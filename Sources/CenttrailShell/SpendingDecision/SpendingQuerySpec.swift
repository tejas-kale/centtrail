#if os(macOS)
import Foundation
import Ledger

public enum SpendingMeasure: String, CaseIterable, Codable, Equatable, Sendable {
    case total
    case count
    case average
    case list
    case budgetLeft = "budget_left"
}

public enum SpendingCurrencyFilter: String, CaseIterable, Codable, Equatable, Sendable {
    case eur = "EUR"
    case inr = "INR"
    case both
}

public enum SpendingGroupBy: String, CaseIterable, Codable, Equatable, Sendable {
    case category
    case payee
    case account
    case month
}

public enum SpendingPeriodType: String, CaseIterable, Codable, Equatable, Sendable {
    case thisMonth = "this_month"
    case lastMonth = "last_month"
    case thisYear = "this_year"
    case lastNDays = "last_n_days"
    case namedMonth = "named_month"
    case allTime = "all_time"
}

public struct SpendingPeriod: Codable, Equatable, Hashable, Sendable {
    public let start: String
    public let end: String

    public init(start: String, end: String) {
        self.start = start
        self.end = end
    }
}

public struct SpendingQueryFilters: Codable, Equatable, Hashable, Sendable {
    public let category: [String]
    public let payee: [String]
    public let account: [String]

    public init(category: [String] = [], payee: [String] = [], account: [String] = []) {
        self.category = category
        self.payee = payee
        self.account = account
    }
}

public enum SpendingSortField: String, CaseIterable, Codable, Equatable, Sendable {
    case amount
    case count
    case date
}

public enum SpendingSortDirection: String, CaseIterable, Codable, Equatable, Sendable {
    case asc
    case desc
}

public struct SpendingSort: Codable, Equatable, Sendable {
    public let by: SpendingSortField
    public let direction: SpendingSortDirection

    public init(by: SpendingSortField, direction: SpendingSortDirection) {
        self.by = by
        self.direction = direction
    }
}

public enum SpendingSpecError: Error, LocalizedError, Equatable, Sendable {
    case invalidLimit(Int)
    case invalidBudgetScope(String)
    case unsupportedMeasure(String)

    public var errorDescription: String? {
        switch self {
        case .invalidLimit(let limit):
            return "limit must be between 1 and 500, got \(limit)."
        case .invalidBudgetScope(let message):
            return message
        case .unsupportedMeasure(let measure):
            return "Unsupported measure: \(measure)."
        }
    }
}

public struct SpendingQuerySpec: Equatable, Sendable {
    public let measure: SpendingMeasure
    public let currency: SpendingCurrencyFilter
    public let groupBy: SpendingGroupBy?
    public let period: SpendingPeriod?
    public let filters: SpendingQueryFilters
    public let sort: SpendingSort?
    public let limit: Int?

    public init(
        measure: SpendingMeasure,
        currency: SpendingCurrencyFilter,
        groupBy: SpendingGroupBy? = nil,
        period: SpendingPeriod? = nil,
        filters: SpendingQueryFilters = SpendingQueryFilters(),
        sort: SpendingSort? = nil,
        limit: Int? = nil
    ) throws {
        if let limit, !(1...500).contains(limit) {
            throw SpendingSpecError.invalidLimit(limit)
        }
        self.measure = measure
        self.currency = currency
        self.groupBy = groupBy
        self.period = period
        self.filters = filters
        self.sort = sort
        self.limit = limit
    }

    /// Deterministic sorted-keys JSON matching the Python prototype's `json.dumps(spec.to_dict(), sort_keys=True)`.
    public func canonicalJSONString() throws -> String {
        let dict: [String: Any] = [
            "measure": measure.rawValue,
            "currency": currency.rawValue,
            "group_by": groupBy?.rawValue ?? NSNull(),
            "period": period.map { ["start": $0.start, "end": $0.end] } ?? NSNull(),
            "filters": [
                "category": filters.category,
                "payee": filters.payee,
                "account": filters.account,
            ],
            "sort": sort.map { ["by": $0.by.rawValue, "direction": $0.direction.rawValue] } ?? NSNull(),
            "limit": limit ?? NSNull(),
        ]
        let data = try JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }
}

public struct PayeeShortlistInfo: Equatable, Sendable {
    public let name: String
    public let aliases: [String]

    public init(name: String, aliases: [String] = []) {
        self.name = name
        self.aliases = aliases
    }
}

public struct SpendingLedgerMetadata: Equatable, Sendable {
    public let categories: [String]
    public let payees: [PayeeShortlistInfo]
    public let accounts: [String]

    public init(categories: [String], payees: [PayeeShortlistInfo], accounts: [String]) {
        self.categories = categories
        self.payees = payees
        self.accounts = accounts
    }
}

public struct SpendingQueryResult: Equatable, Sendable {
    public let columns: [String]
    public let rows: [[String: AnalysisValue]]
    public let truncated: Bool
    public let sql: String
    public let arguments: [AnalysisValue]

    public init(
        columns: [String],
        rows: [[String: AnalysisValue]],
        truncated: Bool,
        sql: String,
        arguments: [AnalysisValue]
    ) {
        self.columns = columns
        self.rows = rows
        self.truncated = truncated
        self.sql = sql
        self.arguments = arguments
    }
}
#endif
