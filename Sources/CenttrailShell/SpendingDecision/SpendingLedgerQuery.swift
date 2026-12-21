#if os(macOS)
import Foundation
import Ledger

public enum SpendingLedgerQuery {
    public static let supportedCurrencies = ["EUR", "INR"]
    private static let maxRowLimit = 500

    public static func validateBudgetSpec(
        _ spec: SpendingQuerySpec,
        currentMonth: String
    ) throws {
        if spec.groupBy != nil {
            throw SpendingSpecError.invalidBudgetScope(
                "budget_left does not support group_by; monthly budgets are per category."
            )
        }
        if !spec.filters.payee.isEmpty || !spec.filters.account.isEmpty {
            throw SpendingSpecError.invalidBudgetScope(
                "budget_left does not support payee or account filters."
            )
        }
        if let period = spec.period {
            let startMonth = String(period.start.prefix(7))
            let endMonth = String(period.end.prefix(7))
            if startMonth != currentMonth || endMonth != currentMonth {
                throw SpendingSpecError.invalidBudgetScope(
                    "budget_left only supports the current calendar month (\(currentMonth)), got \(period.start) to \(period.end)."
                )
            }
        }
    }

    private static func inClause(column: String, values: [String], arguments: inout [AnalysisValue]) -> String {
        let placeholders = Array(repeating: "?", count: values.count).joined(separator: ", ")
        for value in values {
            arguments.append(.text(value))
        }
        return "\(column) IN (\(placeholders))"
    }

    public static func buildSQL(
        spec: SpendingQuerySpec,
        currentMonth: String
    ) throws -> (sql: String, arguments: [AnalysisValue]) {
        var arguments: [AnalysisValue] = []
        var whereClauses: [String] = []

        if spec.measure == .budgetLeft {
            try validateBudgetSpec(spec, currentMonth: currentMonth)
            let dateJoinClause: String
            if let period = spec.period {
                dateJoinClause = "spending.reporting_date >= ? AND spending.reporting_date <= ?"
                arguments.append(.text(period.start))
                arguments.append(.text(period.end))
            } else {
                dateJoinClause = "substr(spending.reporting_date, 1, 7) = ?"
                arguments.append(.text(currentMonth))
            }

            whereClauses.append("category.is_removed = 0 AND category.counts_as_spending = 1")
            if spec.currency != .both {
                whereClauses.append("budget.currency = ?")
                arguments.append(.text(spec.currency.rawValue))
            }
            if !spec.filters.category.isEmpty {
                whereClauses.append(inClause(column: "category.name", values: spec.filters.category, arguments: &arguments))
            }
            let whereSQL = " WHERE \(whereClauses.joined(separator: " AND "))"
            var sql = """
                SELECT category.name AS category, \
                budget.currency AS currency, \
                budget.amount_cents AS budget_cents, \
                COALESCE(SUM(spending.amount_cents), 0) AS spent_cents, \
                (budget.amount_cents - COALESCE(SUM(spending.amount_cents), 0)) AS remaining_cents \
                FROM budget \
                JOIN effective_category AS category ON category.id = budget.category_id \
                LEFT JOIN spending ON spending.category_id = budget.category_id \
                AND spending.currency = budget.currency \
                AND \(dateJoinClause)\(whereSQL) \
                GROUP BY budget.id \
                ORDER BY budget.currency ASC, category.name ASC
                """
            if let limit = spec.limit {
                sql += " LIMIT ?"
                arguments.append(.integer(Int64(limit)))
            }
            return (sql, arguments)
        }

        if spec.currency != .both {
            whereClauses.append("currency = ?")
            arguments.append(.text(spec.currency.rawValue))
        }
        if let period = spec.period {
            whereClauses.append("reporting_date >= ? AND reporting_date <= ?")
            arguments.append(.text(period.start))
            arguments.append(.text(period.end))
        }
        if !spec.filters.category.isEmpty {
            whereClauses.append(inClause(column: "category", values: spec.filters.category, arguments: &arguments))
        }
        if !spec.filters.payee.isEmpty {
            whereClauses.append(inClause(column: "payee", values: spec.filters.payee, arguments: &arguments))
        }
        if !spec.filters.account.isEmpty {
            whereClauses.append(inClause(column: "account", values: spec.filters.account, arguments: &arguments))
        }

        let whereSQL = whereClauses.isEmpty ? "" : " WHERE \(whereClauses.joined(separator: " AND "))"
        let direction = (spec.sort?.direction == .asc) ? "ASC" : "DESC"

        if spec.measure == .list {
            let sortBy = spec.sort?.by ?? .date
            let orderSQL = sortBy == .amount
                ? "amount_cents \(direction), reporting_date DESC"
                : "reporting_date \(direction), amount_cents DESC"
            let rowLimit = spec.limit ?? 5
            let sql = "SELECT reporting_date, COALESCE(payee, 'Unknown') AS payee, category, account, currency, amount_cents FROM spending\(whereSQL) ORDER BY \(orderSQL) LIMIT ?"
            arguments.append(.integer(Int64(rowLimit)))
            return (sql, arguments)
        }

        let metricSQL: String
        let orderCol: String
        switch spec.measure {
        case .total:
            metricSQL = "COALESCE(SUM(amount_cents), 0) AS total_cents, COUNT(*) AS entry_count"
            orderCol = "total_cents"
        case .count:
            metricSQL = "COUNT(*) AS entry_count"
            orderCol = "entry_count"
        case .average:
            metricSQL = "CAST(ROUND(AVG(amount_cents)) AS INTEGER) AS avg_cents, COUNT(*) AS entry_count"
            orderCol = "avg_cents"
        case .list, .budgetLeft:
            throw SpendingSpecError.unsupportedMeasure(spec.measure.rawValue)
        }

        // Always include currency in GROUP BY so EUR and INR are never summed together.
        guard let groupBy = spec.groupBy else {
            let sql = "SELECT currency, \(metricSQL) FROM spending\(whereSQL) GROUP BY currency ORDER BY currency ASC"
            return (sql, arguments)
        }

        let groupExpr: String
        switch groupBy {
        case .category: groupExpr = "category"
        case .payee: groupExpr = "COALESCE(payee, 'Unknown')"
        case .account: groupExpr = "account"
        case .month: groupExpr = "substr(reporting_date, 1, 7)"
        }

        let orderSQL: String
        if groupBy == .month && spec.sort == nil {
            orderSQL = "group_key ASC, currency ASC"
        } else {
            orderSQL = "\(orderCol) \(direction), group_key ASC, currency ASC"
        }

        var sql = "SELECT \(groupExpr) AS group_key, currency, \(metricSQL) FROM spending\(whereSQL) GROUP BY group_key, currency ORDER BY \(orderSQL)"
        if let limit = spec.limit {
            sql += " LIMIT ?"
            arguments.append(.integer(Int64(limit)))
        }
        return (sql, arguments)
    }

