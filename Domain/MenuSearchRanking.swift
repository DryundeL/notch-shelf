import Foundation

struct MenuSearchResult: Equatable, Sendable {
    let bundleID: String
    let item: MenuItemIdentity
    let entry: MenuIndexEntry
    let score: Int
}

enum MenuSearchRanking {
    static let maxQueryLength = 128
    static let maxResults = 50

    private static let recentWindow: TimeInterval = 7 * 24 * 3600
    private static let separator = "\u{1F}"

    /// Case- and diacritic-insensitive subsequence search over `appName + " " + path`.
    /// Disabled items are returned after all enabled ones.
    static func rank(_ query: String, in index: MenuIndex, appNames: [String: String], now: Date) -> [MenuSearchResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let needle = Array(fold(String(trimmed.prefix(maxQueryLength))).unicodeScalars)
        guard !needle.isEmpty else { return [] }

        var results: [MenuSearchResult] = []
        for owner in index.owners {
            let appName = fold(appNames[owner.bundleID] ?? owner.bundleID)
            for entry in owner.entries {
                let folded = entry.path.map(fold)
                let haystack = Array(([appName] + folded).joined(separator: " ").unicodeScalars)
                guard var score = match(needle, in: haystack) else { continue }

                if let leaf = folded.last, match(needle, in: Array(leaf.unicodeScalars)) != nil {
                    score += 60
                }
                let key = entry.path.joined(separator: separator)
                if let last = owner.lastExecutedAt[key], now.timeIntervalSince(last) <= recentWindow, last <= now {
                    score += 40
                }
                score -= min(haystack.count, 100) / 10
                results.append(MenuSearchResult(bundleID: owner.bundleID, item: owner.item, entry: entry, score: score))
            }
        }

        // Stable: enabled first, then score; ties keep index order.
        let ordered = results.enumerated().sorted { l, r in
            if l.element.entry.enabled != r.element.entry.enabled { return l.element.entry.enabled }
            if l.element.score != r.element.score { return l.element.score > r.element.score }
            return l.offset < r.offset
        }
        return ordered.prefix(maxResults).map(\.element)
    }

    private static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    /// Greedy left-to-right subsequence match, O(text). Returns nil when the needle is not a subsequence.
    private static func match(_ needle: [Unicode.Scalar], in text: [Unicode.Scalar]) -> Int? {
        var n = 0
        var score = 0
        var previous = -2
        for (i, ch) in text.enumerated() where n < needle.count && ch == needle[n] {
            let wordStart = i == 0 || text[i - 1] == " "
            if wordStart { score += 10 }
            if i == previous + 1 { score += 5 }
            score += 1
            previous = i
            n += 1
        }
        return n == needle.count ? score : nil
    }
}
