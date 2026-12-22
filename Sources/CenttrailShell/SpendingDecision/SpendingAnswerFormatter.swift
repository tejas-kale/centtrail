#if os(macOS)
import Foundation
import Ledger

public enum SpendingAnswerFormatter {
    /// Format exact integer minor units with currency symbol, never combining currencies.
    public static func formatMoney(cents: Int64, currency: String) -> String {
        let sign = cents < 0 ? "-" : ""
        let absCents: UInt64 = cents == Int64.min ? UInt64(Int64.max) + 1 : UInt64(abs(cents))
        let whole = absCents / 100
        let frac = absCents % 100
        let wholeDigits = String(whole)
        var grouped = ""
        grouped.reserveCapacity(wholeDigits.count + wholeDigits.count / 3)
        for (index, ch) in wholeDigits.reversed().enumerated() {
            if index > 0 && index % 3 == 0 {
                grouped.append(",")
            }
            grouped.append(ch)
        }
        let fracString = frac < 10 ? "0\(frac)" : "\(frac)"
        let formattedNumber = "\(String(grouped.reversed())).\(fracString)"
        switch currency {
        case "EUR":
            return "\(sign)€\(formattedNumber)"
        case "INR":
            return "\(sign)₹\(formattedNumber)"
        default:
            return "\(sign)\(currency) \(formattedNumber)"
        }
    }

    private static let fullMonthNames = [
        "",
        "January", "February", "March", "April", "May", "June",
        "July", "August", "September", "October", "November", "December",
    ]

    private static let shortMonthNames = [
        "",
        "Jan", "Feb", "Mar", "Apr", "May", "Jun",
        "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    ]

    static func lastDayOfMonth(year: Int, month: Int) -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        guard let date = calendar.date(from: DateComponents(year: year, month: month, day: 1)),
              let range = calendar.range(of: .day, in: .month, for: date) else {
            return 28
        }
        return range.count
    }

    public static func formatCompactPeriod(_ period: SpendingPeriod) -> String {
        guard let start = ReportingDate(iso8601: period.start),
              let end = ReportingDate(iso8601: period.end),
              fullMonthNames.indices.contains(start.month),
              fullMonthNames.indices.contains(end.month) else {
            return "\(period.start) to \(period.end)"
        }
        let startShort = shortMonthNames[start.month]
        let endShort = shortMonthNames[end.month]
        if start == end {
            return "\(start.day) \(startShort) \(start.year)"
        }
        if start.year == end.year && start.month == 1 && start.day == 1 && end.month == 12 && end.day == 31 {
            return "\(start.year)"
        }
        if start.year == end.year && start.month == end.month {
            if start.day == 1 && end.day == lastDayOfMonth(year: start.year, month: start.month) {
                return "\(fullMonthNames[start.month]) \(start.year)"
            }
            return "\(start.day) to \(end.day) \(startShort) \(start.year)"
        }
        if start.year == end.year {
            return "\(start.day) \(startShort) to \(end.day) \(endShort) \(start.year)"
        }
        return "\(start.day) \(startShort) \(start.year) to \(end.day) \(endShort) \(end.year)"
    }

    public static func formatScopeHeader(_ spec: SpendingQuerySpec) -> String {
        var parts: [String] = []
        let filterParts = spec.filters.category + spec.filters.payee + spec.filters.account

        if spec.measure == .budgetLeft {
            if filterParts.isEmpty {
                parts.append("Budgets")
            } else {
                parts.append("\(filterParts.joined(separator: ", ")) budget")
            }
        } else if let groupBy = spec.groupBy {
            if filterParts.isEmpty {
                if spec.measure == .average {
                    parts.append("Average by \(groupBy.rawValue)")
                } else {
                    parts.append("By \(groupBy.rawValue)")
                }
            } else {
                parts.append(contentsOf: filterParts)
                if spec.measure == .average {
                    parts.append("average by \(groupBy.rawValue)")
                } else {
                    parts.append("by \(groupBy.rawValue)")
                }
            }
        } else if !filterParts.isEmpty {
            if spec.measure == .average {
                parts.append("\(filterParts.joined(separator: ", ")) average")
            } else {
                parts.append(contentsOf: filterParts)
            }
        } else {
            switch spec.measure {
            case .total: parts.append("Spending")
            case .average: parts.append("Average spending")
            case .count: parts.append("Spending entries")
            case .list: parts.append("Entries")
            case .budgetLeft: parts.append("Budgets")
            }
        }

        if let period = spec.period {
            parts.append(formatCompactPeriod(period))
        } else {
            parts.append("all time")
        }
        return parts.joined(separator: ", ")
    }