    public static func execute(
        spec: SpendingQuerySpec,
        on ledger: Ledger,
        currentMonth: String
    ) throws -> SpendingQueryResult {
        let (sql, arguments) = try buildSQL(spec: spec, currentMonth: currentMonth)
        let raw = try ledger.query(sql: sql, arguments: arguments)
        let rows = raw.rows.map { values in
            Dictionary(uniqueKeysWithValues: zip(raw.columns, values))
        }
        let result = SpendingQueryResult(
            columns: raw.columns,
            rows: rows,
            truncated: raw.truncated,
            sql: sql,
            arguments: arguments
        )
        return normalizeBothCurrencyTotals(spec: spec, result: result)
    }

    static func normalizeBothCurrencyTotals(
        spec: SpendingQuerySpec,
        result: SpendingQueryResult
    ) -> SpendingQueryResult {
        guard spec.measure == .total, spec.currency == .both, spec.groupBy == nil else {
            return result
        }
        var byCurrency: [String: [String: AnalysisValue]] = [:]
        for row in result.rows {
            if case .text(let code) = row["currency"] {
                byCurrency[code] = row
            }
        }
        let orderedRows: [[String: AnalysisValue]] = supportedCurrencies.map { code in
            byCurrency[code] ?? [
                "currency": .text(code),
                "total_cents": .integer(0),
                "entry_count": .integer(0),
            ]
        }
        return SpendingQueryResult(
            columns: result.columns.isEmpty ? ["currency", "total_cents", "entry_count"] : result.columns,
            rows: orderedRows,
            truncated: result.truncated,
            sql: result.sql,
            arguments: result.arguments
        )
    }

    private static func queryAllPages(
        ledger: Ledger,
        baseSQL: String,
        arguments: [AnalysisValue] = []
    ) throws -> [[String: AnalysisValue]] {
        var allRows: [[String: AnalysisValue]] = []
        var offset = 0
        while true {
            let pageArgs = arguments + [.integer(Int64(maxRowLimit)), .integer(Int64(offset))]
            let page = try ledger.query(
                sql: "\(baseSQL) LIMIT ? OFFSET ?",
                arguments: pageArgs,
                limit: maxRowLimit
            )
            let mapped = page.rows.map { Dictionary(uniqueKeysWithValues: zip(page.columns, $0)) }
            allRows.append(contentsOf: mapped)
            if mapped.count < maxRowLimit {
                break
            }
            offset += maxRowLimit
        }
        return allRows
    }

    public static func loadMetadata(from ledger: Ledger) throws -> SpendingLedgerMetadata {
        let categoryRows = try queryAllPages(
            ledger: ledger,
            baseSQL: "SELECT name FROM effective_category WHERE is_removed = 0 AND counts_as_spending = 1 ORDER BY name ASC, id ASC"
        )
        let categories = categoryRows.compactMap { row -> String? in
            if case .text(let name) = row["name"], !name.isEmpty { return name }
            return nil
        }

        let accountRows = try queryAllPages(
            ledger: ledger,
            baseSQL: "SELECT name FROM effective_account WHERE is_removed = 0 ORDER BY name ASC, id ASC"
        )
        let accounts = accountRows.compactMap { row -> String? in
            if case .text(let name) = row["name"], !name.isEmpty { return name }
            return nil
        }

        let payeeRows = try queryAllPages(
            ledger: ledger,
            baseSQL: "SELECT id, name FROM counterparty ORDER BY name ASC, id ASC"
        )
        let aliasRows = try queryAllPages(
            ledger: ledger,
            baseSQL: "SELECT counterparty_id, name FROM counterparty_alias ORDER BY counterparty_id ASC, name ASC, id ASC"
        )
        var aliasesByID: [String: [String]] = [:]
        for row in aliasRows {
            if case .text(let counterpartyID) = row["counterparty_id"],
               case .text(let alias) = row["name"],
               !alias.isEmpty {
                var bucket = aliasesByID[counterpartyID] ?? []
                if !bucket.contains(alias) {
                    bucket.append(alias)
                    aliasesByID[counterpartyID] = bucket
                }
            }
        }

        let payees: [PayeeShortlistInfo] = payeeRows.compactMap { row in
            guard case .text(let id) = row["id"],
                  case .text(let name) = row["name"],
                  !name.isEmpty else {
                return nil
            }
            return PayeeShortlistInfo(name: name, aliases: aliasesByID[id] ?? [])
        }
        return SpendingLedgerMetadata(categories: categories, payees: payees, accounts: accounts)
    }
}
#endif
