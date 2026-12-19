import SwiftUI
import ApplicationServices

@MainActor
final class SettingsModel: ObservableObject {
    @Published private(set) var settings: ShelfSettings
    @Published var errorMessage: String?
    @Published private(set) var displays: [DisplaySnapshot] = []
    /// Shared with the shelf and owned by the app; nil in tests that do not need displays.
    private let displayProvider: (any DisplayProvider)?
    private var displayObserver: UUID?
    @Published private(set) var loginItemStatus: LoginItemStatus
    private let loginItem: any LoginItemService
    @Published private(set) var menuBarItems: [MenuBarScanner.Candidate] = []
    @Published var selectedMenuBarItem: UUID?
    enum InventoryState: Equatable { case notLoaded, scanning, permissionRequired, ready, empty }
    @Published private(set) var inventoryState: InventoryState = .notLoaded

    func beginInventoryRefresh(permissionGranted: Bool) {
        inventoryState = permissionGranted ? .scanning : .permissionRequired
        if !permissionGranted {
            requestedSectionCollapsed = false
            setMenuBarItems([])
            inventoryState = .permissionRequired
        }
    }
    @Published private(set) var visibilityMessage = L("Выберите обнаруженный значок после сканирования.")
    @Published private(set) var visibilityBusy = false
    @Published private(set) var hiddenCandidates: [MenuBarScanner.Candidate] = []
    @Published var pendingHiddenBundleIDs: Set<String> = []
    @Published private(set) var iconAvailableBundleIDs: Set<String> = []
    private let resourceIcons = MenuBarResourceIconProvider()
    private let iconAvailability: ((MenuBarScanner.Candidate) -> Bool)?
    private let accessibilityTrusted: () -> Bool
    @Published private(set) var visibilityNeedsExplicitRetry = false
    @Published private(set) var menuBarSectionCollapsed = false
    private var requestedSectionCollapsed = false
    private let nativeVisibility: any NativeVisibilityService
    private let installedApplication: () -> Bool
    private let runningProcesses: () -> [MenuBarScanner.Process]
    private let recovery: (any VisibilityRecoveryStore)?
    @Published private(set) var visibilityPausedAfterCrash: Bool
    private var visibilityGeneration = UUID()
    private var inventoryObservation: NSKeyValueObservation?
    /// Owners the confirmed restriction targets (shelf + collapsed row), including ones not running now.
    private var appliedSelection: Set<String> = []
    /// Processes the confirmed allow-list was computed from.
    private var appliedPIDs: Set<pid_t> = []
    private var reconciling = false
    private var reconcileAgain = false
    private var reconcileForced = false
    /// Hidden owner shown in the menu bar for the duration of one forwarded click.
    private(set) var revealedBundleID: String?

    /// A restriction is applied or being applied; process changes are handled here, not by a full rescan.
    var isVisibilityActive: Bool { visibilityBusy || !appliedSelection.isEmpty }
    var onHiddenItems: (([MenuBarScanner.Candidate]) -> Void)?
    var onInventoryChanged: (() -> Void)?
    var onSectionModeChanged: (() -> Void)?
    /// Fired after menu search enable/hot key/persistence/exclusions were saved.
    var onMenuSearchSettingsChanged: (() -> Void)?
    var onClearMenuIndex: (() -> Void)?
    /// true while the hot key recorder captures a shortcut (the global hot key must not fire then).
    var onHotKeyRecordingChanged: ((Bool) -> Void)?
    /// Hot key conflict or index storage problems; set by the search coordinator.
    @Published var menuSearchStatus: String?
    @Published var menuIndexStorageError: String?
    private let store: any SettingsStore

    init(store: any SettingsStore, displays displayProvider: (any DisplayProvider)? = nil, loginItem: any LoginItemService = SystemLoginItemService(), recovery: (any VisibilityRecoveryStore)? = nil,
         iconAvailability: ((MenuBarScanner.Candidate) -> Bool)? = nil,
         accessibilityTrusted: @escaping () -> Bool = { AXIsProcessTrusted() },
         nativeVisibility: any NativeVisibilityService = SystemNativeVisibility(),
         installedApplication: @escaping () -> Bool = { Bundle.main.bundleURL.path.hasPrefix("/Applications/") },
         runningProcesses: @escaping () -> [MenuBarScanner.Process] = {
             NSWorkspace.shared.runningApplications.map { .init(pid: $0.processIdentifier, bundleID: $0.bundleIdentifier ?? "", name: $0.localizedName ?? "") }
         }) {
        self.displayProvider = displayProvider
        self.nativeVisibility = nativeVisibility
        self.installedApplication = installedApplication
        self.runningProcesses = runningProcesses
        self.accessibilityTrusted = accessibilityTrusted
        self.iconAvailability = iconAvailability
        self.recovery = recovery
        visibilityPausedAfterCrash = recovery?.requiresRecovery ?? false
        self.loginItem = loginItem
        loginItemStatus = loginItem.status
        self.store = store
        settings = store.load()
        pendingHiddenBundleIDs = Set(settings.hiddenBundleIDs)
        displays = displayProvider?.snapshots ?? []
        displayObserver = displayProvider?.addObserver { [weak self] in self?.displays = $0 }
    }

