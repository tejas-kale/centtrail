#if os(macOS)
import Foundation
import Ledger

public enum SpendingDateResolver {
    private static let monthNames: [String: Int] = [
        "january": 1, "jan": 1,
        "february": 2, "feb": 2,
        "march": 3, "mar": 3,
        "april": 4, "apr": 4,
        "may": 5,
        "june": 6, "jun": 6,
        "july": 7, "jul": 7,
        "august": 8, "aug": 8,
        "september": 9, "sep": 9, "sept": 9,
        "october": 10, "oct": 10,
        "november": 11, "nov": 11,
        "december": 12, "dec": 12,
    ]

    private static let numberWords: [String: Int] = [
        "one": 1, "a": 1, "two": 2, "three": 3, "four": 4, "five": 5,
        "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10,
        "eleven": 11, "twelve": 12, "fourteen": 14, "fifteen": 15,
        "twenty": 20, "thirty": 30, "sixty": 60, "ninety": 90,
    ]

    private static let numberTokenPattern: String = {
        let sortedWords = numberWords.keys.sorted { $0.count > $1.count }
        return "(\\d+|" + sortedWords.joined(separator: "|") + ")"
    }()

    private static let lastNDaysRegex = try! NSRegularExpression(
        pattern: "\\b(?:last|past)\\s+\(numberTokenPattern)\\s+(day|days|week|weeks)\\b",
        options: [.caseInsensitive]
    )

    private static let bareDurationRegex = try! NSRegularExpression(
        pattern: "\\b\(numberTokenPattern)\\s+(day|days|week|weeks)\\b",
        options: [.caseInsensitive]
    )

    private static let lastWeekRegex = try! NSRegularExpression(
        pattern: "\\b(?:last|past)\\s+week\\b",
        options: [.caseInsensitive]
    )

    private static let bareWeekRegex = try! NSRegularExpression(
        pattern: "^\\s*(?:a\\s+)?week\\s*$",
        options: [.caseInsensitive]
    )

    private static let namedMonthRegex: NSRegularExpression = {
        let sortedMonths = monthNames.keys.sorted { $0.count > $1.count }.joined(separator: "|")
        return try! NSRegularExpression(
            pattern: "\\b(\(sortedMonths))\\b(?:\\s+(20\\d{2}))?",
            options: [.caseInsensitive]
        )
    }()

    private static let limitRegex = try! NSRegularExpression(
        pattern: "\\b(?:top|last|first|latest|recent)\\s+\(numberTokenPattern)(?!\\s+(?:day|days|week|weeks|month|months|year|years)\\b)\\b",
        options: [.caseInsensitive]
    )

    private static func parseNumberToken(_ token: String) -> Int? {
        let lowered = token.lowercased()
        if let intValue = Int(lowered), lowered.allSatisfy(\.isNumber) {
            return intValue > 0 ? intValue : nil
        }
        return numberWords[lowered]
    }

