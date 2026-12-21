#if os(macOS)
import Foundation

public enum SpendingShortlist {
    private static let stopwords: Set<String> = [
        "how", "much", "did", "i", "spend", "spent", "spending",
        "on", "at", "in", "for", "from", "to", "the", "a", "an",
        "my", "this", "last", "month", "year", "days", "day",
        "week", "weeks", "what", "was", "were", "is", "are",
        "total", "average", "count", "many", "times", "entries",
        "expenses", "list", "show", "budget", "left", "remaining",
        "by", "per", "category", "payee", "account", "euros",
        "euro", "eur", "rupees", "rupee", "inr", "all", "time",
        "pay", "paid", "with", "and", "or", "of", "top",
    ]

    private static func tokenize(_ text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        for scalar in text.lowercased().unicodeScalars {
            let isAsciiAlnum = (scalar.value >= 97 && scalar.value <= 122)
                || (scalar.value >= 48 && scalar.value <= 57)
            if isAsciiAlnum {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                tokens.append(current)
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    private static func normalize(_ text: String) -> String {
        tokenize(text).joined(separator: " ")
    }

    private static func questionNgrams(_ question: String, maxN: Int = 3) -> [String] {
        let tokens = tokenize(question)
        guard !tokens.isEmpty else { return [] }
        var grams: [String] = []
        let upper = min(maxN, tokens.count)
        for n in 1...upper {
            for i in 0...(tokens.count - n) {
                let chunk = Array(tokens[i..<(i + n)])
                if n == 1 && (stopwords.contains(chunk[0]) || chunk[0].count < 2) {
                    continue
                }
                if chunk.allSatisfy({ stopwords.contains($0) }) {
                    continue
                }
                grams.append(chunk.joined(separator: " "))
            }
        }
        return grams
    }

    /// Matches Python's `difflib.SequenceMatcher(None, a, b).ratio()`.
    static func sequenceMatcherRatio(_ a: String, _ b: String) -> Double {
        let aChars = Array(a)
        let bChars = Array(b)
        let total = aChars.count + bChars.count
        if total == 0 { return 1.0 }

        func findLongestMatch(alo: Int, ahi: Int, blo: Int, bhi: Int) -> (i: Int, j: Int, size: Int) {
            var bestI = alo
            var bestJ = blo
            var bestSize = 0
            var j2len: [Int: Int] = [:]
            for i in alo..<ahi {
                var newJ2len: [Int: Int] = [:]
                for j in blo..<bhi where bChars[j] == aChars[i] {
                    let k = (j2len[j - 1] ?? 0) + 1
                    newJ2len[j] = k
                    if k > bestSize {
                        bestI = i - k + 1
                        bestJ = j - k + 1
                        bestSize = k
                    }
                }
                j2len = newJ2len
            }
            return (bestI, bestJ, bestSize)
        }

        var queue: [(Int, Int, Int, Int)] = [(0, aChars.count, 0, bChars.count)]
        var matches = 0
        while let (alo, ahi, blo, bhi) = queue.popLast() {
            let (i, j, k) = findLongestMatch(alo: alo, ahi: ahi, blo: blo, bhi: bhi)
            if k > 0 {
                matches += k
                if alo < i && blo < j {
                    queue.append((alo, i, blo, j))
                }
                if i + k < ahi && j + k < bhi {
                    queue.append((i + k, ahi, j + k, bhi))
                }
            }
        }
        return Double(2 * matches) / Double(total)
    }

    private static func containsTokenBoundedPhrase(_ phrase: String, in haystack: String) -> Bool {
        guard !phrase.isEmpty else { return false }
        let paddedHaystack = " \(haystack) "
        let paddedPhrase = " \(phrase) "
        return paddedHaystack.contains(paddedPhrase)
    }

    private static func scoreCandidate(questionNorm: String, ngrams: [String], candidate: String) -> Double {
        let candNorm = normalize(candidate)
        guard !candNorm.isEmpty else { return 0.0 }
        if containsTokenBoundedPhrase(candNorm, in: questionNorm) {
            return 1.0
        }
        var best = 0.0
        let candLen = candNorm.count
        for gram in ngrams {
            if gram.count < 3 && candLen < 3 {
                if gram == candNorm {
                    return 1.0
                }
                continue
            }
            let ratio = sequenceMatcherRatio(gram, candNorm)
            if ratio > best {
                best = ratio
            }
        }
        return best
    }

    public static func shortlistPayees(
        question: String,
        payees: [PayeeShortlistInfo],
        maxCandidates: Int = 5,
        minScore: Double = 0.80
    ) -> [String] {
        let questionNorm = normalize(question)
        let ngrams = questionNgrams(question)
        var scored: [(score: Double, name: String)] = []
        for payee in payees {
            var best = scoreCandidate(questionNorm: questionNorm, ngrams: ngrams, candidate: payee.name)
            for alias in payee.aliases {
                let aliasScore = scoreCandidate(questionNorm: questionNorm, ngrams: ngrams, candidate: alias)
                if aliasScore > best {
                    best = aliasScore
                }
            }
            if best >= minScore {
                scored.append((best, payee.name))
            }
        }
        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.name < rhs.name
        }
        return scored.prefix(maxCandidates).map(\.name)
    }

    public static func shortlistAccounts(
        question: String,
        accounts: [String],
        maxCandidates: Int = 5,
        minScore: Double = 0.85
    ) -> [String] {
        let questionNorm = normalize(question)
        let ngrams = questionNgrams(question)
        var scored: [(score: Double, name: String)] = []
        for name in accounts {
            let score = scoreCandidate(questionNorm: questionNorm, ngrams: ngrams, candidate: name)
            if score >= minScore {
                scored.append((score, name))
            }
        }
        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.name < rhs.name
        }
        return scored.prefix(maxCandidates).map(\.name)
    }
}
#endif
