#if os(macOS)
import Foundation
import Ledger

public enum PipelineStatus: String, Equatable, Sendable {
    case answered
    case followUp = "follow_up"
    case unanswerable
}

public struct PipelineOutcome: Equatable, Sendable {
    public let question: String
    public let status: PipelineStatus
    public let spec: SpendingQuerySpec?
    public let decisions: [String: DecisionAnswer]
    public let verification: DecisionAnswer?
    public let answer: String?
    public let followUp: String?
    public let result: SpendingQueryResult?

    /// Single sentence to speak or return to Siri regardless of status.
    public var spokenResponse: String {
        answer ?? followUp ?? "I could not answer that spending question."
    }
}

public struct SpendingDecisionPipeline: Sendable {
    public static let defaultTieMargin = 0.15

    public let client: DecisionBridgeClient
    public let tieMargin: Double

    public init(
        client: DecisionBridgeClient,
        tieMargin: Double = SpendingDecisionPipeline.defaultTieMargin
    ) {
        self.client = client
        self.tieMargin = tieMargin
    }

    private static func buildOptionalChoice(
        instructions: String,
        noneDescription: String,
        options: [String],
        optionDescription: (String) -> String
    ) -> DecisionQuestionDefinition {
        var criteria: [String: String] = ["none": noneDescription]
        for opt in options {
            criteria[opt] = optionDescription(opt)
        }
        return DecisionQuestionDefinition(type: "choice", instructions: instructions, criteria: criteria)
    }

    static func buildDecisionQuestions(
        categories: [String],
        payeeShortlist: [String],
        accountShortlist: [String]
    ) -> [String: DecisionQuestionDefinition] {
        var questions: [String: DecisionQuestionDefinition] = [
            "answerable": DecisionQuestionDefinition(
                type: "noul",
                instructions: "Is this a spending or budget question that a personal expense ledger can answer?"
            ),
            "measure": DecisionQuestionDefinition(
                type: "choice",
                instructions: "Which measure is the user asking for?",
                criteria: [
                    "total": "Total amount spent (sum of expenses).",
                    "count": "Number of spending entries or transactions.",
                    "average": "Average amount per spending entry.",
                    "list": "List of individual spending entries.",
                    "budget_left": "Remaining monthly budget allowance for a category.",
                ]
            ),
            "group_by": DecisionQuestionDefinition(
                type: "choice",
                instructions: "How should the results be grouped?",
                criteria: [
                    "none": "No grouping; return a single aggregate or list.",
                    "category": "Group results by spending category.",
                    "payee": "Group results by payee or merchant.",
                    "account": "Group results by bank or cash account.",
                    "month": "Group results by calendar month.",
                ]
            ),
            "period_type": DecisionQuestionDefinition(
                type: "choice",
                instructions: "What time period does the question ask about? Choose 'this_month' when no period is mentioned.",
                criteria: [
                    "this_month": "The current calendar month up to today (default when no time period is mentioned, including 'last N purchases' or 'last N entries' without a date range).",
                    "last_month": "The previous calendar month.",
                    "this_year": "The current calendar year up to today.",
                    "last_n_days": "A rolling window of the last N days or weeks (only when days or weeks are mentioned, never for 'last N purchases' or 'last N entries').",
                    "named_month": "A specific named calendar month such as October or November 2025.",
                    "all_time": "Only when the question explicitly asks for all time, ever, or overall.",
                ]
            ),
            "currency": DecisionQuestionDefinition(
                type: "choice",
                instructions: "Which currency is explicitly named in the question? Choose 'both' when no currency is mentioned.",
                criteria: [
                    "EUR": "Only when EUR, euro, euros, or € is explicitly mentioned.",
                    "INR": "Only when INR, rupee, rupees, or ₹ is explicitly mentioned.",
                    "both": "Default when no currency is explicitly mentioned (do not infer currency from a bank, payee, or account name).",
                ]
            ),
        ]

        if !categories.isEmpty {
            questions["category"] = buildOptionalChoice(
                instructions: "Which spending category is explicitly named in the question? Choose 'none' if only a payee or account is mentioned.",
                noneDescription: "No spending category is explicitly named (do not infer a category from a payee, store, or merchant name).",
                options: categories,
                optionDescription: { "The question explicitly names the \($0) category." }
            )
        }
        if !payeeShortlist.isEmpty {
            questions["payee"] = buildOptionalChoice(
                instructions: "Which payee filter applies, if any?",
                noneDescription: "No payee filter.",
                options: payeeShortlist,
                optionDescription: { "Filter to expenses paid to \($0)." }
            )
        }
        if !accountShortlist.isEmpty {
            questions["account"] = buildOptionalChoice(
                instructions: "Which account filter applies, if any?",
                noneDescription: "No account filter.",
                options: accountShortlist,
                optionDescription: { "Filter to expenses paid from the \($0) account." }
            )
        }
        return questions
    }

