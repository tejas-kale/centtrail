import Combine
import Foundation
import Interpreter
import Ledger
import SwiftUI

public extension Notification.Name {
    static let centtrailNewEntry = Notification.Name("centtrailNewEntry")
}

@MainActor
final class CaptureModel: ObservableObject {
    let ledger: Ledger
    let today: ReportingDate

    @Published private(set) var editingEntryID: LedgerTransaction.ID?
    @Published var draftNote = ""
    @Published var amountText = ""
    @Published var receivedAmountText = ""
    @Published var kind: Kind = .expense
    @Published var payee = ""
    @Published var selectedDate: Date
    @Published var categoryID: LedgerCategoryID?
    @Published var accountID: Account.ID?
    @Published var destinationAccountID: Account.ID?
    @Published var accounts: [Account] = []
    @Published var categories: [LedgerCategory] = []
    @Published var budgets: [CategoryBudget] = []
    @Published var payees: [Payee] = []
    @Published private var frequentPayeesByKind: [Kind: [FrequentPayee]] = [:]

    var frequentPayees: [FrequentPayee] {
        frequentPayeesByKind[kind] ?? []
    }

    var isCrossCurrencyTransfer: Bool {
        guard kind == .transfer,
              let source = accounts.first(where: { $0.id == accountID }),
              let destination = accounts.first(where: { $0.id == destinationAccountID })
        else { return false }
        return source.currency != destination.currency
    }
    @Published var transactions: [LedgerTransaction] = []
    @Published var reviewInbox: [LedgerTransaction] = []
    @Published var monthSummary: MonthSummary?
    @Published var isPresentingAddSheet = false
    @Published private(set) var shouldStartListening = false
    @Published var draftMessage: String?
    @Published var errorMessage: String?
    @Published private(set) var isInterpretingSpeech = false

    private var applyingPrefill = false
    private var categoryChosenManually = false
    nonisolated(unsafe) private var newEntryObserver: NSObjectProtocol?
    private var ledgerObservation: LedgerObservation?
    private var reloadScheduled = false
    private var speechInterpretationID: UUID?

