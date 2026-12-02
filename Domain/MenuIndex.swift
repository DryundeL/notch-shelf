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
    static let maxPathElementLength = 128
    /// `maxDepth` elements of up to `maxPathElementLength` characters plus separators.
    static let maxExecutionKeyLength = 6 * 129

    var schemaVersion: Int
    var owners: [MenuIndexOwner]

    static let empty = MenuIndex(schemaVersion: MenuIndex.schemaVersion, owners: [])

    private static let bundleIDChars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_")

    /// Validates the persistable form: `pid:`-prefixed owners are in-memory only and rejected here.
    var isValid: Bool {
        schemaVersion == Self.schemaVersion &&
        owners.count <= Self.maxPersistentOwners &&
        owners.allSatisfy { owner in
            !owner.bundleID.isEmpty && owner.bundleID.utf8.count <= 255 &&
            owner.bundleID.unicodeScalars.allSatisfy { Self.bundleIDChars.contains($0) } &&
            (owner.item.axIdentifier?.utf8.count ?? 0) <= 128 &&
            owner.item.position >= 0 && owner.item.ownerItemCount >= 1 &&
            owner.entries.count <= Self.maxEntries &&
            owner.entries.allSatisfy { entry in
                !entry.path.isEmpty && entry.path.count <= Self.maxDepth && entry.positions.count == entry.path.count &&
                entry.duplicatedTitle.count == entry.path.count &&
                entry.path.allSatisfy { !$0.isEmpty && $0.count <= Self.maxPathElementLength } &&
                entry.positions.allSatisfy { $0 >= 0 }
            } &&
            owner.lastExecutedAt.count <= Self.maxEntries &&
            owner.lastExecutedAt.keys.allSatisfy { $0.count <= Self.maxExecutionKeyLength }
        }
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

    func persistable(excluding: Set<String>) -> MenuIndex {
        let kept = owners
            .filter { !$0.bundleID.hasPrefix(Self.pidPrefix) && !excluding.contains($0.bundleID) }
            .sorted { $0.observedAt > $1.observedAt }
            .prefix(Self.maxPersistentOwners)
        return MenuIndex(schemaVersion: schemaVersion, owners: Array(kept))
    }
}
