#if os(macOS)
import Combine
import Foundation
import Ledger
import SwiftUI

struct AskChatMessage: Identifiable, Equatable, Sendable {
    enum Role: Equatable, Sendable {
        case user
        case assistant
    }

    let id: UUID
    let role: Role
    let text: String
    let spec: SpendingQuerySpec?
    let result: SpendingQueryResult?
    let status: PipelineStatus?
    let isError: Bool

    init(
        id: UUID = UUID(),
        role: Role,
        text: String,
        spec: SpendingQuerySpec? = nil,
        result: SpendingQueryResult? = nil,
        status: PipelineStatus? = nil,
        isError: Bool = false
    ) {
        self.id = id
        self.role = role
        self.text = text
        self.spec = spec
        self.result = result
        self.status = status
        self.isError = isError
    }
}

@MainActor
final class AskViewModel: ObservableObject {
    static let offlineMessage = "Decision bridge is not running on this Mac."

    @Published var messages: [AskChatMessage] = []
    @Published var draftQuestion = ""
    @Published private(set) var isAsking = false
    @Published private(set) var context = SpendingConversationContext()

    private let ledger: Ledger
    private let today: ReportingDate
    private let pipeline: SpendingDecisionPipeline
    private var activeTask: Task<Void, Never>?
    private var conversationGeneration: UInt64 = 0

    init(
        ledger: Ledger,
        today: ReportingDate,
        pipeline: SpendingDecisionPipeline = SpendingDecisionPipeline(client: DecisionBridgeClient())
    ) {
        self.ledger = ledger
        self.today = today
        self.pipeline = pipeline
    }

    deinit {
        activeTask?.cancel()
    }

    func send() {
        let question = draftQuestion
        guard !question.isBlank, !isAsking else { return }
        draftQuestion = ""
        activeTask = Task { [weak self] in
            await self?.submit(question)
        }
    }

    func submit(_ rawQuestion: String) async {
        let trimmed = rawQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isAsking else { return }

        let generation = conversationGeneration
        let currentContext = context
        messages.append(AskChatMessage(role: .user, text: trimmed))
        isAsking = true
        defer {
            if conversationGeneration == generation {
                isAsking = false
            }
        }

        do {
            let metadata = try SpendingLedgerQuery.loadMetadata(from: ledger)
            let planned = try await pipeline.ask(
                trimmed,
                metadata: metadata,
                today: today,
                execute: false,
                context: currentContext
            )
            guard !Task.isCancelled, conversationGeneration == generation else { return }
            let outcome = try SpendingDecisionPipeline.execute(planned, on: ledger, today: today)
            context = outcome.updatedContext
            messages.append(
                AskChatMessage(
                    role: .assistant,
                    text: outcome.spokenResponse,
                    spec: outcome.spec,
                    result: outcome.result,
                    status: outcome.status
                )
            )
        } catch DecisionBridgeError.unavailable {
            guard !Task.isCancelled, conversationGeneration == generation else { return }
            messages.append(
                AskChatMessage(
                    role: .assistant,
                    text: Self.offlineMessage,
                    isError: true
                )
            )
        } catch {
            guard !Task.isCancelled, conversationGeneration == generation else { return }
            messages.append(
                AskChatMessage(
                    role: .assistant,
                    text: error.localizedDescription,
                    isError: true
                )
            )
        }
    }

    func resetConversation() {
        activeTask?.cancel()
        activeTask = nil
        conversationGeneration &+= 1
        messages = []
        context = SpendingConversationContext()
        draftQuestion = ""
        isAsking = false
    }
}

