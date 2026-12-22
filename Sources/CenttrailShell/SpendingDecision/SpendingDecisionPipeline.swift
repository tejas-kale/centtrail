#if os(macOS)
import Foundation
import Ledger

public enum PipelineStatus: String, Equatable, Sendable {
    case answered
    case followUp = "follow_up"
    case unanswerable
}

public struct SpendingConversationTurn: Equatable, Sendable {
    public let question: String
    public let response: String
    public let status: PipelineStatus
    public let spec: SpendingQuerySpec?
    public let periodType: SpendingPeriodType?

    public init(
        question: String,
        response: String,
        status: PipelineStatus,
        spec: SpendingQuerySpec? = nil,
        periodType: SpendingPeriodType? = nil
    ) {
        self.question = question
        self.response = response
        self.status = status
        self.spec = spec
        self.periodType = periodType
    }
}

public struct SpendingPendingClarification: Equatable, Sendable {
    public let originalQuestion: String
    public let prompt: String
    public let tiedDecision: String?
    public let candidates: [String]

    public init(
        originalQuestion: String,
        prompt: String,
        tiedDecision: String? = nil,
        candidates: [String] = []
    ) {
        self.originalQuestion = originalQuestion
        self.prompt = prompt
        self.tiedDecision = tiedDecision
        self.candidates = candidates
    }
}

public struct SpendingConversationContext: Equatable, Sendable {
    public var turns: [SpendingConversationTurn]
    public var activeSpec: SpendingQuerySpec?
    public var activePeriodType: SpendingPeriodType?
    public var pendingClarification: SpendingPendingClarification?

    public init(
        turns: [SpendingConversationTurn] = [],
        activeSpec: SpendingQuerySpec? = nil,
        activePeriodType: SpendingPeriodType? = nil,
        pendingClarification: SpendingPendingClarification? = nil
    ) {
        self.turns = turns
        self.activeSpec = activeSpec
        self.activePeriodType = activePeriodType
        self.pendingClarification = pendingClarification
    }

    public var isEmpty: Bool {
        turns.isEmpty && activeSpec == nil && pendingClarification == nil
    }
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
    public let updatedContext: SpendingConversationContext

