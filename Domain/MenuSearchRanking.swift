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

    /// Case- and diacritic-insensitive subsequence search over `appName + " " + path`.
    /// Disabled items are returned after all enabled ones.
    static func rank(_ query: String, in index: MenuIndex, appNames: [String: String], now: Date) -> [MenuSearchResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let foldedQuery = fold(String(trimmed.prefix(maxQueryLength)))
        let needle = Array(foldedQuery.unicodeScalars)
        guard !needle.isEmpty else { return [] }

        var results: [MenuSearchResult] = []
        for owner in index.owners {
            let appName = fold(appNames[owner.bundleID] ?? owner.bundleID)
            for entry in owner.entries {
                let folded = entry.path.map(fold)
                let haystack = Array(([appName] + folded).joined(separator: " ").unicodeScalars)
                guard var score = match(needle, in: haystack) else { continue }

                if let leaf = folded.last { score += leafBonus(foldedQuery, needle: needle, leaf: leaf) }
                let key = MenuIndexOwner.executionKey(entry.path)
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

    /// How well the query names the leaf itself. Contiguous text beats a scattered subsequence, which
    /// otherwise collects a word-start bonus per letter ("save" must rank "Save" above "Show All Versions…").
    /// Tiers: exact title > a word of the title starts with the query > substring > subsequence.
    static func leafBonus(_ query: String, needle: [Unicode.Scalar], leaf: String) -> Int {
        if leaf == query { return 200 }
        if leaf.hasPrefix(query) || leaf.contains(" " + query) { return 140 }
        if leaf.contains(query) { return 100 }
        return match(needle, in: Array(leaf.unicodeScalars)) != nil ? 60 : 0
    }

    private static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    /// Best-scoring subsequence alignment (word-start and consecutive bonuses), O(needle x text).
    /// Returns nil when the needle is not a subsequence.
    private static func match(_ needle: [Unicode.Scalar], in text: [Unicode.Scalar]) -> Int? {
        guard needle.count <= text.count else { return nil }
        // prev[j]: best score with needle[i-1] placed exactly at text[j]; -1 means impossible.
        var prev = [Int](repeating: -1, count: text.count)
        var cur = prev
        for i in 0..<needle.count {
            var prefixBest = -1 // best prev[k] for k < j - 1
            for j in 0..<text.count {
                cur[j] = -1
                if j >= 2 { prefixBest = max(prefixBest, prev[j - 2]) }
                guard text[j] == needle[i] else { continue }
                let base = 1 + ((j == 0 || text[j - 1] == " ") ? 10 : 0)
                var best = -1
                if i == 0 {
                    best = 0
                } else {
                    if prefixBest >= 0 { best = prefixBest }
                    if j >= 1, prev[j - 1] >= 0 { best = max(best, prev[j - 1] + 5) }
                }
                if best >= 0 { cur[j] = best + base }
            }
            swap(&prev, &cur)
        }
        let result = prev.max() ?? -1
        return result >= 0 ? result : nil
    }
}
