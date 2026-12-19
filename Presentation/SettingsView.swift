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

    private var menuSearchSection: some View {
        Section(L("Поиск по меню")) {
            Toggle(L("Поиск по меню"), isOn: Binding(
                get: { model.settings.menuSearchEnabled },
                set: { value in model.update { $0.menuSearchEnabled = value } }))
            LabeledContent(L("Сочетание клавиш"), value: model.settings.menuSearchHotKey.displayString)
            Button(recordingHotKey ? L("Нажмите сочетание… (Esc — отмена)") : L("Записать сочетание")) {
                recordingHotKey ? stopRecording() : startRecording()
            }
            Toggle(L("Сохранять индекс между запусками"), isOn: Binding(
                get: { model.settings.menuIndexPersistenceEnabled },
                set: { value in model.update { $0.menuIndexPersistenceEnabled = value } }))
            Button(L("Очистить индекс")) { model.onClearMenuIndex?() }
            let excludable = Set(model.menuBarItems.map(\.bundleID)).union(model.settings.menuIndexExcludedBundleIDs).sorted()
            if excludable.isEmpty {
                Text(L("Список приложений появится после сканирования значков.")).font(.caption)
            } else {
                Text(L("Исключить из индекса:")).font(.caption)
            }
            ForEach(excludable, id: \.self) { bundleID in
                Toggle(bundleID, isOn: Binding(
                    get: { model.settings.menuIndexExcludedBundleIDs.contains(bundleID) },
                    set: { excluded in model.update {
                        $0.menuIndexExcludedBundleIDs.removeAll { $0 == bundleID }
                        if excluded { $0.menuIndexExcludedBundleIDs.append(bundleID) }
                    } }))
            }
            if let status = model.menuSearchStatus { Text(status).font(.caption).foregroundStyle(.red) }
            if let storage = model.menuIndexStorageError { Text(storage).font(.caption).foregroundStyle(.red) }
        }
    }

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

    var body: some View {
        Form {
            Section(L("Общие")) {
                Picker(L("Язык приложения"), selection: $language) {
                    Text(L("Как в macOS")).tag("system")
                    Text("Русский").tag("ru")
                    Text("English").tag("en")
                }
                Text(L("Изменение языка применяется после перезапуска приложения.")).font(.caption)
                Toggle(L("Запускать при входе"), isOn: Binding(
                    get: { model.loginItemStatus.isRegistered },
                    set: { model.setLaunchAtLogin($0) }))
                if model.loginItemStatus == .requiresApproval {
                    Text(L("Автозапуск зарегистрирован, но требуется разрешение в системных настройках."))
                        .font(.caption)
                    Button(L("Открыть объекты входа")) { model.openLoginItemSettings() }
                } else if model.loginItemStatus == .notFound {
                    Text(L("macOS пока не находит службу автозапуска. Попробуйте включить её; при отказе будет показан код ошибки.")).font(.caption)
                }
            }
            Section(L("Оформление")) {
                Picker(L("Положение панели"), selection: Binding(
                    get: { model.settings.defaultDisplayMode },
                    set: { value in model.update { $0.defaultDisplayMode = value } })) {
                    Text(L("Автоматически")).tag(ShelfSettings.DisplayMode.automatic)
                    Text(L("Под значком")).tag(ShelfSettings.DisplayMode.floating)
                }
                Toggle(L("Анимация панели"), isOn: Binding(
                    get: { model.settings.animationsEnabled },
                    set: { value in model.update { $0.animationsEnabled = value } }))
                Stepper(L("Длительность: %@ мс", String(describing: model.settings.animationDurationMs)), value: Binding(
                    get: { model.settings.animationDurationMs },
                    set: { value in model.update { $0.animationDurationMs = value } }), in: 1...1000, step: 10)
                    .disabled(!model.settings.animationsEnabled)
            }
            Section(L("Дисплеи")) {
                ForEach(model.displays, id: \.runtimeID) { display in
                    if let key = display.profileKey, model.displays.filter({ $0.profileKey == key }).count == 1 {
                        Picker(display.name, selection: Binding(
                            get: { model.settings.perDisplayModes[key]?.rawValue ?? "inherit" },
                            set: { value in model.update { $0.perDisplayModes[key] = ShelfSettings.DisplayMode(rawValue: value) } })) {
                            Text(L("Общее положение")).tag("inherit")
                            Text(L("Автоматически")).tag("automatic")
                            if display.hasNotch { Text(L("Под вырезом")).tag("notch") }
                            Text(L("Под значком")).tag("floating")
                            Text(L("Минимальный")).tag("minimal")
                        }
                    } else {
                        LabeledContent(display.name, value: L("Под значком — профиль недоступен"))
                    }
                }
                Text(L("Минимальный режим открывает настройки без панели. Изменения применяются при следующем клике по значку."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section(L("Режим строки меню")) {
                Toggle(L("Разрешить скрытие через Command-перетаскивание"), isOn: Binding(
                    get: { model.settings.menuBarSectionEnabled },
                    set: { value in model.update { $0.menuBarSectionEnabled = value } }))
                Text(L("Удерживая Command, перенесите значок влево от NotchShelf, чтобы добавить его в скрываемую группу, или вправо, чтобы убрать. ЛКМ раскрывает группу, ПКМ открывает меню. Стрелка появляется только для непустой группы."))
                    .font(.caption)
            }
            Section(L("Приложения в шторке")) {
                Text(L("Выберите приложения, которые нужно убрать из строки меню. Их значки будут доступны в шторке."))
                    .font(.caption)
                if model.visibilityPausedAfterCrash {
                    Text(L("Предыдущий сеанс завершился некорректно. Значки оставлены видимыми; для продолжения нажмите «Применить выбор»."))
                        .font(.caption)
                }
                if let refreshInventory {
                    Button(model.inventoryState == .permissionRequired ? L("Разрешить доступ и найти приложения…") : L("Обновить список приложений"), action: refreshInventory)
                        .disabled(model.inventoryState == .scanning || model.visibilityBusy)
                }
                switch model.inventoryState {
                case .scanning:
                    ProgressView(L("Ищем значки в строке меню…"))
                case .permissionRequired:
                    Text(L("Нужен доступ Accessibility. После выдачи разрешения список обновится при возвращении в настройки."))
                        .font(.caption)
                case .empty:
                    Text(L("Доступных для открытия значков не найдено. Проверьте Accessibility для установленной копии Notch Shelf и обновите список. Подробности — в отчёте диагностики."))
                        .font(.caption)
                case .notLoaded:
                    Text(L("Нажмите «Обновить список приложений».")).font(.caption)
                case .ready:
                    Text(L("Доступных значков: %@", String(describing: model.menuBarItems.count))).font(.caption)
                }
                ForEach(Array(Set(model.menuBarItems.map(\.bundleID)).union(model.pendingHiddenBundleIDs)).sorted(), id: \.self) { bundleID in
                    let item = model.menuBarItems.first(where: { $0.bundleID == bundleID })
                        Toggle(isOn: Binding(
                            get: { model.pendingHiddenBundleIDs.contains(bundleID) },
                            set: { if $0 && model.iconAvailableBundleIDs.contains(bundleID) { model.pendingHiddenBundleIDs.insert(bundleID) } else { model.pendingHiddenBundleIDs.remove(bundleID) } })) {
                            VStack(alignment: .leading) {
                                Text(item.flatMap { NSRunningApplication(processIdentifier: $0.pid)?.localizedName } ?? L("%@ — не найдено", String(describing: bundleID)))
                                if !model.iconAvailableBundleIDs.contains(bundleID) {
                                    Text(L("Значок недоступен — скрытие отключено")).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }.disabled(model.visibilityBusy || !model.iconAvailableBundleIDs.contains(bundleID) || bundleID.hasPrefix("com.apple.") || bundleID == Bundle.main.bundleIdentifier)
                }
                Text(L("Скрыть можно только приложения, для которых найден значок в ресурсах владельца, без записи экрана. Если значок недоступен или неоднозначен, приложение остаётся в строке меню. Динамические состояния пока не синхронизируются."))
                    .font(.caption)
                Button(L("Применить выбор")) { if let applySelection { applySelection() } else { model.applyHiddenApplications() } }
                    .disabled(model.visibilityBusy || model.inventoryState != .ready)
                Button(L("Вернуть все значки")) { model.revealAll() }
                Text(model.visibilityMessage).font(.caption)
            }
            menuSearchSection
            Section(L("Диагностика")) {
                Button(L("Сканировать значки…"), action: scan)
                Button(L("Показать отчёт"), action: showReport)
            }
            Section {
                Button(L("Выйти из Notch Shelf"), action: quit)
            }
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
        .formStyle(.grouped)
        .frame(minWidth: 500, minHeight: 420)
        .alert(L("Не удалось применить изменение"), isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } })) {
                Button("OK") { model.errorMessage = nil }
            } message: {
                Text(model.errorMessage ?? "")
            }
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