    func refreshLoginItem() { loginItemStatus = loginItem.status }

    func openLoginItemSettings() { loginItem.openSettings() }

    func setLaunchAtLogin(_ enabled: Bool) {
        refreshLoginItem()
        guard enabled != loginItemStatus.isRegistered else { return }
        do {
            try loginItem.setEnabled(enabled)
            refreshLoginItem()
            update { $0.launchAtLogin = loginItemStatus.isRegistered }
        } catch {
            refreshLoginItem()
            let failure = error as NSError
            errorMessage = L("Не удалось изменить автозапуск (%@, код %@). Проверьте раздел «Объекты входа» в системных настройках.", String(describing: failure.domain), String(describing: failure.code))
        }
    }

    func visibilityMessageForActivation(_ result: String) { visibilityMessage = result }

    func setMenuBarItems(_ items: [MenuBarScanner.Candidate]) {
        restoreVisibility(resetSection: false)
        let previousSelection = selectedMenuBarItem
        menuBarItems = items
        refreshIconAvailability()
        selectedMenuBarItem = items.contains(where: { $0.id == previousSelection }) ? previousSelection : items.first?.id
        inventoryState = items.isEmpty ? .empty : .ready
    }

    private func refreshIconAvailability() {
        resourceIcons.invalidate()
        iconAvailableBundleIDs = Set(menuBarItems.filter { item in
            if let iconAvailability { return iconAvailability(item) }
            guard let app = NSRunningApplication(processIdentifier: item.pid),
                  app.bundleIdentifier == item.bundleID, let url = app.bundleURL else { return false }
            return resourceIcons.image(bundleID: item.bundleID, bundleURL: url) != nil
        }.map(\.bundleID))
        let unsupported = Set(menuBarItems.map(\.bundleID)).subtracting(iconAvailableBundleIDs)
        pendingHiddenBundleIDs.subtract(unsupported)
    }

    /// Resets the model's visibility state. `keepingRestriction` leaves the system restriction in force
    /// for a caller that replaces it right away: dropping it first flashes hidden icons into the menu bar.
    func restoreVisibility(resetSection: Bool = true, keepingRestriction: Bool = false) {
        if resetSection { requestedSectionCollapsed = false }
        visibilityGeneration = UUID()
        inventoryObservation?.invalidate()
        inventoryObservation = nil
        appliedSelection = []
        appliedPIDs = []
        reconciling = false
        reconcileAgain = false
        reconcileForced = false
        revealedBundleID = nil
        hiddenCandidates = []
        menuBarSectionCollapsed = false
        visibilityBusy = false
        // The shelf keeps its buttons until the replacement is confirmed or fails (full restore).
        guard !keepingRestriction else { return }
        nativeVisibility.restore()
        recovery?.clear()
        onHiddenItems?([])
        visibilityMessage = L("Ограничение снято. Значки возвращены в системную строку.")
    }

    func revealAll() {
        restoreVisibility()
        update { $0.hiddenBundleIDs = []; $0.menuBarSectionBundleIDs = [] }
        if settings.hiddenBundleIDs.isEmpty { pendingHiddenBundleIDs = [] }
    }

    var availableSectionBundleIDs: Set<String> {
        NativeVisibilityPolicy.sectionBundleIDs(
            discovered: Set(menuBarItems.map(\.bundleID)).intersection(settings.menuBarSectionBundleIDs),
            shelf: Set(settings.hiddenBundleIDs), own: Bundle.main.bundleIdentifier ?? "")
    }

    @discardableResult
    func setSectionMembership(bundleID: String, hidden: Bool) -> Bool {
        guard settings.menuBarSectionEnabled, !visibilityBusy,
              menuBarItems.contains(where: { $0.bundleID == bundleID }),
              !bundleID.hasPrefix("com.apple."), bundleID != Bundle.main.bundleIdentifier,
              !settings.hiddenBundleIDs.contains(bundleID) else { return false }
        var ids = Set(settings.menuBarSectionBundleIDs)
        guard ids.contains(bundleID) != hidden else { return false }
        if hidden { ids.insert(bundleID) } else { ids.remove(bundleID) }
        update { $0.menuBarSectionBundleIDs = ids.sorted() }
        return Set(settings.menuBarSectionBundleIDs) == ids
    }

    @discardableResult
    func requireAccessibility() -> Bool {
        guard accessibilityTrusted() else {
            visibilityNeedsExplicitRetry = true
            beginInventoryRefresh(permissionGranted: false)
            visibilityMessage = L("Доступ Accessibility потерян. Значки возвращены. После выдачи доступа обновите список и нажмите «Применить выбор».")
            return false
        }
        return true
    }

