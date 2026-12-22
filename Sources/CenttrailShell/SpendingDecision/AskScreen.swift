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
    let referenceDate: ReportingDate?
    let isError: Bool

    init(
        id: UUID = UUID(),
        role: Role,
        text: String,
        spec: SpendingQuerySpec? = nil,
        result: SpendingQueryResult? = nil,
        status: PipelineStatus? = nil,
        referenceDate: ReportingDate? = nil,
        isError: Bool = false
    ) {
        self.id = id
        self.role = role
        self.text = text
        self.spec = spec
        self.result = result
        self.status = status
        self.referenceDate = referenceDate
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
    private let todayProvider: @Sendable () -> ReportingDate
    private let pipeline: SpendingDecisionPipeline
    private var activeTask: Task<Void, Never>?
    private var conversationGeneration: UInt64 = 0

    init(
        ledger: Ledger,
        todayProvider: @escaping @Sendable () -> ReportingDate,
        pipeline: SpendingDecisionPipeline = SpendingDecisionPipeline(client: DecisionBridgeClient())
    ) {
        self.ledger = ledger
        self.todayProvider = todayProvider
        self.pipeline = pipeline
    }

    convenience init(
        ledger: Ledger,
        today: ReportingDate,
        pipeline: SpendingDecisionPipeline = SpendingDecisionPipeline(client: DecisionBridgeClient())
    ) {
        self.init(ledger: ledger, todayProvider: { today }, pipeline: pipeline)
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
        let submissionToday = todayProvider()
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
                today: submissionToday,
                execute: false,
                context: currentContext
            )
            guard !Task.isCancelled, conversationGeneration == generation else { return }
            let outcome = try SpendingDecisionPipeline.execute(planned, on: ledger, today: submissionToday)
            context = outcome.updatedContext
            messages.append(
                AskChatMessage(
                    role: .assistant,
                    text: outcome.spokenResponse,
                    spec: outcome.spec,
                    result: outcome.result,
                    status: outcome.status,
                    referenceDate: submissionToday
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

    func loadEntries(
        for scope: SpendingEntryScope,
        limit: Int = SpendingEntryPage.defaultPageSize,
        offset: Int = 0
    ) throws -> SpendingEntryPage {
        try SpendingLedgerQuery.fetchEntries(scope: scope, on: ledger, limit: limit, offset: offset)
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
    let fallbackToday: ReportingDate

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
                            AskMessageRow(
                                message: message,
                                fallbackToday: fallbackToday,
                                loadEntries: { scope, offset in
                                    try viewModel.loadEntries(for: scope, offset: offset)
                                }
                            )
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
    let fallbackToday: ReportingDate
    let loadEntries: (SpendingEntryScope, Int) throws -> SpendingEntryPage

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
            } else if message.status == .answered,
                      let spec = message.spec,
                      let result = message.result,
                      !result.rows.isEmpty {
                AskStructuredResultView(
                    spec: spec,
                    result: result,
                    today: message.referenceDate ?? fallbackToday,
                    loadEntries: loadEntries
                )
                Spacer(minLength: 32)
            } else {
                Text(message.text)
                    .foregroundStyle(message.isError ? AnyShapeStyle(.ayuError) : AnyShapeStyle(.ayuText))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(12)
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

private struct AskExpandedEntryState {
    var entries: [SpendingEntryRow] = []
    var hasMore = false
    var nextOffset = 0
    var errorMessage: String?
}

private struct AskStructuredResultView: View {
    let spec: SpendingQuerySpec
    let result: SpendingQueryResult
    let today: ReportingDate
    let loadEntries: (SpendingEntryScope, Int) throws -> SpendingEntryPage

    @State private var expandedRows: [String: AskExpandedEntryState] = [:]

    private var isSummaryCard: Bool {
        spec.measure != .budgetLeft && spec.measure != .list && spec.groupBy == nil
    }

    private var currentMonth: String {
        String(format: "%04d-%02d", today.year, today.month)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(SpendingAnswerFormatter.formatScopeHeader(spec))
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)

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
        .padding(12)
        .frame(
            maxWidth: (isSummaryCard && expandedRows.isEmpty) ? nil : .infinity,
            alignment: .leading
        )
        .background(.ayuRow, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(.quaternary, lineWidth: 0.5)
        )
    }

    private var summaryRows: some View {
        let rows = filteredSummaryRows
        return VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                let rowKey = "summary-\(index)"
                let currency = textValue(row["currency"])
                let entryCount = intValue(row["entry_count"])
                let scope = SpendingEntryScope.forSummary(spec: spec, rowCurrency: currency)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(summaryValue(row))
                            .font(.title3.weight(.semibold))
                            .monospacedDigit()
                            .textSelection(.enabled)

                        if entryCount > 0 {
                            entryDisclosureButton(
                                label: spec.measure == .count ? "Entries" : entryCountLabel(entryCount),
                                isExpanded: expandedRows[rowKey] != nil
                            ) {
                                toggleExpanded(key: rowKey, scope: scope)
                            }
                        }
                    }

                    if let statsLine = summarySecondaryStats(row) {
                        Text(statsLine)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }

                    if let expanded = expandedRows[rowKey] {
                        expandedEntryList(expanded, scope: scope, rowKey: rowKey)
                    }
                }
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
        let shares = SpendingCardMetrics.breakdownShares(measure: spec.measure, rows: result.rows)
        return VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(result.rows.enumerated()), id: \.offset) { index, row in
                if index > 0 {
                    Divider()
                }
                let rowKey = "breakdown-\(index)"
                let groupKey = textValue(row["group_key"])
                let currency = textValue(row["currency"])
                let entryCount = intValue(row["entry_count"])
                let share = shares.indices.contains(index) ? shares[index] : nil
                let scope = SpendingEntryScope.forBreakdown(
                    spec: spec,
                    groupKey: groupKey,
                    rowCurrency: currency
                )

                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(groupKey)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            if let share {
                                Text(SpendingCardMetrics.formatSharePercent(share))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                            Text(breakdownValue(row))
                                .monospacedDigit()
                        }
                    }

                    if let share {
                        shareBar(fraction: share)
                    }

                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        if entryCount > 0 {
                            entryDisclosureButton(
                                label: spec.measure == .count
                                    ? (currency.isEmpty ? "Entries" : "\(currency) entries")
                                    : entryCountLabel(entryCount),
                                isExpanded: expandedRows[rowKey] != nil
                            ) {
                                toggleExpanded(key: rowKey, scope: scope)
                            }
                        } else if spec.measure == .count, !currency.isEmpty {
                            Text(currency)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        if spec.measure == .total,
                           let statsLine = SpendingCardMetrics.formatTotalStats(
                               totalCents: intValue(row["total_cents"]),
                               entryCount: entryCount,
                               currency: currency,
                               period: spec.groupBy == .month ? nil : spec.period
                           ) {
                            Text(statsLine)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }

                    if let expanded = expandedRows[rowKey] {
                        expandedEntryList(expanded, scope: scope, rowKey: rowKey)
                    }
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
                let rowKey = "budget-\(index)"
                let category = textValue(row["category"])
                let currency = textValue(row["currency"])
                let budgetCents = intValue(row["budget_cents"])
                let spentCents = intValue(row["spent_cents"])
                let remainingCents = intValue(row["remaining_cents"])
                let entryCount = intValue(row["entry_count"])
                let fraction = budgetCents > 0 ? min(max(Double(spentCents) / Double(budgetCents), 0), 1) : 1
                let statusColor: AyuStyle = remainingCents < 0
                    ? AyuStyle(role: .error)
                    : (fraction >= 0.8 ? AyuStyle(role: .warning) : AyuStyle(role: .tint))
                let scope = SpendingEntryScope.forBudget(
                    spec: spec,
                    category: category,
                    currency: currency,
                    currentMonth: currentMonth
                )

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
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(
                            "\(SpendingAnswerFormatter.formatMoney(cents: spentCents, currency: currency)) spent of \(SpendingAnswerFormatter.formatMoney(cents: budgetCents, currency: currency))"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()

                        if let statsLine = SpendingCardMetrics.formatTotalStats(
                            totalCents: spentCents,
                            entryCount: entryCount,
                            currency: currency,
                            period: nil
                        ) {
                            Text(statsLine)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }

                        if entryCount > 0 {
                            Spacer(minLength: 8)
                            entryDisclosureButton(
                                label: entryCountLabel(entryCount),
                                isExpanded: expandedRows[rowKey] != nil
                            ) {
                                toggleExpanded(key: rowKey, scope: scope)
                            }
                        }
                    }

                    if let expanded = expandedRows[rowKey] {
                        expandedEntryList(expanded, scope: scope, rowKey: rowKey)
                    }
                }
            }
        }
    }

    private func shareBar(fraction: Double) -> some View {
        let clamped = min(max(fraction, 0), 1)
        return GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(.quaternary)
                Capsule()
                    .fill(.ayuTint.opacity(0.65))
                    .frame(width: max(geo.size.width * clamped, clamped > 0 ? 3 : 0))
            }
        }
        .frame(height: 4)
    }

    private func entryDisclosureButton(
        label: String,
        isExpanded: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Text(label)
                    .monospacedDigit()
                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                    .font(.caption2.weight(.semibold))
            }
            .font(.caption)
            .foregroundStyle(.ayuTint)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func expandedEntryList(
        _ state: AskExpandedEntryState,
        scope: SpendingEntryScope,
        rowKey: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if !state.entries.isEmpty {
                ForEach(Array(state.entries.enumerated()), id: \.element.id) { index, entry in
                    if index > 0 {
                        Divider()
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(entry.payee)
                                .font(.subheadline)
                                .lineLimit(1)
                            Text(entrySubtitle(entry))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        Text(SpendingAnswerFormatter.formatMoney(
                            cents: entry.amountCents,
                            currency: entry.currency
                        ))
                        .font(.subheadline)
                        .monospacedDigit()
                    }
                }
            } else if state.errorMessage == nil {
                Text("No matching entries.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let errorMessage = state.errorMessage {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.ayuError)
                    Button("Retry") {
                        retryExpanded(key: rowKey, scope: scope)
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.ayuTint)
                    .buttonStyle(.plain)
                }
                .padding(.top, 2)
            } else if state.hasMore {
                Button("Show more") {
                    loadMore(key: rowKey, scope: scope)
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.ayuTint)
                .buttonStyle(.plain)
                .padding(.top, 2)
            }
        }
        .padding(.top, 6)
        .padding(.leading, 8)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(.quaternary)
                .frame(width: 2)
                .padding(.top, 6)
        }
    }

    private func toggleExpanded(key: String, scope: SpendingEntryScope) {
        if expandedRows[key] != nil {
            expandedRows.removeValue(forKey: key)
            return
        }
        loadInitialPage(key: key, scope: scope)
    }

    private func loadInitialPage(key: String, scope: SpendingEntryScope) {
        do {
            let page = try loadEntries(scope, 0)
            expandedRows[key] = AskExpandedEntryState(
                entries: page.entries,
                hasMore: page.hasMore,
                nextOffset: page.nextOffset
            )
        } catch {
            expandedRows[key] = AskExpandedEntryState(errorMessage: error.localizedDescription)
        }
    }

    private func retryExpanded(key: String, scope: SpendingEntryScope) {
        guard let current = expandedRows[key] else {
            loadInitialPage(key: key, scope: scope)
            return
        }
        if current.entries.isEmpty {
            loadInitialPage(key: key, scope: scope)
        } else {
            loadMore(key: key, scope: scope)
        }
    }

    private func loadMore(key: String, scope: SpendingEntryScope) {
        guard var current = expandedRows[key], current.hasMore else { return }
        do {
            let page = try loadEntries(scope, current.nextOffset)
            current.entries.append(contentsOf: page.entries)
            current.hasMore = page.hasMore
            current.nextOffset = page.nextOffset
            current.errorMessage = nil
            expandedRows[key] = current
        } catch {
            current.errorMessage = error.localizedDescription
            expandedRows[key] = current
        }
    }

    private func summaryValue(_ row: [String: AnalysisValue]) -> String {
        let formatted = SpendingAnswerFormatter.formatMeasureValue(measure: spec.measure, row: row)
        if spec.measure == .count {
            let currency = SpendingAnswerFormatter.textValue(row["currency"])
            return currency.isEmpty ? formatted : "\(formatted) (\(currency))"
        }
        return formatted
    }

    private func summarySecondaryStats(_ row: [String: AnalysisValue]) -> String? {
        guard spec.measure == .total else { return nil }
        return SpendingCardMetrics.formatTotalStats(
            totalCents: intValue(row["total_cents"]),
            entryCount: intValue(row["entry_count"]),
            currency: textValue(row["currency"]),
            period: spec.period
        )
    }

    private func entryCountLabel(_ count: Int64) -> String {
        let word = count == 1 ? "entry" : "entries"
        return "\(count) \(word)"
    }

    private func entrySubtitle(_ entry: SpendingEntryRow) -> String {
        var parts: [String] = []
        if !entry.category.isEmpty { parts.append(entry.category) }
        if !entry.account.isEmpty { parts.append(entry.account) }
        if let parsed = ReportingDate(iso8601: entry.reportingDate) {
            parts.append(shortDayLabel(parsed, today: today))
        } else if !entry.reportingDate.isEmpty {
            parts.append(entry.reportingDate)
        }
        return parts.joined(separator: " · ")
    }

    private func transactionSubtitle(_ row: [String: AnalysisValue]) -> String {
        var parts: [String] = []
        let category = SpendingAnswerFormatter.textValue(row["category"])
        if !category.isEmpty { parts.append(category) }
        let account = SpendingAnswerFormatter.textValue(row["account"])
        if !account.isEmpty { parts.append(account) }
        let rawDate = SpendingAnswerFormatter.textValue(row["reporting_date"])
        if let parsed = ReportingDate(iso8601: rawDate) {
            parts.append(shortDayLabel(parsed, today: today))
        } else if !rawDate.isEmpty {
            parts.append(rawDate)
        }
        return parts.joined(separator: " · ")
    }

    private func breakdownValue(_ row: [String: AnalysisValue]) -> String {
        SpendingAnswerFormatter.formatMeasureValue(measure: spec.measure, row: row)
    }

    private func intValue(_ value: AnalysisValue?) -> Int64 {
        SpendingAnswerFormatter.intValue(value)
    }

    private func textValue(_ value: AnalysisValue?) -> String {
        SpendingAnswerFormatter.textValue(value)
    }
}
#endif
