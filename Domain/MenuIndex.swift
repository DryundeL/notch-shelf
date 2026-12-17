import Foundation

struct MenuItemIdentity: Codable, Equatable, Sendable {
    var axIdentifier: String?
    var position: Int
    var ownerItemCount: Int
}

struct MenuIndexEntry: Codable, Equatable, Sendable {
    var path: [String]
    var positions: [Int]
    var enabled: Bool
    var checked: Bool
    /// Per path level: at index time more than one sibling `AXMenuItem` had this `safe()` title.
    /// Such a level is matched only at its exact position (see `MenuPathMatching.step`).
    var duplicatedTitle: [Bool]
}

struct MenuIndexOwner: Codable, Equatable, Sendable {
    var bundleID: String
    var item: MenuItemIdentity
    var entries: [MenuIndexEntry]
    var observedAt: Date
    var lastExecutedAt: [String: Date]

    /// Key format of `lastExecutedAt`.
    static func executionKey(_ path: [String]) -> String { path.joined(separator: "\u{1F}") }
}

struct MenuIndex: Codable, Equatable, Sendable {
    /// 2: `MenuIndexEntry.duplicatedTitle` added.
    static let schemaVersion = 2
    static let maxPersistentOwners = 64
    static let maxEntries = 128
    static let maxDepth = 6
    static let pidPrefix = "pid:"
    /// In Unicode scalars, the unit `MenuBarScanner.safe` truncates by.
    static let maxPathElementLength = 128
    /// `maxDepth` elements of up to `maxPathElementLength` scalars plus separators.
    static let maxExecutionKeyLength = 6 * 129
    /// In UTF-8 bytes; `clampedIdentifier` truncates by the same unit.
    static let maxIdentifierBytes = 128

    var schemaVersion: Int
    var owners: [MenuIndexOwner]

    static let empty = MenuIndex(schemaVersion: MenuIndex.schemaVersion, owners: [])

    private static let bundleIDChars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_")

    /// Validates the persistable form: `pid:`-prefixed owners are in-memory only and rejected here.
    /// A loaded file is all-or-nothing; `persistable` drops invalid parts individually before a save.
    var isValid: Bool {
        schemaVersion == Self.schemaVersion &&
        owners.count <= Self.maxPersistentOwners &&
        owners.allSatisfy(Self.isValidOwner)
    }

    static func isValidOwner(_ owner: MenuIndexOwner) -> Bool {
        isValidOwnerIdentity(owner) &&
        owner.entries.count <= maxEntries && owner.entries.allSatisfy(isValidEntry) &&
        owner.lastExecutedAt.count <= maxEntries && owner.lastExecutedAt.keys.allSatisfy(isValidExecutionKey)
    }

    private static func isValidOwnerIdentity(_ owner: MenuIndexOwner) -> Bool {
        !owner.bundleID.isEmpty && owner.bundleID.utf8.count <= 255 &&
        owner.bundleID.unicodeScalars.allSatisfy { bundleIDChars.contains($0) } &&
        (owner.item.axIdentifier?.utf8.count ?? 0) <= maxIdentifierBytes &&
        owner.item.position >= 0 && owner.item.ownerItemCount >= 1
    }

    static func isValidEntry(_ entry: MenuIndexEntry) -> Bool {
        !entry.path.isEmpty && entry.path.count <= maxDepth && entry.positions.count == entry.path.count &&
        entry.duplicatedTitle.count == entry.path.count &&
        entry.path.allSatisfy { !$0.isEmpty && $0.unicodeScalars.count <= maxPathElementLength } &&
        entry.positions.allSatisfy { $0 >= 0 }
    }

    static func isValidExecutionKey(_ key: String) -> Bool { key.unicodeScalars.count <= maxExecutionKeyLength }

    /// Longest prefix of whole characters that fits `maxIdentifierBytes` UTF-8 bytes (the validation rule),
    /// so a long non-ASCII AX identifier never makes an owner unsavable.
    static func clampedIdentifier(_ value: String) -> String {
        var result = ""
        var bytes = 0
        for character in value {
            let size = character.utf8.count
            guard bytes + size <= maxIdentifierBytes else { break }
            result.append(character)
            bytes += size
        }
        return result
    }

    func replacing(_ owner: MenuIndexOwner) -> MenuIndex {
        var copy = self
        if let i = copy.owners.firstIndex(where: { $0.bundleID == owner.bundleID && $0.item == owner.item }) {
            copy.owners[i] = owner
        } else {
            copy.owners.append(owner)
        }
        return copy
    }

    func removing(bundleID: String) -> MenuIndex {
        var copy = self
        copy.owners.removeAll { $0.bundleID == bundleID }
        return copy
    }

    /// Always satisfies `isValid` (for the current schema): invalid entries, execution keys and owners
    /// are dropped one by one, so a single bad owner never blocks saving the rest.
    func persistable(excluding: Set<String>) -> MenuIndex {
        let kept = owners
            .filter { !$0.bundleID.hasPrefix(Self.pidPrefix) && !excluding.contains($0.bundleID) }
            .compactMap(Self.sanitized)
            .sorted { $0.observedAt > $1.observedAt }
            .prefix(Self.maxPersistentOwners)
        return MenuIndex(schemaVersion: schemaVersion, owners: Array(kept))
    }

    private static func sanitized(_ owner: MenuIndexOwner) -> MenuIndexOwner? {
        guard isValidOwnerIdentity(owner) else { return nil }
        var copy = owner
        copy.entries = Array(owner.entries.filter(isValidEntry).prefix(maxEntries))
        let executed = owner.lastExecutedAt.filter { isValidExecutionKey($0.key) }
            .sorted { $0.value > $1.value }.prefix(maxEntries)
        copy.lastExecutedAt = Dictionary(uniqueKeysWithValues: executed.map { ($0.key, $0.value) })
        return isValidOwner(copy) ? copy : nil
    }
}