    /// Single sentence summary regardless of status.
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
        accountShortlist: [String],
        hasContext: Bool = false
    ) -> [String: DecisionQuestionDefinition] {
        let answerableInstructions = hasContext
            ? "Is this a spending or budget question, a follow-up to the previous spending question, or a reply to the clarifying question?"
            : "Is this a spending or budget question that a personal expense ledger can answer?"
        let periodInstructions = hasContext
            ? "What time period does the question ask about? If this is a follow-up that does not name a new period, keep the active period from the previous turn; otherwise choose 'this_month' when no period is mentioned."
            : "What time period does the question ask about? Choose 'this_month' when no period is mentioned."
        let currencyInstructions = hasContext
            ? "Which currency applies? If this is a follow-up that does not change the currency, keep the active currency from the previous turn; otherwise choose 'both' when no currency is mentioned."
            : "Which currency is explicitly named in the question? Choose 'both' when no currency is mentioned."
        let categoryInstructions = hasContext
            ? "Which spending category applies? Keep the active category from the previous turn unless the follow-up changes or clears it; otherwise choose 'none' if none is named."
            : "Which spending category is explicitly named in the question? Choose 'none' if only a payee or account is mentioned."
        let payeeInstructions = hasContext
            ? "Which payee filter applies, if any? Keep the active payee from the previous turn unless the follow-up changes or clears it."
            : "Which payee filter applies, if any?"
        let accountInstructions = hasContext
            ? "Which account filter applies, if any? Keep the active account from the previous turn unless the follow-up changes or clears it."
            : "Which account filter applies, if any?"

        var questions: [String: DecisionQuestionDefinition] = [
            "answerable": DecisionQuestionDefinition(
                type: "noul",
                instructions: answerableInstructions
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
                instructions: periodInstructions,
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
                instructions: currencyInstructions,
                criteria: [
                    "EUR": "Only when EUR, euro, euros, or € is explicitly mentioned.",
                    "INR": "Only when INR, rupee, rupees, or ₹ is explicitly mentioned.",
                    "both": "Default when no currency is explicitly mentioned (do not infer currency from a bank, payee, or account name).",
                ]
            ),
        ]

        if !categories.isEmpty {
            questions["category"] = buildOptionalChoice(
                instructions: categoryInstructions,
                noneDescription: "No spending category is explicitly named (do not infer a category from a payee, store, or merchant name).",
                options: categories,
                optionDescription: { "The question explicitly names the \($0) category." }
            )
        }
        if !payeeShortlist.isEmpty {
            questions["payee"] = buildOptionalChoice(
                instructions: payeeInstructions,
                noneDescription: "No payee filter.",
                options: payeeShortlist,
                optionDescription: { "Filter to expenses paid to \($0)." }
            )
        }
        if !accountShortlist.isEmpty {
            questions["account"] = buildOptionalChoice(
                instructions: accountInstructions,
                noneDescription: "No account filter.",
                options: accountShortlist,
                optionDescription: { "Filter to expenses paid from the \($0) account." }
            )
        }
        return questions
    }

    private static func rankedCandidates(for answer: DecisionAnswer) -> [String] {
        answer.probabilities.sorted { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value > rhs.value }
            return lhs.key < rhs.key
        }.map(\.key)
    }

    private static func formatTieFollowUp(decisionName: String, answer: DecisionAnswer) -> String {
        let ranked = rankedCandidates(for: answer)
        let first = ranked[0]
        let second = ranked[1]
        let label = decisionName.replacingOccurrences(of: "_", with: " ")
        return "Your question was close on \(label): did you mean '\(first)' or '\(second)'?"
    }

    private static func deduplicated(_ values: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for value in values where !value.isEmpty && !seen.contains(value) {
            seen.insert(value)
            result.append(value)
        }
        return result
    }

    private static func describeActiveSpec(_ spec: SpendingQuerySpec, periodType: SpendingPeriodType?) -> String {
        let periodText: String
        if let period = spec.period {
            if let periodType {
                periodText = "\(period.start) to \(period.end) (\(periodType.rawValue))"
            } else {
                periodText = "\(period.start) to \(period.end)"
            }
        } else {
            periodText = "all_time"
        }
        let categoryText = spec.filters.category.isEmpty ? "none" : spec.filters.category.joined(separator: ", ")
        let payeeText = spec.filters.payee.isEmpty ? "none" : spec.filters.payee.joined(separator: ", ")
        let accountText = spec.filters.account.isEmpty ? "none" : spec.filters.account.joined(separator: ", ")
        return "measure=\(spec.measure.rawValue), group_by=\(spec.groupBy?.rawValue ?? "none"), period=\(periodText), currency=\(spec.currency.rawValue), category=\(categoryText), payee=\(payeeText), account=\(accountText)"
    }

    private static func buildContextLines(context: SpendingConversationContext) -> [String] {
        guard !context.isEmpty else { return [] }
        var lines: [String] = []
        let recentTurns = context.turns.suffix(6)
        if !recentTurns.isEmpty {
            lines.append("Previous conversation:")
            for turn in recentTurns {
                lines.append("- User: \(turn.question)")
                lines.append("- Assistant: \(turn.response)")
            }
        }
        if let activeSpec = context.activeSpec {
            lines.append("Active query from previous turn: \(describeActiveSpec(activeSpec, periodType: context.activePeriodType))")
        }
        if let pending = context.pendingClarification {
            lines.append("Pending clarification for original question \"\(pending.originalQuestion)\": \(pending.prompt)")
        }
        return lines
    }

    private static func nextContext(
        from context: SpendingConversationContext,
        question: String,
        status: PipelineStatus,
        response: String,
        spec: SpendingQuerySpec? = nil,
        periodType: SpendingPeriodType? = nil,
        pendingClarification: SpendingPendingClarification? = nil
    ) -> SpendingConversationContext {
        var updated = context
        updated.turns.append(
            SpendingConversationTurn(
                question: question,
                response: response,
                status: status,
                spec: spec,
                periodType: periodType
            )
        )
        switch status {
        case .answered:
            if let spec {
                updated.activeSpec = spec
                updated.activePeriodType = periodType
            }
            updated.pendingClarification = nil
        case .followUp:
            updated.pendingClarification = pendingClarification
        case .unanswerable:
            updated.pendingClarification = nil
        }
        return updated
    }

    public func ask(
        _ question: String,
        ledger: Ledger? = nil,
        metadata overrideMetadata: SpendingLedgerMetadata? = nil,
        today: ReportingDate,
        execute: Bool = true,
        context: SpendingConversationContext = SpendingConversationContext()
    ) async throws -> PipelineOutcome {
        let metadata: SpendingLedgerMetadata
        if let overrideMetadata {
            metadata = overrideMetadata
        } else if let ledger {
            metadata = try SpendingLedgerQuery.loadMetadata(from: ledger)
        } else {
            throw DecisionBridgeError.protocolError("Provide either a Ledger or SpendingLedgerMetadata.")
        }

        var payeeCandidates = SpendingShortlist.shortlistPayees(question: question, payees: metadata.payees)
        var accountCandidates = SpendingShortlist.shortlistAccounts(question: question, accounts: metadata.accounts)
        if let pending = context.pendingClarification {
            payeeCandidates.append(contentsOf: SpendingShortlist.shortlistPayees(question: pending.originalQuestion, payees: metadata.payees))
            accountCandidates.append(contentsOf: SpendingShortlist.shortlistAccounts(question: pending.originalQuestion, accounts: metadata.accounts))
        }
        if let activeFilters = context.activeSpec?.filters {
            payeeCandidates.append(contentsOf: activeFilters.payee)
            accountCandidates.append(contentsOf: activeFilters.account)
        }
        let payeeShortlist = Self.deduplicated(payeeCandidates)
        let accountShortlist = Self.deduplicated(accountCandidates)
        let questions = Self.buildDecisionQuestions(
            categories: metadata.categories,
            payeeShortlist: payeeShortlist,
            accountShortlist: accountShortlist,
            hasContext: !context.isEmpty
        )

        // Send only the question, conversation context, reference date, and candidate option lists. Never send ledger rows or raw SQL.
        var stateLines: [String] = ["Today's date: \(today.iso8601)"]
        stateLines.append(contentsOf: Self.buildContextLines(context: context))
        stateLines.append("User question: \(question)")
        stateLines.append("Available currencies: EUR, INR (never combined).")
        let state = stateLines.joined(separator: "\n")

        let decisionResponse = try await client.decide(state: state, questions: questions)
        let answers = decisionResponse.answers

        let clarificationOrigin = context.pendingClarification?.originalQuestion ?? question

        guard let answerable = answers["answerable"], answerable.value.boolValue == true else {
            let reply = "I can only answer questions about your Centtrail spending and monthly budgets."
            return PipelineOutcome(
                question: question,
                status: .unanswerable,
                spec: nil,
                decisions: answers,
                verification: nil,
                answer: nil,
                followUp: reply,
                result: nil,
                updatedContext: Self.nextContext(
                    from: context,
                    question: question,
                    status: .unanswerable,
                    response: reply
                )
            )
        }

        // Check tie margin across all choice decisions in deterministic order.
        let orderedDecisionKeys = ["measure", "group_by", "period_type", "currency", "category", "payee", "account"]
        let extraKeys = answers.keys.filter { !orderedDecisionKeys.contains($0) }.sorted()
        for name in orderedDecisionKeys + extraKeys {
            guard let ans = answers[name] else { continue }
            if ans.questionType == "choice" && ans.topTwoMargin() < tieMargin {
                let prompt = Self.formatTieFollowUp(decisionName: name, answer: ans)
                let candidates = Array(Self.rankedCandidates(for: ans).prefix(2))
                let pending = SpendingPendingClarification(
                    originalQuestion: clarificationOrigin,
                    prompt: prompt,
                    tiedDecision: name,
                    candidates: candidates
                )
                return PipelineOutcome(
                    question: question,
                    status: .followUp,
                    spec: nil,
                    decisions: answers,
                    verification: nil,
                    answer: nil,
                    followUp: prompt,
                    result: nil,
                    updatedContext: Self.nextContext(
                        from: context,
                        question: question,
                        status: .followUp,
                        response: prompt,
                        pendingClarification: pending
                    )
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
            let prompt = "Monthly budgets are tracked per category for the current month only. Would you like to check this month's budget instead?"
            let pending = SpendingPendingClarification(
                originalQuestion: clarificationOrigin,
                prompt: prompt
            )
            return PipelineOutcome(
                question: question,
                status: .followUp,
                spec: nil,
                decisions: answers,
                verification: nil,
                answer: nil,
                followUp: prompt,
                result: nil,
                updatedContext: Self.nextContext(
                    from: context,
                    question: question,
                    status: .followUp,
                    response: prompt,
                    pendingClarification: pending
                )
            )
        }

        var periodObj = SpendingDateResolver.resolvePeriod(periodType: periodType, question: question, today: today)
        if periodObj == nil && (periodType == .lastNDays || periodType == .namedMonth) {
            if let pending = context.pendingClarification {
                periodObj = SpendingDateResolver.resolvePeriod(
                    periodType: periodType,
                    question: pending.originalQuestion,
                    today: today
                )
            }
            if periodObj == nil && context.activePeriodType == periodType {
                periodObj = context.activeSpec?.period
            }
        }
        if (periodType == .lastNDays || periodType == .namedMonth) && periodObj == nil {
            let prompt = "Which specific month or number of days did you want me to check?"
            let pending = SpendingPendingClarification(
                originalQuestion: clarificationOrigin,
                prompt: prompt
            )
            return PipelineOutcome(
                question: question,
                status: .followUp,
                spec: nil,
                decisions: answers,
                verification: nil,
                answer: nil,
                followUp: prompt,
                result: nil,
                updatedContext: Self.nextContext(
                    from: context,
                    question: question,
                    status: .followUp,
                    response: prompt,
                    pendingClarification: pending
                )
            )
        }

        var (sort, limit) = SpendingDateResolver.extractLimitAndSort(
            question: question,
            measure: measure,
            groupBy: groupBy
        )
        if sort == nil && limit == nil, let pending = context.pendingClarification {
            (sort, limit) = SpendingDateResolver.extractLimitAndSort(
                question: pending.originalQuestion,
                measure: measure,
                groupBy: groupBy
            )
        }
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
            "Defaults: this_month when no period is named; currency='both' when no currency is named; empty category/payee/account filters unless explicitly named. Follow-up turns inherit active filters and period from the previous turn unless changed.",
        ]
        verifyLines.append(contentsOf: Self.buildContextLines(context: context))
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
            let prompt = "I'm not sure I understood the exact filter or time period. Could you rephrase your spending question?"
            let pending = SpendingPendingClarification(
                originalQuestion: clarificationOrigin,
                prompt: prompt
            )
            return PipelineOutcome(
                question: question,
                status: .followUp,
                spec: spec,
                decisions: answers,
                verification: verification,
                answer: nil,
                followUp: prompt,
                result: nil,
                updatedContext: Self.nextContext(
                    from: context,
                    question: question,
                    status: .followUp,
                    response: prompt,
                    spec: spec,
                    pendingClarification: pending
                )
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

        let responseText = formatted ?? "I could not answer that spending question."
        return PipelineOutcome(
            question: question,
            status: .answered,
            spec: spec,
            decisions: answers,
            verification: verification,
            answer: formatted,
            followUp: nil,
            result: result,
            updatedContext: Self.nextContext(
                from: context,
                question: question,
                status: .answered,
                response: responseText,
                spec: spec,
                periodType: periodType
            )
        )
    }

    /// Executes an already-verified `.answered` outcome against `ledger` on the caller's actor.
    public static func execute(
        _ outcome: PipelineOutcome,
        on ledger: Ledger,
        today: ReportingDate
    ) throws -> PipelineOutcome {
        guard outcome.status == .answered, let spec = outcome.spec else {
            return outcome
        }
        let currentMonth = String(format: "%04d-%02d", today.year, today.month)
        let executed = try SpendingLedgerQuery.execute(spec: spec, on: ledger, currentMonth: currentMonth)
        let formatted = SpendingAnswerFormatter.formatAnswer(spec: spec, result: executed)
        var updatedContext = outcome.updatedContext
        if let last = updatedContext.turns.last {
            updatedContext.turns[updatedContext.turns.count - 1] = SpendingConversationTurn(
                question: last.question,
                response: formatted,
                status: last.status,
                spec: last.spec,
                periodType: last.periodType
            )
        }
        return PipelineOutcome(
            question: outcome.question,
            status: outcome.status,
            spec: spec,
            decisions: outcome.decisions,
            verification: outcome.verification,
            answer: formatted,
            followUp: nil,
            result: executed,
            updatedContext: updatedContext
        )
    }
}
#endif
