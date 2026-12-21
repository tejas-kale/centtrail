import AppIntents
@testable import CenttrailShell
import Foundation
import Ledger
import Testing

@Suite(.serialized)
struct SystemEntryPointsTests {
    @MainActor
    @Test func addExpenseIntentOpensAddSheetAndNeverSavesToLedger() async throws {
        _ = CenttrailEntryTrigger.shared.consumePendingNewEntry()
        let ledger = try Ledger.openInMemory()
        let today = try #require(ReportingDate(iso8601: "2026-11-14"))
        let model = try CaptureModel(ledger: ledger, today: today)
        #expect(model.isPresentingAddSheet == false)

        _ = try await AddExpenseIntent().perform()

        #expect(model.isPresentingAddSheet == true)
        #expect(model.shouldStartListening == true)
        #expect(model.amountText.isEmpty)
        #expect(model.payee.isEmpty)
        #expect(model.kind == .expense)
        #expect(try ledger.transactions().isEmpty)
    }

    @MainActor
    @Test func addExpenseIntentBeforeModelInitializesStillOpensAddSheetOnLaunch() async throws {
        _ = CenttrailEntryTrigger.shared.consumePendingNewEntry()
        let ledger = try Ledger.openInMemory()
        let today = try #require(ReportingDate(iso8601: "2026-11-14"))

        _ = try await AddExpenseIntent().perform()

        let model = try CaptureModel(ledger: ledger, today: today)
        #expect(model.isPresentingAddSheet == true)
        #expect(model.shouldStartListening == true)
        #expect(try ledger.transactions().isEmpty)
    }

    @Test func addExpenseIntentExposesForegroundBehavior() {
        #expect(AddExpenseIntent.openAppWhenRun == true)
    }

    @MainActor
    @Test func centtrailNewEntryNotificationOpensAddSheetWithoutListeningOrSaving() throws {
        _ = CenttrailEntryTrigger.shared.consumePendingNewEntry()
        let ledger = try Ledger.openInMemory()
        let today = try #require(ReportingDate(iso8601: "2026-11-14"))
        let model = try CaptureModel(ledger: ledger, today: today)
        #expect(model.isPresentingAddSheet == false)

        NotificationCenter.default.post(name: .centtrailNewEntry, object: nil)

        #expect(model.isPresentingAddSheet == true)
        #expect(model.shouldStartListening == false)
        #expect(try ledger.transactions().isEmpty)
    }

    @MainActor
    @Test func inAppAddOpensAddSheetWithoutListeningAndConsumeClearsListeningFlag() async throws {
        _ = CenttrailEntryTrigger.shared.consumePendingNewEntry()
        let ledger = try Ledger.openInMemory()
        let today = try #require(ReportingDate(iso8601: "2026-11-14"))
        let model = try CaptureModel(ledger: ledger, today: today)

        model.openAddSheet()
        #expect(model.isPresentingAddSheet == true)
        #expect(model.shouldStartListening == false)
        #expect(model.consumeStartListening() == false)

        _ = try await AddExpenseIntent().perform()
        #expect(model.consumeStartListening() == true)
        #expect(model.shouldStartListening == false)
        #expect(model.consumeStartListening() == false)
    }

    @Test func recordEntryIntentNeverOpensApp() {
        #expect(RecordEntryIntent.openAppWhenRun == false)
        #expect(RecordEntryIntent().text == nil)
    }

    @Test func recordEntryIntentSavesKnownPayeeAndConfirmsDetails() async throws {
        let ledger = try Ledger.openInMemory()
        let accounts = try ledger.accounts()
        let supermarket = try #require(try ledger.categories().first { $0.name == "Supermarket" })
        let nov01 = try #require(ReportingDate(iso8601: "2026-11-01"))
        let today = try #require(ReportingDate(iso8601: "2026-11-15"))
        _ = try ledger.record(EntryDraft(
            amount: Cents(500),
            kind: .expense,
            payee: "Lidl",
            reportingDate: nov01,
            categoryID: supermarket.id,
            accountID: accounts[0].id
        ))

        let dialog = try await RecordEntryIntent.record("12.50 Lidl", in: ledger, today: today)

        let transactions = try ledger.transactions()
        #expect(transactions.count == 2)
        let saved = transactions[0]
        #expect(saved.needsReview == false)
        #expect(saved.amount == Cents(1250))
        #expect(saved.payee?.name == "Lidl")
        #expect(saved.category == supermarket)
        #expect(dialog.contains("€") || dialog.contains("EUR"))
        #expect(dialog.contains("12"))
        #expect(dialog.contains("Lidl"))
        #expect(dialog.contains("Supermarket"))
    }

    @Test func recordEntryIntentSavesNewPayeeToReviewAndSaysToReview() async throws {
        let ledger = try Ledger.openInMemory()
        let today = try #require(ReportingDate(iso8601: "2026-11-15"))

        let dialog = try await RecordEntryIntent.record("7.50 Bakery", in: ledger, today: today)

        let inbox = try ledger.reviewInbox()
        #expect(inbox.count == 1)
        #expect(inbox[0].amount == Cents(750))
        #expect(inbox[0].payee?.name == "Bakery")
        #expect(dialog.contains("€") || dialog.contains("EUR"))
        #expect(dialog.contains("7"))
        #expect(dialog.contains("Bakery"))
        #expect(dialog.contains("to review"))
    }

