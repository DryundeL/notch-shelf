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

/// How an open attempt reaches the owner's status item.
enum MenuOpenTrigger: Hashable, Sendable {
    /// AXPress on the scanned status item.
    case press
    /// Synthetic click through the shelf's forwarding path; only for items whose menu was indexed.
    case forwardClick
}

/// Result of one open attempt. `delivered` vs `notDelivered` decides whether a fallback is allowed:
/// once a trigger reached the app it may have run the icon's primary action, so nothing is sent again.
enum MenuOpenResult {
    case opened(AXElementRef)
    /// The press/click reached the app, but no menu of the item appeared in time.
    case delivered
    /// Nothing was sent: no AXPress action, AXPress failed, or the click could not be posted.
    case notDelivered
}

/// Side effects needed to execute an indexed item. Implemented by `StatusItemController`;
/// tests use a fake.
@MainActor
protocol MenuExecutionEnvironment: AnyObject {
    /// Claims the app-wide one-operation gate shared with the shelf (`pressTask`); false if busy.
    func beginOperation() -> Bool
    func endOperation()
    func liveItems(bundleID: String) async -> [LiveStatusItem]
    /// pid of the scanned item, only if its process still runs with the scanned bundle ID.
    func pid(for candidateID: UUID) -> pid_t?
    func hiddenPlace(bundleID: String) -> HiddenPlace
    /// Temporarily shows a shelf-hidden owner. nil on success, otherwise a localized reason.
    func reveal(bundleID: String) async -> String?
    /// Ends a temporary reveal; a no-op if nothing is revealed.
    func endReveal()
    /// Arms a one-shot wait for a menu of this status item, fires `trigger`, waits up to `timeout`.
    /// `.opened` carries only a menu that belongs to the item.
    func waitForMenu(of candidateID: UUID, after trigger: MenuOpenTrigger, timeout: Duration) async -> MenuOpenResult
    func perform(_ entry: MenuIndexEntry, in menu: AXElementRef) async -> MenuExecutionOutcome
    /// Returns once the menu has closed (bounded).
    func waitUntilClosed(_ menu: AXElementRef) async
}

@MainActor
final class MenuSearchController {
    weak var environment: MenuExecutionEnvironment?

