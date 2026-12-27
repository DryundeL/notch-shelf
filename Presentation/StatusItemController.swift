import AppKit
import SwiftUI
@preconcurrency import ApplicationServices

/// Собственный status item и явно включаемый эксперимент секции.
@MainActor
final class StatusItemController: NSObject, NSWindowDelegate, NSMenuDelegate {
    private let settingsStore = UserDefaultsSettingsStore()
    private var settingsModel: SettingsModel?
    /// The only display provider in the process; the shelf and the settings model subscribe to it.
    private let displays = ScreenDisplayProvider()
    private lazy var shelf = ShelfPanelController(displays: displays)
    private var settingsWindow: NSWindow?
    private let scanner = MenuBarScanner()
    private let clickForwarder = StatusItemClickForwarder()
    private var candidates: [MenuBarScanner.Candidate] = []
    private var candidatePicker: NSPopUpButton?
    private var actionStatus: NSTextField?
    private var pressButton: NSButton?
    private var pressTask: Task<Void, Never>?
    private var scanTask: Task<Void, Never>?
    private var reportWindow: NSWindow?
    private var latestReport = ""
    private let statusItem: NSStatusItem
    private var sectionMarkers: [NSStatusItem] = []
    private var dragLocalMonitor: Any?
    private var dragGlobalMonitor: Any?
    private var dragGeneration = UUID()
    private struct DragCapture {
        let item: MenuBarScanner.Candidate
        let source: CGPoint
        let frame: CGRect
    }
    private var dragTask: Task<DragCapture?, Never>?
    private var dropTask: Task<Void, Never>?
    private var applicationObservation: NSKeyValueObservation?
    private var inventoryRefreshTask: Task<Void, Never>?
    private var knownProcessIDs: Set<pid_t> = []
    /// Assigned by the menu-search wiring, which must also feed every `onMenuOpened` delivery to
    /// `menuDidOpen(pid:menu:)`. nil = an opened menu cannot be confirmed, so execution presses nothing.
    var menuOpenObserver: MenuOpenObserver?
    private var menuOpenWaiter: MenuOpenWaiter?
    /// The menu `waitForMenu` last confirmed, with the owner's windows before the press/click:
    /// `waitUntilClosed` detects closing by those windows, not by the AX element (it outlives the menu).
    private var openedMenu: (menu: AXElementRef, pid: pid_t, bundleID: String, baseline: Set<CGWindowID>)?
    /// Placeholder stored in `pressTask` while a menu-search operation runs, so every existing
    /// `pressTask == nil` guard (shelf clicks, scans, drags, selection) also sees that operation.
    private var menuSearchOperation: Task<Void, Never>?
    private lazy var menuSearch: MenuSearchController = makeMenuSearch()
    private let hotKey = GlobalHotKey()
    private let searchView = MenuSearchView(frame: .zero)
    /// The hot key Carbon currently holds for us (may differ from settings after a conflict).
    private var registeredHotKey: HotKey?
    /// Execution or «open menu» started from search; cancelled in `stop()`.
    private var searchTask: Task<Void, Never>?
    /// Reading menus exposed without opening them, after each scan.
    private var indexRefreshTask: Task<Void, Never>?
    /// bundleID → localized name, rebuilt on every scan so search does not query per keystroke.
    private var appNameCache: [String: String] = [:]
    private var indexStoreUnavailable = false
    /// Last observed Accessibility trust; a true → false transition revokes the in-memory index.
    private var menuSearchTrusted = AXIsProcessTrusted()
    /// Indexing (scans for search, menu reads, observation) is user-initiated: set by the first hot key
    /// press, or at startup when the saved index already has owners.
    private var menuSearchActivated = false
    /// The next index refresh reads every candidate (activation, settings change), not only new ones.
    private var pendingFullIndexRefresh = false
    /// Recording of a menu opened by the user; replaced by the next open, cancelled in `stop()`.
    private var menuRecordTask: Task<Void, Never>?
    /// Set while the settings recorder captures a new shortcut: the global hot key is unregistered.
    private var hotKeyRecording = false
    /// The working hot key before recording started, kept as the fallback for a conflicting new one.
    private var hotKeyBeforeRecording: HotKey?
    private func applySelection(saveSelection: Bool = true) {
        guard let model = settingsModel, !model.visibilityBusy, scanTask == nil, pressTask == nil else { return }
        model.applyHiddenApplications(saveSelection: saveSelection)
    }

    @objc private func checkAccessibility() {
        checkMenuSearchTrust()
        guard let model = settingsModel, model.visibilityBusy || model.menuBarSectionCollapsed || !model.hiddenCandidates.isEmpty else { return }
        model.requireAccessibility()
    }