    @Test func recordEntryIntentWithUnparseableAmountSavesNothingAndSaysSo() async throws {
        let ledger = try Ledger.openInMemory()
        let today = try #require(ReportingDate(iso8601: "2026-11-15"))

        let dialog = try await RecordEntryIntent.record("coffee at Lidl", in: ledger, today: today)

        #expect(try ledger.transactions().isEmpty)
        #expect(try ledger.reviewInbox().isEmpty)
        #expect(dialog.contains("Nothing was saved"))
    }

    @Test func recordEntryIntentSavesINREntryAndConfirmsInINR() async throws {
        let ledger = try Ledger.openInMemory()
        let inrAccount = try ledger.addAccount(name: "INR Cash", currency: .inr)
        let dining = try #require(try ledger.categories().first { $0.name == "Restaurant" })
        let nov01 = try #require(ReportingDate(iso8601: "2026-11-01"))
        let today = try #require(ReportingDate(iso8601: "2026-11-15"))
        _ = try ledger.record(EntryDraft(
            amount: Cents(10000),
            kind: .expense,
            payee: "Chai Point",
            reportingDate: nov01,
            categoryID: dining.id,
            accountID: inrAccount.id
        ))

        let dialog = try await RecordEntryIntent.record("250 Chai Point", in: ledger, today: today)

        let transactions = try ledger.transactions()
        #expect(transactions.count == 2)
        let saved = transactions[0]
        #expect(saved.account.currency == .inr)
        #expect(dialog.contains("₹") || dialog.contains("INR"))
        #expect(!dialog.contains("€"))
        #expect(!dialog.contains("EUR"))
        #expect(dialog.contains("Chai Point"))
    }

    #if os(macOS)
    @Test func askSpendingIntentNeverOpensApp() {
        #expect(AskSpendingIntent.openAppWhenRun == false)
        #expect(AskSpendingIntent().question == nil)
    }

    @Test func appShortcutsProvidersLiveInHostAppTargetsOnly() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let packageSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/CenttrailShell/SystemEntryPoints.swift"),
            encoding: .utf8
        )
        let macSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/CenttrailMac/CenttrailMain.swift"),
            encoding: .utf8
        )
        let iosSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Apps/iOS/CenttrailIOSApp.swift"),
            encoding: .utf8
        )

        #expect(!packageSource.contains(": AppShortcutsProvider"))
        #expect(macSource.contains(": AppShortcutsProvider"))
        #expect(macSource.contains("AddExpenseIntent()"))
        #expect(macSource.contains("RecordEntryIntent()"))
        #expect(macSource.contains("AskSpendingIntent()"))
        #expect(macSource.contains("CenttrailShortcuts.updateAppShortcutParameters()"))
        #expect(iosSource.contains(": AppShortcutsProvider"))
        #expect(iosSource.contains("AddExpenseIntent()"))
        #expect(iosSource.contains("RecordEntryIntent()"))
        #expect(iosSource.contains("CenttrailShortcuts.updateAppShortcutParameters()"))
    }

    @Test func askSpendingIntentOpensLedgerReadOnlyAndReturnsOfflineMessageWhenBridgeUnavailable() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("ledger.sqlite")
        let missingFile = directory.appendingPathComponent("missing.sqlite")

        // Opening a missing ledger read-only must fail without creating the file.
        let offlineClient = DecisionBridgeClient(transport: { _, _, _, _, _ in
            throw DecisionBridgeError.unavailable("connection refused")
        })
        await #expect(throws: (any Error).self) {
            _ = try await AskSpendingIntent.answer(
                "How much did I spend this month?",
                ledgerURL: missingFile,
                client: offlineClient
            )
        }
        #expect(!FileManager.default.fileExists(atPath: missingFile.path))

        _ = try Ledger.open(at: file)
        let today = try #require(ReportingDate(iso8601: "2026-11-15"))
        let reply = try await AskSpendingIntent.answer(
            "How much did I spend this month?",
            ledgerURL: file,
            today: today,
            client: offlineClient
        )
        #expect(reply == "Decision bridge is not running on this Mac.")
    }

    @Test func askSpendingIntentSpeaksFollowUpAndUnanswerableSentences() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("ledger.sqlite")
        _ = try Ledger.open(at: file)
        let today = try #require(ReportingDate(iso8601: "2026-11-15"))

        let unanswerableClient = DecisionBridgeClient(transport: { _, _, _, _, _ in
            let data = try JSONSerialization.data(withJSONObject: [
                "model": "test",
                "answers": [
                    "answerable": ["type": "noul", "value": false, "probabilities": ["yes": 0.05, "no": 0.95]],
                    "measure": ["type": "choice", "value": "total", "probabilities": ["total": 0.9, "count": 0.1]],
                    "group_by": ["type": "choice", "value": "none", "probabilities": ["none": 0.9, "category": 0.1]],
                    "period_type": ["type": "choice", "value": "this_month", "probabilities": ["this_month": 0.9, "last_month": 0.1]],
                    "currency": ["type": "choice", "value": "both", "probabilities": ["both": 0.9, "EUR": 0.1]],
                    "category": ["type": "choice", "value": "none", "probabilities": ["none": 0.9, "Supermarket": 0.1]],
                ],
            ])
            return BridgeHTTPResponse(statusCode: 200, body: data)
        })
        let reply = try await AskSpendingIntent.answer(
            "What is the weather tomorrow?",
            ledgerURL: file,
            today: today,
            client: unanswerableClient
        )
        #expect(reply == "I can only answer questions about your Centtrail spending and monthly budgets.")
    }
    #endif
}