    func applyHiddenApplications(saveSelection: Bool = true, sectionCollapsed: Bool? = nil) {
        guard !visibilityBusy else { return }
        if !saveSelection && sectionCollapsed == nil && (visibilityPausedAfterCrash || visibilityNeedsExplicitRetry) { return }
        guard requireAccessibility() else { return }
        guard inventoryState == .ready else {
            visibilityMessage = L("Нужен свежий список и разрешение Accessibility."); return
        }
        guard installedApplication() else {
            visibilityMessage = L("Запустите установленную копию из /Applications/NotchShelf.app."); return
        }
        refreshIconAvailability()
        let unsupported = Set(menuBarItems.map(\.bundleID)).subtracting(iconAvailableBundleIDs)
        let desired = (saveSelection ? pendingHiddenBundleIDs : Set(settings.hiddenBundleIDs)).subtracting(unsupported)
        let apps = runningProcesses()
        let live = menuBarItems.filter { item in
            desired.contains(item.bundleID) && iconAvailableBundleIDs.contains(item.bundleID) && apps.contains { $0.pid == item.pid && $0.bundleID == item.bundleID }
        }
        let selected = Set(live.map(\.bundleID))
        let collapseSection = settings.menuBarSectionEnabled && (sectionCollapsed ?? requestedSectionCollapsed)
        let own = Bundle.main.bundleIdentifier ?? ""
        let liveOwners = Set(menuBarItems.filter { item in
            apps.contains { $0.pid == item.pid && $0.bundleID == item.bundleID }
        }.map(\.bundleID))
        let sectionOwners = collapseSection ? NativeVisibilityPolicy.sectionBundleIDs(discovered: liveOwners.intersection(settings.menuBarSectionBundleIDs), shelf: Set(desired), own: own) : []
        let allSelected = selected.union(sectionOwners)
        // Every early exit below reveals everything, as before; only a valid replacement keeps the restriction.
        func revealEverything() {
            restoreVisibility(resetSection: false)
            requestedSectionCollapsed = collapseSection
        }
        guard !allSelected.isEmpty else {
            revealEverything()
            if saveSelection || desired != Set(settings.hiddenBundleIDs) { update { $0.hiddenBundleIDs = desired.sorted() } }
            return
        }
        guard !own.isEmpty,
              let allowed = NativeVisibilityPolicy.allowedBundleIDs(
                running: apps.map(\.bundleID).filter { !$0.isEmpty }, selected: allSelected, own: own) else {
            revealEverything()
            visibilityMessage = L("Некорректный выбор приложений. Обновите список."); return
        }
        var next = settings
        next.hiddenBundleIDs = desired.sorted()
        next.menuBarSectionBundleIDs.removeAll { desired.contains($0) }
        guard next.isValid else {
            revealEverything()
            visibilityMessage = L("Список приложений некорректен или превышает лимит 128."); return
        }
        // Swap in place (NSHNativeVisibility activates the new restriction before dropping the old one).
        restoreVisibility(resetSection: false, keepingRestriction: true)
        requestedSectionCollapsed = collapseSection
        visibilityGeneration = UUID()
        let generation = visibilityGeneration
        visibilityBusy = true
        visibilityMessage = L("Применяем выбор…")
        inventoryObservation = NSWorkspace.shared.observe(\.runningApplications, options: []) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self, self.visibilityGeneration == generation else { return }
                self.runningApplicationsDidChange()
            }
        }
        let committedSettings = next
        recovery?.markActive()
        nativeVisibility.hide(withAllowedBundleIDs: allowed) { [weak self] message in
            Task { @MainActor [weak self] in
                guard let self, self.visibilityGeneration == generation else { return }
                guard self.requireAccessibility() else { return }
                if let message {
                    self.restoreVisibility()
                    self.visibilityNeedsExplicitRetry = true
                    self.visibilityMessage = message
                    return
                }
                if saveSelection || committedSettings.hiddenBundleIDs != self.settings.hiddenBundleIDs {
                    do { try self.store.save(committedSettings); self.settings = committedSettings }
                    catch {
                        self.restoreVisibility()
                        self.visibilityNeedsExplicitRetry = true
                        self.errorMessage = L("Не удалось сохранить выбор. Значки возвращены в строку меню.")
                        return
                    }
                }
                self.visibilityBusy = false
                self.visibilityPausedAfterCrash = false
                self.visibilityNeedsExplicitRetry = false
                self.hiddenCandidates = live
                self.menuBarSectionCollapsed = !sectionOwners.isEmpty
                self.onHiddenItems?(live)
                self.visibilityMessage = L("Приложений в шторке: %@. Наведите курсор на вырез или нажмите NS.", String(describing: selected.count))
                if !sectionOwners.isEmpty { self.visibilityMessage = L("Строка свёрнута: %@ приложений. Шторка: %@.", String(describing: sectionOwners.count), String(describing: selected.count)) }
                self.appliedSelection = allSelected
                self.appliedPIDs = Set(apps.map(\.pid))
                // Processes may have changed while the system was confirming.
                self.runningApplicationsDidChange()
            }
        }
    }

    /// Keeps the restriction in force while unrelated apps launch or quit, instead of revealing
    /// every hidden icon, rescanning and hiding again (the visible flicker). The allow-list is
    /// replaced in place; a newly launched unrelated app becomes visible as soon as it is allowed.
    /// Only a (re)launch of a hidden owner needs a rescan, because its new status items must be discovered.
    func runningApplicationsDidChange() { reconcile(force: false, completion: nil) }

    /// Shows one hidden owner in the menu bar so a click can reach its real status item.
    /// The restriction stays in force for every other owner and is swapped without a gap.
    /// `completion` is called exactly once: nil when the owner is visible, otherwise the reason.
    func revealTemporarily(_ bundleID: String, completion: @escaping @MainActor (String?) -> Void) {
        guard !appliedSelection.isEmpty, !visibilityBusy, !reconciling, revealedBundleID == nil,
              hiddenCandidates.contains(where: { $0.bundleID == bundleID }) else {
            completion(L("Предыдущая операция ещё выполняется.")); return
        }
        revealedBundleID = bundleID
        reconcile(force: true) { [weak self] message in
            if message != nil, self?.revealedBundleID == bundleID { self?.revealedBundleID = nil }
            completion(message)
        }
    }

    /// Where a menu bar owner is hidden right now. A selected owner without a live shelf item (e.g.
    /// relaunched, not rescanned yet) is reported as `.shelf`: `revealTemporarily` then refuses it.
    func hiddenPlace(_ bundleID: String) -> HiddenPlace {
        if hiddenCandidates.contains(where: { $0.bundleID == bundleID }) { return .shelf }
        guard appliedSelection.contains(bundleID) else { return .visible }
        return settings.menuBarSectionBundleIDs.contains(bundleID) ? .section : .shelf
    }

    /// Hides the temporarily shown owner again. Safe to call after a reset: then it does nothing.
    func endTemporaryReveal() {
        guard revealedBundleID != nil else { return }
        revealedBundleID = nil
        guard !appliedSelection.isEmpty else { return }
        if reconciling { reconcileAgain = true; reconcileForced = true; return }
        reconcile(force: true, completion: nil)
    }

    /// Bundle IDs the menu bar may show: everything except hidden owners; a revealed owner is allowed.
    private func allowList(running: [String]) -> [String]? {
        let own = Bundle.main.bundleIdentifier ?? ""
        var selected = appliedSelection.intersection(running)
        if let revealedBundleID { selected.remove(revealedBundleID) }
        guard selected.isEmpty else {
            return NativeVisibilityPolicy.allowedBundleIDs(running: running, selected: selected, own: own)
        }
        // The revealed owner was the only hidden one: keep the assertion (no flash on re-hide) but allow all.
        guard revealedBundleID != nil, !own.isEmpty, running.count <= 512 else { return nil }
        return Array(Set(running).union([own])).sorted()
    }

    private func reconcile(force: Bool, completion: (@MainActor (String?) -> Void)?) {
        guard !appliedSelection.isEmpty, !visibilityBusy else { completion?(L("Ограничение не активно.")); return }
        if reconciling {
            reconcileAgain = true
            reconcileForced = reconcileForced || force
            completion?(L("Предыдущая операция ещё выполняется."))
            return
        }
        let apps = runningProcesses()
        let pids = Set(apps.map(\.pid))
        guard force || pids != appliedPIDs else { completion?(nil); return }
        let ownerLaunched = apps.contains { !appliedPIDs.contains($0.pid) && appliedSelection.contains($0.bundleID) }
        let running = apps.map(\.bundleID).filter { !$0.isEmpty }
        guard !ownerLaunched, let allowed = allowList(running: running) else {
            restoreVisibility(resetSection: false)
            onInventoryChanged?()
            completion?(L("Список приложений изменился. Значки возвращены."))
            return
        }
        let generation = visibilityGeneration
        reconciling = true
        nativeVisibility.hide(withAllowedBundleIDs: allowed) { [weak self] message in
            Task { @MainActor [weak self] in
                guard let self, self.visibilityGeneration == generation else {
                    completion?(L("Операция отменена.")); return
                }
                self.reconciling = false
                if let message {
                    self.restoreVisibility()
                    self.visibilityNeedsExplicitRetry = true
                    self.visibilityMessage = message
                    completion?(message)
                    return
                }
                self.appliedPIDs = pids
                let live = self.hiddenCandidates.filter { pids.contains($0.pid) }
                if live.count != self.hiddenCandidates.count {
                    self.hiddenCandidates = live
                    self.onHiddenItems?(live)
                }
                completion?(nil)
                if self.reconcileAgain {
                    let forced = self.reconcileForced
                    self.reconcileAgain = false
                    self.reconcileForced = false
                    self.reconcile(force: forced, completion: nil)
                }
            }
        }
    }

    func stop() {
        restoreVisibility()
        if let displayObserver { displayProvider?.removeObserver(displayObserver) }
        displayObserver = nil
    }

    func update(_ change: (inout ShelfSettings) -> Void) {
        let previousSectionMode = settings.menuBarSectionEnabled
        let previous = settings
        var next = settings
        change(&next)
        do {
            try store.save(next)
            settings = next
            errorMessage = nil
            if next.menuBarSectionEnabled != previousSectionMode { onSectionModeChanged?() }
            if next.menuSearchEnabled != previous.menuSearchEnabled || next.menuSearchHotKey != previous.menuSearchHotKey ||
                next.menuIndexPersistenceEnabled != previous.menuIndexPersistenceEnabled ||
                next.menuIndexExcludedBundleIDs != previous.menuIndexExcludedBundleIDs { onMenuSearchSettingsChanged?() }
        } catch SettingsStoreError.unsupportedVersion {
            errorMessage = L("Настройки созданы другой версией приложения. Изменения не сохранены, исходные данные оставлены без изменений.")
        } catch {
            errorMessage = L("Не удалось сохранить настройки. Изменение отменено.")
        }
    }
}