struct AskScreen: View {
    @ObservedObject var viewModel: AskViewModel
    let today: ReportingDate

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                messageThread
                Divider()
                inputBar
            }
            .background(.ayuBackground)
            .navigationTitle("Ask")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        viewModel.resetConversation()
                    } label: {
                        Label("New Chat", systemImage: "square.and.pencil")
                    }
                    .disabled(viewModel.messages.isEmpty && !viewModel.isAsking)
                }
            }
        }
    }

    @ViewBuilder
    private var messageThread: some View {
        if viewModel.messages.isEmpty && !viewModel.isAsking {
            ContentUnavailableView(
                "Ask about spending",
                systemImage: "bubble.left.and.text.bubble.right",
                description: Text("Ask a question about your expenses, categories, payees, or monthly budgets.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ForEach(viewModel.messages) { message in
                            AskMessageRow(message: message, today: today)
                                .id(message.id)
                        }
                        if viewModel.isAsking {
                            HStack(spacing: 8) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Checking your ledger...")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 4)
                            .id("ask-loading-indicator")
                        }
                    }
                    .padding(16)
                    .frame(maxWidth: 720, alignment: .leading)
                    .frame(maxWidth: .infinity)
                }
                .onChange(of: viewModel.messages.count) { _, _ in
                    scrollToBottom(proxy: proxy)
                }
                .onChange(of: viewModel.isAsking) { _, _ in
                    scrollToBottom(proxy: proxy)
                }
            }
        }
    }

    private func scrollToBottom(proxy: ScrollViewProxy) {
        if viewModel.isAsking {
            withAnimation(.easeOut(duration: 0.15)) {
                proxy.scrollTo("ask-loading-indicator", anchor: .bottom)
            }
        } else if let lastID = viewModel.messages.last?.id {
            withAnimation(.easeOut(duration: 0.15)) {
                proxy.scrollTo(lastID, anchor: .bottom)
            }
        }
    }

    private var inputBar: some View {
        HStack(spacing: 10) {
            TextField("Ask about your spending...", text: $viewModel.draftQuestion)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    viewModel.send()
                }
                .disabled(viewModel.isAsking)
            Button("Ask") {
                viewModel.send()
            }
            .buttonStyle(.borderedProminent)
            .tint(AyuStyle(role: .accent))
            .disabled(viewModel.draftQuestion.isBlank || viewModel.isAsking)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: 720)
        .frame(maxWidth: .infinity)
    }
}

private struct AskMessageRow: View {
    let message: AskChatMessage
    let today: ReportingDate

    var body: some View {
        HStack {
            if message.role == .user {
                Spacer(minLength: 48)
                Text(message.text)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.ayuRow, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(.ayuTint.opacity(0.35), lineWidth: 1)
                    )
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    Text(message.text)
                        .foregroundStyle(message.isError ? AnyShapeStyle(.ayuError) : AnyShapeStyle(.ayuText))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)

                    if message.status == .answered,
                       let spec = message.spec,
                       let result = message.result,
                       !result.rows.isEmpty {
                        AskStructuredResultView(spec: spec, result: result, today: today)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.ayuRow, in: RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(.quaternary, lineWidth: 0.5)
                )
                Spacer(minLength: 32)
            }
        }
    }
}