    public static func formatPeriod(_ period: SpendingPeriod) -> String {
        guard let start = ReportingDate(iso8601: period.start),
              let end = ReportingDate(iso8601: period.end),
              fullMonthNames.indices.contains(start.month),
              fullMonthNames.indices.contains(end.month) else {
            return "from \(period.start) to \(period.end)"
        }
        let startMonth = fullMonthNames[start.month]
        let endMonth = fullMonthNames[end.month]
        if start == end {
            return "on \(start.day) \(startMonth) \(start.year)"
        }
        if start.year == end.year && start.month == 1 && start.day == 1 && end.month == 12 && end.day == 31 {
            return "in \(start.year)"
        }
        if start.year == end.year && start.month == end.month {
            if start.day == 1 && end.day == lastDayOfMonth(year: start.year, month: start.month) {
                return "in \(startMonth) \(start.year)"
            }
            return "from \(start.day) to \(end.day) \(startMonth) \(start.year)"
        }
        if start.year == end.year {
            return "from \(start.day) \(startMonth) to \(end.day) \(endMonth) \(start.year)"
        }
        return "from \(start.day) \(startMonth) \(start.year) to \(end.day) \(endMonth) \(end.year)"
    }

    private static func describeScope(_ spec: SpendingQuerySpec) -> String {
        var parts: [String] = []
        if !spec.filters.category.isEmpty {
            parts.append("on \(spec.filters.category.joined(separator: ", "))")
        }
        if !spec.filters.payee.isEmpty {
            parts.append("at \(spec.filters.payee.joined(separator: ", "))")
        }
        if !spec.filters.account.isEmpty {
            parts.append("from \(spec.filters.account.joined(separator: ", "))")
        }
        if let period = spec.period {
            parts.append(formatPeriod(period))
        } else {
            parts.append("across all time")
        }
        return parts.joined(separator: " ")
    }

    static func intValue(_ value: AnalysisValue?) -> Int64 {
        switch value {
        case .integer(let i): return i
        case .real(let d): return Int64(d.rounded())
        default: return 0
        }
    }

    static func textValue(_ value: AnalysisValue?) -> String {
        switch value {
        case .text(let s): return s
        case .integer(let i): return String(i)
        case .real(let d): return String(d)
        default: return ""
        }
    }

    static func formatMeasureValue(measure: SpendingMeasure, row: [String: AnalysisValue]) -> String {
        let currency = textValue(row["currency"])
        switch measure {
        case .total:
            return formatMoney(cents: intValue(row["total_cents"]), currency: currency)
        case .average:
            return formatMoney(cents: intValue(row["avg_cents"]), currency: currency)
        default:
            let count = intValue(row["entry_count"])
            let word = count == 1 ? "entry" : "entries"
            return "\(count) \(word)"
        }
    }

