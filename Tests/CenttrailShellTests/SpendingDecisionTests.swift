#if os(macOS)
@testable import CenttrailShell
import Foundation
import Ledger
import SQLite3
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

    @Test func formatterFormatsCompactCardDateLabels() {
        #expect(SpendingAnswerFormatter.formatCompactPeriod(SpendingPeriod(start: "2026-11-01", end: "2026-11-30")) == "November 2026")
        #expect(SpendingAnswerFormatter.formatCompactPeriod(SpendingPeriod(start: "2026-02-01", end: "2026-02-28")) == "February 2026")
        #expect(SpendingAnswerFormatter.formatCompactPeriod(SpendingPeriod(start: "2024-02-01", end: "2024-02-29")) == "February 2024")
        #expect(SpendingAnswerFormatter.formatCompactPeriod(SpendingPeriod(start: "2026-01-01", end: "2026-12-31")) == "2026")
        #expect(SpendingAnswerFormatter.formatCompactPeriod(SpendingPeriod(start: "2026-11-01", end: "2026-11-15")) == "1 to 15 Nov 2026")
        #expect(SpendingAnswerFormatter.formatCompactPeriod(SpendingPeriod(start: "2026-01-01", end: "2026-12-22")) == "1 Jan to 22 Dec 2026")
        #expect(SpendingAnswerFormatter.formatCompactPeriod(SpendingPeriod(start: "2025-12-20", end: "2026-01-10")) == "20 Dec 2025 to 10 Jan 2026")
        #expect(SpendingAnswerFormatter.formatCompactPeriod(SpendingPeriod(start: "2026-11-15", end: "2026-11-15")) == "15 Nov 2026")
    }

    @Test func formatterBuildsShortScopeHeadersForStructuredCards() throws {
        let nov = SpendingPeriod(start: "2026-11-01", end: "2026-11-30")
        let ytd = SpendingPeriod(start: "2026-01-01", end: "2026-12-22")

        let categoryTotal = try SpendingQuerySpec(
            measure: .total,
            currency: .both,
            period: nov,
            filters: SpendingQueryFilters(category: ["Software"])
        )
        #expect(SpendingAnswerFormatter.formatScopeHeader(categoryTotal) == "Software, November 2026")

        let allSpending = try SpendingQuerySpec(
            measure: .total,
            currency: .both,
            period: ytd
        )
        #expect(SpendingAnswerFormatter.formatScopeHeader(allSpending) == "Spending, 1 Jan to 22 Dec 2026")

        let grouped = try SpendingQuerySpec(
            measure: .total,
            currency: .both,
            groupBy: .category,
            period: nov
        )
        #expect(SpendingAnswerFormatter.formatScopeHeader(grouped) == "By category, November 2026")

        let filteredGrouped = try SpendingQuerySpec(
            measure: .total,
            currency: .both,
            groupBy: .payee,
            period: nov,
            filters: SpendingQueryFilters(category: ["Supermarket"])
        )
        #expect(SpendingAnswerFormatter.formatScopeHeader(filteredGrouped) == "Supermarket, by payee, November 2026")

        let budgets = try SpendingQuerySpec(
            measure: .budgetLeft,
            currency: .both,
            period: nov
        )
        #expect(SpendingAnswerFormatter.formatScopeHeader(budgets) == "Budgets, November 2026")

        let categoryBudget = try SpendingQuerySpec(
            measure: .budgetLeft,
            currency: .eur,
            period: nov,
            filters: SpendingQueryFilters(category: ["Supermarket"])
        )
        #expect(SpendingAnswerFormatter.formatScopeHeader(categoryBudget) == "Supermarket budget, November 2026")

        let allTimePayee = try SpendingQuerySpec(
            measure: .list,
            currency: .both,
            period: nil,
            filters: SpendingQueryFilters(payee: ["Lidl"])
        )
        #expect(SpendingAnswerFormatter.formatScopeHeader(allTimePayee) == "Lidl, all time")

        let filteredAverage = try SpendingQuerySpec(
            measure: .average,
            currency: .eur,
            period: nov,
            filters: SpendingQueryFilters(category: ["Software"])
        )
        #expect(SpendingAnswerFormatter.formatScopeHeader(filteredAverage) == "Software average, November 2026")

        let groupedAverage = try SpendingQuerySpec(
            measure: .average,
            currency: .eur,
            groupBy: .category,
            period: nov
        )
        #expect(SpendingAnswerFormatter.formatScopeHeader(groupedAverage) == "Average by category, November 2026")

        let filteredGroupedAverage = try SpendingQuerySpec(
            measure: .average,
            currency: .eur,
            groupBy: .payee,
            period: nov,
            filters: SpendingQueryFilters(category: ["Software"])
        )
        #expect(SpendingAnswerFormatter.formatScopeHeader(filteredGroupedAverage) == "Software, average by payee, November 2026")
    }

    @Test func breakdownSharesAreComputedPerCurrencyAndNeverCombineEURAndINR() {
        let rows: [[String: AnalysisValue]] = [
            ["group_key": .text("Supermarket"), "currency": .text("EUR"), "total_cents": .integer(30_000), "entry_count": .integer(6)],
            ["group_key": .text("Restaurant"), "currency": .text("EUR"), "total_cents": .integer(10_000), "entry_count": .integer(2)],
            ["group_key": .text("Supermarket"), "currency": .text("INR"), "total_cents": .integer(80_000), "entry_count": .integer(1)],
            ["group_key": .text("Travel"), "currency": .text("INR"), "total_cents": .integer(20_000), "entry_count": .integer(3)],
        ]

        let totalShares = SpendingCardMetrics.breakdownShares(measure: .total, rows: rows)
        #expect(totalShares.count == 4)
        #expect(totalShares[0] == 0.75)
        #expect(totalShares[1] == 0.25)
        #expect(totalShares[2] == 0.80)
        #expect(totalShares[3] == 0.20)

        let countShares = SpendingCardMetrics.breakdownShares(measure: .count, rows: rows)
        #expect(countShares == [0.75, 0.25, 0.25, 0.75])

        let avgShares = SpendingCardMetrics.breakdownShares(measure: .average, rows: rows)
        #expect(avgShares == [nil, nil, nil, nil])

        #expect(SpendingCardMetrics.formatSharePercent(0.75) == "75%")
        #expect(SpendingCardMetrics.formatSharePercent(0.004) == "<1%")
        #expect(SpendingCardMetrics.formatSharePercent(0.0) == "0%")
        #expect(SpendingCardMetrics.formatSharePercent(1.0) == "100%")
    }

    @Test func totalStatsComputeAveragePerEntryAndMultiMonthAverage() {
        // Single entry: no secondary stats
        #expect(SpendingCardMetrics.totalStats(
            totalCents: 4250,
            entryCount: 1,
            period: SpendingPeriod(start: "2026-11-01", end: "2026-11-30")
        ) == nil)

        // Multiple entries within a single month: average per entry only
        let singleMonth = SpendingCardMetrics.totalStats(
            totalCents: 10_000,
            entryCount: 4,
            period: SpendingPeriod(start: "2026-11-01", end: "2026-11-30")
        )
        #expect(singleMonth == SpendingTotalStats(averagePerEntryCents: 2500, monthlyAverageCents: nil, monthCount: nil))

        // Short 7-day window crossing a month boundary: average per entry only, no misleading monthly average
        let shortCrossMonth = SpendingCardMetrics.totalStats(
            totalCents: 7000,
            entryCount: 2,
            period: SpendingPeriod(start: "2026-10-29", end: "2026-11-04")
        )
        #expect(shortCrossMonth == SpendingTotalStats(averagePerEntryCents: 3500, monthlyAverageCents: nil, monthCount: nil))

        // Multi-month period (Jan 1 to Dec 22 = 12 months): both average per entry and monthly average
        let yearToDate = SpendingCardMetrics.totalStats(
            totalCents: 120_000,
            entryCount: 10,
            period: SpendingPeriod(start: "2026-01-01", end: "2026-12-22")
        )
        #expect(yearToDate == SpendingTotalStats(averagePerEntryCents: 12_000, monthlyAverageCents: 10_000, monthCount: 12))

        // All time (nil period): average per entry only
        let allTime = SpendingCardMetrics.totalStats(totalCents: 9000, entryCount: 3, period: nil)
        #expect(allTime == SpendingTotalStats(averagePerEntryCents: 3000, monthlyAverageCents: nil, monthCount: nil))

        #expect(SpendingCardMetrics.formatTotalStats(totalCents: 8000, entryCount: 8, currency: "EUR", period: nil) == "€10.00/entry")
        #expect(SpendingCardMetrics.formatTotalStats(
            totalCents: 120_000,
            entryCount: 10,
            currency: "EUR",
            period: SpendingPeriod(start: "2026-01-01", end: "2026-12-22")
        ) == "€120.00/entry · €100.00/month")
        #expect(SpendingCardMetrics.formatTotalStats(totalCents: 5000, entryCount: 1, currency: "EUR", period: nil) == nil)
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

    @Test func onDemandEntryQueryPaginatesAndScopesSummaryBreakdownAndBudgetRows() throws {
        try withTempLedger { ledger in
            let accounts = try ledger.accounts()
            let n26 = try #require(accounts.first { $0.name == "N26" })
            let cash = try #require(accounts.first { $0.name == "Cash" })
            let india = try #require(accounts.first { $0.name == "India" })
            try ledger.setAccountCurrency(id: india.id, to: .inr)

            let categories = try ledger.categories()
            let supermarket = try #require(categories.first { $0.name == "Supermarket" })
            let restaurant = try #require(categories.first { $0.name == "Restaurant" })

            // Record 13 EUR supermarket entries across Nov 1..13, plus 1 INR entry
            for day in 1...13 {
                let date = try #require(ReportingDate(iso8601: String(format: "2026-11-%02d", day)))
                _ = try ledger.record(EntryDraft(
                    amount: Cents(day * 100),
                    kind: .expense,
                    payee: "Lidl",
                    reportingDate: date,
                    categoryID: supermarket.id,
                    accountID: n26.id
                ))
            }
            let nov10 = try #require(ReportingDate(iso8601: "2026-11-10"))
            _ = try ledger.record(EntryDraft(
                amount: Cents(50_000),
                kind: .expense,
                payee: "BigBasket",
                reportingDate: nov10,
                categoryID: supermarket.id,
                accountID: india.id
            ))
            // Record an entry in Cash / Restaurant, plus a December entry
            let nov12 = try #require(ReportingDate(iso8601: "2026-11-12"))
            _ = try ledger.record(EntryDraft(
                amount: Cents(1800),
                kind: .expense,
                payee: "Bakery",
                reportingDate: nov12,
                categoryID: restaurant.id,
                accountID: cash.id
            ))
            let dec03 = try #require(ReportingDate(iso8601: "2026-12-03"))
            _ = try ledger.record(EntryDraft(
                amount: Cents(2500),
                kind: .expense,
                payee: "Cafe",
                reportingDate: dec03,
                categoryID: restaurant.id,
                accountID: n26.id
            ))

            // 1. Summary pagination (EUR Supermarket in Nov 2026 -> 13 rows, 10 then 3)
            let summarySpec = try SpendingQuerySpec(
                measure: .total,
                currency: .both,
                period: SpendingPeriod(start: "2026-11-01", end: "2026-11-30"),
                filters: SpendingQueryFilters(category: ["Supermarket"])
            )
            let summaryScope = SpendingEntryScope.forSummary(spec: summarySpec, rowCurrency: "EUR")
            let page1 = try SpendingLedgerQuery.fetchEntries(scope: summaryScope, on: ledger, limit: 10, offset: 0)
            #expect(page1.entries.count == 10)
            #expect(page1.hasMore == true)
            #expect(page1.nextOffset == 10)
            #expect(page1.entries.first?.reportingDate == "2026-11-13")
            #expect(page1.entries.allSatisfy { $0.currency == "EUR" && $0.category == "Supermarket" })

            let page2 = try SpendingLedgerQuery.fetchEntries(scope: summaryScope, on: ledger, limit: 10, offset: page1.nextOffset)
            #expect(page2.entries.count == 3)
            #expect(page2.hasMore == false)
            #expect(page2.nextOffset == 13)
            #expect(page2.entries.last?.reportingDate == "2026-11-01")

            let combinedIDs = Set((page1.entries + page2.entries).map(\.id))
            #expect(combinedIDs.count == 13)

            // 2. Breakdown by payee (plus "Unknown" NULL-payee scope flag)
            let payeeGroupSpec = try SpendingQuerySpec(
                measure: .total,
                currency: .eur,
                groupBy: .payee,
                period: SpendingPeriod(start: "2026-11-01", end: "2026-11-30")
            )
            let bakeryScope = SpendingEntryScope.forBreakdown(spec: payeeGroupSpec, groupKey: "Bakery", rowCurrency: "EUR")
            let bakeryPage = try SpendingLedgerQuery.fetchEntries(scope: bakeryScope, on: ledger)
            #expect(bakeryPage.entries.count == 1)
            #expect(bakeryPage.entries[0].payee == "Bakery")
            #expect(bakeryPage.entries[0].amountCents == 1800)

            let unknownScope = SpendingEntryScope.forBreakdown(spec: payeeGroupSpec, groupKey: "Unknown", rowCurrency: "EUR")
            #expect(unknownScope.includeUnknownPayee == true)
            #expect(unknownScope.filters.payee.isEmpty)

            // 3. Breakdown by account
            let accountGroupSpec = try SpendingQuerySpec(
                measure: .total,
                currency: .eur,
                groupBy: .account,
                period: SpendingPeriod(start: "2026-11-01", end: "2026-11-30")
            )
            let cashScope = SpendingEntryScope.forBreakdown(spec: accountGroupSpec, groupKey: "Cash", rowCurrency: "EUR")
            let cashPage = try SpendingLedgerQuery.fetchEntries(scope: cashScope, on: ledger)
            #expect(cashPage.entries.count == 1)
            #expect(cashPage.entries[0].account == "Cash")

            // 4. Breakdown by month intersects with the original spec period (Nov 10..Dec 20 -> Nov row is Nov 10..30)
            let monthGroupSpec = try SpendingQuerySpec(
                measure: .total,
                currency: .eur,
                groupBy: .month,
                period: SpendingPeriod(start: "2026-11-10", end: "2026-12-20"),
                filters: SpendingQueryFilters(category: ["Supermarket"])
            )
            let novScope = SpendingEntryScope.forBreakdown(spec: monthGroupSpec, groupKey: "2026-11", rowCurrency: "EUR")
            let novPage = try SpendingLedgerQuery.fetchEntries(scope: novScope, on: ledger)
            #expect(novPage.entries.count == 4) // Nov 10, 11, 12, 13
            #expect(novPage.entries.allSatisfy { $0.reportingDate >= "2026-11-10" && $0.reportingDate <= "2026-11-30" })

            // 5. Budget row includes entry_count and scopes entries to category + currency + period
            try ledger.setBudget(categoryID: supermarket.id, amount: Cents(50_000), currency: .eur)
            let budgetSpec = try SpendingQuerySpec(
                measure: .budgetLeft,
                currency: .eur,
                period: SpendingPeriod(start: "2026-11-01", end: "2026-11-05"),
                filters: SpendingQueryFilters(category: ["Supermarket"])
            )
            let budgetResult = try SpendingLedgerQuery.execute(spec: budgetSpec, on: ledger, currentMonth: "2026-11")
            #expect(budgetResult.rows.count == 1)
            #expect(budgetResult.rows[0]["entry_count"] == .integer(5))

            let budgetScope = SpendingEntryScope.forBudget(
                spec: budgetSpec,
                category: "Supermarket",
                currency: "EUR",
                currentMonth: "2026-11"
            )
            let budgetEntries = try SpendingLedgerQuery.fetchEntries(scope: budgetScope, on: ledger)
            #expect(budgetEntries.entries.count == 5)
            #expect(budgetEntries.entries.allSatisfy { $0.reportingDate >= "2026-11-01" && $0.reportingDate <= "2026-11-05" })
        }
    }

    @Test func limitedBreakdownComputesShareAgainstFullCurrencyTotal() throws {
        try withTempLedger { ledger in
            let n26 = try #require(try ledger.accounts().first { $0.name == "N26" })
            let categories = try ledger.categories()
            let supermarket = try #require(categories.first { $0.name == "Supermarket" })
            let restaurant = try #require(categories.first { $0.name == "Restaurant" })
            let shopping = try #require(categories.first { $0.name == "Shopping" })
            let nov10 = try #require(ReportingDate(iso8601: "2026-11-10"))

            _ = try ledger.record(EntryDraft(amount: Cents(6000), kind: .expense, payee: "Lidl", reportingDate: nov10, categoryID: supermarket.id, accountID: n26.id))
            _ = try ledger.record(EntryDraft(amount: Cents(3000), kind: .expense, payee: "Cafe", reportingDate: nov10, categoryID: restaurant.id, accountID: n26.id))
            _ = try ledger.record(EntryDraft(amount: Cents(1000), kind: .expense, payee: "Shop", reportingDate: nov10, categoryID: shopping.id, accountID: n26.id))

            let topOneSpec = try SpendingQuerySpec(
                measure: .total,
                currency: .eur,
                groupBy: .category,
                period: SpendingPeriod(start: "2026-11-01", end: "2026-11-30"),
                sort: SpendingSort(by: .amount, direction: .desc),
                limit: 1
            )
            let result = try SpendingLedgerQuery.execute(spec: topOneSpec, on: ledger, currentMonth: "2026-11")
            #expect(result.rows.count == 1)
            #expect(result.rows[0]["group_key"] == .text("Supermarket"))

            let shares = SpendingCardMetrics.breakdownShares(measure: .total, rows: result.rows)
            #expect(shares == [0.60])
        }
    }

    @Test func unknownPayeeDisclosurePreservesOriginalPayeeFilter() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let dbURL = directory.appendingPathComponent("ledger.sqlite")
        let ledger = try Ledger.open(at: dbURL)

        let n26 = try #require(try ledger.accounts().first { $0.name == "N26" })
        let supermarket = try #require(try ledger.categories().first { $0.name == "Supermarket" })
        let nov10 = try #require(ReportingDate(iso8601: "2026-11-10"))

        _ = try ledger.record(EntryDraft(
            amount: Cents(1500),
            kind: .expense,
            payee: "Unknown",
            reportingDate: nov10,
            categoryID: supermarket.id,
            accountID: n26.id
        ))
        let nullPayeeTx = try ledger.record(EntryDraft(
            amount: Cents(2500),
            kind: .expense,
            payee: "TemporaryPayee",
            reportingDate: nov10,
            categoryID: supermarket.id,
            accountID: n26.id
        ))

        // Clear counterparty_id on the second entry to simulate a legacy NULL-payee row.
        var db: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        #expect(sqlite3_prepare_v2(db, "UPDATE entry SET counterparty_id = NULL WHERE lower(id) = lower(?)", -1, &stmt, nil) == SQLITE_OK)
        sqlite3_bind_text(stmt, 1, nullPayeeTx.id.rawValue.uuidString, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        #expect(sqlite3_step(stmt) == SQLITE_DONE)
        sqlite3_finalize(stmt)
        #expect(sqlite3_changes(db) == 1)

        // Filtered to literal payee "Unknown": aggregate and disclosure must both exclude the NULL-payee entry.
        let filteredSpec = try SpendingQuerySpec(
            measure: .total,
            currency: .eur,
            groupBy: .payee,
            period: SpendingPeriod(start: "2026-11-01", end: "2026-11-30"),
            filters: SpendingQueryFilters(payee: ["Unknown"])
        )
        let filteredResult = try SpendingLedgerQuery.execute(spec: filteredSpec, on: ledger, currentMonth: "2026-11")
        #expect(filteredResult.rows.count == 1)
        #expect(filteredResult.rows[0]["total_cents"] == .integer(1500))

        let filteredScope = SpendingEntryScope.forBreakdown(spec: filteredSpec, groupKey: "Unknown", rowCurrency: "EUR")
        let filteredEntries = try SpendingLedgerQuery.fetchEntries(scope: filteredScope, on: ledger)
        #expect(filteredEntries.entries.count == 1)
        #expect(filteredEntries.entries[0].amountCents == 1500)

        // Unfiltered payee breakdown: "Unknown" bucket includes both the literal "Unknown" and the NULL-payee entry.
        let unfilteredSpec = try SpendingQuerySpec(
            measure: .total,
            currency: .eur,
            groupBy: .payee,
            period: SpendingPeriod(start: "2026-11-01", end: "2026-11-30")
        )
        let unfilteredScope = SpendingEntryScope.forBreakdown(spec: unfilteredSpec, groupKey: "Unknown", rowCurrency: "EUR")
        let unfilteredEntries = try SpendingLedgerQuery.fetchEntries(scope: unfilteredScope, on: ledger)
        #expect(unfilteredEntries.entries.count == 2)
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

    @MainActor
    @Test func askViewModelLoadsEntriesOnDemandWithoutAddingChatMessages() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let ledger = try Ledger.open(at: directory.appendingPathComponent("ledger.sqlite"))
        let n26 = try #require(try ledger.accounts().first { $0.name == "N26" })
        let supermarket = try #require(try ledger.categories().first { $0.name == "Supermarket" })
        let today = try #require(ReportingDate(iso8601: "2026-11-15"))

        let nov05 = try #require(ReportingDate(iso8601: "2026-11-05"))
        _ = try ledger.record(EntryDraft(
            amount: Cents(1250),
            kind: .expense,
            payee: "Lidl",
            reportingDate: nov05,
            categoryID: supermarket.id,
            accountID: n26.id
        ))

        let viewModel = AskViewModel(ledger: ledger, today: today)
        let spec = try SpendingQuerySpec(
            measure: .total,
            currency: .eur,
            period: SpendingPeriod(start: "2026-11-01", end: "2026-11-15"),
            filters: SpendingQueryFilters(category: ["Supermarket"])
        )
        let scope = SpendingEntryScope.forSummary(spec: spec, rowCurrency: "EUR")
        let page = try viewModel.loadEntries(for: scope)
        #expect(page.entries.count == 1)
        #expect(page.entries[0].payee == "Lidl")
        #expect(page.entries[0].amountCents == 1250)
        #expect(viewModel.messages.isEmpty)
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
