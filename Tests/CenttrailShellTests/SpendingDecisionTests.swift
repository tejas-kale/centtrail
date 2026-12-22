#if os(macOS)
@testable import CenttrailShell
import Foundation
import Ledger
import Testing

struct SpendingDecisionTests {
    // MARK: - Shortlisting

    @Test func shortlistPayeesMatchesExactFuzzyAndAliases() {
        let payees = [
            PayeeShortlistInfo(name: "REWE", aliases: ["Rewe Markt", "Rewe City"]),
            PayeeShortlistInfo(name: "Lidl", aliases: ["Lidl Filiale"]),
            PayeeShortlistInfo(name: "Amazon", aliases: ["AMZN Mktp"]),
            PayeeShortlistInfo(name: "Deutsche Bahn", aliases: ["DB Bahn"]),
        ]

        #expect(SpendingShortlist.shortlistPayees(question: "How much did I spend at Lidl this month?", payees: payees) == ["Lidl"])
        #expect(SpendingShortlist.shortlistPayees(question: "Total at Rewe City last month", payees: payees) == ["REWE"])
        #expect(SpendingShortlist.shortlistPayees(question: "How much at Amzon this year?", payees: payees) == ["Amazon"])
        #expect(SpendingShortlist.shortlistPayees(question: "How much did I spend this month?", payees: payees).isEmpty)
    }

    @Test func shortlistAccountsMatchesExactAndFuzzy() {
        let accounts = ["N26", "Commerzbank", "India", "Cash"]
        #expect(SpendingShortlist.shortlistAccounts(question: "Expenses from N26 this month", accounts: accounts) == ["N26"])
        #expect(SpendingShortlist.shortlistAccounts(question: "Paid with Comerzbank", accounts: accounts) == ["Commerzbank"])
        #expect(SpendingShortlist.shortlistAccounts(question: "Total spending this month", accounts: accounts).isEmpty)
    }

    // MARK: - Dates, Sort & Limit