    private static func formatTieFollowUp(decisionName: String, answer: DecisionAnswer) -> String {
        let ranked = answer.probabilities.sorted { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value > rhs.value }
            return lhs.key < rhs.key
        }
        let first = ranked[0].key
        let second = ranked[1].key
        let label = decisionName.replacingOccurrences(of: "_", with: " ")
        return "Your question was close on \(label): did you mean '\(first)' or '\(second)'?"
    }

    public func ask(
        _ question: String,
        ledger: Ledger? = nil,
        metadata overrideMetadata: SpendingLedgerMetadata? = nil,
        today: ReportingDate,
        execute: Bool = true
    ) async throws -> PipelineOutcome {
        let metadata: SpendingLedgerMetadata
        if let overrideMetadata {
            metadata = overrideMetadata
        } else if let ledger {
            metadata = try SpendingLedgerQuery.loadMetadata(from: ledger)
        } else {
            throw DecisionBridgeError.protocolError("Provide either a Ledger or SpendingLedgerMetadata.")
        }

        let payeeShortlist = SpendingShortlist.shortlistPayees(question: question, payees: metadata.payees)
        let accountShortlist = SpendingShortlist.shortlistAccounts(question: question, accounts: metadata.accounts)
        let questions = Self.buildDecisionQuestions(
            categories: metadata.categories,
            payeeShortlist: payeeShortlist,
            accountShortlist: accountShortlist
        )

        // Send only the spoken question, reference date, and candidate option lists. Never send ledger rows or raw SQL.
        let state = """
            Today's date: \(today.iso8601)
            User question: \(question)
            Available currencies: EUR, INR (never combined).
            """
        let decisionResponse = try await client.decide(state: state, questions: questions)
        let answers = decisionResponse.answers

        guard let answerable = answers["answerable"], answerable.value.boolValue == true else {
            return PipelineOutcome(
                question: question,
                status: .unanswerable,
                spec: nil,
                decisions: answers,
                verification: nil,
                answer: nil,
                followUp: "I can only answer questions about your Centtrail spending and monthly budgets.",
                result: nil
            )
        }

        // Check tie margin across all choice decisions in deterministic order.
        let orderedDecisionKeys = ["measure", "group_by", "period_type", "currency", "category", "payee", "account"]
        let extraKeys = answers.keys.filter { !orderedDecisionKeys.contains($0) }.sorted()
        for name in orderedDecisionKeys + extraKeys {
            guard let ans = answers[name] else { continue }
            if ans.questionType == "choice" && ans.topTwoMargin() < tieMargin {
                return PipelineOutcome(
                    question: question,
                    status: .followUp,
                    spec: nil,
                    decisions: answers,
                    verification: nil,
                    answer: nil,
                    followUp: Self.formatTieFollowUp(decisionName: name, answer: ans),
                    result: nil
                )
            }
        }

        guard let measureRaw = answers["measure"]?.value.stringValue,
              let measure = SpendingMeasure(rawValue: measureRaw) else {
            throw DecisionBridgeError.protocolError("Unsupported measure returned by decision-bridge.")
        }
        let rawGroup = answers["group_by"]?.value.stringValue ?? "none"
        let groupBy: SpendingGroupBy?
        if rawGroup == "none" {
            groupBy = nil
        } else if let parsed = SpendingGroupBy(rawValue: rawGroup) {
            groupBy = parsed
        } else {
            throw DecisionBridgeError.protocolError("Unsupported group_by returned by decision-bridge: \(rawGroup)")
        }

        guard let periodTypeRaw = answers["period_type"]?.value.stringValue,
              let periodType = SpendingPeriodType(rawValue: periodTypeRaw) else {
            throw DecisionBridgeError.protocolError("Unsupported period_type returned by decision-bridge.")
        }
        guard let currencyRaw = answers["currency"]?.value.stringValue,
              let currency = SpendingCurrencyFilter(rawValue: currencyRaw) else {
            throw DecisionBridgeError.protocolError("Unsupported currency returned by decision-bridge.")
        }

        let rawCategory = answers["category"]?.value.stringValue ?? "none"
        let categoriesFilter = rawCategory == "none" ? [] : [rawCategory]

        let rawPayee = answers["payee"]?.value.stringValue ?? "none"
        let payeesFilter = rawPayee == "none" ? [] : [rawPayee]

        let rawAccount = answers["account"]?.value.stringValue ?? "none"
        let accountsFilter = rawAccount == "none" ? [] : [rawAccount]

        if measure == .budgetLeft && (
            periodType != .thisMonth
                || groupBy != nil
                || !payeesFilter.isEmpty
                || !accountsFilter.isEmpty
        ) {
            return PipelineOutcome(
                question: question,
                status: .followUp,
                spec: nil,
                decisions: answers,
                verification: nil,
                answer: nil,
                followUp: "Monthly budgets are tracked per category for the current month only. Would you like to check this month's budget instead?",
                result: nil
            )
        }

        let periodObj = SpendingDateResolver.resolvePeriod(periodType: periodType, question: question, today: today)
        if (periodType == .lastNDays || periodType == .namedMonth) && periodObj == nil {
            return PipelineOutcome(
                question: question,
                status: .followUp,
                spec: nil,
                decisions: answers,
                verification: nil,
                answer: nil,
                followUp: "Which specific month or number of days did you want me to check?",
                result: nil
            )
        }

        let (sort, limit) = SpendingDateResolver.extractLimitAndSort(
            question: question,
            measure: measure,
            groupBy: groupBy
        )
        let spec = try SpendingQuerySpec(
            measure: measure,
            currency: currency,
            groupBy: groupBy,
            period: periodObj,
            filters: SpendingQueryFilters(
                category: categoriesFilter,
                payee: payeesFilter,
                account: accountsFilter
            ),
            sort: sort,
            limit: limit
        )

        // Final noul verification: fail closed unless decisively yes.
        var verifyLines: [String] = [
            "Today's date: \(today.iso8601)",
            "Defaults: this_month when no period is named; currency='both' when no currency is named; empty category/payee/account filters unless explicitly named.",
        ]
        if let periodObj {
            verifyLines.append("Resolved period (\(periodType.rawValue)): \(periodObj.start) to \(periodObj.end)")
        } else {
            verifyLines.append("Resolved period (\(periodType.rawValue)): period=null means all time (no date filter)")
        }
        if !payeesFilter.isEmpty {
            var aliasesByName: [String: [String]] = [:]
            for payee in metadata.payees {
                var merged = aliasesByName[payee.name] ?? []
                for alias in payee.aliases where !merged.contains(alias) {
                    merged.append(alias)
                }
                aliasesByName[payee.name] = merged
            }
            let aliasNotes = payeesFilter.compactMap { payeeName -> String? in
                guard let aliases = aliasesByName[payeeName], !aliases.isEmpty else { return nil }
                return "\(payeeName) (aliases: \(aliases.joined(separator: ", ")))"
            }
            if !aliasNotes.isEmpty {
                verifyLines.append("Resolved payee aliases: \(aliasNotes.joined(separator: "; "))")
            }
        }
        verifyLines.append("User question: \(question)")
        verifyLines.append("Proposed query spec: \(try spec.canonicalJSONString())")
        let verifyState = verifyLines.joined(separator: "\n")

        let verifyResponse = try await client.decide(
            state: verifyState,
            questions: [
                "spec_matches": DecisionQuestionDefinition(
                    type: "noul",
                    instructions: "Does this query spec accurately match the user's question?"
                ),
            ]
        )
        let verification = verifyResponse.answers["spec_matches"]
        let isVerified: Bool = {
            guard let verification,
                  verification.value.boolValue == true,
                  let yesProb = verification.probabilities["yes"],
                  let noProb = verification.probabilities["no"],
                  yesProb.isFinite,
                  noProb.isFinite else {
                return false
            }
            return yesProb >= 0.5 && (yesProb - noProb) >= tieMargin
        }()

        if !isVerified {
            return PipelineOutcome(
                question: question,
                status: .followUp,
                spec: spec,
                decisions: answers,
                verification: verification,
                answer: nil,
                followUp: "I'm not sure I understood the exact filter or time period. Could you rephrase your spending question?",
                result: nil
            )
        }

        var result: SpendingQueryResult?
        var formatted: String?
        if execute, let ledger {
            let currentMonth = String(format: "%04d-%02d", today.year, today.month)
            let executed = try SpendingLedgerQuery.execute(spec: spec, on: ledger, currentMonth: currentMonth)
            result = executed
            formatted = SpendingAnswerFormatter.formatAnswer(spec: spec, result: executed)
        }

        return PipelineOutcome(
            question: question,
            status: .answered,
            spec: spec,
            decisions: answers,
            verification: verification,
            answer: formatted,
            followUp: nil,
            result: result
        )
    }
}
#endif