    private func scheduleInventoryRefresh() {
        guard inventoryRefreshTask == nil,
              settingsWindow?.isVisible == true || (settingsModel?.settings.hiddenBundleIDs.isEmpty == false || settingsModel?.settings.menuBarSectionEnabled == true)
                || menuSearchNeedsInventory() else { return }
        inventoryRefreshTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            guard let self else { return }
            self.inventoryRefreshTask = nil
            self.refreshMenuBarItems(showReport: false, requestPermission: false)
        }
    }

    override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        statusItem.button?.title = ""
        statusItem.button?.image = Self.menuBarIcon()
        statusItem.button?.imagePosition = .imageOnly
        statusItem.button?.setAccessibilityLabel("Notch Shelf")

        shelf.onSettings = { [weak self] in self?.showSettings() }
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        statusItem.button?.toolTip = L("Приложения в шторке, настройки и выход")

        // Только явный запуск PoC; обычный запуск не создаёт разделители.
        if ProcessInfo.processInfo.arguments.contains("--section-markers-poc") {
            for title in ["│ A", "│ B"] {
                let marker = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
                marker.autosaveName = "NotchShelf.SectionMarker.\(title)"
                marker.button?.title = title
                marker.button?.setAccessibilityLabel(L("Тестовый разделитель %@", String(describing: title)))
                sectionMarkers.append(marker)
            }
        }
        let model = ensureSettingsModel()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(checkAccessibility), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        knownProcessIDs = Set(NSWorkspace.shared.runningApplications.map(\.processIdentifier))
        applicationObservation = NSWorkspace.shared.observe(\.runningApplications, options: []) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let next = Set(NSWorkspace.shared.runningApplications.map(\.processIdentifier))
                guard next != self.knownProcessIDs else { return }
                self.knownProcessIDs = next
                // While a restriction is active the model updates its allow-list in place and asks for a
                // rescan (onInventoryChanged) only when needed: a rescan here would reveal and re-hide every icon.
                guard self.settingsModel?.isVisibilityActive != true else { return }
                self.scheduleInventoryRefresh()
            }
        }
        // The model is the single in-memory source of truth; re-reading UserDefaults and decoding JSON
        // on every hover/close was a hot-path cost and could diverge from the model after a failed save.
        shelf.configureHover(settings: { [weak self] in self?.settingsModel?.settings ?? .defaults })
        configureSectionControl()
        configureMenuSearch()
        if !model.settings.hiddenBundleIDs.isEmpty || model.settings.menuBarSectionEnabled || menuSearchNeedsInventory() {
            refreshMenuBarItems(showReport: false, requestPermission: false)
        }
    }

    private func configureSectionControl() {
        removeDragMonitors()
        if settingsModel?.settings.menuBarSectionEnabled == true {
            statusItem.menu = nil
            statusItem.button?.target = self
            statusItem.button?.action = #selector(statusItemClicked)
            statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
            dragLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
                self?.handleCommandDrag(event)
                return event
            }
            dragGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
                self?.handleCommandDrag(event)
            }
        } else {
            statusItem.button?.action = nil
            let menu = NSMenu()
            menu.delegate = self
            statusItem.menu = menu
        }
        updateSectionControl()
    }

    private func updateSectionControl() {
        let hasItems = settingsModel?.settings.menuBarSectionEnabled == true && settingsModel?.availableSectionBundleIDs.isEmpty == false
        let base = Self.menuBarIcon()
        if hasItems {
            let collapsed = settingsModel?.menuBarSectionCollapsed == true
            let arrow = NSImage(systemSymbolName: collapsed ? "chevron.left" : "chevron.right", accessibilityDescription: nil)
            let image = NSImage(size: NSSize(width: 32, height: 18), flipped: false) { _ in
                base.draw(in: NSRect(x: 0, y: 0, width: 20, height: 18))
                arrow?.draw(in: NSRect(x: 23, y: 3, width: 7, height: 12))
                return true
            }
            image.isTemplate = true
            statusItem.button?.image = image
        } else { statusItem.button?.image = base }
        statusItem.button?.setAccessibilityLabel("Notch Shelf")
        statusItem.button?.toolTip = settingsModel?.settings.menuBarSectionEnabled == true
            ? L("Command-перенос влево — скрыть, вправо — вернуть. ЛКМ — группа, ПКМ — меню.")
            : L("Приложения в шторке, настройки и выход")
    }

    @objc private func statusItemClicked() {
        guard NSApplication.shared.currentEvent?.modifierFlags.contains(.command) != true, dropTask == nil else { return }
        if NSApplication.shared.currentEvent?.type == .rightMouseUp || NSApplication.shared.currentEvent?.modifierFlags.contains(.control) == true {
            let menu = NSMenu()
            menuNeedsUpdate(menu)
            guard let button = statusItem.button else { return }
            let cell = ShelfPanelController.makeDropDownCell(menu: menu)
            cell.performClick(withFrame: button.bounds, in: button)
        } else if settingsModel?.availableSectionBundleIDs.isEmpty == false { toggleSection() }
    }

    private func anchorFrame() -> CGRect? {
        guard let button = statusItem.button, let window = button.window else { return nil }
        let frame = window.convertToScreen(button.convert(button.bounds, to: nil))
        guard frame.width > 0, frame.height > 0,
              NSScreen.screens.contains(where: { $0.frame.contains(CGPoint(x: frame.midX, y: frame.midY)) }) else { return nil }
        return frame
    }

    private func appKitFrame(_ frame: CGRect) -> CGRect? {
        guard let primary = NSScreen.screens.first else { return nil }
        return CGRect(x: frame.minX, y: primary.frame.maxY - frame.maxY, width: frame.width, height: frame.height)
    }

    private func handleCommandDrag(_ event: NSEvent) {
        guard let model = settingsModel, model.settings.menuBarSectionEnabled else { return }
        if event.type == .leftMouseDown {
            dragTask?.cancel()
            dropTask?.cancel()
            dragTask = nil
            dragGeneration = UUID()
            guard event.modifierFlags.contains(.command), !model.visibilityBusy, scanTask == nil, pressTask == nil,
                  let anchor = anchorFrame() else { return }
            let source = NSEvent.mouseLocation
            guard source.y >= anchor.minY - 4, source.y <= anchor.maxY + 4, AXIsProcessTrusted() else { return }
            let generation = dragGeneration
            let scanner = self.scanner
            dragTask = Task { @MainActor [weak self] in
                let frames = await scanner.menuBarItemFrames()
                guard !Task.isCancelled, let self, self.dragGeneration == generation else { return nil }
                for item in self.candidates {
                    if let raw = frames[item.id], let frame = self.appKitFrame(raw), frame.contains(source) {
                        return DragCapture(item: item, source: source, frame: frame)
                    }
                }
                return nil
            }
        } else if event.type == .leftMouseUp, let captureTask = dragTask {
            let generation = dragGeneration
            dragTask = nil
            let scanner = self.scanner
            dropTask = Task { @MainActor [weak self] in
                defer { if self?.dragGeneration == generation { self?.dropTask = nil } }
                guard let capture = await captureTask.value, !Task.isCancelled else { return }
                // MenuBar's remote layout settles after the mouse-up event.
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
                let frames = await scanner.menuBarItemFrames()
                guard !Task.isCancelled, let self, self.dragGeneration == generation,
                      let anchor = self.anchorFrame(), let raw = frames[capture.item.id], let after = self.appKitFrame(raw),
                      let hidden = MenuBarDragPolicy.membership(source: capture.source, before: capture.frame, after: after, anchor: anchor),
                      model.setSectionMembership(bundleID: capture.item.bundleID, hidden: hidden) else { return }
                self.updateSectionControl()
                model.applyHiddenApplications(saveSelection: false, sectionCollapsed: true)
            }
        }
    }

    private func removeDragMonitors() {
        dragGeneration = UUID()
        dragTask?.cancel(); dragTask = nil
        dropTask?.cancel(); dropTask = nil
        if let monitor = dragLocalMonitor { NSEvent.removeMonitor(monitor) }
        if let monitor = dragGlobalMonitor { NSEvent.removeMonitor(monitor) }
        dragLocalMonitor = nil
        dragGlobalMonitor = nil
    }

    @objc private func toggleSection() {
        guard let model = settingsModel, model.settings.menuBarSectionEnabled,
              !model.visibilityBusy, scanTask == nil, pressTask == nil else { return }
        guard model.inventoryState == .ready else {
            showSettings()
            return
        }
        model.applyHiddenApplications(saveSelection: false, sectionCollapsed: !model.menuBarSectionCollapsed)
        if model.inventoryState == .permissionRequired { showSettings() }
    }

    /// The app icon's motif: the notch with the shelf below it. Edges sit on whole points to stay sharp at 1x.
    static func menuBarIcon() -> NSImage {
        let image = NSImage(size: NSSize(width: 20, height: 18), flipped: true) { _ in
            NSColor.black.setFill()
            let notch = NSBezierPath()
            notch.move(to: NSPoint(x: 5, y: 3))
            notch.curve(to: NSPoint(x: 6, y: 4), controlPoint: NSPoint(x: 6, y: 3))
            notch.line(to: NSPoint(x: 6, y: 5))
            notch.curve(to: NSPoint(x: 8, y: 7), controlPoint: NSPoint(x: 6, y: 7))
            notch.line(to: NSPoint(x: 12, y: 7))
            notch.curve(to: NSPoint(x: 14, y: 5), controlPoint: NSPoint(x: 14, y: 7))
            notch.line(to: NSPoint(x: 14, y: 4))
            notch.curve(to: NSPoint(x: 15, y: 3), controlPoint: NSPoint(x: 14, y: 3))
            notch.close()
            notch.fill()
            NSBezierPath(roundedRect: NSRect(x: 2, y: 9, width: 16, height: 6), xRadius: 3, yRadius: 3).fill()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Notch Shelf"
        return image
    }

    static func makeStatusMenu(applicationNames: [String], settingsTarget: AnyObject?) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let names = Array(Set(applicationNames)).sorted()
        let header = NSMenuItem(title: names.isEmpty ? L("В шторке пока нет приложений") : L("Приложения в шторке"), action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        for name in names {
            let item = NSMenuItem(title: name, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let settings = NSMenuItem(title: L("Настройки…"), action: #selector(showSettings), keyEquivalent: ",")
        settings.target = settingsTarget
        menu.addItem(settings)
        let quit = NSMenuItem(title: L("Выйти из Notch Shelf"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApplication.shared
        menu.addItem(quit)
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        shelf.close()
        let names = (settingsModel?.hiddenCandidates ?? []).map {
            NSRunningApplication(processIdentifier: $0.pid)?.localizedName ?? $0.bundleID
        }
        let contents = Self.makeStatusMenu(applicationNames: names, settingsTarget: self)
        menu.removeAllItems()
        for item in contents.items { contents.removeItem(item); menu.addItem(item) }
    }

    private func ensureSettingsModel() -> SettingsModel {
        if let settingsModel { return settingsModel }
        let model = SettingsModel(store: settingsStore, displays: displays, recovery: UserDefaultsVisibilityRecoveryStore())
        model.setMenuBarItems(candidates)
        model.onHiddenItems = { [weak self] candidates in
            guard let self else { return }
            self.updateSectionControl()
            self.shelf.setItems(candidates) { [weak self] id, click in
                guard let self else { return }
                guard self.pressTask == nil,
                      let candidate = self.candidates.first(where: { $0.id == id }),
                      let app = NSRunningApplication(processIdentifier: candidate.pid),
                      !app.isTerminated, app.bundleIdentifier == candidate.bundleID else {
                    self.shelf.cancelContextMenuRequest(L("Приложение недоступно или предыдущая операция ещё выполняется."))
                    return
                }
                guard self.settingsModel?.requireAccessibility() == true else {
                    self.showSettings()
                    return
                }
                // Option-click is meaningful to many status items: always give it to the original.
                if click.option { self.forwardClick(to: candidate, click: click); return }
                self.pressTask = Task { [weak self] in
                    guard let self else { return }
                    var menu = await self.scanner.menuSnapshot(id)
                    if menu.isEmpty {
                        // The menu may exist only while open: press the hidden item, read the menu and close it.
                        let baseline = Set(self.clickForwarder.windows().filter { $0.pid == candidate.pid }.map(\.id))
                        let opened = await self.scanner.openedMenuSnapshot(id)
                        let found: [MenuBarScanner.MenuEntry]?
                        if case .menu(let entries) = opened { found = entries } else { found = nil }
                        if case .notDelivered = opened {} else { try? await Task.sleep(for: .milliseconds(150)) }
                        let ownerOpened = !StatusItemClickPolicy.openedWindows(before: baseline, now: self.clickForwarder.windows(),
                                                                               pid: candidate.pid).isEmpty
                        let delivered: Bool
                        if case .notDelivered = opened { delivered = false } else { delivered = true }
                        switch ShelfPressFollowUp.decide(delivered: delivered, menuFound: found != nil, ownerOpenedWindows: ownerOpened) {
                        case .showMenu: menu = found ?? []
                        case .forwardClick:
                            self.pressTask = nil
                            self.forwardClick(to: candidate, click: click); return
                        case .leaveOpen:
                            self.pressTask = nil
                            self.shelf.cancelContextMenuRequest(L("Значок открыл собственное окно приложения."))
                            return
                        }
                    }
                    self.pressTask = nil
                    // No AX menu (popover, slider, custom view): the original handles the click.
                    if menu.isEmpty { self.forwardClick(to: candidate, click: click); return }
                    self.shelf.showContextMenu(menu, for: id) { [weak self] actionID in
                        guard let self, self.pressTask == nil else { return }
                        self.pressTask = Task { [weak self] in
                            guard let self else { return }
                            let result = await self.scanner.performMenuAction(actionID)
                            self.settingsModel?.visibilityMessageForActivation(result)
                            self.shelf.showActionStatus(result)
                            self.pressTask = nil
                        }
                    }
                }
            }
        }
        model.onInventoryChanged = { [weak self] in self?.scheduleInventoryRefresh() }
        model.onMenuSearchSettingsChanged = { [weak self] in self?.menuSearchSettingsChanged() }
        model.onClearMenuIndex = { [weak self] in self?.clearMenuIndex() }
        model.onHotKeyRecordingChanged = { [weak self] recording in self?.hotKeyRecordingChanged(recording) }
        settingsModel = model
        model.onSectionModeChanged = { [weak self, weak model] in
            guard let self else { return }
            model?.restoreVisibility()
            self.configureSectionControl()
            self.scheduleInventoryRefresh()
        }
        return model
    }

    /// Briefly shows the hidden owner in the menu bar, clicks its real status item and hides it
    /// again once whatever the click opened (menu, popover, panel) has closed.
    private func forwardClick(to candidate: MenuBarScanner.Candidate, click: ShelfItemClick) {
        guard pressTask == nil, let model = settingsModel else { return }
        shelf.close()
        pressTask = Task { [weak self] in
            guard let self else { return }
            let message = await self.performForwardedClick(candidate, click: click, model: model)
            model.endTemporaryReveal()
            self.pressTask = nil
            if let message {
                model.visibilityMessageForActivation(message)
                self.shelf.showActionStatus(message)
            }
        }
    }

    private func performForwardedClick(_ candidate: MenuBarScanner.Candidate, click: ShelfItemClick, model: SettingsModel) async -> String? {
        let revealError: String? = await withCheckedContinuation { continuation in
            model.revealTemporarily(candidate.bundleID) { continuation.resume(returning: $0) }
        }
        if let revealError { return revealError }
        let pid = candidate.pid
        let baseline: Set<CGWindowID>
        switch await sendForwardedClick(candidate, click: click, model: model, requireReveal: true) {
        case .success(let value): baseline = value
        case .failure(let failure): return failure.message
        }
        await waitForInteractionEnd(pid: pid, baseline: baseline) { model.revealedBundleID == candidate.bundleID }
        return nil
    }

    /// Returns once whatever a click/press opened for `pid` has closed (`StatusItemClickPolicy.isInteractionOver`),
    /// or early when `keepGoing` turns false, the process exits or the task is cancelled.
    /// Polling window metadata is cheap and runs only while this one interaction lasts.
    private func waitForInteractionEnd(pid: pid_t, baseline: Set<CGWindowID>, keepGoing: () -> Bool) async {
        let clock = ContinuousClock(), start = clock.now
        var opened = false
        while true {
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            guard keepGoing(), NSRunningApplication(processIdentifier: pid)?.isTerminated == false else { return }
            let openNow = !StatusItemClickPolicy.openedWindows(before: baseline, now: clickForwarder.windows(), pid: pid).isEmpty
            opened = opened || openNow
            if StatusItemClickPolicy.isInteractionOver(everOpened: opened, openNow: openNow, elapsed: clock.now - start) { return }
        }
    }

    /// `message` nil = cancelled silently.
    private struct ForwardFailure: Error { let message: String? }

    /// Waits for a stable layout of the item and sends one synthetic click. Does not reveal and does not
    /// end a reveal: the caller owns it. `requireReveal`: abort if the owner's temporary reveal was reset.
    private func sendForwardedClick(_ candidate: MenuBarScanner.Candidate, click: ShelfItemClick, model: SettingsModel,
                                    requireReveal: Bool) async -> Result<Set<CGWindowID>, ForwardFailure> {
        let pid = candidate.pid
        // The menu bar lays the item out asynchronously; require the same frame and target twice in a row.
        var target: (frame: CGRect, target: StatusItemClickPolicy.Target)?
        var previous: (frame: CGRect, target: StatusItemClickPolicy.Target)?
        for _ in 0..<16 {
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return .failure(ForwardFailure(message: nil)) }
            if requireReveal {
                guard model.revealedBundleID == candidate.bundleID else { return .failure(ForwardFailure(message: L("Операция отменена."))) }
            }
            guard let frame = await scanner.itemFrame(candidate.id),
                  let found = StatusItemClickPolicy.target(for: frame, pid: pid, windows: clickForwarder.windows(),
                                                           ownerAtCenter: clickForwarder.ownerPID(at: CGPoint(x: frame.midX, y: frame.midY))) else {
                previous = nil; continue
            }
            if let previous, previous.frame == frame, previous.target == found { target = (frame, found); break }
            previous = (frame, found)
        }
        guard let target else { return .failure(ForwardFailure(message: L("Значок не появился в строке меню. Возможно, ему не хватает места рядом с вырезом."))) }
        switch clickForwarder.click(itemFrame: target.frame, target: target.target, click: click) {
        case .success(let value): return .success(value)
        case .failure(.noPostEventAccess): return .failure(ForwardFailure(message: L("macOS не разрешила отправку событий. Проверьте доступ Accessibility.")))
        case .failure(.notVisible): return .failure(ForwardFailure(message: L("Значок оказался за вырезом или вне строки меню; клик не отправлен.")))
        case .failure(.eventCreation): return .failure(ForwardFailure(message: L("Не удалось создать событие клика.")))
        }
    }

    @objc func showSettings() {
        shelf.close()
        let application = NSApplication.shared
        let dockWarning = L("macOS не удалось показать значок приложения в Dock.")
        if settingsModel?.errorMessage == dockWarning { settingsModel?.errorMessage = nil }
        if application.activationPolicy() != .regular {
            let changed = application.setActivationPolicy(.regular)
            if !changed && application.activationPolicy() != .regular {
                settingsModel?.errorMessage = dockWarning
            }
        }
        if let settingsWindow {
            if settingsWindow.isMiniaturized { settingsWindow.deminiaturize(nil) }
            settingsWindow.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate(ignoringOtherApps: true)
            if settingsModel?.visibilityBusy != true { refreshMenuBarItems(showReport: false, requestPermission: false) }
            return
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 600),
                              styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = L("Notch Shelf — Настройки")
        window.isReleasedWhenClosed = false
        window.delegate = self
        let model = ensureSettingsModel()
        window.contentView = NSHostingView(rootView: SettingsView(model: model,
            scan: { [weak self] in self?.scanMenuBar() },
            showReport: { [weak self] in self?.reopenReport() },
            quit: { NSApplication.shared.terminate(nil) },
            applySelection: { [weak self] in self?.applySelection() },
            refreshInventory: { [weak self] in self?.refreshMenuBarItems(showReport: false, requestPermission: true) }))
        settingsWindow = window
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
        refreshMenuBarItems(showReport: false, requestPermission: false)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === settingsWindow else { return }
        // Demote after AppKit has removed the closing settings window.
        Task { @MainActor [weak self] in
            guard let self, let settingsWindow = self.settingsWindow,
                  !settingsWindow.isVisible, !settingsWindow.isMiniaturized else { return }
            _ = NSApplication.shared.setActivationPolicy(.accessory)
        }
    }

    @objc private func scanMenuBar() {
        refreshMenuBarItems(showReport: true, requestPermission: true)
    }

    private func refreshMenuBarItems(showReport shouldShowReport: Bool, requestPermission: Bool) {
        guard scanTask == nil, pressTask == nil else { return }
        settingsModel?.restoreVisibility(resetSection: false)
        let trusted = AXIsProcessTrusted()
        checkMenuSearchTrust()
        settingsModel?.beginInventoryRefresh(permissionGranted: trusted)
        guard trusted else {
            guard requestPermission else { return }
            let alert = NSAlert()
            alert.messageText = L("Доступ к значкам menu bar")
            alert.informativeText = L("Для чтения ролей и доступных действий значков нужен Accessibility. Снимки экрана не собираются. Содержимое меню не собирается, пока не используется поиск по меню: после первого нажатия его сочетания названия пунктов меню значков читаются и хранятся локально; индекс можно очистить или выключить, а приложения — исключить в настройках. После выдачи доступа повторите сканирование.")
            alert.addButton(withTitle: L("Запросить доступ"))
            alert.addButton(withTitle: L("Отмена"))
            if alert.runModal() == .alertFirstButtonReturn {
                let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                _ = AXIsProcessTrustedWithOptions(options)
            }
            return
        }
        let processes = NSWorkspace.shared.runningApplications
            .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && !$0.isTerminated }
            .map { MenuBarScanner.Process(pid: $0.processIdentifier, bundleID: $0.bundleIdentifier ?? "pid:\($0.processIdentifier)", name: $0.localizedName ?? L("Без названия")) }
        pressButton?.isEnabled = false
        let scanner = self.scanner
        scanTask = Task { [weak self] in
            let report = await scanner.scan(processes)
            let candidates = await scanner.availableCandidates()
            guard !Task.isCancelled, let self else { return }
            self.scanTask = nil
            self.candidates = candidates
            self.menuSearchInventoryChanged()
            self.settingsModel?.setMenuBarItems(candidates)
            self.updateSectionControl()
            if self.settingsModel?.settings.hiddenBundleIDs.isEmpty == false || self.settingsModel?.settings.menuBarSectionEnabled == true {
                self.applySelection(saveSelection: false)
            }
            if shouldShowReport { self.showReport(report) }
            else { self.latestReport = report }
        }
    }

    @objc private func pressSelectedItem() {
        guard scanTask == nil, pressTask == nil, let picker = candidatePicker,
              candidates.indices.contains(picker.indexOfSelectedItem) else { return }
        let candidate = candidates[picker.indexOfSelectedItem]
        guard let app = NSRunningApplication(processIdentifier: candidate.pid), !app.isTerminated,
              app.bundleIdentifier == candidate.bundleID else {
            actionStatus?.stringValue = L("Процесс завершён или сменился. Повторите сканирование.")
            return
        }
        pressButton?.isEnabled = false
        actionStatus?.stringValue = L("Проверка…")
        // Убираем окно диагностики, чтобы оно не закрывало чужое меню фокусом.
        reportWindow?.orderOut(nil)
        let scanner = self.scanner
        pressTask = Task { [weak self] in
            let result = await scanner.press(candidate.id)
            guard !Task.isCancelled, let self else { return }
            self.pressTask = nil
            self.pressButton?.isEnabled = true
            self.actionStatus?.stringValue = result
            self.latestReport += L("\nПРОВЕРКА %@: %@", String(describing: candidate.label), String(describing: result))
            // Не активируем окно обратно: это может закрыть открывшееся меню.
        }
    }

    @objc private func reopenReport() {
        if reportWindow == nil, !latestReport.isEmpty { showReport(latestReport); return }
        reportWindow?.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    @objc private func copyReport() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(latestReport, forType: .string)
    }

    @objc private func saveReport() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "notch-shelf-ax-report.txt"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try latestReport.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            let alert = NSAlert()
            alert.messageText = L("Не удалось сохранить отчёт")
            alert.informativeText = L("Проверьте доступ к выбранной папке и попробуйте снова.")
            alert.runModal()
        }
    }

    private func showReport(_ report: String) {
        latestReport = report
        let window = reportWindow ?? NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 480), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = L("Диагностика значков")
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 760, height: 480))
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autoresizingMask = [.width, .height]
        let text = NSTextView(frame: scroll.bounds)
        text.isEditable = false
        text.isRichText = false
        text.isSelectable = true
        text.minSize = NSSize(width: 0, height: scroll.contentSize.height)
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.isHorizontallyResizable = false
        text.textContainer?.widthTracksTextView = true
        text.textContainer?.containerSize = NSSize(width: scroll.contentSize.width, height: CGFloat.greatestFiniteMagnitude)
        text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        text.string = report
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        scroll.documentView = text
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 760, height: 480))
        scroll.frame = NSRect(x: 0, y: 115, width: 760, height: 365)
        let picker = NSPopUpButton(frame: NSRect(x: 12, y: 78, width: 420, height: 28))
        picker.addItems(withTitles: candidates.map(\.label))
        picker.autoresizingMask = [.width]
        content.addSubview(picker)
        candidatePicker = picker
        let press = NSButton(title: L("Проверить открытие"), target: self, action: #selector(pressSelectedItem))
        press.frame = NSRect(x: 445, y: 78, width: 205, height: 28)
        press.autoresizingMask = [.minXMargin]
        press.isEnabled = !candidates.isEmpty
        pressButton = press
        content.addSubview(press)
        let status = NSTextField(labelWithString: L("AXPress может выполнить действие значка. Окно скроется; вернуть: Настройки → Показать отчёт."))
        status.frame = NSRect(x: 12, y: 42, width: 736, height: 32)
        status.autoresizingMask = [.width]
        actionStatus = status
        content.addSubview(status)
        let copy = NSButton(title: L("Скопировать отчёт"), target: self, action: #selector(copyReport))
        copy.frame = NSRect(x: 12, y: 8, width: 190, height: 28)
        content.addSubview(scroll)
        content.addSubview(copy)
        let save = NSButton(title: L("Сохранить отчёт…"), target: self, action: #selector(saveReport))
        save.frame = NSRect(x: 210, y: 8, width: 190, height: 28)
        content.addSubview(save)
        window.contentView = content
        reportWindow = window
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    func stop() {
        stopMenuSearch()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        applicationObservation?.invalidate()
        applicationObservation = nil
        inventoryRefreshTask?.cancel()
        inventoryRefreshTask = nil
        shelf.stop()
        settingsModel?.stop()
        settingsModel = nil
        // Stopped last, after every subscriber has unsubscribed.
        displays.stop()
        settingsWindow?.delegate = nil
        settingsWindow?.close()
        settingsWindow = nil
        pressTask?.cancel()
        pressTask = nil
        scanTask?.cancel()
        scanTask = nil
        reportWindow?.close()
        reportWindow = nil
        latestReport = ""
        removeDragMonitors()
        for marker in sectionMarkers {
            NSStatusBar.system.removeStatusItem(marker)
        }
        sectionMarkers.removeAll()
        NSStatusBar.system.removeStatusItem(statusItem)
    }
}

/// One-shot wait for the next menu opened by `pid`; resumed at most once.
@MainActor
private final class MenuOpenWaiter {
    let pid: pid_t
    private var menu: AXElementRef?
    private var continuation: CheckedContinuation<AXElementRef?, Never>?

    init(pid: pid_t) { self.pid = pid }

    func deliver(_ opened: AXElementRef) {
        guard menu == nil else { return }
        menu = opened
        continuation?.resume(returning: opened)
        continuation = nil
    }

    /// A menu delivered before the call (e.g. while the press was in flight) is returned at once.
    func wait(timeout: Duration) async -> AXElementRef? {
        if let menu { return menu }
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            Task { @MainActor in
                try? await Task.sleep(for: timeout)
                self.timeOut()
            }
        }
    }

    private func timeOut() {
        continuation?.resume(returning: nil)
        continuation = nil
    }
}

extension StatusItemController: MenuExecutionEnvironment {
    /// Feed for `MenuOpenObserver.onMenuOpened`; only the armed waiter for that pid consumes it.
    func menuDidOpen(pid: pid_t, menu: AXUIElement) {
        guard let waiter = menuOpenWaiter, waiter.pid == pid else { return }
        waiter.deliver(AXElementRef(menu))
    }

    func beginOperation() -> Bool {
        guard pressTask == nil, scanTask == nil, dropTask == nil, settingsModel?.visibilityBusy != true else { return false }
        let token = Task<Void, Never> {}
        menuSearchOperation = token
        pressTask = token
        return true
    }

    func endOperation() {
        if let token = menuSearchOperation, pressTask == token { pressTask = nil }
        menuSearchOperation = nil
        // The execute path never calls `waitUntilClosed`; do not keep the AX menu past the operation.
        openedMenu = nil
    }

    func liveItems(bundleID: String) async -> [LiveStatusItem] { await scanner.liveItems(bundleID: bundleID) }

    func pid(for candidateID: UUID) -> pid_t? {
        guard let candidate = candidates.first(where: { $0.id == candidateID }),
              let app = NSRunningApplication(processIdentifier: candidate.pid), !app.isTerminated else { return nil }
        let bundleID = app.bundleIdentifier ?? "\(MenuIndex.pidPrefix)\(candidate.pid)"
        return bundleID == candidate.bundleID ? candidate.pid : nil
    }

    func hiddenPlace(bundleID: String) -> HiddenPlace { settingsModel?.hiddenPlace(bundleID) ?? .visible }

    func reveal(bundleID: String) async -> String? {
        guard let model = settingsModel else { return L("Выполнение недоступно.") }
        return await withCheckedContinuation { continuation in
            model.revealTemporarily(bundleID) { continuation.resume(returning: $0) }
        }
    }

    func endReveal() { settingsModel?.endTemporaryReveal() }

    func waitForMenu(of candidateID: UUID, after trigger: MenuOpenTrigger, timeout: Duration) async -> MenuOpenResult {
        guard menuOpenObserver != nil, let model = settingsModel,
              let candidate = candidates.first(where: { $0.id == candidateID }),
              pid(for: candidateID) == candidate.pid else { return .notDelivered }
        // Armed before the trigger: the notification may arrive while the press is still in flight.
        let waiter = MenuOpenWaiter(pid: candidate.pid)
        menuOpenWaiter = waiter
        defer { if menuOpenWaiter === waiter { menuOpenWaiter = nil } }
        openedMenu = nil
        let baseline: Set<CGWindowID>
        switch trigger {
        case .press:
            baseline = Set(clickForwarder.windows().filter { $0.pid == candidate.pid }.map(\.id))
            guard await scanner.pressStatusItem(candidateID) else { return .notDelivered }
        case .forwardClick:
            let revealed = model.revealedBundleID == candidate.bundleID
            guard case .success(let windows) = await sendForwardedClick(candidate, click: ShelfItemClick(), model: model,
                                                                        requireReveal: revealed) else { return .notDelivered }
            baseline = windows
        }
        // From here on the trigger reached the app: any failure is `.delivered`, never a reason to retry.
        guard !Task.isCancelled, let menu = await waiter.wait(timeout: timeout),
              await scanner.isMenu(menu, of: candidateID) else { return .delivered }
        openedMenu = (menu, candidate.pid, candidate.bundleID, baseline)
        return .opened(menu)
    }

    func perform(_ entry: MenuIndexEntry, in menu: AXElementRef) async -> MenuExecutionOutcome {
        await scanner.perform(entry, in: menu)
    }

    func waitUntilClosed(_ menu: AXElementRef) async {
        guard let opened = openedMenu, CFEqual(opened.menu.element, menu.element) else { return }
        openedMenu = nil
        await waitForInteractionEnd(pid: opened.pid, baseline: opened.baseline) {
            self.settingsModel?.revealedBundleID == opened.bundleID
        }
    }
}

// MARK: - Menu search wiring

extension StatusItemController {
    private func makeMenuSearch() -> MenuSearchController {
        let store: FileMenuIndexStore?
        do { store = try FileMenuIndexStore.production() } catch {
            store = nil
            indexStoreUnavailable = true
        }
        return MenuSearchController(store: store, source: ScannerSnapshotSource(scanner: scanner),
                                    settings: { [weak self] in self?.settingsModel?.settings ?? .defaults },
                                    appName: { [weak self] in self?.cachedAppName($0) })
    }

    /// Called once from `init`, after the settings model exists.
    fileprivate func configureMenuSearch() {
        menuSearch.environment = self
        menuSearch.onStorageErrorChanged = { [weak self] in self?.syncMenuIndexStorageError() }
        let observer = MenuOpenObserver()
        observer.onMenuOpened = { [weak self] pid, menu in self?.menuOpened(pid: pid, menu: menu) }
        menuOpenObserver = observer
        hotKey.onPressed = { [weak self] in self?.toggleMenuSearch() }
        searchView.onQueryChanged = { [weak self] query in self?.updateSearchResults(query) }
        searchView.onExecute = { [weak self] result in
            self?.runSearchOperation { await $0.execute(result) }
        }
        searchView.onOpenMenu = { [weak self] candidate in
            self?.runSearchOperation { await $0.openMenu(of: candidate) }
        }
        searchView.onCancel = { [weak self] in self?.shelf.hideSearch() }
        searchView.onRequestAccessibility = { [weak self] in self?.requestAccessibilityForSearch() }
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(runningApplicationsChanged), name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        workspace.addObserver(self, selector: #selector(runningApplicationsChanged), name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        menuSearch.loadPersisted()
        // The user already used search on an earlier launch: keep the index current from the start.
        menuSearchActivated = !menuSearch.index.owners.isEmpty
        pendingFullIndexRefresh = menuSearchActivated
        syncMenuIndexStorageError()
        applyHotKeyRegistration()
        updateMenuObservation()
    }

    /// Teardown on main, before the settings model (which the index save reads) is released.
    fileprivate func stopMenuSearch() {
        searchTask?.cancel()
        searchTask = nil
        indexRefreshTask?.cancel()
        indexRefreshTask = nil
        menuRecordTask?.cancel()
        menuRecordTask = nil
        hotKey.onPressed = nil
        hotKey.unregister()
        registeredHotKey = nil
        menuOpenObserver?.onMenuOpened = nil
        menuOpenObserver?.stopAll()
        menuSearch.flushPendingSave()
    }

    fileprivate func menuSearchNeedsInventory() -> Bool {
        settingsModel?.settings.menuSearchEnabled == true && menuSearchActivated && AXIsProcessTrusted()
    }

    /// First use: start scanning, observing and a full read of the current icons.
    private func activateMenuSearch() {
        guard !menuSearchActivated else { return }
        menuSearchActivated = true
        pendingFullIndexRefresh = true
        updateMenuObservation()
        if candidates.isEmpty { scheduleInventoryRefresh() } else { startIndexRefresh() }
    }

    // MARK: Trust

    /// Detects loss and return of Accessibility. Loss stops observing and empties the in-memory index
    /// (the file stays); return reloads the file and rescans.
    @discardableResult
    fileprivate func checkMenuSearchTrust() -> Bool {
        let trusted = AXIsProcessTrusted()
        guard trusted != menuSearchTrusted else { return trusted }
        menuSearchTrusted = trusted
        if trusted {
            menuSearch.loadPersisted()
            syncMenuIndexStorageError()
            updateMenuObservation()
            scheduleInventoryRefresh()
        } else {
            indexRefreshTask?.cancel()
            indexRefreshTask = nil
            menuRecordTask?.cancel()
            menuRecordTask = nil
            menuOpenObserver?.stopAll()
            menuSearch.accessibilityRevoked()
            if shelf.isSearching { searchView.showAccessibilityRequired() }
        }
        return trusted
    }

    private func requestAccessibilityForSearch() {
        shelf.close()
        // Shows the system prompt that leads to Privacy & Security → Accessibility.
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        showSettings()
    }

    // MARK: Observation and indexing

    @objc private func runningApplicationsChanged() { updateMenuObservation() }

    /// Observes only pids of scanned, still running owners, and only while search is on and trusted.
    private func updateMenuObservation() {
        guard let observer = menuOpenObserver else { return }
        guard settingsModel?.settings.menuSearchEnabled == true, menuSearchActivated, menuSearchTrusted, AXIsProcessTrusted() else {
            observer.stopAll()
            return
        }
        observer.observe(pids: Set(candidates.compactMap { pid(for: $0.id) }))
    }

    fileprivate func menuSearchInventoryChanged() {
        var names: [String: String] = [:]
        for candidate in candidates where names[candidate.bundleID] == nil {
            if let name = NSRunningApplication(processIdentifier: candidate.pid)?.localizedName { names[candidate.bundleID] = name }
        }
        appNameCache = names
        updateMenuObservation()
        startIndexRefresh()
    }

    /// After a process change only new or unindexed icons are read; see `pendingFullIndexRefresh`.
    private func startIndexRefresh() {
        indexRefreshTask?.cancel()
        indexRefreshTask = nil
        guard settingsModel?.settings.menuSearchEnabled == true, menuSearchActivated, menuSearchTrusted else { return }
        let full = pendingFullIndexRefresh
        pendingFullIndexRefresh = false
        let controller = menuSearch
        indexRefreshTask = Task { [weak self] in
            await controller.refreshFromCandidates(onlyNewOrUnindexed: !full)
            guard !Task.isCancelled, let self else { return }
            self.indexRefreshTask = nil
            self.refreshVisibleSearch()
        }
    }

    /// Feeds the execution waiter first, then records the menu if it belongs to a scanned status item.
    private func menuOpened(pid: pid_t, menu: AXUIElement) {
        menuDidOpen(pid: pid, menu: menu)
        guard let settings = settingsModel?.settings, settings.menuSearchEnabled, menuSearchActivated, menuSearchTrusted else { return }
        let excluded = Set(settings.menuIndexExcludedBundleIDs)
        // Excluded owners are dropped before any AX read.
        let owners = candidates.filter { $0.pid == pid && !excluded.contains($0.bundleID) && self.pid(for: $0.id) == pid }
        guard !owners.isEmpty else { return }
        let ref = AXElementRef(menu)
        let scanner = self.scanner
        menuRecordTask?.cancel()
        menuRecordTask = Task { [weak self] in
            for owner in owners {
                guard await scanner.isMenu(ref, of: owner.id) else { continue }
                let entries = await scanner.indexSnapshot(menu: ref)
                guard !Task.isCancelled, let self, !entries.isEmpty, self.menuSearchTrusted,
                      self.settingsModel?.settings.menuSearchEnabled == true else { return }
                self.menuSearch.record(bundleID: owner.bundleID, item: owner.identity, entries: entries)
                self.refreshVisibleSearch()
                return
            }
        }
    }

    // MARK: Settings

    fileprivate func menuSearchSettingsChanged() {
        menuSearch.settingsChanged()
        syncMenuIndexStorageError()
        applyHotKeyRegistration()
        updateMenuObservation()
        if settingsModel?.settings.menuSearchEnabled == true {
            refreshVisibleSearch()
            if menuSearchActivated {
                pendingFullIndexRefresh = true
                if candidates.isEmpty { scheduleInventoryRefresh() } else { startIndexRefresh() }
            }
        } else {
            indexRefreshTask?.cancel()
            indexRefreshTask = nil
            shelf.hideSearch()
        }
    }

    /// Clearing also ends activation: indexing stays off until the next hot key press, so the index
    /// does not refill by itself right after «Очистить индекс».
    fileprivate func clearMenuIndex() {
        menuSearchActivated = false
        pendingFullIndexRefresh = false
        indexRefreshTask?.cancel()
        indexRefreshTask = nil
        menuRecordTask?.cancel()
        menuRecordTask = nil
        updateMenuObservation()
        menuSearch.clear()
        syncMenuIndexStorageError()
        refreshVisibleSearch()
    }

    /// Registers the configured hot key. On failure the previous working one is restored if possible;
    /// the settings show why the configured one is not active.
    private func applyHotKeyRegistration() {
        guard let model = settingsModel, !hotKeyRecording else { return }
        let settings = model.settings
        guard settings.menuSearchEnabled else {
            hotKey.unregister()
            registeredHotKey = nil
            hotKeyBeforeRecording = nil
            model.menuSearchStatus = nil
            return
        }
        let wanted = settings.menuSearchHotKey
        if registeredHotKey == wanted, model.menuSearchStatus == nil { return }
        let previous = registeredHotKey ?? hotKeyBeforeRecording
        hotKeyBeforeRecording = nil
        do {
            try hotKey.register(wanted)
            registeredHotKey = wanted
            model.menuSearchStatus = nil
        } catch {
            // `register` already unregistered the previous hot key.
            registeredHotKey = nil
            model.menuSearchStatus = (error as? GlobalHotKey.RegistrationError) == .conflict
                ? L("Сочетание занято другим приложением.")
                : L("Не удалось зарегистрировать сочетание клавиш.")
            if let previous, previous != wanted, (try? hotKey.register(previous)) != nil { registeredHotKey = previous }
        }
    }

    /// The recorder must receive the current shortcut too, so the global hot key is off while it records.
    fileprivate func hotKeyRecordingChanged(_ recording: Bool) {
        guard recording != hotKeyRecording else { return }
        if recording {
            hotKeyBeforeRecording = registeredHotKey
            hotKey.unregister()
            registeredHotKey = nil
            hotKeyRecording = true
        } else {
            hotKeyRecording = false
            applyHotKeyRegistration()
        }
    }

    private func syncMenuIndexStorageError() {
        guard let model = settingsModel else { return }
        if let error = menuSearch.storageError {
            model.menuIndexStorageError = Self.menuIndexStorageMessage(error)
        } else if indexStoreUnavailable, model.settings.menuIndexPersistenceEnabled {
            model.menuIndexStorageError = L("Папка для файла индекса меню недоступна. Индекс хранится только в памяти.")
        } else {
            model.menuIndexStorageError = nil
        }
    }

    static func menuIndexStorageMessage(_ error: MenuIndexStoreError) -> String {
        switch error {
        case .unreadable:
            return L("Файл индекса меню повреждён или не читается. Он оставлен без изменений; «Очистить индекс» удалит его.")
        case .unsupportedVersion:
            return L("Файл индекса меню создан другой версией приложения. Он оставлен без изменений; «Очистить индекс» удалит его.")
        case .insecurePermissions:
            return L("У файла индекса меню небезопасные права доступа, он не прочитан. «Очистить индекс» удалит его.")
        case .writeFailed:
            return L("Не удалось записать или удалить файл индекса меню.")
        }
    }

    // MARK: Search panel

    private func toggleMenuSearch() {
        if shelf.isSearching { shelf.hideSearch(); return }
        guard settingsModel?.settings.menuSearchEnabled == true else { return }
        guard checkMenuSearchTrust() else {
            // No scanning without Accessibility: only the explanation.
            searchView.showAccessibilityRequired()
            shelf.showSearch(searchView)
            return
        }
        searchView.reset()
        updateSearchResults("")
        shelf.showSearch(searchView)
        activateMenuSearch()
    }

    private func refreshVisibleSearch() {
        guard shelf.isSearching, menuSearchTrusted else { return }
        updateSearchResults(searchView.query)
    }

    private func updateSearchResults(_ query: String) {
        let results = menuSearch.search(query)
        let unindexed = menuSearch.unindexedOwners()
        var names: [String: String] = [:]
        for bundleID in Set(results.map(\.bundleID) + unindexed.map(\.bundleID)) {
            if let name = cachedAppName(bundleID) { names[bundleID] = name }
        }
        searchView.show(results: results, unindexed: unindexed, appNames: names)
    }

    private func cachedAppName(_ bundleID: String) -> String? {
        if let name = appNameCache[bundleID] { return name }
        // Owners known only from the saved index: resolve once per scan cycle.
        let name = MenuSearchController.runningAppName(bundleID) ?? bundleID
        appNameCache[bundleID] = name
        return name
    }

    /// Closes search first so the target menu is not covered, then runs one operation at a time.
    private func runSearchOperation(_ operation: @escaping @MainActor (MenuSearchController) async -> String) {
        guard searchTask == nil else {
            shelf.showActionStatus(L("Предыдущая операция ещё выполняется."))
            return
        }
        shelf.hideSearch()
        let controller = menuSearch
        searchTask = Task { [weak self] in
            let message = await operation(controller)
            guard !Task.isCancelled, let self else { return }
            self.searchTask = nil
            self.shelf.showActionStatus(message)
        }
    }
}
