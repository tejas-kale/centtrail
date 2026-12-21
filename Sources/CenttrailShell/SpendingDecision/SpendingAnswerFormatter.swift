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
            parts.append("from \(period.start) to \(period.end)")
        } else {
            parts.append("across all time")
        }
        return parts.joined(separator: " ")
    }

    private static func intValue(_ value: AnalysisValue?) -> Int64 {
        switch value {
        case .integer(let i): return i
        case .real(let d): return Int64(d.rounded())
        default: return 0
        }
    }

    private static func textValue(_ value: AnalysisValue?) -> String {
        switch value {
        case .text(let s): return s
        case .integer(let i): return String(i)
        case .real(let d): return String(d)
        default: return ""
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
            let amounts = SpendingLedgerQuery.supportedCurrencies.map { code in
                formatMoney(cents: byCurrency[code] ?? 0, currency: code)
            }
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
