import AppIntents
import Foundation
import Interpreter
import Ledger
import SwiftUI

@MainActor
final class CenttrailEntryTrigger {
    struct PendingEntry {
        let startListening: Bool
    }

    static let shared = CenttrailEntryTrigger()

    private var pendingEntry: PendingEntry?

    private init() {}

    func triggerNewEntry(startListening: Bool = false) {
        pendingEntry = PendingEntry(startListening: startListening)
        NotificationCenter.default.post(name: .centtrailNewEntry, object: nil)
    }

    @discardableResult
    func consumePendingNewEntry() -> PendingEntry? {
        defer { pendingEntry = nil }
        return pendingEntry
    }
}

public struct AddExpenseIntent: AppIntent {
    public static let title: LocalizedStringResource = "Add expense"
    public static let description = IntentDescription(
        "Opens the Centtrail capture card in listening mode. Nothing is saved until you tap Save."
    )
    public static let openAppWhenRun = true

    public init() {}

    public func perform() async throws -> some IntentResult {
        await MainActor.run {
            CenttrailEntryTrigger.shared.triggerNewEntry(startListening: true)
        }
        return .result()
    }
}

public struct RecordEntryIntent: AppIntent {
    public static let title: LocalizedStringResource = "Record entry"
    public static let description = IntentDescription(
        "Records a spoken Centtrail entry without opening the app."
    )
    public static let openAppWhenRun = false

    @Parameter(
        title: "Entry",
        requestValueDialog: IntentDialog("What would you like to record?")
    )
    public var text: String?

    public init() {}

    public init(text: String) {
        self.text = text
    }

    public func perform() async throws -> some IntentResult & ProvidesDialog & ShowsSnippetView {
        let entryText: String
        if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            entryText = text
        } else {
            entryText = try await $text.requestValue(IntentDialog("What would you like to record?"))
        }
        let (ledger, today) = try CaptureModel.openDefaultLedger()
        let dialog = try await Self.record(entryText, in: ledger, today: today)
        return .result(
            dialog: IntentDialog("\(dialog)"),
            view: IntentResponseSnippetView(prompt: nil, response: dialog)
        )
    }

    static func record(_ text: String, in ledger: Ledger, today: ReportingDate) async throws -> String {
        let defaultAccountID = try ledger.mostRecentlyUsedAccount()?.id ?? ledger.accounts().first?.id
        let defaults = EntryDraft(kind: .expense, reportingDate: today, accountID: defaultAccountID)
        let interpretation = try await Interpreter(ledger: ledger, today: today)
            .interpretCaptureAsync(text, defaults: defaults)
        guard interpretation.parsed.amount != nil else {
            return "Could not parse an amount from \"\(text)\". Nothing was saved."
        }
        let completion = DraftCompletion(
            draft: interpretation.draft,
            missingFields: interpretation.missingFields
        )
        do {
            let saved = try ledger.record(completion)
            let formattedAmount = formatAmount(saved.amount.value, currency: saved.account.currency)
            let payeeName = saved.payee?.name ?? "Unknown"
            if saved.needsReview {
                return "Saved \(formattedAmount) at \(payeeName) to review."
            }
            let categoryName = saved.category?.name ?? "Uncategorised"
            return "Saved \(formattedAmount) at \(payeeName) under \(categoryName)."
        } catch RecordEntryError.incomplete(let missing) {
            if missing.contains(.payee) {
                return "Could not find a payee in \"\(text)\". Nothing was saved."
            }
            return "Could not save entry from \"\(text)\". Nothing was saved."
        }
    }
}

#if os(macOS)
public struct AskSpendingIntent: AppIntent {
    public static let offlineMessage = "Decision bridge is not running on this Mac."

    public static let title: LocalizedStringResource = "Ask about spending"
    public static let description = IntentDescription(
        "Answers a spending or budget question using your local Centtrail ledger without opening the app.",
        categoryName: "Spending",
        searchKeywords: ["spending", "expenses", "budget", "spent", "transactions"]
    )
    public static let openAppWhenRun = false

    @Parameter(
        title: "Question",
        requestValueDialog: IntentDialog("What would you like to ask about your spending?")
    )
    public var question: String?

    public init() {}

    public init(question: String) {
        self.question = question
    }

    public func perform() async throws -> some IntentResult & ProvidesDialog & ReturnsValue<String> & ShowsSnippetView {
        let askedQuestion: String
        if let question, !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            askedQuestion = question
        } else {
            askedQuestion = try await $question.requestValue(
                IntentDialog("What would you like to ask about your spending?")
            )
        }
        let (ledger, today) = try CaptureModel.openDefaultLedgerReadOnly()
        let client = DecisionBridgeClient()
        let response = try await Self.answer(askedQuestion, in: ledger, today: today, client: client)
        return .result(
            value: response,
            dialog: IntentDialog("\(response)"),
            view: IntentResponseSnippetView(prompt: askedQuestion, response: response)
        )
    }

    static func answer(
        _ question: String,
        ledgerURL: URL,
        today: ReportingDate? = nil,
        client: DecisionBridgeClient
    ) async throws -> String {
        let (ledger, resolvedToday) = try CaptureModel.openDefaultLedgerReadOnly(at: ledgerURL)
        return try await Self.answer(question, in: ledger, today: today ?? resolvedToday, client: client)
    }

    static func answer(
        _ question: String,
        in ledger: Ledger,
        today: ReportingDate,
        client: DecisionBridgeClient
    ) async throws -> String {
        let pipeline = SpendingDecisionPipeline(client: client)
        do {
            let outcome = try await pipeline.ask(question, ledger: ledger, today: today, execute: true)
            return outcome.spokenResponse
        } catch DecisionBridgeError.unavailable {
            return offlineMessage
        }
    }
}
#endif

private struct IntentResponseSnippetView: View {
    let prompt: String?
    let response: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let prompt, !prompt.isEmpty {
                Text(prompt)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(response)
                .font(.body)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
    }
}

/// Exposes package intents to each signed app host.
/// AppShortcutsProvider must live in each host app target so Xcode extracts autoShortcuts.
public struct CenttrailAppIntentsPackage: AppIntentsPackage {}