@MainActor
struct SettingsView: View {
    @AppStorage("shelf.language") private var language = "system"
    @ObservedObject var model: SettingsModel
    let scan: () -> Void
    let showReport: () -> Void
    let quit: () -> Void
    var applySelection: (() -> Void)? = nil
    var refreshInventory: (() -> Void)? = nil

    @State private var recordingHotKey = false
    @State private var hotKeyMonitor: Any?
    @State private var recordingWindow: NSWindow?
    @State private var pane: SettingsPane = .shelf

    private func startRecording() {
        stopRecording()
        recordingHotKey = true
        model.onHotKeyRecordingChanged?(true)
        let window = NSApp.keyWindow
        recordingWindow = window
        hotKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard let window, event.window === window else { return event }
            if event.keyCode == 53 { stopRecording(); return nil }
            let modifiers = HotKeyFormatter.carbonModifiers(from: event.modifierFlags)
            guard modifiers != 0 else { return nil }
            let candidate = HotKey(keyCode: UInt32(event.keyCode), carbonModifiers: modifiers)
            if candidate.isValid { model.update { $0.menuSearchHotKey = candidate } }
            stopRecording()
            return nil
        }
    }

    private func stopRecording() {
        if let hotKeyMonitor { NSEvent.removeMonitor(hotKeyMonitor) }
        hotKeyMonitor = nil
        recordingWindow = nil
        let wasRecording = recordingHotKey
        recordingHotKey = false
        if wasRecording { model.onHotKeyRecordingChanged?(false) }
    }

    // MARK: Building blocks

    /// Name of an application as people know it; the bundle ID only when nothing better is known.
    private func appName(_ bundleID: String) -> String {
        if let item = model.menuBarItems.first(where: { $0.bundleID == bundleID }),
           let name = NSRunningApplication(processIdentifier: item.pid)?.localizedName { return name }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        }
        return bundleID
    }

    private func appRow(_ bundleID: String, note: String? = nil) -> some View {
        HStack(spacing: 10) {
            AppIconView(bundleID: bundleID)
            VStack(alignment: .leading, spacing: 1) {
                Text(appName(bundleID))
                if let note { Text(note).font(.caption).foregroundStyle(.secondary) }
            }
        }
        .help(bundleID)
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .foregroundStyle(.orange).font(.callout).fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Shelf

    private var shelfTab: some View {
        Form {
            Section {
                if model.visibilityPausedAfterCrash {
                    warning(L("Прошлый запуск завершился с ошибкой, поэтому все значки сейчас на месте. Нажмите «Применить выбор», чтобы снова спрятать отмеченные."))
                }
                inventoryStatus
                let bundleIDs = Array(Set(model.menuBarItems.map(\.bundleID)).union(model.pendingHiddenBundleIDs)).sorted {
                    appName($0).localizedCaseInsensitiveCompare(appName($1)) == .orderedAscending
                }
                ForEach(bundleIDs, id: \.self) { bundleID in
                    let available = model.iconAvailableBundleIDs.contains(bundleID)
                    let found = model.menuBarItems.contains { $0.bundleID == bundleID }
                    Toggle(isOn: Binding(
                        get: { model.pendingHiddenBundleIDs.contains(bundleID) },
                        set: { if $0 && available { model.pendingHiddenBundleIDs.insert(bundleID) } else { model.pendingHiddenBundleIDs.remove(bundleID) } })) {
                        appRow(bundleID, note: !found ? L("Сейчас не запущено") : (available ? nil : L("Нельзя спрятать: не удалось найти его значок")))
                    }
                    .disabled(model.visibilityBusy || !available || bundleID.hasPrefix("com.apple.") || bundleID == Bundle.main.bundleIdentifier)
                }
            } header: {
                Label(L("Что спрятать в шторку"), systemImage: "eye.slash")
            } footer: {
                hint(L("Отмеченные значки исчезнут из строки меню и появятся в шторке — она открывается, когда вы наводите курсор на вырез экрана."))
            }
            Section {
                HStack {
                    Button {
                        if let applySelection { applySelection() } else { model.applyHiddenApplications() }
                    } label: { Label(L("Применить выбор"), systemImage: "checkmark") }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.visibilityBusy || model.inventoryState != .ready)
                    .help(L("Спрятать отмеченные значки и вернуть остальные"))
                    Button { model.revealAll() } label: { Label(L("Вернуть все значки"), systemImage: "arrow.uturn.backward") }
                        .help(L("Показать все значки в строке меню, ничего не прятать"))
                    Spacer()
                    if model.visibilityBusy { ProgressView().controlSize(.small) }
                }
                if !model.visibilityMessage.isEmpty {
                    Label(model.visibilityMessage, systemImage: "info.circle").font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } footer: {
                hint(L("Спрятать можно не каждое приложение: NotchShelf должен найти картинку его значка. Системные значки Apple остаются на месте."))
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder private var inventoryStatus: some View {
        HStack(alignment: .firstTextBaseline) {
            switch model.inventoryState {
            case .scanning:
                ProgressView().controlSize(.small)
                Text(L("Ищем значки в строке меню…")).foregroundStyle(.secondary)
            case .permissionRequired:
                Label(L("Нужно разрешение «Универсальный доступ», чтобы видеть значки других приложений."), systemImage: "lock.shield")
                    .fixedSize(horizontal: false, vertical: true)
            case .empty:
                Label(L("Значки не найдены. Проверьте разрешение «Универсальный доступ» и обновите список."), systemImage: "questionmark.circle")
                    .fixedSize(horizontal: false, vertical: true)
            case .notLoaded:
                Label(L("Список приложений ещё не загружен."), systemImage: "list.bullet")
            case .ready:
                Label(L("Найдено приложений: %@", String(describing: Set(model.menuBarItems.map(\.bundleID)).count)), systemImage: "checkmark.circle")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if let refreshInventory {
                if model.inventoryState == .permissionRequired {
                    Button(L("Разрешить…"), action: refreshInventory).buttonStyle(.borderedProminent)
                        .disabled(model.visibilityBusy)
                } else {
                    Button(action: refreshInventory) { Label(L("Обновить"), systemImage: "arrow.clockwise") }
                        .disabled(model.inventoryState == .scanning || model.visibilityBusy)
                        .help(L("Заново найти значки в строке меню"))
                }
            }
        }
    }

    // MARK: Appearance

    private var appearanceTab: some View {
        Form {
            Section {
                Picker(selection: Binding(
                    get: { model.settings.defaultDisplayMode },
                    set: { value in model.update { $0.defaultDisplayMode = value } })) {
                    Text(L("Под вырезом, если он есть")).tag(ShelfSettings.DisplayMode.automatic)
                    Text(L("Под значком NotchShelf")).tag(ShelfSettings.DisplayMode.floating)
                } label: { Label(L("Где открывать шторку"), systemImage: "rectangle.topthird.inset.filled") }
                LabeledContent {
                    HStack(spacing: 8) {
                        Image(systemName: "circle.fill").foregroundStyle(.secondary).help(L("Плотнее"))
                        Slider(value: Binding(
                            get: { Double(model.settings.bubbleTransparencyPercent) },
                            set: { value in model.update { $0.bubbleTransparencyPercent = Int(value.rounded()) } }),
                               in: 0...80, step: 10)
                        Image(systemName: "circle.dotted").foregroundStyle(.secondary).help(L("Прозрачнее"))
                        Text("\(model.settings.bubbleTransparencyPercent)%").monospacedDigit().frame(width: 40, alignment: .trailing)
                    }
                } label: { Label(L("Прозрачность фона"), systemImage: "drop.halffull") }
            } header: {
                Label(L("Шторка"), systemImage: "capsule")
            } footer: {
                hint(L("Прозрачность 0% — как у системных панелей macOS. Значки и текст всегда остаются чёткими. Изменения видны при следующем открытии шторки."))
            }
            Section {
                Toggle(isOn: Binding(
                    get: { model.settings.animationsEnabled },
                    set: { value in model.update { $0.animationsEnabled = value } })) {
                    Label(L("Плавное появление"), systemImage: "wand.and.stars")
                }
                Stepper(value: Binding(
                    get: { model.settings.animationDurationMs },
                    set: { value in model.update { $0.animationDurationMs = value } }), in: 1...1000, step: 10) {
                    Label(L("Длительность: %@ мс", String(describing: model.settings.animationDurationMs)), systemImage: "timer")
                }
                .disabled(!model.settings.animationsEnabled)
            } header: {
                Label(L("Анимация"), systemImage: "sparkles")
            } footer: {
                hint(L("Чем меньше миллисекунд, тем быстрее. Если в macOS включено «Уменьшить движение», анимации не будет."))
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Menu search

    private var menuSearchTab: some View {
        Form {
            Section {
                Toggle(isOn: Binding(
                    get: { model.settings.menuSearchEnabled },
                    set: { value in model.update { $0.menuSearchEnabled = value } })) {
                    Label(L("Включить поиск по меню"), systemImage: "power")
                }
                LabeledContent {
                    HStack(spacing: 8) {
                        Text(recordingHotKey ? L("Нажмите сочетание…") : model.settings.menuSearchHotKey.displayString)
                            .font(.system(.body, design: .rounded).weight(.medium))
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.15)))
                        Button(recordingHotKey ? L("Отмена") : L("Изменить")) {
                            recordingHotKey ? stopRecording() : startRecording()
                        }
                        .help(L("Нажмите «Изменить», затем нужное сочетание с ⌘, ⌥, ⌃ или ⇧. Esc — отмена."))
                    }
                } label: { Label(L("Сочетание клавиш"), systemImage: "keyboard") }
                if let status = model.menuSearchStatus { warning(status) }
            } header: {
                Label(L("Поиск по меню"), systemImage: "magnifyingglass")
            } footer: {
                hint(L("Нажмите сочетание клавиш и начните печатать: NotchShelf найдёт нужный пункт в меню значков строки меню — даже спрятанных в шторку."))
            }
            Section {
                Toggle(isOn: Binding(
                    get: { model.settings.menuIndexPersistenceEnabled },
                    set: { value in model.update { $0.menuIndexPersistenceEnabled = value } })) {
                    Label(L("Помнить меню после перезапуска"), systemImage: "clock.arrow.circlepath")
                }
                Button(role: .destructive) { model.onClearMenuIndex?() } label: {
                    Label(L("Забыть все запомненные меню"), systemImage: "trash")
                }
                if let storage = model.menuIndexStorageError { warning(storage) }
            } header: {
                Label(L("Память"), systemImage: "internaldrive")
            } footer: {
                hint(L("Названия пунктов меню хранятся только на этом Mac."))
            }
            Section {
                let excludable = Set(model.menuBarItems.map(\.bundleID)).union(model.settings.menuIndexExcludedBundleIDs).sorted {
                    appName($0).localizedCaseInsensitiveCompare(appName($1)) == .orderedAscending
                }
                if excludable.isEmpty {
                    hint(L("Приложения появятся здесь после поиска значков на вкладке «Шторка»."))
                }
                ForEach(excludable, id: \.self) { bundleID in
                    Toggle(isOn: Binding(
                        get: { model.settings.menuIndexExcludedBundleIDs.contains(bundleID) },
                        set: { excluded in model.update {
                            $0.menuIndexExcludedBundleIDs.removeAll { $0 == bundleID }
                            if excluded { $0.menuIndexExcludedBundleIDs.append(bundleID) }
                        } })) { appRow(bundleID) }
                }
            } header: {
                Label(L("Не искать в этих приложениях"), systemImage: "hand.raised")
            } footer: {
                hint(L("Меню отмеченных приложений не читается и не сохраняется."))
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Displays

    private var displaysTab: some View {
        Form {
            Section {
                ForEach(model.displays, id: \.runtimeID) { display in
                    let icon = display.hasNotch ? "laptopcomputer" : "display"
                    if let key = display.profileKey, model.displays.filter({ $0.profileKey == key }).count == 1 {
                        Picker(selection: Binding(
                            get: { model.settings.perDisplayModes[key]?.rawValue ?? "inherit" },
                            set: { value in model.update { $0.perDisplayModes[key] = ShelfSettings.DisplayMode(rawValue: value) } })) {
                            Text(L("Как на вкладке «Вид»")).tag("inherit")
                            Text(L("Под вырезом, если он есть")).tag("automatic")
                            if display.hasNotch { Text(L("Всегда под вырезом")).tag("notch") }
                            Text(L("Под значком NotchShelf")).tag("floating")
                            Text(L("Не показывать шторку")).tag("minimal")
                        } label: { Label(display.name, systemImage: icon) }
                    } else {
                        LabeledContent { Text(L("Под значком NotchShelf")).foregroundStyle(.secondary) } label: {
                            Label(display.name, systemImage: icon)
                        }
                        .help(L("Этот экран нельзя надёжно отличить от другого такого же, поэтому для него нет своей настройки."))
                    }
                }
            } header: {
                Label(L("Шторка на каждом экране"), systemImage: "display.2")
            } footer: {
                hint(L("«Не показывать шторку» — клик по значку NotchShelf на этом экране открывает настройки. Изменения применяются при следующем открытии."))
            }
        }
        .formStyle(.grouped)
    }

    // MARK: General

    private var generalTab: some View {
        Form {
            Section {
                Toggle(isOn: Binding(
                    get: { model.loginItemStatus.isRegistered },
                    set: { model.setLaunchAtLogin($0) })) {
                    Label(L("Запускать при входе в систему"), systemImage: "power.circle")
                }
                if model.loginItemStatus == .requiresApproval {
                    warning(L("Автозапуск нужно разрешить в системных настройках."))
                    Button(L("Открыть объекты входа")) { model.openLoginItemSettings() }
                } else if model.loginItemStatus == .notFound {
                    hint(L("macOS пока не находит службу автозапуска. Попробуйте включить её; при отказе будет показан код ошибки."))
                }
                Picker(selection: $language) {
                    Text(L("Как в macOS")).tag("system")
                    Text("Русский").tag("ru")
                    Text("English").tag("en")
                } label: { Label(L("Язык приложения"), systemImage: "globe") }
            } footer: {
                hint(L("Новый язык включится после перезапуска NotchShelf."))
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Advanced

    private var advancedTab: some View {
        Form {
            Section {
                Toggle(isOn: Binding(
                    get: { model.settings.menuBarSectionEnabled },
                    set: { value in model.update { $0.menuBarSectionEnabled = value } })) {
                    Label(L("Прятать значки перетаскиванием с ⌘"), systemImage: "command")
                }
            } header: {
                Label(L("Сворачиваемая группа в строке меню"), systemImage: "menubar.rectangle")
            } footer: {
                hint(L("Удерживая ⌘, перетащите значок левее NotchShelf — он попадёт в группу, которая сворачивается кликом по NotchShelf. Перетащите правее — значок вернётся. Правый клик по NotchShelf открывает его меню."))
            }
            Section {
                Button(action: scan) { Label(L("Проверить значки строки меню…"), systemImage: "waveform.path.ecg") }
                Button(action: showReport) { Label(L("Показать отчёт"), systemImage: "doc.text.magnifyingglass") }
            } header: {
                Label(L("Диагностика"), systemImage: "stethoscope")
            } footer: {
                hint(L("Пригодится, если какой-то значок не прячется или не открывается из шторки."))
            }
            Section {
                Button(role: .destructive, action: quit) { Label(L("Выйти из Notch Shelf"), systemImage: "xmark.circle") }
            }
        }
        .formStyle(.grouped)
    }

    var body: some View {
        NavigationSplitView {
            List(SettingsPane.allCases, selection: $pane) { pane in
                Label(pane.title, systemImage: pane.icon).tag(pane)
            }
            .navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 240)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            Group {
                switch pane {
                case .shelf: shelfTab
                case .appearance: appearanceTab
                case .search: menuSearchTab
                case .displays: displaysTab
                case .general: generalTab
                case .advanced: advancedTab
                }
            }
            .navigationTitle(pane.title)
        }
        .onAppear { model.refreshLoginItem() }
        .onDisappear { stopRecording() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
            if recordingHotKey, note.object as? NSWindow === recordingWindow { stopRecording() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { note in
            if recordingHotKey, note.object as? NSWindow === recordingWindow { stopRecording() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshLoginItem()
            if model.inventoryState == .permissionRequired && AXIsProcessTrusted() { refreshInventory?() }
        }
        .frame(minWidth: 760, minHeight: 520)
        .alert(L("Не удалось применить изменение"), isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } })) {
                Button("OK") { model.errorMessage = nil }
            } message: {
                Text(model.errorMessage ?? "")
            }
    }
}

/// Sections of the settings window, in sidebar order.
enum SettingsPane: String, CaseIterable, Identifiable {
    case shelf, appearance, search, displays, general, advanced
    var id: Self { self }
    var title: String {
        switch self {
        case .shelf: L("Шторка")
        case .appearance: L("Вид")
        case .search: L("Поиск")
        case .displays: L("Дисплеи")
        case .general: L("Основное")
        case .advanced: L("Дополнительно")
        }
    }
    var icon: String {
        switch self {
        case .shelf: "tray.full"
        case .appearance: "paintbrush"
        case .search: "magnifyingglass"
        case .displays: "display.2"
        case .general: "gearshape"
        case .advanced: "wrench.and.screwdriver"
        }
    }
}

/// Icon of an installed application, or a generic app icon.
private struct AppIconView: View {
    let bundleID: String
    var body: some View {
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        let image = url.map { NSWorkspace.shared.icon(forFile: $0.path) } ?? NSWorkspace.shared.icon(for: .application)
        Image(nsImage: image).resizable().interpolation(.high).frame(width: 22, height: 22)
    }
}

enum HotKeyFormatter {
    static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var result: UInt32 = 0
        if flags.contains(.command) { result |= 0x0100 }
        if flags.contains(.shift) { result |= 0x0200 }
        if flags.contains(.option) { result |= 0x0800 }
        if flags.contains(.control) { result |= 0x1000 }
        return result
    }
}