    public static func formatAnswer(spec: SpendingQuerySpec, result: SpendingQueryResult) -> String {
        let scope = describeScope(spec)

        if spec.measure == .budgetLeft {
            if result.rows.isEmpty {
                return "No active budget matched your request (\(scope))."
            }
            let parts = result.rows.map { row -> String in
                let currency = textValue(row["currency"])
                let rem = formatMoney(cents: intValue(row["remaining_cents"]), currency: currency)
                let spent = formatMoney(cents: intValue(row["spent_cents"]), currency: currency)
                let budget = formatMoney(cents: intValue(row["budget_cents"]), currency: currency)
                let category = textValue(row["category"])
                return "\(category) has \(rem) left this month (\(spent) spent of \(budget))"
            }
            return parts.joined(separator: "; ") + "."
        }

        if spec.measure == .total && spec.groupBy == nil && spec.currency == .both {
            var byCurrency: [String: Int64] = [:]
            for row in result.rows {
                byCurrency[textValue(row["currency"])] = intValue(row["total_cents"])
            }
            let totals = SpendingLedgerQuery.supportedCurrencies.map { code in
                (currency: code, cents: byCurrency[code] ?? 0)
            }
            let nonZero = totals.filter { $0.cents != 0 }
            let displayed = nonZero.isEmpty ? totals : nonZero
            let amounts = displayed.map { formatMoney(cents: $0.cents, currency: $0.currency) }
            return "You spent \(amounts.joined(separator: " and ")) \(scope)."
        }

        if result.rows.isEmpty {
            return "No matching spending entries were found \(scope)."
        }

        if spec.measure == .list {
            let displayLimit = spec.limit ?? 5
            let displayedRows = result.rows.prefix(displayLimit)
            let items = displayedRows.map { row -> String in
                let payee = textValue(row["payee"])
                let money = formatMoney(cents: intValue(row["amount_cents"]), currency: textValue(row["currency"]))
                let date = textValue(row["reporting_date"])
                return "\(payee) \(money) (\(date))"
            }
            if displayedRows.count < result.rows.count {
                return "Found \(result.rows.count) entries \(scope) (showing first \(displayedRows.count)): \(items.joined(separator: ", "))."
            }
            return "Found \(result.rows.count) entries \(scope): \(items.joined(separator: ", "))."
        }

        if let groupBy = spec.groupBy {
            let displayLimit = spec.limit ?? 5
            let displayedRows = result.rows.prefix(displayLimit)
            let items = displayedRows.map { row -> String in
                let key = textValue(row["group_key"])
                let currency = textValue(row["currency"])
                let val: String
                switch spec.measure {
                case .total:
                    val = formatMoney(cents: intValue(row["total_cents"]), currency: currency)
                case .average:
                    val = formatMoney(cents: intValue(row["avg_cents"]), currency: currency)
                default:
                    val = "\(intValue(row["entry_count"])) entries (\(currency))"
                }
                return "\(key) \(val)"
            }
            let label = spec.measure.rawValue.replacingOccurrences(of: "_", with: " ")
            if displayedRows.count < result.rows.count {
                return "Spending \(label) by \(groupBy.rawValue) \(scope) (showing top \(displayedRows.count) of \(result.rows.count)): \(items.joined(separator: ", "))."
            }
            return "Spending \(label) by \(groupBy.rawValue) \(scope): \(items.joined(separator: ", "))."
        }

        if spec.measure == .total {
            let amounts = result.rows.map { row in
                formatMoney(cents: intValue(row["total_cents"]), currency: textValue(row["currency"]))
            }
            return "You spent \(amounts.joined(separator: " and ")) \(scope)."
        }

        if spec.measure == .average {
            let amounts = result.rows.map { row in
                formatMoney(cents: intValue(row["avg_cents"]), currency: textValue(row["currency"]))
            }
            return "Your average spending \(scope) was \(amounts.joined(separator: " and "))."
        }

        if spec.measure == .count {
            let counts = result.rows.map { row in
                "\(intValue(row["entry_count"])) in \(textValue(row["currency"]))"
            }
            let totalEntries = result.rows.reduce(Int64(0)) { $0 + intValue($1["entry_count"]) }
            if counts.count == 1 {
                let word = totalEntries == 1 ? "entry" : "entries"
                return "You had \(totalEntries) spending \(word) \(scope)."
            }
            return "You had \(totalEntries) spending entries (\(counts.joined(separator: ", "))) \(scope)."
        }

        return "Found \(result.rows.count) rows \(scope)."
    }
}
#endif
