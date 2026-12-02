import AppKit
import Foundation

@MainActor
protocol MenuSnapshotSource: AnyObject {
    func candidates() async -> [MenuBarScanner.Candidate]
    func indexSnapshot(_ id: UUID) async -> [MenuIndexEntry]
}

/// `MenuBarScanner` is an actor and cannot adopt a `@MainActor` protocol directly.
@MainActor
final class ScannerSnapshotSource: MenuSnapshotSource {
    private let scanner: MenuBarScanner

    init(scanner: MenuBarScanner) { self.scanner = scanner }

    func candidates() async -> [MenuBarScanner.Candidate] { await scanner.availableCandidates() }
    func indexSnapshot(_ id: UUID) async -> [MenuIndexEntry] { await scanner.indexSnapshot(id) }
}

@MainActor
final class MenuSearchController {
    private(set) var index: MenuIndex = .empty
    /// Last storage failure, shown to the user. Only a load failure blocks writes (see `loadFailed`).
    private(set) var storageError: MenuIndexStoreError?
    /// After a load failure nothing is saved or deleted until `clear()`,
    /// so a corrupt or foreign file is never overwritten silently.
    private var loadFailed = false
    /// Bumped by `clear()` and `accessibilityRevoked()` to abort an in-flight refresh.
    private var generation = 0

    private let store: MenuIndexStore?
    private let source: MenuSnapshotSource
    private let settings: () -> ShelfSettings
    private let now: () -> Date
    private let appName: (String) -> String?
    private let saveDelay: Duration
    private var saveTask: Task<Void, Never>?
    private var candidates: [MenuBarScanner.Candidate] = []

    init(store: MenuIndexStore?, source: MenuSnapshotSource, settings: @escaping () -> ShelfSettings,
         now: @escaping () -> Date = Date.init,
         appName: @escaping (String) -> String? = MenuSearchController.runningAppName,
         saveDelay: Duration = .seconds(2)) {
        self.store = store
        self.source = source
        self.settings = settings
        self.now = now
        self.appName = appName
        self.saveDelay = saveDelay
    }

    // MARK: Lifecycle

    func loadPersisted() {
        let current = settings()
        guard current.menuIndexPersistenceEnabled, let store else { return }
        do {
            let excluded = Set(current.menuIndexExcludedBundleIDs)
            index = excluded.reduce(try store.load()) { $0.removing(bundleID: $1) }
        } catch {
            index = .empty
            storageError = error as? MenuIndexStoreError ?? .unreadable
            loadFailed = true
        }
    }

    func refreshFromCandidates() async {
        let started = generation
        let found = await source.candidates()
        guard generation == started else { return }
        candidates = found
        for candidate in found {
            let entries = await source.indexSnapshot(candidate.id)
            guard generation == started else { return }
            // Empty means a lazy menu: keep what was learned earlier.
            guard !entries.isEmpty else { continue }
            record(bundleID: candidate.bundleID, item: candidate.identity, entries: entries)
        }
    }

    func record(bundleID: String, item: MenuItemIdentity, entries: [MenuIndexEntry]) {
        guard !settings().menuIndexExcludedBundleIDs.contains(bundleID) else { return }
        let capped = Array(entries.prefix(MenuIndex.maxEntries))
        let sameItem: (MenuIndexOwner) -> Bool = { owner in
            guard owner.bundleID == bundleID else { return false }
            if let ax = item.axIdentifier { return owner.item.axIdentifier == ax }
            return owner.item.position == item.position
        }
        let previous = index.owners.first { $0.item == item && $0.bundleID == bundleID } ?? index.owners.first(where: sameItem)
        let alive = Set(capped.map { MenuIndexOwner.executionKey($0.path) })
        let executed = (previous?.lastExecutedAt ?? [:]).filter { alive.contains($0.key) }

        var next = index
        next.owners.removeAll(where: sameItem)
        index = next.replacing(MenuIndexOwner(bundleID: bundleID, item: item, entries: capped,
                                              observedAt: now(), lastExecutedAt: executed))
        scheduleSave()
    }