    @Test func resolvePeriodHandlesAllPeriodTypes() throws {
        let today = try #require(ReportingDate(iso8601: "2026-03-15"))

        #expect(SpendingDateResolver.resolvePeriod(periodType: .thisMonth, question: "this month", today: today)
            == SpendingPeriod(start: "2026-03-01", end: "2026-03-15"))
        #expect(SpendingDateResolver.resolvePeriod(periodType: .lastMonth, question: "last month", today: today)
            == SpendingPeriod(start: "2026-02-01", end: "2026-02-28"))
        #expect(SpendingDateResolver.resolvePeriod(periodType: .thisYear, question: "this year", today: today)
            == SpendingPeriod(start: "2026-01-01", end: "2026-03-15"))
        #expect(SpendingDateResolver.resolvePeriod(periodType: .lastNDays, question: "last 7 days", today: today)
            == SpendingPeriod(start: "2026-03-09", end: "2026-03-15"))
        #expect(SpendingDateResolver.resolvePeriod(periodType: .lastNDays, question: "past two weeks", today: today)
            == SpendingPeriod(start: "2026-03-02", end: "2026-03-15"))
        #expect(SpendingDateResolver.resolvePeriod(periodType: .lastNDays, question: "last week", today: today)
            == SpendingPeriod(start: "2026-03-09", end: "2026-03-15"))
        #expect(SpendingDateResolver.resolvePeriod(periodType: .namedMonth, question: "in January", today: today)
            == SpendingPeriod(start: "2026-01-01", end: "2026-01-31"))
        #expect(SpendingDateResolver.resolvePeriod(periodType: .namedMonth, question: "in November", today: today)
            == SpendingPeriod(start: "2025-11-01", end: "2025-11-30"))
        #expect(SpendingDateResolver.resolvePeriod(periodType: .namedMonth, question: "October 2024", today: today)
            == SpendingPeriod(start: "2024-10-01", end: "2024-10-31"))
        #expect(SpendingDateResolver.resolvePeriod(periodType: .allTime, question: "all time", today: today) == nil)
        #expect(SpendingDateResolver.resolvePeriod(periodType: .namedMonth, question: "no month here", today: today) == nil)
        #expect(SpendingDateResolver.resolvePeriod(periodType: .lastNDays, question: "recently", today: today) == nil)
    }

    @Test func resolvePeriodLastMonthHandlesJanuaryRollover() throws {
        let jan = try #require(ReportingDate(iso8601: "2026-01-10"))
        #expect(SpendingDateResolver.resolvePeriod(periodType: .lastMonth, question: "last month", today: jan)
            == SpendingPeriod(start: "2025-12-01", end: "2025-12-31"))
    }

    @Test func extractLimitAndSortHandlesCountsLimitsAndDirections() {
        let topThree = SpendingDateResolver.extractLimitAndSort(
            question: "Top 3 categories this month",
            measure: .total,
            groupBy: .category
        )
        #expect(topThree.limit == 3)
        #expect(topThree.sort == SpendingSort(by: .amount, direction: .desc))

        let recentList = SpendingDateResolver.extractLimitAndSort(
            question: "Show my last five purchases",
            measure: .list
        )
        #expect(recentList.limit == 5)
        #expect(recentList.sort == SpendingSort(by: .date, direction: .desc))

        let daysNotLimit = SpendingDateResolver.extractLimitAndSort(
            question: "Total spent in the last 14 days",
            measure: .total
        )
        #expect(daysNotLimit.limit == nil)
        #expect(daysNotLimit.sort == nil)

        let capped = SpendingDateResolver.extractLimitAndSort(
            question: "Show top 250 expenses",
            measure: .list
        )
        #expect(capped.limit == 100)
    }

    // MARK: - DecisionBridgeClient

    @Test func clientEnforcesFixedEndpointRefusesRedirectsAndValidatesHealthStrictly() async throws {
        #expect(throws: DecisionBridgeError.self) {
            _ = try DecisionBridgeClient.validateEndpointURL("https://127.0.0.1:47616")
        }
        #expect(throws: DecisionBridgeError.self) {
            _ = try DecisionBridgeClient.validateEndpointURL("http://localhost:47616")
        }
        #expect(throws: DecisionBridgeError.self) {
            _ = try DecisionBridgeClient.validateEndpointURL("http://127.0.0.1:47617")
        }
        #expect(throws: DecisionBridgeError.self) {
            _ = try DecisionBridgeClient.validateEndpointURL("http://192.168.1.10:47616")
        }
        #expect(try DecisionBridgeClient.validateEndpointURL("http://127.0.0.1:47616/health") == "http://127.0.0.1:47616/health")

        let redirectClient = DecisionBridgeClient(transport: { _, _, _, _, _ in
            BridgeHTTPResponse(statusCode: 302, headers: ["Location": "http://example.com"], body: Data())
        })
        await #expect(throws: DecisionBridgeError.self) {
            _ = try await redirectClient.decide(
                state: "test",
                questions: ["answerable": DecisionQuestionDefinition(type: "noul", instructions: "ok?")]
            )
        }

        actor Recorder {
            var capturedHeaders: [String: String] = [:]
            var capturedTimeout: TimeInterval = 0
            var capturedURL: String = ""
            func record(url: URL, headers: [String: String], timeout: TimeInterval) {
                capturedURL = url.absoluteString
                capturedHeaders = headers
                capturedTimeout = timeout
            }
        }
        let recorder = Recorder()
        let okClient = DecisionBridgeClient(transport: { _, url, headers, _, timeout in
            await recorder.record(url: url, headers: headers, timeout: timeout)
            return BridgeHTTPResponse(statusCode: 200, body: Data(#"{"ok": true}"#.utf8))
        })
        #expect(await okClient.checkHealth(timeout: 30.0) == true)
        #expect(await recorder.capturedURL == "http://127.0.0.1:47616/health")
        #expect(await recorder.capturedHeaders[DecisionBridgeClient.bridgeHeaderName] == DecisionBridgeClient.bridgeHeaderValue)
        #expect(await recorder.capturedTimeout == 30.0)

        let status204Client = DecisionBridgeClient(transport: { _, _, _, _, _ in
            BridgeHTTPResponse(statusCode: 204, body: Data(#"{"ok": true}"#.utf8))
        })
        #expect(await status204Client.checkHealth() == false)

        let numericOneHealthClient = DecisionBridgeClient(transport: { _, _, _, _, _ in
            BridgeHTTPResponse(statusCode: 200, body: Data(#"{"ok": 1}"#.utf8))
        })
        #expect(await numericOneHealthClient.checkHealth() == false)

        let badHealthClient = DecisionBridgeClient(transport: { _, _, _, _, _ in
            BridgeHTTPResponse(statusCode: 200, body: Data(#"{"ok": false}"#.utf8))
        })
        #expect(await badHealthClient.checkHealth() == false)

        let offlineClient = DecisionBridgeClient(transport: { _, _, _, _, _ in
            throw DecisionBridgeError.unavailable("connection refused")
        })
        #expect(await offlineClient.checkHealth() == false)
    }

    // MARK: - SQL, Ledger Execution, EUR/INR Separation & Formatter

    @Test func ledgerExecutionSeparatesEURAndINRAndFormatsOneSentence() throws {
        try withTempLedger { ledger in
            let accounts = try ledger.accounts()
            let n26 = try #require(accounts.first { $0.name == "N26" })
            let india = try #require(accounts.first { $0.name == "India" })
            try ledger.setAccountCurrency(id: india.id, to: .inr)
            let supermarket = try #require(try ledger.categories().first { $0.name == "Supermarket" })
            let restaurant = try #require(try ledger.categories().first { $0.name == "Restaurant" })

            let d1 = try #require(ReportingDate(iso8601: "2026-11-05"))
            let d2 = try #require(ReportingDate(iso8601: "2026-11-10"))
            _ = try ledger.record(EntryDraft(
                amount: Cents(4250),
                kind: .expense,
                payee: "Lidl",
                reportingDate: d1,
                categoryID: supermarket.id,
                accountID: n26.id
            ))
            _ = try ledger.record(EntryDraft(
                amount: Cents(150_000),
                kind: .expense,
                payee: "BigBasket",
                reportingDate: d2,
                categoryID: supermarket.id,
                accountID: india.id
            ))
            _ = try ledger.record(EntryDraft(
                amount: Cents(2000),
                kind: .expense,
                payee: "Cafe",
                reportingDate: d2,
                categoryID: restaurant.id,
                accountID: n26.id
            ))

            let spec = try SpendingQuerySpec(
                measure: .total,
                currency: .both,
                period: SpendingPeriod(start: "2026-11-01", end: "2026-11-15")
            )
            let result = try SpendingLedgerQuery.execute(spec: spec, on: ledger, currentMonth: "2026-11")
            #expect(result.rows.count == 2)
            #expect(result.rows[0]["currency"] == .text("EUR"))
            #expect(result.rows[0]["total_cents"] == .integer(6250))
            #expect(result.rows[1]["currency"] == .text("INR"))
            #expect(result.rows[1]["total_cents"] == .integer(150_000))

            let sentence = SpendingAnswerFormatter.formatAnswer(spec: spec, result: result)
            #expect(sentence == "You spent €62.50 and ₹1,500.00 from 1 to 15 November 2026.")

            // Single currency EUR only
            let eurSpec = try SpendingQuerySpec(
                measure: .total,
                currency: .eur,
                period: SpendingPeriod(start: "2026-11-01", end: "2026-11-15"),
                filters: SpendingQueryFilters(category: ["Supermarket"])
            )
            let eurResult = try SpendingLedgerQuery.execute(spec: eurSpec, on: ledger, currentMonth: "2026-11")
            let eurSentence = SpendingAnswerFormatter.formatAnswer(spec: eurSpec, result: eurResult)
            #expect(eurSentence == "You spent €42.50 on Supermarket from 1 to 15 November 2026.")

            // Count across both currencies
            let countSpec = try SpendingQuerySpec(
                measure: .count,
                currency: .both,
                period: SpendingPeriod(start: "2026-11-01", end: "2026-11-15")
            )
            let countResult = try SpendingLedgerQuery.execute(spec: countSpec, on: ledger, currentMonth: "2026-11")
            let countSentence = SpendingAnswerFormatter.formatAnswer(spec: countSpec, result: countResult)
            #expect(countSentence == "You had 3 spending entries (2 in EUR, 1 in INR) from 1 to 15 November 2026.")
        }
    }

    @Test func formatterOmitsZeroTotalCurrenciesUnlessAllAreZero() throws {
        let period = SpendingPeriod(start: "2026-11-01", end: "2026-11-30")
        let spec = try SpendingQuerySpec(measure: .total, currency: .both, period: period)

        let eurOnlyResult = SpendingQueryResult(
            columns: ["currency", "total_cents", "entry_count"],
            rows: [
                ["currency": .text("EUR"), "total_cents": .integer(4250), "entry_count": .integer(1)],
                ["currency": .text("INR"), "total_cents": .integer(0), "entry_count": .integer(0)],
            ],
            truncated: false,
            sql: "",
            arguments: []
        )
        #expect(SpendingAnswerFormatter.formatAnswer(spec: spec, result: eurOnlyResult) == "You spent €42.50 in November 2026.")

        let inrOnlyResult = SpendingQueryResult(
            columns: ["currency", "total_cents", "entry_count"],
            rows: [
                ["currency": .text("EUR"), "total_cents": .integer(0), "entry_count": .integer(0)],
                ["currency": .text("INR"), "total_cents": .integer(150_000), "entry_count": .integer(2)],
            ],
            truncated: false,
            sql: "",
            arguments: []
        )
        #expect(SpendingAnswerFormatter.formatAnswer(spec: spec, result: inrOnlyResult) == "You spent ₹1,500.00 in November 2026.")

        let allZeroResult = SpendingQueryResult(
            columns: ["currency", "total_cents", "entry_count"],
            rows: [
                ["currency": .text("EUR"), "total_cents": .integer(0), "entry_count": .integer(0)],
                ["currency": .text("INR"), "total_cents": .integer(0), "entry_count": .integer(0)],
            ],
            truncated: false,
            sql: "",
            arguments: []
        )
        #expect(SpendingAnswerFormatter.formatAnswer(spec: spec, result: allZeroResult) == "You spent €0.00 and ₹0.00 in November 2026.")
    }

    @Test func formatterFormatsPlainEnglishDateRanges() {
        #expect(SpendingAnswerFormatter.formatPeriod(SpendingPeriod(start: "2026-11-01", end: "2026-11-30")) == "in November 2026")
        #expect(SpendingAnswerFormatter.formatPeriod(SpendingPeriod(start: "2026-02-01", end: "2026-02-28")) == "in February 2026")
        #expect(SpendingAnswerFormatter.formatPeriod(SpendingPeriod(start: "2024-02-01", end: "2024-02-29")) == "in February 2024")
        #expect(SpendingAnswerFormatter.formatPeriod(SpendingPeriod(start: "2026-01-01", end: "2026-12-31")) == "in 2026")
        #expect(SpendingAnswerFormatter.formatPeriod(SpendingPeriod(start: "2026-11-01", end: "2026-11-15")) == "from 1 to 15 November 2026")
        #expect(SpendingAnswerFormatter.formatPeriod(SpendingPeriod(start: "2026-01-01", end: "2026-03-15")) == "from 1 January to 15 March 2026")
        #expect(SpendingAnswerFormatter.formatPeriod(SpendingPeriod(start: "2025-12-20", end: "2026-01-10")) == "from 20 December 2025 to 10 January 2026")
        #expect(SpendingAnswerFormatter.formatPeriod(SpendingPeriod(start: "2026-11-15", end: "2026-11-15")) == "on 15 November 2026")
    }

    @Test func budgetLeftExecutesAgainstBudgetsViewAndValidatesScope() throws {
        try withTempLedger { ledger in
            let supermarket = try #require(try ledger.categories().first { $0.name == "Supermarket" })
            try ledger.setBudget(categoryID: supermarket.id, amount: Cents(40_000), currency: .eur)

            let now = Date()
            let cal = Calendar(identifier: .gregorian)
            let comps = cal.dateComponents([.year, .month], from: now)
            let currentMonth = String(format: "%04d-%02d", comps.year!, comps.month!)
            let todayDate = try #require(ReportingDate(iso8601: "\(currentMonth)-05"))
            let futureDate = try #require(ReportingDate(iso8601: "\(currentMonth)-20"))
            let n26 = try #require(try ledger.accounts().first { $0.name == "N26" })

            _ = try ledger.record(EntryDraft(
                amount: Cents(12_500),
                kind: .expense,
                payee: "Lidl",
                reportingDate: todayDate,
                categoryID: supermarket.id,
                accountID: n26.id
            ))
            // Future-dated expense later in the same month must not reduce budget left as of todayDate.
            _ = try ledger.record(EntryDraft(
                amount: Cents(5_000),
                kind: .expense,
                payee: "REWE",
                reportingDate: futureDate,
                categoryID: supermarket.id,
                accountID: n26.id
            ))

            let spec = try SpendingQuerySpec(
                measure: .budgetLeft,
                currency: .eur,
                period: SpendingPeriod(start: "\(currentMonth)-01", end: "\(currentMonth)-05"),
                filters: SpendingQueryFilters(category: ["Supermarket"])
            )
            let result = try SpendingLedgerQuery.execute(spec: spec, on: ledger, currentMonth: currentMonth)
            let answer = SpendingAnswerFormatter.formatAnswer(spec: spec, result: result)
            #expect(answer == "Supermarket has €275.00 left this month (€125.00 spent of €400.00).")

            let badPeriodSpec = try SpendingQuerySpec(
                measure: .budgetLeft,
                currency: .eur,
                period: SpendingPeriod(start: "2020-01-01", end: "2020-01-31")
            )
            #expect(throws: SpendingSpecError.self) {
                _ = try SpendingLedgerQuery.execute(spec: badPeriodSpec, on: ledger, currentMonth: currentMonth)
            }
        }
    }

    @Test func formatterHonoursExplicitLimitAndLabelsTruncatedLists() throws {
        let rows: [[String: AnalysisValue]] = (1...7).map { i in
            [
                "payee": .text("Shop\(i)"),
                "amount_cents": .integer(Int64(i * 100)),
                "currency": .text("EUR"),
                "reporting_date": .text("2026-11-0\(i)"),
            ]
        }
        let result = SpendingQueryResult(
            columns: ["reporting_date", "payee", "currency", "amount_cents"],
            rows: rows,
            truncated: false,
            sql: "",
            arguments: []
        )

        let explicitLimitSpec = try SpendingQuerySpec(
            measure: .list,
            currency: .eur,
            period: SpendingPeriod(start: "2026-11-01", end: "2026-11-15"),
            limit: 7
        )
        let explicitAnswer = SpendingAnswerFormatter.formatAnswer(spec: explicitLimitSpec, result: result)
        #expect(explicitAnswer.contains("Shop7"))
        #expect(!explicitAnswer.contains("showing first"))

        let defaultLimitSpec = try SpendingQuerySpec(
            measure: .list,
            currency: .eur,
            period: SpendingPeriod(start: "2026-11-01", end: "2026-11-15")
        )
        let truncatedAnswer = SpendingAnswerFormatter.formatAnswer(spec: defaultLimitSpec, result: result)
        #expect(truncatedAnswer.contains("Found 7 entries"))
        #expect(truncatedAnswer.contains("(showing first 5)"))
        #expect(truncatedAnswer.contains("Shop5"))
        #expect(!truncatedAnswer.contains("Shop6"))
    }

    // MARK: - Two-Pass Pipeline

    @Test func pipelineHandlesHappyPathAndNeverSendsLedgerRowsOrSQL() async throws {
        try await withTempLedgerAsync { ledger in
            let n26 = try #require(try ledger.accounts().first { $0.name == "N26" })
            let supermarket = try #require(try ledger.categories().first { $0.name == "Supermarket" })
            let nov05 = try #require(ReportingDate(iso8601: "2026-11-05"))
            let today = try #require(ReportingDate(iso8601: "2026-11-15"))
            _ = try ledger.record(EntryDraft(
                amount: Cents(3300),
                kind: .expense,
                payee: "Lidl",
                reportingDate: nov05,
                categoryID: supermarket.id,
                accountID: n26.id
            ))

            actor RequestLog {
                var bodies: [String] = []
                func append(_ text: String) { bodies.append(text) }
            }
            let log = RequestLog()
            let client = DecisionBridgeClient(transport: { _, _, _, body, _ in
                let text = String(decoding: body ?? Data(), as: UTF8.self)
                await log.append(text)
                if text.contains("spec_matches") {
                    return Self.jsonResponse([
                        "model": "test-model",
                        "answers": [
                            "spec_matches": ["type": "noul", "value": true, "probabilities": ["yes": 0.92, "no": 0.08]],
                        ],
                    ])
                }
                return Self.jsonResponse([
                    "model": "test-model",
                    "answers": [
                        "answerable": ["type": "noul", "value": true, "probabilities": ["yes": 0.96, "no": 0.04]],
                        "measure": ["type": "choice", "value": "total", "probabilities": ["total": 0.90, "count": 0.10]],
                        "group_by": ["type": "choice", "value": "none", "probabilities": ["none": 0.95, "category": 0.05]],
                        "period_type": ["type": "choice", "value": "this_month", "probabilities": ["this_month": 0.92, "last_month": 0.08]],
                        "currency": ["type": "choice", "value": "both", "probabilities": ["both": 0.90, "EUR": 0.10]],
                        "category": ["type": "choice", "value": "none", "probabilities": ["none": 0.90, "Supermarket": 0.10]],
                        "payee": ["type": "choice", "value": "Lidl", "probabilities": ["Lidl": 0.94, "none": 0.06]],
                    ],
                ])
            })

            let pipeline = SpendingDecisionPipeline(client: client)
            let outcome = try await pipeline.ask("How much did I spend at Lidl this month?", ledger: ledger, today: today)
            #expect(outcome.status == .answered)
            #expect(outcome.answer == "You spent €33.00 at Lidl from 1 to 15 November 2026.")

            let sent = await log.bodies
            #expect(sent.count == 2)
            for payload in sent {
                #expect(!payload.contains("SELECT "))
                #expect(!payload.contains("3300"))
            }
        }
    }

    @Test func pipelineRejectsTiesBudgetScopeAndFailedVerification() async throws {
        let today = try #require(ReportingDate(iso8601: "2026-11-15"))
        let meta = SpendingLedgerMetadata(
            categories: ["Supermarket", "Restaurant"],
            payees: [PayeeShortlistInfo(name: "Lidl")],
            accounts: ["N26"]
        )

        // 1. Tie margin < 0.15
        let tieClient = DecisionBridgeClient(transport: { _, _, _, _, _ in
            Self.jsonResponse([
                "model": "test",
                "answers": [
                    "answerable": ["type": "noul", "value": true, "probabilities": ["yes": 0.9, "no": 0.1]],
                    "measure": ["type": "choice", "value": "total", "probabilities": ["total": 0.54, "average": 0.46]],
                    "group_by": ["type": "choice", "value": "none", "probabilities": ["none": 0.9, "category": 0.1]],
                    "period_type": ["type": "choice", "value": "this_month", "probabilities": ["this_month": 0.9, "last_month": 0.1]],
                    "currency": ["type": "choice", "value": "both", "probabilities": ["both": 0.9, "EUR": 0.1]],
                    "category": ["type": "choice", "value": "none", "probabilities": ["none": 0.9, "Supermarket": 0.1]],
                ],
            ])
        })
        let tieOutcome = try await SpendingDecisionPipeline(client: tieClient)
            .ask("Show me spending", metadata: meta, today: today, execute: false)
        #expect(tieOutcome.status == .followUp)
        #expect(tieOutcome.followUp?.contains("close on measure") == true)

        // 2. Budget scope violation (budget_left for last_month)
        let budgetScopeClient = DecisionBridgeClient(transport: { _, _, _, _, _ in
            Self.jsonResponse([
                "model": "test",
                "answers": [
                    "answerable": ["type": "noul", "value": true, "probabilities": ["yes": 0.95, "no": 0.05]],
                    "measure": ["type": "choice", "value": "budget_left", "probabilities": ["budget_left": 0.90, "total": 0.10]],
                    "group_by": ["type": "choice", "value": "none", "probabilities": ["none": 0.95, "category": 0.05]],
                    "period_type": ["type": "choice", "value": "last_month", "probabilities": ["last_month": 0.90, "this_month": 0.10]],
                    "currency": ["type": "choice", "value": "EUR", "probabilities": ["EUR": 0.90, "both": 0.10]],
                    "category": ["type": "choice", "value": "Supermarket", "probabilities": ["Supermarket": 0.90, "none": 0.10]],
                ],
            ])
        })
        let budgetOutcome = try await SpendingDecisionPipeline(client: budgetScopeClient)
            .ask("How much Supermarket budget was left last month?", metadata: meta, today: today, execute: false)
        #expect(budgetOutcome.status == .followUp)
        #expect(budgetOutcome.followUp?.contains("current month only") == true)

        // 3. Fail-closed spec_matches: weak margin, contradictory yes/no, and incomplete probabilities
        let badVerificationResponses: [BridgeHTTPResponse] = [
            Self.jsonResponse(["model": "test", "answers": ["spec_matches": ["type": "noul", "value": true, "probabilities": ["yes": 0.55, "no": 0.45]]]]),
            Self.jsonResponse(["model": "test", "answers": ["spec_matches": ["type": "noul", "value": true, "probabilities": ["yes": 0.50, "no": 0.80]]]]),
            Self.jsonResponse(["model": "test", "answers": ["spec_matches": ["type": "noul", "value": true, "probabilities": ["yes": 0.50]]]]),
        ]
        for verificationResponse in badVerificationResponses {
            let verifyClient = DecisionBridgeClient(transport: { _, _, _, body, _ in
                let text = String(decoding: body ?? Data(), as: UTF8.self)
                if text.contains("spec_matches") {
                    return verificationResponse
                }
                return Self.jsonResponse([
                    "model": "test",
                    "answers": [
                        "answerable": ["type": "noul", "value": true, "probabilities": ["yes": 0.95, "no": 0.05]],
                        "measure": ["type": "choice", "value": "total", "probabilities": ["total": 0.90, "count": 0.10]],
                        "group_by": ["type": "choice", "value": "none", "probabilities": ["none": 0.95, "category": 0.05]],
                        "period_type": ["type": "choice", "value": "this_month", "probabilities": ["this_month": 0.90, "last_month": 0.10]],
                        "currency": ["type": "choice", "value": "both", "probabilities": ["both": 0.90, "EUR": 0.10]],
                        "category": ["type": "choice", "value": "none", "probabilities": ["none": 0.90, "Supermarket": 0.10]],
                    ],
                ])
            })
            let verifyOutcome = try await SpendingDecisionPipeline(client: verifyClient)
                .ask("How much did I spend this month?", metadata: meta, today: today, execute: false)
            #expect(verifyOutcome.status == .followUp)
            #expect(verifyOutcome.followUp?.contains("rephrase") == true)
        }
    }

    @Test func pipelineHandlesDuplicatePayeeNamesWithoutCrashing() async throws {
        let today = try #require(ReportingDate(iso8601: "2026-11-15"))
        let meta = SpendingLedgerMetadata(
            categories: ["Supermarket"],
            payees: [
                PayeeShortlistInfo(name: "Lidl", aliases: ["Lidl Filiale"]),
                PayeeShortlistInfo(name: "Lidl", aliases: ["Lidl Markt"]),
            ],
            accounts: ["N26"]
        )
        let client = DecisionBridgeClient(transport: { _, _, _, body, _ in
            let text = String(decoding: body ?? Data(), as: UTF8.self)
            if text.contains("spec_matches") {
                return Self.jsonResponse([
                    "model": "test",
                    "answers": [
                        "spec_matches": ["type": "noul", "value": true, "probabilities": ["yes": 0.92, "no": 0.08]],
                    ],
                ])
            }
            return Self.jsonResponse([
                "model": "test",
                "answers": [
                    "answerable": ["type": "noul", "value": true, "probabilities": ["yes": 0.95, "no": 0.05]],
                    "measure": ["type": "choice", "value": "total", "probabilities": ["total": 0.90, "count": 0.10]],
                    "group_by": ["type": "choice", "value": "none", "probabilities": ["none": 0.95, "category": 0.05]],
                    "period_type": ["type": "choice", "value": "this_month", "probabilities": ["this_month": 0.90, "last_month": 0.10]],
                    "currency": ["type": "choice", "value": "both", "probabilities": ["both": 0.90, "EUR": 0.10]],
                    "category": ["type": "choice", "value": "none", "probabilities": ["none": 0.90, "Supermarket": 0.10]],
                    "payee": ["type": "choice", "value": "Lidl", "probabilities": ["Lidl": 0.92, "none": 0.08]],
                ],
            ])
        })
        let outcome = try await SpendingDecisionPipeline(client: client)
            .ask("How much at Lidl this month?", metadata: meta, today: today, execute: false)
        #expect(outcome.status == .answered)
        #expect(outcome.spec?.filters.payee == ["Lidl"])
    }

    @Test func pipelineFollowUpsReuseActiveFiltersAndPeriodAcrossTurns() async throws {
        try await withTempLedgerAsync { ledger in
            let n26 = try #require(try ledger.accounts().first { $0.name == "N26" })
            let supermarket = try #require(try ledger.categories().first { $0.name == "Supermarket" })
            let nov05 = try #require(ReportingDate(iso8601: "2026-11-05"))
            let dec10 = try #require(ReportingDate(iso8601: "2026-12-10"))
            let today = try #require(ReportingDate(iso8601: "2026-12-15"))

            _ = try ledger.record(EntryDraft(
                amount: Cents(3300),
                kind: .expense,
                payee: "Lidl",
                reportingDate: nov05,
                categoryID: supermarket.id,
                accountID: n26.id
            ))
            _ = try ledger.record(EntryDraft(
                amount: Cents(1850),
                kind: .expense,
                payee: "Lidl",
                reportingDate: dec10,
                categoryID: supermarket.id,
                accountID: n26.id
            ))

            actor RequestRecorder {
                var bodies: [String] = []
                func record(_ body: String) { bodies.append(body) }
                func count() -> Int { bodies.count }
            }
            let recorder = RequestRecorder()

            let client = DecisionBridgeClient(transport: { _, _, _, body, _ in
                let text = String(decoding: body ?? Data(), as: UTF8.self)
                await recorder.record(text)
                if text.contains("spec_matches") {
                    return Self.jsonResponse([
                        "model": "test-model",
                        "answers": [
                            "spec_matches": ["type": "noul", "value": true, "probabilities": ["yes": 0.94, "no": 0.06]],
                        ],
                    ])
                }
                if text.contains("User question: Show me the list") {
                    return Self.jsonResponse([
                        "model": "test-model",
                        "answers": [
                            "answerable": ["type": "noul", "value": true, "probabilities": ["yes": 0.95, "no": 0.05]],
                            "measure": ["type": "choice", "value": "list", "probabilities": ["list": 0.92, "total": 0.08]],
                            "group_by": ["type": "choice", "value": "none", "probabilities": ["none": 0.95, "category": 0.05]],
                            "period_type": ["type": "choice", "value": "named_month", "probabilities": ["named_month": 0.90, "this_month": 0.10]],
                            "currency": ["type": "choice", "value": "both", "probabilities": ["both": 0.90, "EUR": 0.10]],
                            "category": ["type": "choice", "value": "none", "probabilities": ["none": 0.90, "Supermarket": 0.10]],
                            "payee": ["type": "choice", "value": "Lidl", "probabilities": ["Lidl": 0.92, "none": 0.08]],
                        ],
                    ])
                }
                if text.contains("User question: What about this month?") {
                    return Self.jsonResponse([
                        "model": "test-model",
                        "answers": [
                            "answerable": ["type": "noul", "value": true, "probabilities": ["yes": 0.95, "no": 0.05]],
                            "measure": ["type": "choice", "value": "total", "probabilities": ["total": 0.92, "list": 0.08]],
                            "group_by": ["type": "choice", "value": "none", "probabilities": ["none": 0.95, "category": 0.05]],
                            "period_type": ["type": "choice", "value": "this_month", "probabilities": ["this_month": 0.94, "named_month": 0.06]],
                            "currency": ["type": "choice", "value": "both", "probabilities": ["both": 0.90, "EUR": 0.10]],
                            "category": ["type": "choice", "value": "none", "probabilities": ["none": 0.90, "Supermarket": 0.10]],
                            "payee": ["type": "choice", "value": "Lidl", "probabilities": ["Lidl": 0.92, "none": 0.08]],
                        ],
                    ])
                }
                return Self.jsonResponse([
                    "model": "test-model",
                    "answers": [
                        "answerable": ["type": "noul", "value": true, "probabilities": ["yes": 0.96, "no": 0.04]],
                        "measure": ["type": "choice", "value": "total", "probabilities": ["total": 0.92, "count": 0.08]],
                        "group_by": ["type": "choice", "value": "none", "probabilities": ["none": 0.95, "category": 0.05]],
                        "period_type": ["type": "choice", "value": "named_month", "probabilities": ["named_month": 0.92, "this_month": 0.08]],
                        "currency": ["type": "choice", "value": "both", "probabilities": ["both": 0.90, "EUR": 0.10]],
                        "category": ["type": "choice", "value": "none", "probabilities": ["none": 0.90, "Supermarket": 0.10]],
                        "payee": ["type": "choice", "value": "Lidl", "probabilities": ["Lidl": 0.94, "none": 0.06]],
                    ],
                ])
            })

            let pipeline = SpendingDecisionPipeline(client: client)
            let turn1 = try await pipeline.ask("How much did I spend at Lidl in November?", ledger: ledger, today: today)
            #expect(turn1.status == .answered)
            #expect(turn1.answer == "You spent €33.00 at Lidl in November 2026.")
            #expect(turn1.updatedContext.activeSpec?.filters.payee == ["Lidl"])
            #expect(turn1.updatedContext.activeSpec?.period == SpendingPeriod(start: "2026-11-01", end: "2026-11-30"))

            // Turn 2: follow-up without restating payee or month
            let turn2 = try await pipeline.ask(
                "Show me the list",
                ledger: ledger,
                today: today,
                context: turn1.updatedContext
            )
            #expect(turn2.status == .answered)
            #expect(turn2.spec?.measure == .list)
            #expect(turn2.spec?.filters.payee == ["Lidl"])
            #expect(turn2.spec?.period == SpendingPeriod(start: "2026-11-01", end: "2026-11-30"))
            #expect(turn2.result?.rows.count == 1)

            // Turn 3: change period while keeping payee filter
            let turn3 = try await pipeline.ask(
                "What about this month?",
                ledger: ledger,
                today: today,
                context: turn2.updatedContext
            )
            #expect(turn3.status == .answered)
            #expect(turn3.answer == "You spent €18.50 at Lidl from 1 to 15 December 2026.")

            let requests = await recorder.bodies
            #expect(requests.count == 6)
            // Turn 2 pass 1 must include Lidl in payee candidates and prior context in state.
            #expect(requests[2].contains("Lidl"))
            #expect(requests[2].contains("How much did I spend at Lidl in November?"))
            // Never leak transaction amounts or entry dates from previous answers to the bridge.
            for payload in requests {
                #expect(!payload.contains("33.00"))
                #expect(!payload.contains("18.50"))
                #expect(!payload.contains("2026-11-05"))
                #expect(!payload.contains("2026-12-10"))
            }
        }
    }

    @Test func pipelineDateClarificationAcceptsBareDurationReply() async throws {
        let today = try #require(ReportingDate(iso8601: "2026-12-15"))
        let meta = SpendingLedgerMetadata(
            categories: ["Supermarket"],
            payees: [PayeeShortlistInfo(name: "Lidl")],
            accounts: ["N26"]
        )

        let client = DecisionBridgeClient(transport: { _, _, _, body, _ in
            let text = String(decoding: body ?? Data(), as: UTF8.self)
            if text.contains("spec_matches") {
                return Self.jsonResponse([
                    "model": "test",
                    "answers": [
                        "spec_matches": ["type": "noul", "value": true, "probabilities": ["yes": 0.94, "no": 0.06]],
                    ],
                ])
            }
            return Self.jsonResponse([
                "model": "test",
                "answers": [
                    "answerable": ["type": "noul", "value": true, "probabilities": ["yes": 0.95, "no": 0.05]],
                    "measure": ["type": "choice", "value": "total", "probabilities": ["total": 0.92, "count": 0.08]],
                    "group_by": ["type": "choice", "value": "none", "probabilities": ["none": 0.95, "category": 0.05]],
                    "period_type": ["type": "choice", "value": "last_n_days", "probabilities": ["last_n_days": 0.92, "this_month": 0.08]],
                    "currency": ["type": "choice", "value": "both", "probabilities": ["both": 0.90, "EUR": 0.10]],
                    "category": ["type": "choice", "value": "none", "probabilities": ["none": 0.90, "Supermarket": 0.10]],
                    "payee": ["type": "choice", "value": "Lidl", "probabilities": ["Lidl": 0.92, "none": 0.08]],
                ],
            ])
        })

        let pipeline = SpendingDecisionPipeline(client: client)
        let turn1 = try await pipeline.ask("How much at Lidl recently?", metadata: meta, today: today, execute: false)
        #expect(turn1.status == .followUp)
        #expect(turn1.followUp?.contains("number of days") == true)

        let turn2 = try await pipeline.ask(
            "3 days",
            metadata: meta,
            today: today,
            execute: false,
            context: turn1.updatedContext
        )
        #expect(turn2.status == .answered)
        #expect(turn2.spec?.period == SpendingPeriod(start: "2026-12-13", end: "2026-12-15"))
        #expect(turn2.spec?.filters.payee == ["Lidl"])
    }

    @Test func pipelineClarificationReplyResolvesPendingQuestion() async throws {
        let today = try #require(ReportingDate(iso8601: "2026-12-15"))
        let meta = SpendingLedgerMetadata(
            categories: ["Supermarket", "Restaurant"],
            payees: [PayeeShortlistInfo(name: "Lidl")],
            accounts: ["N26"]
        )

        actor RequestRecorder {
            var bodies: [String] = []
            func record(_ body: String) { bodies.append(body) }
        }
        let recorder = RequestRecorder()

        let client = DecisionBridgeClient(transport: { _, _, _, body, _ in
            let text = String(decoding: body ?? Data(), as: UTF8.self)
            await recorder.record(text)
            if text.contains("spec_matches") {
                return Self.jsonResponse([
                    "model": "test",
                    "answers": [
                        "spec_matches": ["type": "noul", "value": true, "probabilities": ["yes": 0.93, "no": 0.07]],
                    ],
                ])
            }
            if text.contains("User question: average") {
                return Self.jsonResponse([
                    "model": "test",
                    "answers": [
                        "answerable": ["type": "noul", "value": true, "probabilities": ["yes": 0.95, "no": 0.05]],
                        "measure": ["type": "choice", "value": "average", "probabilities": ["average": 0.94, "total": 0.06]],
                        "group_by": ["type": "choice", "value": "none", "probabilities": ["none": 0.95, "category": 0.05]],
                        "period_type": ["type": "choice", "value": "this_month", "probabilities": ["this_month": 0.92, "last_month": 0.08]],
                        "currency": ["type": "choice", "value": "both", "probabilities": ["both": 0.90, "EUR": 0.10]],
                        "category": ["type": "choice", "value": "none", "probabilities": ["none": 0.90, "Supermarket": 0.10]],
                        "payee": ["type": "choice", "value": "Lidl", "probabilities": ["Lidl": 0.92, "none": 0.08]],
                    ],
                ])
            }
            return Self.jsonResponse([
                "model": "test",
                "answers": [
                    "answerable": ["type": "noul", "value": true, "probabilities": ["yes": 0.9, "no": 0.1]],
                    "measure": ["type": "choice", "value": "total", "probabilities": ["total": 0.54, "average": 0.46]],
                    "group_by": ["type": "choice", "value": "none", "probabilities": ["none": 0.9, "category": 0.1]],
                    "period_type": ["type": "choice", "value": "this_month", "probabilities": ["this_month": 0.9, "last_month": 0.1]],
                    "currency": ["type": "choice", "value": "both", "probabilities": ["both": 0.9, "EUR": 0.1]],
                    "category": ["type": "choice", "value": "none", "probabilities": ["none": 0.9, "Supermarket": 0.1]],
                    "payee": ["type": "choice", "value": "Lidl", "probabilities": ["Lidl": 0.92, "none": 0.08]],
                ],
            ])
        })

        let pipeline = SpendingDecisionPipeline(client: client)
        let turn1 = try await pipeline.ask("Show me spending at Lidl", metadata: meta, today: today, execute: false)
        #expect(turn1.status == .followUp)
        #expect(turn1.updatedContext.pendingClarification?.originalQuestion == "Show me spending at Lidl")
        #expect(turn1.updatedContext.pendingClarification?.tiedDecision == "measure")

        let turn2 = try await pipeline.ask(
            "average",
            metadata: meta,
            today: today,
            execute: false,
            context: turn1.updatedContext
        )
        #expect(turn2.status == .answered)
        #expect(turn2.spec?.measure == .average)
        #expect(turn2.spec?.filters.payee == ["Lidl"])
        #expect(turn2.updatedContext.pendingClarification == nil)

        let requests = await recorder.bodies
        #expect(requests.count == 3)
        #expect(requests[1].contains("Show me spending at Lidl"))
        #expect(requests[1].contains("Lidl"))
    }

    // MARK: - AskViewModel

    @MainActor
    @Test func askViewModelHandlesFollowUpClarificationAndReset() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let ledger = try Ledger.open(at: directory.appendingPathComponent("ledger.sqlite"))
        let n26 = try #require(try ledger.accounts().first { $0.name == "N26" })
        let supermarket = try #require(try ledger.categories().first { $0.name == "Supermarket" })
        let nov05 = try #require(ReportingDate(iso8601: "2026-11-05"))
        let today = try #require(ReportingDate(iso8601: "2026-11-15"))
        _ = try ledger.record(EntryDraft(
            amount: Cents(3300),
            kind: .expense,
            payee: "Lidl",
            reportingDate: nov05,
            categoryID: supermarket.id,
            accountID: n26.id
        ))

        let client = DecisionBridgeClient(transport: { _, _, _, body, _ in
            let text = String(decoding: body ?? Data(), as: UTF8.self)
            if text.contains("spec_matches") {
                return Self.jsonResponse([
                    "model": "test",
                    "answers": [
                        "spec_matches": ["type": "noul", "value": true, "probabilities": ["yes": 0.94, "no": 0.06]],
                    ],
                ])
            }
            if text.contains("User question: total") {
                return Self.jsonResponse([
                    "model": "test",
                    "answers": [
                        "answerable": ["type": "noul", "value": true, "probabilities": ["yes": 0.96, "no": 0.04]],
                        "measure": ["type": "choice", "value": "total", "probabilities": ["total": 0.94, "average": 0.06]],
                        "group_by": ["type": "choice", "value": "none", "probabilities": ["none": 0.95, "category": 0.05]],
                        "period_type": ["type": "choice", "value": "this_month", "probabilities": ["this_month": 0.92, "last_month": 0.08]],
                        "currency": ["type": "choice", "value": "both", "probabilities": ["both": 0.90, "EUR": 0.10]],
                        "category": ["type": "choice", "value": "none", "probabilities": ["none": 0.90, "Supermarket": 0.10]],
                        "payee": ["type": "choice", "value": "Lidl", "probabilities": ["Lidl": 0.92, "none": 0.08]],
                    ],
                ])
            }
            return Self.jsonResponse([
                "model": "test",
                "answers": [
                    "answerable": ["type": "noul", "value": true, "probabilities": ["yes": 0.92, "no": 0.08]],
                    "measure": ["type": "choice", "value": "total", "probabilities": ["total": 0.54, "average": 0.46]],
                    "group_by": ["type": "choice", "value": "none", "probabilities": ["none": 0.95, "category": 0.05]],
                    "period_type": ["type": "choice", "value": "this_month", "probabilities": ["this_month": 0.92, "last_month": 0.08]],
                    "currency": ["type": "choice", "value": "both", "probabilities": ["both": 0.90, "EUR": 0.10]],
                    "category": ["type": "choice", "value": "none", "probabilities": ["none": 0.90, "Supermarket": 0.10]],
                    "payee": ["type": "choice", "value": "Lidl", "probabilities": ["Lidl": 0.92, "none": 0.08]],
                ],
            ])
        })

        let viewModel = AskViewModel(
            ledger: ledger,
            today: today,
            pipeline: SpendingDecisionPipeline(client: client)
        )
        await viewModel.submit("Spending at Lidl")
        #expect(viewModel.messages.count == 2)
        #expect(viewModel.messages[0].role == .user)
        #expect(viewModel.messages[1].role == .assistant)
        #expect(viewModel.messages[1].status == .followUp)
        #expect(viewModel.context.pendingClarification != nil)

        await viewModel.submit("total")
        #expect(viewModel.messages.count == 4)
        #expect(viewModel.messages[3].status == .answered)
        #expect(viewModel.messages[3].text == "You spent €33.00 at Lidl from 1 to 15 November 2026.")
        #expect(viewModel.messages[3].result != nil)
        #expect(viewModel.context.pendingClarification == nil)

        viewModel.draftQuestion = "Unsent draft"
        viewModel.resetConversation()
        #expect(viewModel.messages.isEmpty)
        #expect(viewModel.context.isEmpty)
        #expect(viewModel.draftQuestion.isEmpty)
    }

    @MainActor
    @Test func askViewModelShowsOfflineMessageWhenBridgeUnavailable() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let ledger = try Ledger.open(at: directory.appendingPathComponent("ledger.sqlite"))
        let today = try #require(ReportingDate(iso8601: "2026-11-15"))
        let offlineClient = DecisionBridgeClient(transport: { _, _, _, _, _ in
            throw DecisionBridgeError.unavailable("connection refused")
        })
        let viewModel = AskViewModel(
            ledger: ledger,
            today: today,
            pipeline: SpendingDecisionPipeline(client: offlineClient)
        )
        await viewModel.submit("How much did I spend this month?")
        #expect(viewModel.messages.count == 2)
        #expect(viewModel.messages[1].isError == true)
        #expect(viewModel.messages[1].text == "Decision bridge is not running on this Mac.")
    }

    @MainActor
    @Test func askViewModelResolvesCurrentDatePerSubmission() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let ledger = try Ledger.open(at: directory.appendingPathComponent("ledger.sqlite"))
        let n26 = try #require(try ledger.accounts().first { $0.name == "N26" })
        let supermarket = try #require(try ledger.categories().first { $0.name == "Supermarket" })
        let nov30 = try #require(ReportingDate(iso8601: "2026-11-30"))
        let dec01 = try #require(ReportingDate(iso8601: "2026-12-01"))
        _ = try ledger.record(EntryDraft(
            amount: Cents(2000),
            kind: .expense,
            payee: "Lidl",
            reportingDate: nov30,
            categoryID: supermarket.id,
            accountID: n26.id
        ))
        _ = try ledger.record(EntryDraft(
            amount: Cents(1500),
            kind: .expense,
            payee: "Lidl",
            reportingDate: dec01,
            categoryID: supermarket.id,
            accountID: n26.id
        ))

        final class ClockBox: @unchecked Sendable {
            var current: ReportingDate
            init(_ initial: ReportingDate) { current = initial }
        }
        let clock = ClockBox(nov30)
        let client = DecisionBridgeClient(transport: { _, _, _, body, _ in
            let text = String(decoding: body ?? Data(), as: UTF8.self)
            if text.contains("spec_matches") {
                return Self.jsonResponse([
                    "model": "test",
                    "answers": [
                        "spec_matches": ["type": "noul", "value": true, "probabilities": ["yes": 0.94, "no": 0.06]],
                    ],
                ])
            }
            return Self.jsonResponse([
                "model": "test",
                "answers": [
                    "answerable": ["type": "noul", "value": true, "probabilities": ["yes": 0.96, "no": 0.04]],
                    "measure": ["type": "choice", "value": "total", "probabilities": ["total": 0.94, "count": 0.06]],
                    "group_by": ["type": "choice", "value": "none", "probabilities": ["none": 0.95, "category": 0.05]],
                    "period_type": ["type": "choice", "value": "this_month", "probabilities": ["this_month": 0.92, "last_month": 0.08]],
                    "currency": ["type": "choice", "value": "both", "probabilities": ["both": 0.90, "EUR": 0.10]],
                    "category": ["type": "choice", "value": "none", "probabilities": ["none": 0.90, "Supermarket": 0.10]],
                ],
            ])
        })

        let viewModel = AskViewModel(
            ledger: ledger,
            todayProvider: { clock.current },
            pipeline: SpendingDecisionPipeline(client: client)
        )
        await viewModel.submit("How much did I spend this month?")
        #expect(viewModel.messages.last?.text == "You spent €20.00 in November 2026.")

        clock.current = dec01
        await viewModel.submit("How much did I spend this month?")
        #expect(viewModel.messages.last?.text == "You spent €15.00 on 1 December 2026.")
    }

    // MARK: - BridgeStatusMonitor

    @MainActor
    @Test func bridgeStatusMonitorUpdatesLabelAndDiscardsSupersededRefreshes() async {
        actor Toggle {
            var healthy = true
            func set(_ value: Bool) { healthy = value }
            func get() -> Bool { healthy }
        }
        let toggle = Toggle()
        let monitor = BridgeStatusMonitor(healthCheck: { await toggle.get() })
        #expect(monitor.statusLabel == "Bridge offline")

        await monitor.refresh()
        #expect(monitor.isConnected == true)
        #expect(monitor.statusLabel == "Bridge connected")

        await toggle.set(false)
        await monitor.refresh()
        #expect(monitor.isConnected == false)
        #expect(monitor.statusLabel == "Bridge offline")

        // Verify a slow older refresh cannot overwrite a newer refresh result.
        actor Gate {
            var calls = 0
            func nextCall() -> Int {
                calls += 1
                return calls
            }
        }
        let gate = Gate()
        let racedMonitor = BridgeStatusMonitor(healthCheck: {
            let call = await gate.nextCall()
            if call == 1 {
                try? await Task.sleep(for: .milliseconds(80))
                return false
            }
            return true
        })
        racedMonitor.triggerRefresh()
        try? await Task.sleep(for: .milliseconds(10))
        await racedMonitor.refresh()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(racedMonitor.isConnected == true)
        #expect(racedMonitor.statusLabel == "Bridge connected")
    }

    // MARK: - Helpers

    private static func jsonResponse(_ object: [String: Any]) -> BridgeHTTPResponse {
        let data = try! JSONSerialization.data(withJSONObject: object, options: [])
        return BridgeHTTPResponse(statusCode: 200, body: data)
    }

    private func withTempLedger(_ body: (Ledger) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let ledger = try Ledger.open(at: directory.appendingPathComponent("ledger.sqlite"))
        try body(ledger)
    }

    private func withTempLedgerAsync(_ body: (Ledger) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let ledger = try Ledger.open(at: directory.appendingPathComponent("ledger.sqlite"))
        try await body(ledger)
    }
}
#endif