    private(set) var index: MenuIndex = .empty
    /// Last storage failure, shown to the user. Only a load failure blocks writes (see `loadFailed`).
    private(set) var storageError: MenuIndexStoreError? {
        didSet { if storageError != oldValue { onStorageErrorChanged?() } }
    }
    /// Called when `storageError` changes, including after a debounced save.
    var onStorageErrorChanged: (() -> Void)?
    /// After a load failure nothing is saved or deleted until `clear()`,
    /// so a corrupt or foreign file is never overwritten silently.
    private var loadFailed = false
    /// Set by `accessibilityRevoked()`: the in-memory index was emptied, but the file must stay as it is
    /// (spec), so nothing is saved until `loadPersisted()` or `clear()` brings memory and file back in sync.
    private var revoked = false
    /// Persistence setting as of the last `settingsChanged()`; turning it on saves the in-memory index.
    /// Seeded in `init`, so `settings` must already return the user's settings when the controller is built.
    private var persistenceEnabled: Bool
    /// Exclusions as of the last `settingsChanged()`: newly excluded apps are purged from the file
    /// even while `revoked` keeps memory and file apart.
    private var excludedBundleIDs: Set<String>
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
        let initial = settings()
        self.persistenceEnabled = initial.menuIndexPersistenceEnabled
        self.excludedBundleIDs = Set(initial.menuIndexExcludedBundleIDs)
    }

    // MARK: Lifecycle

    func loadPersisted() {
        let current = settings()
        // Any load attempt ends the revoked state: either memory is reloaded from the file, or a load
        // failure blocks writes by itself, or persistence is off and there is no file to protect.
        revoked = false
        guard current.menuIndexPersistenceEnabled, let store else { return }
        do {
            let excluded = Set(current.menuIndexExcludedBundleIDs)
            let loaded = try store.load()
            index = excluded.reduce(loaded) { $0.removing(bundleID: $1) }
            // Apps excluded while the file was not loaded leave the file now, not at the next unrelated save.
            if index != loaded { scheduleSave() }
        } catch {
            index = .empty
            storageError = error as? MenuIndexStoreError ?? .unreadable
            loadFailed = true
        }
    }

    /// Reads the menus of the current candidates without opening them. `onlyNewOrUnindexed` skips
    /// candidates already seen by the previous refresh whose item has an indexed owner (used after
    /// process changes; a full read happens only on activation and explicit settings changes).
    /// Excluded owners are skipped before any AX read.
    func refreshFromCandidates(onlyNewOrUnindexed: Bool = false) async {
        let started = generation
        let found = await source.candidates()
        guard generation == started, !Task.isCancelled, settings().menuSearchEnabled else { return }
        let previous = candidates
        candidates = found
        for candidate in found {
            guard !settings().menuIndexExcludedBundleIDs.contains(candidate.bundleID) else { continue }
            if onlyNewOrUnindexed {
                let known = previous.contains {
                    $0.pid == candidate.pid && $0.bundleID == candidate.bundleID && $0.identity == candidate.identity
                }
                let indexed = index.owners.contains {
                    $0.bundleID == candidate.bundleID && Self.sameItem($0.item, candidate.identity)
                }
                if known && indexed { continue }
            }
            let entries = await source.indexSnapshot(candidate.id)
            // A snapshot read before a cancel, a revoke or disabling search is never recorded.
            guard generation == started, !Task.isCancelled, settings().menuSearchEnabled else { return }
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
        guard MenuIndex.isValidExecutionKey(key) else { return }
        index.owners[i].lastExecutedAt[key] = now()
        if index.owners[i].lastExecutedAt.count > MenuIndex.maxEntries,
           let oldest = index.owners[i].lastExecutedAt.min(by: { $0.value < $1.value })?.key {
            index.owners[i].lastExecutedAt.removeValue(forKey: oldest)
        }
        scheduleSave()
    }

    func settingsChanged() {
        let current = settings()
        let persistenceTurnedOn = current.menuIndexPersistenceEnabled && !persistenceEnabled
        persistenceEnabled = current.menuIndexPersistenceEnabled
        let excluded = Set(current.menuIndexExcludedBundleIDs)
        let newlyExcluded = excluded.subtracting(excludedBundleIDs)
        excludedBundleIDs = excluded
        if revoked, !newlyExcluded.isEmpty { purgeFile(of: newlyExcluded, keeping: excluded) }
        if !current.menuIndexPersistenceEnabled {
            saveTask?.cancel()
            saveTask = nil
            if !loadFailed { deleteFile() }
        }
        let before = index
        for id in current.menuIndexExcludedBundleIDs { index = index.removing(bundleID: id) }
        // Unrelated settings changes must not rewrite the file.
        if index != before || persistenceTurnedOn { scheduleSave() }
    }

    /// Explicit user action: the only way out of a storage error.
    func clear() {
        saveTask?.cancel()
        saveTask = nil
        generation += 1
        index = .empty
        storageError = nil
        loadFailed = false
        revoked = false
        deleteFile()
    }

    func accessibilityRevoked() {
        saveTask?.cancel()
        saveTask = nil
        revoked = true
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

    // MARK: Execution

    /// Executes exactly the indexed item or presses nothing. Returns a message for `showActionStatus`.
    func execute(_ result: MenuSearchResult) async -> String {
        guard let environment, isExecutable(result.bundleID) else { return L("Выполнение недоступно.") }
        guard environment.beginOperation() else { return L("Предыдущая операция ещё выполняется.") }
        defer { environment.endOperation() }
        // Every exit after the gate ends a possible reveal (a no-op if nothing was revealed).
        defer { environment.endReveal() }

        let started = generation
        let live = await environment.liveItems(bundleID: result.bundleID)
        let candidateID = MenuPathMatching.resolve(result.item, among: live)
        let resolved = candidateID.flatMap { environment.pid(for: $0) } != nil
        let opened = await openOwnerMenu(candidateID, bundleID: result.bundleID, resolved: resolved,
                                         hasIndexedMenu: hasIndexedMenu(result.bundleID, result.item), environment: environment)
        guard case .success(let menu) = opened.result else {
            if case .failure(let failure) = opened.result { return failure.message }
            return L("Выполнение недоступно.")
        }
        switch await environment.perform(result.entry, in: menu) {
        case .performed:
            if generation == started { markExecuted(result) }
            return L("Пункт выполнен.")
        case .refused(let refreshed):
            if generation == started { record(bundleID: result.bundleID, item: result.item, entries: refreshed) }
            return L("Пункт изменился, индекс обновлён. Выберите пункт снова.")
        case .disabled(let refreshed):
            if generation == started, !refreshed.isEmpty {
                record(bundleID: result.bundleID, item: result.item, entries: refreshed)
            }
            return L("Пункт сейчас недоступен.")
        case .itemNotFound:
            return L("Значок изменился. Откройте его меню, чтобы обновить индекс.")
        case .unavailable(let message):
            return message
        }
    }

    /// Same as clicking the icon: opens its menu (or runs its action if it has none) and leaves it open;
    /// the menu-open observer records it. For a shelf-hidden owner the reveal is kept until the menu closes,
    /// so this returns only then.
    func openMenu(of candidate: MenuBarScanner.Candidate) async -> String {
        guard let environment, isExecutable(candidate.bundleID) else { return L("Выполнение недоступно.") }
        guard environment.beginOperation() else { return L("Предыдущая операция ещё выполняется.") }
        defer { environment.endOperation() }
        defer { environment.endReveal() }

        let resolved = environment.pid(for: candidate.id) == candidate.pid
        let opened = await openOwnerMenu(candidate.id, bundleID: candidate.bundleID, resolved: resolved,
                                         hasIndexedMenu: hasIndexedMenu(candidate.bundleID, candidate.identity), environment: environment)
        switch opened.result {
        case .success(let menu):
            if opened.revealed { await environment.waitUntilClosed(menu) }
            return L("Меню открыто.")
        case .failure(let failure):
            return failure.kind == .didNotOpen ? L("Меню не открылось.") : failure.message
        }
    }

    private struct OpenFailure: Error {
        enum Kind { case changed, section, reveal, didNotOpen, pressedNoMenu, cancelled }
        let kind: Kind
        let message: String
    }

    /// Drives `MenuExecutionPolicy` until the owner's menu is open or the policy refuses.
    private func openOwnerMenu(_ candidateID: UUID?, bundleID: String, resolved: Bool, hasIndexedMenu: Bool,
                               environment: MenuExecutionEnvironment) async -> (result: Result<AXElementRef, OpenFailure>, revealed: Bool) {
        var place = environment.hiddenPlace(bundleID: bundleID)
        var revealed = false
        var attempt = 0
        var menu: AXElementRef?
        var delivered = false
        while true {
            guard !Task.isCancelled else {
                let message = delivered ? L("Значок нажат, операция отменена.") : L("Операция отменена.")
                return (.failure(OpenFailure(kind: .cancelled, message: message)), revealed)
            }
            let action = MenuExecutionPolicy.nextAction(resolved: resolved && candidateID != nil, hiddenIn: place,
                                                        hasIndexedMenu: hasIndexedMenu, menuOpened: menu != nil,
                                                        triggerDelivered: delivered, attempt: attempt)
            switch action {
            case .refuseChanged:
                return (.failure(OpenFailure(kind: .changed, message: L("Значок изменился. Откройте его меню, чтобы обновить индекс."))), revealed)
            case .refuseSection:
                return (.failure(OpenFailure(kind: .section, message: L("Раскройте секцию строки меню и повторите."))), revealed)
            case .reveal:
                if let error = await environment.reveal(bundleID: bundleID) {
                    return (.failure(OpenFailure(kind: .reveal, message: error)), revealed)
                }
                revealed = true
                place = .visible
            case .press, .forwardClick:
                guard let candidateID else { return (.failure(OpenFailure(kind: .changed, message: L("Значок изменился. Откройте его меню, чтобы обновить индекс."))), revealed) }
                attempt += 1
                switch await environment.waitForMenu(of: candidateID, after: action == .press ? .press : .forwardClick,
                                                     timeout: .seconds(1)) {
                case .opened(let opened): menu = opened
                case .delivered: delivered = true
                case .notDelivered: break
                }
            case .perform:
                guard let menu else { return (.failure(Self.didNotOpen(delivered: delivered)), revealed) }
                return (.success(menu), revealed)
            case .giveUp:
                return (.failure(Self.didNotOpen(delivered: delivered)), revealed)
            }
        }
    }

    /// Honest about whether the icon was actually pressed: a delivered trigger may have run its action.
    private static func didNotOpen(delivered: Bool) -> OpenFailure {
        OpenFailure(kind: delivered ? .pressedNoMenu : .didNotOpen,
                    message: delivered ? L("Значок нажат, но меню не открылось.") : L("Меню значка не открылось. Ничего не нажато."))
    }

    private func isExecutable(_ bundleID: String) -> Bool {
        let current = settings()
        return current.menuSearchEnabled && !current.menuIndexExcludedBundleIDs.contains(bundleID)
    }

    /// A menu of this item was observed: gates the synthetic-click fallback.
    private func hasIndexedMenu(_ bundleID: String, _ item: MenuItemIdentity) -> Bool {
        index.owners.contains { $0.bundleID == bundleID && Self.sameItem($0.item, item) && !$0.entries.isEmpty }
    }

    // MARK: Persistence

    private func scheduleSave() {
        let current = settings()
        guard store != nil, current.menuIndexPersistenceEnabled, !loadFailed, !revoked else { return }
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
        guard let store, current.menuIndexPersistenceEnabled, !loadFailed, !revoked else { return }
        do {
            try store.save(index.persistable(excluding: Set(current.menuIndexExcludedBundleIDs)))
            storageError = nil
        } catch {
            storageError = error as? MenuIndexStoreError ?? .writeFailed
        }
    }

    /// While revoked memory is empty, so excluded apps are removed from the file itself. Only removal:
    /// nothing else in the file changes, and a load failure blocks it like any other write.
    private func purgeFile(of bundleIDs: Set<String>, keeping excluded: Set<String>) {
        guard let store, settings().menuIndexPersistenceEnabled, !loadFailed else { return }
        do {
            let file = try store.load()
            let pruned = bundleIDs.reduce(file) { $0.removing(bundleID: $1) }
            guard pruned != file else { return }
            try store.save(pruned.persistable(excluding: excluded))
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