    init(ledger: Ledger, today: ReportingDate) throws {
        self.ledger = ledger
        self.today = today
        self.selectedDate = Self.date(from: today)
        try reload()
        accountID = (try? ledger.mostRecentlyUsedAccount())?.id ?? accounts.first?.id
        newEntryObserver = NotificationCenter.default.addObserver(forName: .centtrailNewEntry, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let pending = CenttrailEntryTrigger.shared.consumePendingNewEntry()
                self.openAddSheet(startListening: pending?.startListening ?? false)
            }
        }
        if let pending = CenttrailEntryTrigger.shared.consumePendingNewEntry() {
            openAddSheet(startListening: pending.startListening)
        }
        // Edits pulled in by iCloud sync land in the ledger without passing
        // through this model, so refresh whenever the ledger changes.
        ledgerObservation = ledger.observeChanges { [weak self] in
            Task { @MainActor in self?.scheduleReload() }
        }
    }

    deinit {
        if let newEntryObserver {
            NotificationCenter.default.removeObserver(newEntryObserver)
        }
    }

    func openAddSheet(startListening: Bool = false) {
        clearDraft()
        shouldStartListening = startListening
        isPresentingAddSheet = true
    }

    func consumeStartListening() -> Bool {
        guard shouldStartListening else { return false }
        shouldStartListening = false
        return true
    }

    func openEditSheet(_ transaction: LedgerTransaction) {
        clearDraft()
        editingEntryID = transaction.id
        amountText = Self.formatAmountInput(transaction.amount)
        receivedAmountText = transaction.receivedAmount.map(Self.formatAmountInput) ?? ""
        kind = transaction.kind
        payee = transaction.payee?.name ?? ""
        selectedDate = Self.date(from: transaction.reportingDate)
        if transaction.needsReview {
            categoryID = transaction.payee?.defaultCategory?.id
            categoryChosenManually = false
        } else {
            categoryID = transaction.category?.id
            categoryChosenManually = transaction.categoryProvenance == .overridden
        }
        accountID = transaction.account.id
        destinationAccountID = transaction.destinationAccount?.id
        draftNote = transaction.note ?? ""
        isPresentingAddSheet = true
    }

    func clearDraft() {
        cancelSpeechInterpretation()
        editingEntryID = nil
        draftNote = ""
        amountText = ""
        receivedAmountText = ""
        kind = .expense
        payee = ""
        selectedDate = Self.date(from: today)
        categoryID = nil
        accountID = (try? ledger.mostRecentlyUsedAccount())?.id ?? accounts.first?.id
        destinationAccountID = accounts.first(where: { $0.name == "India" })?.id
        categoryChosenManually = false
        shouldStartListening = false
        draftMessage = nil
    }

    func prefillCategory() {
        do {
            if !categoryChosenManually {
                applyingPrefill = true
                categoryID = try ledger.suggestedCategory(forPayeeName: payee)?.id
                applyingPrefill = false
            }
            accountID = try ledger.lastUsedAccount(forPayeeName: payee)?.id
                ?? ledger.mostRecentlyUsedAccount()?.id
                ?? accounts.first?.id
        } catch {
            applyingPrefill = false
            draftMessage = error.localizedDescription
        }
    }

    var payeeSuggestions: [Payee] {
        (try? ledger.payeeSuggestions(matching: payee))?.filter {
            $0.name.caseInsensitiveCompare(payee.trimmingCharacters(in: .whitespacesAndNewlines)) != .orderedSame
        } ?? []
    }

    func selectSuggestedPayee(_ name: String) {
        payee = name
        prefillCategory()
    }

    func selectFrequentPayee(_ suggestion: FrequentPayee) {
        categoryChosenManually = false
        payee = suggestion.payee.name
        categoryID = (try? ledger.suggestedCategory(forPayeeName: suggestion.payee.name))?.id
            ?? suggestion.payee.defaultCategory?.id
        accountID = suggestion.lastUsedAccount.id
    }

    func noteManualCategory() {
        if !applyingPrefill {
            categoryChosenManually = true
        }
    }

    nonisolated static func defaultLedgerURL(createDirectory: Bool) throws -> URL {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: createDirectory
        )
        let directory = support.appendingPathComponent("Centtrail", isDirectory: true)
        if createDirectory {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        // v2 starts clean for CSV re-import and never opens the v1 database.
        return directory.appendingPathComponent("ledger-v2.sqlite")
    }

    nonisolated static func openDefaultLedger() throws -> (ledger: Ledger, today: ReportingDate) {
        let url = try defaultLedgerURL(createDirectory: true)
        let ledger = try Ledger.open(
            at: url,
            sync: LedgerSyncSettings.syncMode(infoDictionary: Bundle.main.infoDictionary ?? [:])
        )
        guard let today = civilDate(Date(), calendar: .current) else {
            throw CalendarDateError()
        }
        return (ledger, today)
    }

    nonisolated static func openDefaultLedgerReadOnly(at url: URL? = nil) throws -> (ledger: Ledger, today: ReportingDate) {
        let ledgerURL = try url ?? defaultLedgerURL(createDirectory: false)
        let ledger = try Ledger.openReadOnly(at: ledgerURL)
        guard let today = civilDate(Date(), calendar: .current) else {
            throw CalendarDateError()
        }
        return (ledger, today)
    }

    static func openDefault() throws -> CaptureModel {
        let (ledger, today) = try openDefaultLedger()
        return try CaptureModel(ledger: ledger, today: today)
    }

    @discardableResult
    func save() -> Bool {
        let draft = currentDraft
        do {
            if let editingEntryID {
                _ = try ledger.update(editingEntryID, with: draft)
            } else {
                _ = try ledger.record(draft)
            }
            clearDraft()
            try reload()
            return true
        } catch let error as RecordEntryError {
            draftMessage = refusalMessage(error)
            return false
        } catch {
            draftMessage = error.localizedDescription
            return false
        }
    }

    private var currentDraft: EntryDraft {
        EntryDraft(
            amount: Cents(euroText: amountText),
            receivedAmount: isCrossCurrencyTransfer ? Cents(euroText: receivedAmountText) : nil,
            kind: kind,
            payee: payee,
            reportingDate: civilDate(selectedDate, calendar: .current),
            categoryID: kind == .transfer ? nil : categoryID,
            accountID: accountID,
            destinationAccountID: kind == .transfer ? destinationAccountID : nil,
            overridesCategory: categoryChosenManually,
            note: draftNote.isEmpty ? nil : draftNote
        )
    }

    func interpretSpeech(_ text: String) async {
        let id = UUID()
        speechInterpretationID = id
        isInterpretingSpeech = true
        draftMessage = nil
        let defaults = currentDraft
        defer { if speechInterpretationID == id { isInterpretingSpeech = false } }
        do {
            let interpretation = try await Interpreter(ledger: ledger, today: today)
                .interpretCaptureAsync(text, defaults: defaults)
            guard speechInterpretationID == id else { return }
            let parsed = interpretation.parsed
            guard parsed.amount != nil || parsed.payeeText != nil || parsed.reportingDate != nil else {
                draftMessage = "Voice could not fill the card from \"\(text)\". Try again or enter the details by hand."
                return
            }
            let draft = interpretation.draft
            if let amount = draft.amount {
                amountText = Self.formatAmountInput(amount)
            }
            if let payee = draft.payee { self.payee = payee }
            if let date = draft.reportingDate { selectedDate = Self.date(from: date) }
            categoryID = draft.categoryID
            categoryChosenManually = draft.overridesCategory
            accountID = draft.accountID
        } catch {
            guard speechInterpretationID == id else { return }
            draftMessage = "The spoken entry could not be filled: \(error.localizedDescription). Try again or enter it by hand."
        }
    }

    func cancelSpeechInterpretation() {
        speechInterpretationID = nil
        isInterpretingSpeech = false
    }

    func trash(_ transaction: LedgerTransaction) {
        do {
            try ledger.trash(transaction.id, on: today)
            try reload()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private static func formatAmountInput(_ amount: Cents) -> String {
        "\(amount.value / 100).\(String(format: "%02d", amount.value % 100))"
    }

    private func scheduleReload() {
        guard !reloadScheduled else { return }
        reloadScheduled = true
        Task { @MainActor in
            reloadScheduled = false
            do {
                try reload()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func reload() throws {
        try ledger.purgeExpiredTrash(today: today)
        accounts = try ledger.accounts()
        categories = try ledger.categories()
        budgets = try ledger.budgets()
        payees = try ledger.payees()
        frequentPayeesByKind = [
            .expense: try ledger.frequentPayees(kind: .expense),
            .income: try ledger.frequentPayees(kind: .income),
        ]
        transactions = try ledger.transactions()
        reviewInbox = try ledger.reviewInbox()
        monthSummary = try ledger.monthSummary(on: today)
    }

    private static func date(from reportingDate: ReportingDate) -> Date {
        var components = DateComponents()
        components.year = reportingDate.year
        components.month = reportingDate.month
        components.day = reportingDate.day
        return Calendar.current.date(from: components) ?? Date()
    }
}

public struct CaptureRoot: View {
    @StateObject private var loader = LedgerLoader()
    #if os(macOS)
    @StateObject private var bridgeStatus = BridgeStatusMonitor()
    #endif

    public init() {}

    public var body: some View {
        Group {
            if let model = loader.model {
                AppTabShell(model: model)
            } else if let failure = loader.failure {
                ContentUnavailableView(
                    "The ledger could not be opened",
                    systemImage: "exclamationmark.triangle",
                    description: Text(failure)
                )
            } else {
                ProgressView("Opening the ledger")
            }
        }
        #if os(macOS)
        .overlay(alignment: .bottomLeading) {
            BridgeStatusIndicator(monitor: bridgeStatus)
                .padding(12)
        }
        #endif
    }
}

private struct AppTabShell: View {
    @ObservedObject var model: CaptureModel
    #if os(macOS)
    @StateObject private var askViewModel: AskViewModel
    #endif

    init(model: CaptureModel) {
        self.model = model
        #if os(macOS)
        let fallbackToday = model.today
        _askViewModel = StateObject(
            wrappedValue: AskViewModel(
                ledger: model.ledger,
                todayProvider: { civilDate(Date(), calendar: .current) ?? fallbackToday }
            )
        )
        #endif
    }

    var body: some View {
        TabView {
            Tab("Home", systemImage: "house") {
                HomeScreen(model: model)
            }
            #if os(macOS)
            Tab("Ask", systemImage: "bubble.left.and.text.bubble.right") {
                AskScreen(viewModel: askViewModel, fallbackToday: model.today)
            }
            #endif
            Tab("Settings", systemImage: "gearshape") {
                SettingsScreen(model: model)
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .ayuTheme()
        .sheet(isPresented: $model.isPresentingAddSheet) {
            AddEntrySheet(model: model)
                .ayuTheme()
        }
    }
}

@MainActor
private final class LedgerLoader: ObservableObject {
    @Published var model: CaptureModel?
    @Published var failure: String?

    init() {
        do {
            model = try CaptureModel.openDefault()
        } catch {
            failure = error.localizedDescription
        }
    }
}

struct TransactionRow: View {
    let transaction: LedgerTransaction
    let today: ReportingDate
    var showsDate = true

    private var subtitle: String {
        var parts = [transaction.account.name + (transaction.destinationAccount.map { " → \($0.name)" } ?? "")]
        if let category = transaction.category, transaction.kind != .transfer { parts.append(category.name) }
        if showsDate { parts.append(shortDayLabel(transaction.reportingDate, today: today)) }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(transaction.payee?.name ?? "Transfer")
                    .lineLimit(1)
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Text(amountLabel)
                .foregroundStyle(transaction.kind == .income ? AnyShapeStyle(.ayuPositive) : AnyShapeStyle(.ayuText))
                .monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }

    private var amountLabel: String {
        let sent = formatAmount(transaction.amount.value, currency: transaction.account.currency)
        if transaction.kind == .transfer,
           let destination = transaction.destinationAccount,
           destination.currency != transaction.account.currency,
           let received = transaction.receivedAmount {
            return "\(sent) → \(formatAmount(received.value, currency: destination.currency))"
        }
        return sent
    }
}

private struct CalendarDateError: Error, LocalizedError {
    var errorDescription: String? { "Today's calendar date could not be read." }
}

private func civilDate(_ date: Date, calendar: Calendar) -> ReportingDate? {
    let parts = calendar.dateComponents([.year, .month, .day], from: date)
    guard let year = parts.year, let month = parts.month, let day = parts.day else { return nil }
    return ReportingDate(year: year, month: month, day: day)
}

func formatEuro(_ cents: Int) -> String {
    formatAmount(cents, currency: .eur)
}

func formatAmount(_ minorUnits: Int, currency: Currency) -> String {
    (Decimal(minorUnits) / 100).formatted(.currency(code: currency.rawValue))
}

func formatSignedEuro(_ cents: Int) -> String {
    let sign = cents > 0 ? "+" : (cents < 0 ? "−" : "")
    let absFormatted = (Decimal(abs(cents)) / 100).formatted(.currency(code: "EUR"))
    return "\(sign)\(absFormatted)"
}

func formatPercentageChange(_ percentage: Double) -> String {
    let sign = percentage > 0 ? "+" : ""
    return "\(sign)\(percentage.formatted(.number.precision(.fractionLength(0...1))))%"
}

private let fullMonthNames = [
    "",
    "January", "February", "March", "April", "May", "June",
    "July", "August", "September", "October", "November", "December",
]

func monthTitle(_ date: ReportingDate) -> String {
    guard fullMonthNames.indices.contains(date.month) else { return date.iso8601 }
    return "\(monthName(date)) \(date.year)"
}

func monthName(_ date: ReportingDate) -> String {
    guard fullMonthNames.indices.contains(date.month) else { return date.iso8601 }
    return fullMonthNames[date.month]
}

func shortRangeLabel(_ range: DateRange) -> String {
    let shortMonths = [
        "",
        "Jan", "Feb", "Mar", "Apr", "May", "Jun",
        "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    ]
    let month = shortMonths.indices.contains(range.end.month) ? shortMonths[range.end.month] : "\(range.end.month)"
    return "\(range.start.day)–\(range.end.day) \(month)"
}

private func refusalMessage(_ error: RecordEntryError) -> String {
    switch error {
    case .incomplete(let fields):
        let ordered: [EntryField] = [.amount, .receivedAmount, .kind, .payee, .reportingDate, .category, .account, .destinationAccount]
        let missing = ordered.filter(fields.contains).map(fieldName)
        return "Enter \(missing.joined(separator: ", "))."
    case .unknownCategory:
        return "Choose one of the owner's categories."
    case .unknownEntry:
        return "That entry could not be found."
    }
}

private func fieldName(_ field: EntryField) -> String {
    switch field {
    case .amount: "an amount"
    case .receivedAmount: "a received amount"
    case .kind: "a kind"
    case .payee: "a payee"
    case .reportingDate: "a reporting date"
    case .category: "a category"
    case .account: "an account"
    case .destinationAccount: "a destination account"
    }
}
