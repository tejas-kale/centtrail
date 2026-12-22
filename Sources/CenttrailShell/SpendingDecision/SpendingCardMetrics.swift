#if os(macOS)
import Foundation
import Ledger

public struct SpendingTotalStats: Equatable, Sendable {
    public let averagePerEntryCents: Int64
    public let monthlyAverageCents: Int64?
    public let monthCount: Int?

    public init(
        averagePerEntryCents: Int64,
        monthlyAverageCents: Int64? = nil,
        monthCount: Int? = nil
    ) {
        self.averagePerEntryCents = averagePerEntryCents
        self.monthlyAverageCents = monthlyAverageCents
        self.monthCount = monthCount
    }
}

public enum SpendingCardMetrics {
    /// Computes proportional shares in 0...1 per currency so EUR and INR are never combined.
    /// Returns nil entries for non-additive measures (such as `.average`) or when a currency total is <= 0.
    public static func breakdownShares(
        measure: SpendingMeasure,
        rows: [[String: AnalysisValue]]
    ) -> [Double?] {
        let valueKey: String
        switch measure {
        case .total:
            valueKey = "total_cents"
        case .count:
            valueKey = "entry_count"
        case .average, .list, .budgetLeft:
            return Array(repeating: nil, count: rows.count)
        }

        var totalsByCurrency: [String: Int64] = [:]
        for row in rows {
            let currency = SpendingAnswerFormatter.textValue(row["currency"])
            let value = max(SpendingAnswerFormatter.intValue(row[valueKey]), 0)
            totalsByCurrency[currency, default: 0] += value
        }

        return rows.map { row in
            let currency = SpendingAnswerFormatter.textValue(row["currency"])
            let preLimitDenominator = SpendingAnswerFormatter.intValue(row["share_denominator"])
            let denominator = preLimitDenominator > 0 ? preLimitDenominator : (totalsByCurrency[currency] ?? 0)
            guard denominator > 0 else {
                return nil
            }
            let value = max(SpendingAnswerFormatter.intValue(row[valueKey]), 0)
            return Double(value) / Double(denominator)
        }
    }

    public static func formatSharePercent(_ share: Double) -> String {
        guard share.isFinite, share > 0 else { return "0%" }
        let percent = share * 100
        let rounded = Int(percent.rounded())
        if rounded == 0 {
            return "<1%"
        }
        return "\(min(rounded, 100))%"
    }

    /// Formats secondary stats for multi-entry totals (average per entry, plus monthly average when applicable).
    public static func formatTotalStats(
        totalCents: Int64,
        entryCount: Int64,
        currency: String,
        period: SpendingPeriod?
    ) -> String? {
        guard let stats = totalStats(
            totalCents: totalCents,
            entryCount: entryCount,
            period: period
        ) else {
            return nil
        }
        var parts = ["\(SpendingAnswerFormatter.formatMoney(cents: stats.averagePerEntryCents, currency: currency))/entry"]
        if let monthly = stats.monthlyAverageCents {
            parts.append("\(SpendingAnswerFormatter.formatMoney(cents: monthly, currency: currency))/month")
        }
        return parts.joined(separator: " · ")
    }

    /// Secondary stats for multi-entry totals: average per entry, plus monthly average
    /// when the period spans at least two calendar months and more than 31 days.
    public static func totalStats(
        totalCents: Int64,
        entryCount: Int64,
        period: SpendingPeriod?
    ) -> SpendingTotalStats? {
        guard entryCount > 1 else { return nil }
        let avgPerEntry = Int64((Double(totalCents) / Double(entryCount)).rounded())

        guard let period,
              let monthCount = multiMonthSpan(for: period) else {
            return SpendingTotalStats(averagePerEntryCents: avgPerEntry)
        }
        let monthlyAvg = Int64((Double(totalCents) / Double(monthCount)).rounded())
        return SpendingTotalStats(
            averagePerEntryCents: avgPerEntry,
            monthlyAverageCents: monthlyAvg,
            monthCount: monthCount
        )
    }

    private static func multiMonthSpan(for period: SpendingPeriod) -> Int? {
        guard let start = ReportingDate(iso8601: period.start),
              let end = ReportingDate(iso8601: period.end),
              start.iso8601 <= end.iso8601 else {
            return nil
        }
        let months = (end.year - start.year) * 12 + (end.month - start.month) + 1
        guard months >= 2 else { return nil }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        guard let startDate = calendar.date(from: DateComponents(year: start.year, month: start.month, day: start.day)),
              let endDate = calendar.date(from: DateComponents(year: end.year, month: end.month, day: end.day)),
              let dayDiff = calendar.dateComponents([.day], from: startDate, to: endDate).day else {
            return nil
        }
        let inclusiveDays = dayDiff + 1
        guard inclusiveDays > 31 else { return nil }
        return months
    }
}
#endif