    /// Mirrors `MenuPathMatching.resolve`: an identified item is matched by identifier alone,
    /// otherwise by position and owner item count (a changed count is not resolvable).
    private static func sameItem(_ a: MenuItemIdentity, _ b: MenuItemIdentity) -> Bool {
        if a.axIdentifier != nil || b.axIdentifier != nil { return a.axIdentifier == b.axIdentifier }
        return a.position == b.position && a.ownerItemCount == b.ownerItemCount
    }

    func search(_ query: String) -> [MenuSearchResult] {
        guard settings().menuSearchEnabled else { return [] }
        var names: [String: String] = [:]
        for owner in index.owners where names[owner.bundleID] == nil {
            if let name = appName(owner.bundleID) { names[owner.bundleID] = name }
        }
        return MenuSearchRanking.rank(query, in: index, appNames: names, now: now())
    }

    func unindexedOwners() -> [MenuBarScanner.Candidate] {
        let excluded = Set(settings().menuIndexExcludedBundleIDs)
        return candidates.filter { candidate in
            !excluded.contains(candidate.bundleID) &&
            !index.owners.contains { $0.bundleID == candidate.bundleID && Self.sameItem($0.item, candidate.identity) }
        }
    }

    func markExecuted(_ result: MenuSearchResult) {
        guard let i = index.owners.firstIndex(where: { $0.bundleID == result.bundleID && $0.item == result.item }) else { return }
        let key = MenuIndexOwner.executionKey(result.entry.path)
        guard key.count <= MenuIndex.maxExecutionKeyLength else { return }
        index.owners[i].lastExecutedAt[key] = now()
        if index.owners[i].lastExecutedAt.count > MenuIndex.maxEntries,
           let oldest = index.owners[i].lastExecutedAt.min(by: { $0.value < $1.value })?.key {
            index.owners[i].lastExecutedAt.removeValue(forKey: oldest)
        }
        scheduleSave()
    }

    func settingsChanged() {
        let current = settings()
        if !current.menuIndexPersistenceEnabled {
            saveTask?.cancel()
            saveTask = nil
            if !loadFailed { deleteFile() }
        }
        for id in current.menuIndexExcludedBundleIDs { index = index.removing(bundleID: id) }
        scheduleSave()
    }

    /// Explicit user action: the only way out of a storage error.
    func clear() {
        saveTask?.cancel()
        saveTask = nil
        generation += 1
        index = .empty
        storageError = nil
        loadFailed = false
        deleteFile()
    }

    func accessibilityRevoked() {
        saveTask?.cancel()
        saveTask = nil
        generation += 1
        index = .empty
        candidates = []
    }

    /// Performs a pending debounced save immediately (also used by tests).
    func flushPendingSave() {
        guard saveTask != nil else { return }
        saveTask?.cancel()
        saveTask = nil
        performSave()
    }

    // MARK: Persistence

    private func scheduleSave() {
        let current = settings()
        guard store != nil, current.menuIndexPersistenceEnabled, !loadFailed else { return }
        saveTask?.cancel()
        let delay = saveDelay
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.saveTask = nil
            self?.performSave()
        }
    }

    private func performSave() {
        let current = settings()
        guard let store, current.menuIndexPersistenceEnabled, !loadFailed else { return }
        do {
            try store.save(index.persistable(excluding: Set(current.menuIndexExcludedBundleIDs)))
            storageError = nil
        } catch {
            storageError = error as? MenuIndexStoreError ?? .writeFailed
        }
    }

    private func deleteFile() {
        guard let store else { return }
        do { try store.delete() } catch { storageError = error as? MenuIndexStoreError ?? .writeFailed }
    }

    // MARK: App names

    nonisolated static func runningAppName(_ bundleID: String) -> String? {
        if bundleID.hasPrefix(MenuIndex.pidPrefix), let pid = pid_t(bundleID.dropFirst(MenuIndex.pidPrefix.count)) {
            return NSRunningApplication(processIdentifier: pid)?.localizedName
        }
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first,
           let name = app.localizedName { return name }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }
}