    private static func lastDayOfMonth(year: Int, month: Int) -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        guard let date = calendar.date(from: DateComponents(year: year, month: month, day: 1)),
              let range = calendar.range(of: .day, in: .month, for: date) else {
            return 28
        }
        return range.count
    }

    private static func isoDate(year: Int, month: Int, day: Int) -> String {
        String(format: "%04d-%02d-%02d", year, month, day)
    }

    public static func resolvePeriod(
        periodType: SpendingPeriodType,
        question: String,
        today: ReportingDate,
        allowBareDuration: Bool = false
    ) -> SpendingPeriod? {
        switch periodType {
        case .thisMonth:
            return SpendingPeriod(
                start: isoDate(year: today.year, month: today.month, day: 1),
                end: today.iso8601
            )

        case .lastMonth:
            let (year, month) = today.month == 1 ? (today.year - 1, 12) : (today.year, today.month - 1)
            let lastDay = lastDayOfMonth(year: year, month: month)
            return SpendingPeriod(
                start: isoDate(year: year, month: month, day: 1),
                end: isoDate(year: year, month: month, day: lastDay)
            )

        case .thisYear:
            return SpendingPeriod(
                start: isoDate(year: today.year, month: 1, day: 1),
                end: today.iso8601
            )

        case .lastNDays:
            let nsQuestion = question as NSString
            let fullRange = NSRange(location: 0, length: nsQuestion.length)
            let days: Int
            if let match = lastNDaysRegex.firstMatch(in: question, range: fullRange) {
                let countToken = nsQuestion.substring(with: match.range(at: 1))
                guard let count = parseNumberToken(countToken) else { return nil }
                let unit = nsQuestion.substring(with: match.range(at: 2)).lowercased()
                days = unit.hasPrefix("week") ? count * 7 : count
            } else if lastWeekRegex.firstMatch(in: question, range: fullRange) != nil {
                days = 7
            } else if allowBareDuration,
                      let match = bareDurationRegex.firstMatch(in: question, range: fullRange) {
                let countToken = nsQuestion.substring(with: match.range(at: 1))
                guard let count = parseNumberToken(countToken) else { return nil }
                let unit = nsQuestion.substring(with: match.range(at: 2)).lowercased()
                days = unit.hasPrefix("week") ? count * 7 : count
            } else if allowBareDuration,
                      bareWeekRegex.firstMatch(in: question, range: fullRange) != nil {
                days = 7
            } else {
                return nil
            }
            guard let start = today.addingDays(-max(days - 1, 0)) else { return nil }
            return SpendingPeriod(start: start.iso8601, end: today.iso8601)

        case .namedMonth:
            let nsQuestion = question as NSString
            let fullRange = NSRange(location: 0, length: nsQuestion.length)
            guard let match = namedMonthRegex.firstMatch(in: question, range: fullRange) else {
                return nil
            }
            let monthToken = nsQuestion.substring(with: match.range(at: 1)).lowercased()
            guard let month = monthNames[monthToken] else { return nil }
            let yearRange = match.range(at: 2)
            let year: Int
            if yearRange.location != NSNotFound,
               let explicitYear = Int(nsQuestion.substring(with: yearRange)) {
                year = explicitYear
            } else {
                year = month > today.month ? today.year - 1 : today.year
            }
            let lastDay = lastDayOfMonth(year: year, month: month)
            return SpendingPeriod(
                start: isoDate(year: year, month: month, day: 1),
                end: isoDate(year: year, month: month, day: lastDay)
            )

        case .allTime:
            return nil
        }
    }

    public static func extractLimitAndSort(
        question: String,
        measure: SpendingMeasure,
        groupBy: SpendingGroupBy? = nil
    ) -> (sort: SpendingSort?, limit: Int?) {
        let lowered = question.lowercased()
        var limit: Int?
        let nsQuestion = question as NSString
        let fullRange = NSRange(location: 0, length: nsQuestion.length)
        if let match = limitRegex.firstMatch(in: question, range: fullRange) {
            let token = nsQuestion.substring(with: match.range(at: 1))
            if let parsed = parseNumberToken(token) {
                limit = min(parsed, 100)
            }
        }

        var sort: SpendingSort?
        if ["largest", "biggest", "highest", "most expensive", "top "].contains(where: { lowered.contains($0) }) {
            let by: SpendingSortField = measure == .count ? .count : .amount
            sort = SpendingSort(by: by, direction: .desc)
        } else if ["smallest", "lowest", "cheapest", "least"].contains(where: { lowered.contains($0) }) {
            let by: SpendingSortField = measure == .count ? .count : .amount
            sort = SpendingSort(by: by, direction: .asc)
        } else if measure == .list && ["latest", "recent", "last "].contains(where: { lowered.contains($0) }) {
            sort = SpendingSort(by: .date, direction: .desc)
        } else if groupBy != nil && limit != nil {
            let by: SpendingSortField = measure == .count ? .count : .amount
            sort = SpendingSort(by: by, direction: .desc)
        }

        return (sort, limit)
    }
}
#endif