private struct AskStructuredResultView: View {
    let spec: SpendingQuerySpec
    let result: SpendingQueryResult
    let today: ReportingDate

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            if spec.measure == .budgetLeft {
                budgetRows
            } else if spec.measure == .list {
                transactionRows
            } else if spec.groupBy != nil {
                breakdownRows
            } else {
                summaryRows
            }
        }
    }

    private var summaryRows: some View {
        let rows = filteredSummaryRows
        return VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(alignment: .firstTextBaseline) {
                    Text(summaryValue(row))
                        .font(.title3.weight(.semibold))
                        .monospacedDigit()
                    Spacer(minLength: 12)
                    if let countText = entryCountSubtitle(row) {
                        Text(countText)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            }
            if let period = spec.period {
                Text(SpendingAnswerFormatter.formatPeriod(period))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var filteredSummaryRows: [[String: AnalysisValue]] {
        guard spec.measure == .total, spec.currency == .both else {
            return result.rows
        }
        let nonZero = result.rows.filter { intValue($0["total_cents"]) != 0 }
        return nonZero.isEmpty ? result.rows : nonZero
    }

    private var transactionRows: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(result.rows.enumerated()), id: \.offset) { index, row in
                if index > 0 {
                    Divider()
                }
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(textValue(row["payee"]))
                            .lineLimit(1)
                        Text(transactionSubtitle(row))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    Text(SpendingAnswerFormatter.formatMoney(
                        cents: intValue(row["amount_cents"]),
                        currency: textValue(row["currency"])
                    ))
                    .monospacedDigit()
                }
            }
        }
    }

    private var breakdownRows: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(result.rows.enumerated()), id: \.offset) { index, row in
                if index > 0 {
                    Divider()
                }
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(textValue(row["group_key"]))
                            .lineLimit(1)
                        if let detail = breakdownSubtitle(row) {
                            Text(detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 8)
                    Text(breakdownValue(row))
                        .monospacedDigit()
                }
            }
        }
    }

    private var budgetRows: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(result.rows.enumerated()), id: \.offset) { index, row in
                if index > 0 {
                    Divider()
                }
                let category = textValue(row["category"])
                let currency = textValue(row["currency"])
                let budgetCents = intValue(row["budget_cents"])
                let spentCents = intValue(row["spent_cents"])
                let remainingCents = intValue(row["remaining_cents"])
                let fraction = budgetCents > 0 ? min(max(Double(spentCents) / Double(budgetCents), 0), 1) : 1
                let statusColor: AyuStyle = remainingCents < 0
                    ? AyuStyle(role: .error)
                    : (fraction >= 0.8 ? AyuStyle(role: .warning) : AyuStyle(role: .tint))

                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(category)
                            .font(.subheadline.weight(.medium))
                        Spacer(minLength: 8)
                        Text("\(SpendingAnswerFormatter.formatMoney(cents: remainingCents, currency: currency)) left")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(remainingCents < 0 ? AnyShapeStyle(.ayuError) : AnyShapeStyle(.ayuText))
                            .monospacedDigit()
                    }
                    ProgressView(value: fraction)
                        .tint(statusColor)
                    Text(
                        "\(SpendingAnswerFormatter.formatMoney(cents: spentCents, currency: currency)) spent of \(SpendingAnswerFormatter.formatMoney(cents: budgetCents, currency: currency))"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                }
            }
        }
    }

    private func summaryValue(_ row: [String: AnalysisValue]) -> String {
        let currency = textValue(row["currency"])
        switch spec.measure {
        case .total:
            return SpendingAnswerFormatter.formatMoney(cents: intValue(row["total_cents"]), currency: currency)
        case .average:
            return SpendingAnswerFormatter.formatMoney(cents: intValue(row["avg_cents"]), currency: currency)
        case .count:
            let count = intValue(row["entry_count"])
            let word = count == 1 ? "entry" : "entries"
            return "\(count) \(word) (\(currency))"
        default:
            return ""
        }
    }

    private func entryCountSubtitle(_ row: [String: AnalysisValue]) -> String? {
        guard spec.measure != .count else { return nil }
        let count = intValue(row["entry_count"])
        guard count > 0 else { return nil }
        let word = count == 1 ? "entry" : "entries"
        return "\(count) \(word)"
    }

    private func transactionSubtitle(_ row: [String: AnalysisValue]) -> String {
        var parts: [String] = []
        let category = textValue(row["category"])
        if !category.isEmpty { parts.append(category) }
        let account = textValue(row["account"])
        if !account.isEmpty { parts.append(account) }
        let rawDate = textValue(row["reporting_date"])
        if let parsed = ReportingDate(iso8601: rawDate) {
            parts.append(shortDayLabel(parsed, today: today))
        } else if !rawDate.isEmpty {
            parts.append(rawDate)
        }
        return parts.joined(separator: " · ")
    }

    private func breakdownValue(_ row: [String: AnalysisValue]) -> String {
        let currency = textValue(row["currency"])
        switch spec.measure {
        case .total:
            return SpendingAnswerFormatter.formatMoney(cents: intValue(row["total_cents"]), currency: currency)
        case .average:
            return SpendingAnswerFormatter.formatMoney(cents: intValue(row["avg_cents"]), currency: currency)
        default:
            let count = intValue(row["entry_count"])
            let word = count == 1 ? "entry" : "entries"
            return "\(count) \(word)"
        }
    }

    private func breakdownSubtitle(_ row: [String: AnalysisValue]) -> String? {
        let currency = textValue(row["currency"])
        let count = intValue(row["entry_count"])
        if spec.measure == .count {
            return currency.isEmpty ? nil : currency
        }
        if count > 0 {
            let word = count == 1 ? "entry" : "entries"
            return "\(count) \(word)"
        }
        return nil
    }

    private func intValue(_ value: AnalysisValue?) -> Int64 {
        switch value {
        case .integer(let i): return i
        case .real(let d): return Int64(d.rounded())
        default: return 0
        }
    }

    private func textValue(_ value: AnalysisValue?) -> String {
        switch value {
        case .text(let s): return s
        case .integer(let i): return String(i)
        case .real(let d): return String(d)
        default: return ""
        }
    }
}
#endif
