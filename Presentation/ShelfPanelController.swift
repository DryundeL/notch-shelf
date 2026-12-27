import AppKit
import QuartzCore

@MainActor
final class ShelfPanelController: NSObject, NSWindowDelegate {
    var onSettings: (() -> Void)?
    /// Shared and owned by the caller; this controller only subscribes.
    private let displays: any DisplayProvider
    private var displayObserver: UUID?
    private let applicationNotifications: NotificationCenter
    private let workspaceNotifications: NotificationCenter
    private(set) var isHoverSuspended = false
    private var panel: ShelfPanel?
    private var state = ShelfState()
    private var transitionID = UUID()
    private var expandedHoverFrame: CGRect?
    /// Invisible strip over the gap between the notch trigger and the bubble: the pointer counts as inside.
    private var hoverBridge: CGRect?
    private weak var contentContainer: NSView?
    private weak var bubbleView: ShelfBubbleView?
    /// Room around the bubble for its shadow and the spring overshoot, so neither is clipped by the window edge.
    private static let shadowPadding: CGFloat = 24
    /// Hysteresis for pointer exit: crossing the seam between trigger and panel must not collapse the shelf.
    private static let hoverExitGrace: Duration = .milliseconds(120)
    private var localMonitor: Any?
    private var globalMonitor: Any?
    private weak var anchorButton: NSStatusBarButton?
    private var dismissArmed = false
    private var dismissGeneration = 0
    private var hoverWindows: [NSPanel] = []
    private var hoverSettings: (() -> ShelfSettings)?
    private var hoverCloseTask: Task<Void, Never>?
    private var openedByHover = false
    private var contextMenuActive = false
    private var pendingContextMenu: (entries: [MenuBarScanner.MenuEntry], id: UUID, perform: (UUID) -> Void)?
    private var activationTimeout: Task<Void, Never>?
    /// Search mode: the panel accepts key status, hover-close is off, Esc/click outside/losing key close it.
    private(set) var isSearching = false
    private weak var searchView: MenuSearchView?
    /// The app that was frontmost when search started; refocused when search is dismissed explicitly.
    private var focusToRestore: NSRunningApplication?
    private static let searchBodySize = CGSize(width: 460, height: 320)

    func cancelContextMenuRequest(_ message: String) {
        pendingContextMenu = nil
        activationTimeout?.cancel()
        contextMenuActive = false
        showActionStatus(message)
        scheduleHoverClose()
    }

    @objc private func applicationActivated() {
        guard let pending = pendingContextMenu else { return }
        pendingContextMenu = nil
        activationTimeout?.cancel()
        showContextMenu(pending.entries, for: pending.id, perform: pending.perform)
    }
    private var contextAction: ((UUID) -> Void)?
    private weak var actionStatusLabel: NSTextField?

    func showActionStatus(_ message: String) {
        actionStatusLabel?.stringValue = message
        actionStatusLabel?.toolTip = message
    }
    private let resourceIcons = MenuBarResourceIconProvider()

    func configureHover(settings: @escaping () -> ShelfSettings) {
        hoverSettings = settings
        rebuildHoverWindows()
    }

    private func rebuildHoverWindows() {
        hoverCloseTask?.cancel()
        hoverWindows.forEach { $0.orderOut(nil) }
        hoverWindows.removeAll()
        guard !isHoverSuspended, !items.isEmpty, let settings = hoverSettings?() else { return }
        for screen in NSScreen.screens {
            guard let id = ScreenDisplayProvider.runtimeID(of: screen),
                  let snapshot = displays.snapshots.first(where: { $0.runtimeID == id }),
                  DisplayProfilePolicy.mode(for: snapshot, among: displays.snapshots, settings: settings) != .minimal else { continue }
            let hasNotch = snapshot.hasNotch
            let left = screen.auxiliaryTopLeftArea?.maxX
            let right = screen.auxiliaryTopRightArea?.minX
            guard let frame = HoverGeometry.trigger(screen: screen.frame, safeTop: hasNotch ? screen.safeAreaInsets.top : 0,
                notchLeft: left, notchRight: right) else { continue }
            let trigger = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            trigger.isOpaque = false
            trigger.backgroundColor = .clear
            trigger.hasShadow = false
            trigger.hidesOnDeactivate = false
            trigger.level = .statusBar
            trigger.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            let view = ShelfHoverView(frame: CGRect(origin: .zero, size: frame.size))
            view.virtualNotch = !hasNotch
            view.toolTip = L("Notch Shelf — наведите для открытия")
            view.setAccessibilityLabel(L("Открыть Notch Shelf"))
            view.onEnter = { [weak self] in
                guard let self, !self.isHoverSuspended, !self.isSearching, let settings = self.hoverSettings?(),
                      !self.items.isEmpty else { return }
                self.hoverCloseTask?.cancel()
                let sameScreen = self.panel?.isVisible == true && self.panel?.screen == screen
                if sameScreen && self.state.phase != .closing { return }
                // A closing shelf on this screen reverses from its current shape instead of restarting.
                if !sameScreen { self.close(animated: false) }
                self.present(on: snapshot, sourceX: snapshot.frame.midX, anchor: nil, settings: settings, hover: true)
            }
            view.onExit = { [weak self] in self?.scheduleHoverClose() }
            trigger.contentView = view
            trigger.orderFrontRegardless()
            hoverWindows.append(trigger)
        }
    }

    private func scheduleHoverClose() {
        guard openedByHover, !contextMenuActive else { return }
        hoverCloseTask?.cancel()
        hoverCloseTask = Task { @MainActor [weak self] in
            // Let the adjacent tracking area receive mouseEntered before checking.
            do { try await Task.sleep(for: Self.hoverExitGrace) } catch { return }
            guard !Task.isCancelled, let self, self.openedByHover, !self.contextMenuActive else { return }
            let pointer = NSEvent.mouseLocation
            var insideBubble = false
            if let window = self.panel, let background = self.bubbleView {
                insideBubble = background.containsShelfPoint(background.convert(window.convertPoint(fromScreen: pointer), from: nil))
            }
            switch ShelfHoverExitPolicy.decide(pointer: pointer, opening: self.state.phase == .opening,
                                               expanded: self.expandedHoverFrame, bridge: self.hoverBridge,
                                               insideBubble: insideBubble,
                                               insideTrigger: self.hoverWindows.contains { $0.frame.contains(pointer) }) {
            case .keep: return
            case .recheck: self.scheduleHoverClose()
            case .close: self.close()
            }
        }
    }
    private var items: [MenuBarScanner.Candidate] = []
    private var activateItem: ((UUID, ShelfItemClick) -> Void)?
    private weak var itemsDocument: NSView?
    private weak var itemsScroll: NSScrollView?
    /// One button per item, in order. Rebuilt only when the list changes; opening just lays them out.
    private(set) var itemButtons: [ShelfItemButton] = []
    var isPanelPrepared: Bool { panel != nil }

    func setItems(_ candidates: [MenuBarScanner.Candidate], activate: @escaping (UUID, ShelfItemClick) -> Void) {
        contextMenuActive = false
        resourceIcons.invalidate()
        items = candidates
        activateItem = activate
        // Creating the window and looking icons up on disk takes several frames: do it now, not under the pointer.
        if panel == nil && !items.isEmpty { panel = makePanel() } else { rebuildItemButtons() }
        rebuildHoverWindows()
    }

    private func rebuildItemButtons() {
        itemButtons.forEach { $0.removeFromSuperview() }
        itemButtons = []
        guard let document = itemsDocument else { return }
        for (index, item) in items.enumerated() {
            let button = ShelfItemButton(title: "", target: self, action: #selector(activateShelfItem(_:)))
            button.tag = index
            let application = NSRunningApplication(processIdentifier: item.pid)
            button.title = String((application?.localizedName ?? item.bundleID).prefix(4))
            button.font = .systemFont(ofSize: 10, weight: .medium)
            button.attributedTitle = NSAttributedString(string: button.title, attributes: [
                .foregroundColor: NSColor.labelColor, .font: NSFont.systemFont(ofSize: 10, weight: .medium)])
            button.contentTintColor = .labelColor
            if application?.bundleIdentifier == item.bundleID, let url = application?.bundleURL,
               let image = resourceIcons.image(bundleID: item.bundleID, bundleURL: url) {
                button.image = image
                button.imageScaling = .scaleProportionallyDown
                button.imagePosition = .imageOnly
            } else { button.imagePosition = .noImage }
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.isBordered = false
            button.bezelStyle = .regularSquare
            button.toolTip = item.label
            button.setAccessibilityLabel(item.label)
            document.addSubview(button)
            itemButtons.append(button)
        }
        layoutItemButtons()
    }

    private func layoutItemButtons() {
        itemsScroll?.isHidden = items.isEmpty || isSearching
        guard let document = itemsDocument else { return }
        let width = max(44, itemsScroll?.contentSize.width ?? 388)
        let frames = BubbleIconGrid.frames(itemCount: items.count, width: width)
        let height = max(44, (frames.map(\.maxY).max() ?? 42) + 2)
        document.setFrameSize(NSSize(width: width, height: height))
        for (button, frame) in zip(itemButtons, frames) { button.frame = frame }
        let visibleHeight = itemsScroll?.contentSize.height ?? height
        document.scroll(NSPoint(x: 0, y: max(0, height - visibleHeight)))
    }

    @objc private func activateShelfItem(_ sender: NSButton) {
        guard items.indices.contains(sender.tag) else { return }
        // Read before activation: the click kind is forwarded to the original item as is.
        let click = ShelfItemClick.current()
        hoverCloseTask?.cancel()
        contextMenuActive = true
        showActionStatus(L("Открываем меню…"))
        NSApplication.shared.activate(ignoringOtherApps: true)
        activateItem?(items[sender.tag].id, click)
    }

    func showContextMenu(_ entries: [MenuBarScanner.MenuEntry], for id: UUID, perform: @escaping (UUID) -> Void) {
        guard panel?.isVisible == true else { cancelContextMenuRequest(""); return }
        if !NSApplication.shared.isActive {
            pendingContextMenu = (entries, id, perform)
            activationTimeout?.cancel()
            activationTimeout = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                self?.cancelContextMenuRequest(L("macOS не активировала окно для показа меню."))
            }
            NSApplication.shared.activate(ignoringOtherApps: true)
            return
        }
        defer { contextMenuActive = false; scheduleHoverClose() }
        guard panel?.isVisible == true, let index = items.firstIndex(where: { $0.id == id }),
              let button = itemButtons.first(where: { $0.tag == index }) else { return }
        contextAction = perform
        showActionStatus("")
        defer { contextAction = nil }
        let menu = makeContextMenu(entries)
        if menu.items.isEmpty {
            let message = NSMenuItem(title: L("Приложение не предоставляет меню для шторки"), action: nil, keyEquivalent: "")
            message.isEnabled = false
            menu.addItem(message)
        }
        let cell = Self.makeDropDownCell(menu: menu)
        cell.performClick(withFrame: button.bounds, in: button)
    }

    static func makeDropDownCell(menu: NSMenu) -> NSPopUpButtonCell {
        let cell = NSPopUpButtonCell(textCell: "", pullsDown: true)
        cell.preferredEdge = .minY
        cell.arrowPosition = .noArrow
        cell.isBordered = false
        // A pull-down reserves its first item for the closed control's title.
        menu.insertItem(NSMenuItem(title: "", action: nil, keyEquivalent: ""), at: 0)
        cell.menu = menu
        cell.altersStateOfSelectedItem = false
        return cell
    }

    func makeContextMenu(_ entries: [MenuBarScanner.MenuEntry]) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for entry in entries {
            if entry.separator { menu.addItem(.separator()); continue }
            let item = NSMenuItem(title: entry.title, action: entry.actionID == nil ? nil : #selector(performContextAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = entry.actionID?.uuidString
            item.isEnabled = entry.enabled
            item.state = entry.checked ? .on : .off
            if !entry.children.isEmpty { item.submenu = makeContextMenu(entry.children) }
            menu.addItem(item)
        }
        return menu
    }

    @objc private func performContextAction(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? String, let id = UUID(uuidString: value) else { return }
        contextAction?(id)
    }

    init(displays: any DisplayProvider, applicationNotifications: NotificationCenter = .default,
         workspaceNotifications: NotificationCenter = NSWorkspace.shared.notificationCenter) {
        self.displays = displays
        self.applicationNotifications = applicationNotifications
        self.workspaceNotifications = workspaceNotifications
        super.init()
        applicationNotifications.addObserver(self, selector: #selector(applicationActivated), name: NSApplication.didBecomeActiveNotification, object: nil)
        displayObserver = displays.addObserver { [weak self] _ in self?.screenChanged() }
        workspaceNotifications.addObserver(self, selector: #selector(screenChanged), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        workspaceNotifications.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        workspaceNotifications.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
    }

    func toggle(from button: NSStatusBarButton, settings: ShelfSettings) {
        if state.phase == .open || state.phase == .opening { close(); return }
        displays.refresh()
        guard let screen = DisplayPolicy.target(in: displays.snapshots,
            sourceID: ScreenDisplayProvider.runtimeID(of: button.window?.screen),
            pointer: NSEvent.mouseLocation, mainID: ScreenDisplayProvider.runtimeID(of: NSScreen.main)) else { return }
        let source = button.window?.convertToScreen(button.convert(button.bounds, to: nil)) ?? .zero
        present(on: screen, sourceX: source.midX, anchor: button, settings: settings, hover: false)
    }

    private func present(on screen: DisplaySnapshot, sourceX: CGFloat, anchor: NSStatusBarButton?, settings: ShelfSettings, hover: Bool) {
        guard !isHoverSuspended else { return }
        let mode = DisplayProfilePolicy.mode(for: screen, among: displays.snapshots, settings: settings)
        // The hot key is an explicit request: search opens even where the shelf itself is off.
        if mode == .minimal && !isSearching { if !hover { onSettings?() }; return }
        guard let nativeScreen = NSScreen.screens.first(where: { ScreenDisplayProvider.runtimeID(of: $0) == screen.runtimeID }) else {
            endSearchMode(); return
        }
        let cutout: CGRect?
        if screen.hasNotch, let left = nativeScreen.auxiliaryTopLeftArea?.maxX, let right = nativeScreen.auxiliaryTopRightArea?.minX {
            cutout = CGRect(x: left, y: screen.frame.maxY - nativeScreen.safeAreaInsets.top,
                            width: right - left, height: nativeScreen.safeAreaInsets.top)
        } else { cutout = nil }
        let menuBarHeight = max(NSStatusBar.system.thickness, screen.frame.maxY - screen.visibleFrame.maxY)
        guard let layout = NotchShelfGeometry.layout(screen: screen.frame, cutout: cutout, itemCount: items.count, menuBarHeight: menuBarHeight,
                                                     bodySize: isSearching ? Self.searchBodySize : nil) else { endSearchMode(); return }
        openedByHover = hover
        transitionID = UUID()
        let currentTransition = transitionID
        state.cancel()
        state.requestOpen()
        expandedHoverFrame = layout.expanded
        hoverBridge = layout.bridge
        let window = panel ?? makePanel()
        panel = window
        if isSearching, let searchView, let container = contentContainer {
            window.acceptsKeyInSearch = true
            if searchView.superview !== container { container.addSubview(searchView) }
        }
        anchorButton = anchor
        dismissArmed = false
        let duration = ShelfAnimationPolicy.duration(settings: settings,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        let windowGlass = bubbleView?.usesWindowGlass == true
        let pad = windowGlass ? 0 : Self.shadowPadding
        // The window keeps its final size. Fallback material: only the bubble's layer animates, and the top margin
        // is the gap, so the drop-in offset stays inside the window. Window glass: the window is the bubble and fades.
        let frame = windowGlass ? layout.body : CGRect(x: layout.body.minX - pad, y: layout.body.minY - pad,
                           width: layout.body.width + pad * 2, height: layout.body.height + pad + NotchShelfGeometry.gap)
        // Reverse a running close in place; otherwise start hidden above the final position.
        let continuing = duration > 0 && window.isVisible && window.frame == frame
        if !continuing { window.setFrame(frame, display: false) }
        window.ignoresMouseEvents = false
        if let background = bubbleView {
            background.glassOpacity = ShelfAnimationPolicy.glassOpacity(transparencyPercent: settings.bubbleTransparencyPercent)
            background.bubbleRect = CGRect(x: pad, y: pad, width: layout.body.width, height: layout.body.height)
            if !continuing { background.setShown(duration <= 0) }
        }
        layoutPanelContent(bubbleSize: layout.body.size)
        let feedbackDuration = ShelfAnimationPolicy.feedbackDuration(settings: settings,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        for button in itemButtons {
            button.feedbackDuration = feedbackDuration
            // A shelf closed under the pointer never got `mouseExited`; a reversed close keeps its highlight.
            if !continuing { button.resetFeedback() }
        }
        if hover { window.orderFrontRegardless() } else { window.makeKeyAndOrderFront(nil) }
        if !hover { NSApplication.shared.activate(ignoringOtherApps: true) }
        if isSearching, let searchView { window.makeFirstResponder(searchView.initialFirstResponder) }
        if hover { NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now) }
        if duration > 0, let background = bubbleView {
            background.animate(shown: true, duration: duration) { [weak self] in
                guard let self, self.transitionID == currentTransition else { return }
                self.state.finishOpening()
                self.scheduleHoverClose()
            }
        } else { state.finishOpening() }
        installMonitors()
        // Текущий mouseDown не должен считаться кликом снаружи.
        dismissGeneration += 1
        let generation = dismissGeneration
        Task { @MainActor [weak self] in
            guard let self, self.dismissGeneration == generation else { return }
            self.dismissArmed = true
        }
    }

    private func makePanel() -> ShelfPanel {
        let window = ShelfPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.title = "Notch Shelf"
        window.isReleasedWhenClosed = false
        window.becomesKeyOnlyIfNeeded = true
        window.isFloatingPanel = true
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        window.hidesOnDeactivate = false
        window.acceptsMouseMovedEvents = true
        window.delegate = self
        let background = ShelfBubbleView()
        background.onEnter = { [weak self] in self?.hoverCloseTask?.cancel() }
        background.onExit = { [weak self] in self?.scheduleHoverClose() }
        window.contentView = background
        // Liquid Glass in a borderless window that is not movable can keep a stale backdrop (macOS 26.2+).
        window.isMovable = background.usesWindowGlass
        bubbleView = background
        let container = NSView()
        background.content.addSubview(container)
        contentContainer = container
        let itemScroll = NSScrollView()
        itemScroll.drawsBackground = false
        itemScroll.hasVerticalScroller = true
        itemScroll.autohidesScrollers = true
        itemScroll.scrollerStyle = .overlay
        let document = NSView()
        itemScroll.documentView = document
        container.addSubview(itemScroll)
        itemsScroll = itemScroll
        itemsDocument = document
        let status = NSTextField(labelWithString: "")
        status.font = .systemFont(ofSize: 10)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        container.addSubview(status)
        actionStatusLabel = status
        rebuildItemButtons()
        return window
    }

    /// Lays content out in the bubble's own coordinates (the content view moves and scales with the bubble).
    func layoutPanelContent(bubbleSize size: CGSize) {
        let width = max(44, size.width - 32)
        contentContainer?.frame = CGRect(origin: .zero, size: size)
        itemsScroll?.frame = CGRect(x: 16, y: 16, width: width, height: max(44, size.height - 20))
        actionStatusLabel?.frame = CGRect(x: 16, y: 0, width: width, height: 16)
        if isSearching {
            searchView?.frame = CGRect(x: 16, y: 20, width: width, height: max(44, size.height - 32))
        }
        layoutItemButtons()
    }

    private func installMonitors() {
        removeMonitors()
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            guard let self else { return event }
            if self.contextMenuActive { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 {
                    // Esc during IME composition cancels the composition, not the search.
                    if self.isSearching, (self.panel?.firstResponder as? NSTextView)?.hasMarkedText() == true { return event }
                    if self.isSearching { self.hideSearch() } else { self.close() }
                    return nil
                }
                return event
            }
            if event.window === self.panel { return event }
            if self.outsideClickShouldClose() { self.close() }
            return event
        }
        // Least privilege: no global keyDown monitor. Observing other apps' keystrokes is a keylogger
        // surface (and needs Accessibility); Escape is handled locally when the shelf is active,
        // and a hover-opened shelf closes on pointer exit.
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self, !self.contextMenuActive else { return }
            if self.outsideClickShouldClose() { self.close() }
        }
    }

    private func outsideClickShouldClose() -> Bool {
        ShelfDismiss.shouldClose(armed: dismissArmed, pointerOnStatusButton: pointerIsOnAnchorButton())
    }

    private func pointerIsOnAnchorButton() -> Bool {
        guard let button = anchorButton, let window = button.window else { return false }
        let rect = window.convertToScreen(button.convert(button.bounds, to: nil))
        return rect.contains(NSEvent.mouseLocation)
    }

    private func removeMonitors() {
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        localMonitor = nil
        globalMonitor = nil
    }

    func close(animated: Bool = true) {
        endSearchMode()
        focusToRestore = nil
        pendingContextMenu = nil
        activationTimeout?.cancel()
        activationTimeout = nil
        hoverCloseTask?.cancel()
        hoverCloseTask = nil
        openedByHover = false
        expandedHoverFrame = nil
        hoverBridge = nil
        contextMenuActive = false
        transitionID = UUID()
        let closingTransition = transitionID
        state.requestClose()
        removeMonitors()
        anchorButton = nil
        dismissArmed = false
        dismissGeneration += 1
        let settings = hoverSettings?() ?? .defaults
        let duration = animated ? min(0.15, ShelfAnimationPolicy.duration(settings: settings,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)) : 0
        if duration > 0, let window = panel, window.isVisible, let background = bubbleView {
            // While closing, let the pointer reach the notch trigger underneath: re-hover reverses the close.
            window.ignoresMouseEvents = true
            background.animate(shown: false, duration: duration) { [weak self] in
                guard let self, self.transitionID == closingTransition else { return }
                self.panel?.orderOut(nil)
                self.state.finishClosing()
            }
        } else {
            panel?.orderOut(nil)
            state.finishClosing()
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        if isSearching { close(); return }
        if !contextMenuActive && outsideClickShouldClose() { close() }
    }
    @objc private func screenChanged() { close(animated: false); state.cancel(); rebuildHoverWindows() }

    @objc private func willSleep() {
        isHoverSuspended = true
        screenChanged()
    }

    @objc private func didWake() {
        guard isHoverSuspended else { return }
        isHoverSuspended = false
        let previous = displays.snapshots
        displays.refresh()
        // A changed snapshot already rebuilds through the display observer.
        if displays.snapshots == previous { screenChanged() }
    }

    func stop() {
        close(animated: false)
        hoverWindows.forEach { $0.orderOut(nil) }
        hoverWindows.removeAll()
        hoverSettings = nil
        if let displayObserver { displays.removeObserver(displayObserver) }
        displayObserver = nil
        applicationNotifications.removeObserver(self)
        workspaceNotifications.removeObserver(self)
        panel?.delegate = nil
        panel = nil
        itemButtons = []
    }
}


// MARK: - Search mode

extension ShelfPanelController {
    /// Opens the shelf in search mode on the display under the pointer. The panel becomes key
    /// (only in this mode) and the app is activated so the field receives typing.
    func showSearch(_ view: MenuSearchView) {
        guard !isHoverSuspended else { return }
        displays.refresh()
        guard let screen = DisplayPolicy.target(in: displays.snapshots, sourceID: nil, pointer: NSEvent.mouseLocation,
                                                mainID: ScreenDisplayProvider.runtimeID(of: NSScreen.main)) else { return }
        let frontmost = NSWorkspace.shared.frontmostApplication
        if panel?.isVisible == true { close(animated: false) }
        focusToRestore = frontmost?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : frontmost
        isSearching = true
        searchView = view
        present(on: screen, sourceX: screen.frame.midX, anchor: nil, settings: hoverSettings?() ?? .defaults, hover: false)
    }

    /// Explicit dismissal (Esc, a chosen result, «open menu»): closes and gives focus back to the
    /// previously frontmost app. Click outside and losing key go through `close()` and keep focus where it went.
    func hideSearch() {
        guard isSearching else { return }
        let restore = focusToRestore
        close()
        if let restore, !restore.isTerminated, NSApplication.shared.isActive { _ = restore.activate() }
    }

    /// Leaves search mode without closing; `close()` calls it first.
    fileprivate func endSearchMode() {
        guard isSearching else { return }
        isSearching = false
        panel?.makeFirstResponder(nil)
        panel?.acceptsKeyInSearch = false
        searchView?.removeFromSuperview()
        searchView = nil
        itemsScroll?.isHidden = items.isEmpty
    }
}

/// Becomes key only in search mode; otherwise keeps NSPanel's own behaviour.
@MainActor
final class ShelfPanel: NSPanel {
    var acceptsKeyInSearch = false
    override var canBecomeKey: Bool { acceptsKeyInSearch || super.canBecomeKey }
}

@MainActor
private final class ShelfHoverView: NSView {
    var virtualNotch = false
    var onEnter: (() -> Void)?
    var onExit: (() -> Void)?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach { removeTrackingArea($0) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { onEnter?() }
    override func mouseExited(with event: NSEvent) { onExit?() }
    override func mouseDown(with event: NSEvent) { onEnter?() }
    override func draw(_ dirtyRect: NSRect) {
        guard virtualNotch else { return }
        NSColor.black.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()
        NSColor.white.withAlphaComponent(0.65).setFill()
        NSBezierPath(roundedRect: NSRect(x: bounds.midX - 12, y: 5, width: 24, height: 2), xRadius: 1, yRadius: 1).fill()
    }
}

/// The shelf: a rounded bubble of native glass (Liquid Glass, `NSGlassEffectView`, on macOS 26+; the
/// `.popover` vibrancy material with a soft shadow before that), inside a transparent window that
/// keeps its final size. Showing and hiding animate the window's alpha and the transform of `motionLayer`
/// (scale from the top centre plus a short drop), on the render server, reversing from what is on screen.
@MainActor
final class ShelfBubbleView: NSView {
    static let cornerRadius: CGFloat = 16
    private static let hiddenScale: CGFloat = 0.92
    private static let hiddenDrop: CGFloat = 6
    private static let animationKey = "bubbleTransition"

    /// Content hosted inside the glass; it moves and scales with the bubble.
    let content = NSView()
    var onEnter: (() -> Void)?
    var onExit: (() -> Void)?
    /// The bubble in this view's coordinates.
    var bubbleRect: CGRect = .zero { didSet { layoutBubble() } }

    private let bubble = NSView()
    /// macOS 26+: Liquid Glass fills this view (the window is exactly the bubble and the glass only fades), with
    /// `content` as a sibling above it, so the glass alone can be made more transparent (`glassOpacity`).
    let usesWindowGlass: Bool
    /// The Liquid Glass background on macOS 26+.
    let liquidGlass: NSView?
    var glassOpacity: CGFloat = 1 { didSet { liquidGlass?.alphaValue = glassOpacity } }
    /// Before macOS 26: the `.popover` material inside this view, hosting `content`.
    private let fallbackGlass: NSVisualEffectView?
    /// What moves on show and hide: the whole bubble in the fallback material, only the content above Liquid
    /// Glass, because a transform on the glass or its ancestors makes it render offscreen, flat and opaque.
    var motionLayer: CALayer? { usesWindowGlass ? content.layer : bubble.layer }
    private var shown = true
    private var pointerInside = false

    override init(frame frameRect: NSRect) {
        if #available(macOS 26.0, *) { usesWindowGlass = true } else { usesWindowGlass = false }
        fallbackGlass = usesWindowGlass ? nil : Self.makeFallbackGlass(content: content)
        liquidGlass = usesWindowGlass ? Self.makeLiquidGlass() : nil
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        if let fallbackGlass {
            bubble.wantsLayer = true
            bubble.layer?.masksToBounds = false
            bubble.layer?.shadowColor = NSColor.black.cgColor
            bubble.layer?.shadowOpacity = 0.25
            bubble.layer?.shadowRadius = 12
            bubble.layer?.shadowOffset = CGSize(width: 0, height: -6)
            addSubview(bubble)
            bubble.addSubview(fallbackGlass)
        } else {
            if let liquidGlass { addSubview(liquidGlass) }
            content.wantsLayer = true
            addSubview(content)
        }
    }

    private static func makeLiquidGlass() -> NSView? {
        guard #available(macOS 26.0, *) else { return nil }
        let glass = NSGlassEffectView()
        glass.style = .regular
        glass.cornerRadius = cornerRadius
        return glass
    }

    private static func makeFallbackGlass(content: NSView) -> NSVisualEffectView {
        let glass = NSVisualEffectView()
        glass.material = .popover
        glass.blendingMode = .behindWindow
        glass.state = .active
        glass.wantsLayer = true
        glass.layer?.cornerRadius = cornerRadius
        glass.layer?.cornerCurve = .continuous
        glass.layer?.masksToBounds = true
        glass.addSubview(content)
        return glass
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func containsShelfPoint(_ point: NSPoint) -> Bool {
        shown && CGPath(roundedRect: bubbleRect, cornerWidth: Self.cornerRadius, cornerHeight: Self.cornerRadius,
                        transform: nil).contains(point)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard containsShelfPoint(convert(point, from: superview)) else { return nil }
        return super.hitTest(point)
    }

    private func layoutBubble() {
        if let fallbackGlass {
            bubble.frame = bubbleRect
            fallbackGlass.frame = bubble.bounds
            content.frame = fallbackGlass.bounds
            bubble.layer?.shadowPath = CGPath(roundedRect: bubble.bounds, cornerWidth: Self.cornerRadius,
                                              cornerHeight: Self.cornerRadius, transform: nil)
        } else {
            liquidGlass?.frame = bubbleRect
            content.frame = bubbleRect
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        motionLayer?.transform = targetTransform(shown: shown)
        CATransaction.commit()
        updateTrackingAreas()
    }

    /// Scale about the bubble's top centre plus a short drop.
    private func targetTransform(shown: Bool) -> CATransform3D {
        guard !shown, let layer = motionLayer else { return CATransform3DIdentity }
        var transform = layer.scaleTransform(Self.hiddenScale, about: CGPoint(x: 0.5, y: 1))
        transform.m42 += Self.hiddenDrop
        return transform
    }

    /// Jumps to the shown or hidden state without animation (before the first frame is displayed).
    func setShown(_ value: Bool) {
        shown = value
        window?.alphaValue = value ? 1 : 0
        guard let layer = motionLayer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: Self.animationKey)
        layer.transform = targetTransform(shown: value)
        CATransaction.commit()
    }

    /// Animates from what is currently *displayed*, so reversing mid-flight never jumps. Showing uses a lightly
    /// damped spring; hiding is a short ease-in. `completion` also runs when a newer transition replaces this one:
    /// callers check their own generation.
    func animate(shown value: Bool, duration: TimeInterval, completion: (@MainActor () -> Void)? = nil) {
        guard duration > 0 else { setShown(value); completion?(); return }
        shown = value
        if let layer = motionLayer { move(layer, shown: value, duration: duration) }
        // Fade the whole window, not a layer above the glass: group opacity on an ancestor makes Liquid Glass
        // render offscreen, flat and opaque. Window alpha is applied by the compositor after the glass, and
        // its animator reverses from the current value.
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: value ? .easeOut : .easeIn)
            window?.animator().alphaValue = value ? 1 : 0
        }, completionHandler: { MainActor.assumeIsolated { completion?() } })
    }

    private func move(_ layer: CALayer, shown value: Bool, duration: TimeInterval) {
        let from = layer.presentation()?.transform ?? layer.transform
        let to = targetTransform(shown: value)
        let animation: CABasicAnimation
        if value {
            let spring = CASpringAnimation(perceptualDuration: duration, bounce: 0.1)
            spring.duration = max(spring.settlingDuration, duration)
            animation = spring
        } else {
            animation = CABasicAnimation()
            animation.timingFunction = CAMediaTimingFunction(name: .easeIn)
            animation.duration = duration
        }
        animation.keyPath = "transform"
        animation.fromValue = NSValue(caTransform3D: from)
        animation.toValue = NSValue(caTransform3D: to)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = to
        layer.add(animation, forKey: Self.animationKey)
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach { removeTrackingArea($0) }
        addTrackingArea(NSTrackingArea(rect: bubbleRect, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways],
                                       owner: self))
    }
    private func updatePointer(with event: NSEvent) {
        let inside = containsShelfPoint(convert(event.locationInWindow, from: nil))
        guard inside != pointerInside else { return }
        pointerInside = inside
        if inside { onEnter?() } else { onExit?() }
    }
    override func mouseEntered(with event: NSEvent) { updatePointer(with: event) }
    override func mouseMoved(with event: NSEvent) { updatePointer(with: event) }
    override func mouseExited(with event: NSEvent) {
        pointerInside = false
        onExit?()
    }
}


private extension CALayer {
    /// Scale about `unit` (0...1, bottom-left origin), whatever anchor point AppKit gave the layer.
    func scaleTransform(_ scale: CGFloat, about unit: CGPoint) -> CATransform3D {
        var transform = CATransform3DMakeScale(scale, scale, 1)
        transform.m41 = bounds.width * (unit.x - anchorPoint.x) * (1 - scale)
        transform.m42 = bounds.height * (unit.y - anchorPoint.y) * (1 - scale)
        return transform
    }
}

/// An icon in the shelf: a soft fill under the pointer and a slight squeeze while pressed.
@MainActor
final class ShelfItemButton: NSButton {
    private static let fillAlpha: CGFloat = 0.12
    private static let pressedScale: CGFloat = 0.9
    /// 0 = no movement and an instant fill (animations off or Reduce Motion).
    var feedbackDuration: TimeInterval = 0
    var isHovered = false { didSet { if isHovered != oldValue { updateFill() } } }
    var isPressed = false { didSet { if isPressed != oldValue { updateScale() } } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Back to rest without animation.
    func resetFeedback() {
        let duration = feedbackDuration
        feedbackDuration = 0
        isHovered = false
        isPressed = false
        feedbackDuration = duration
        layer?.removeAllAnimations()
    }

    private func updateFill() {
        var fill = NSColor.clear.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            fill = NSColor.labelColor.withAlphaComponent(self.isHovered ? Self.fillAlpha : 0).cgColor
        }
        animate(\.backgroundColor, "backgroundColor", to: fill)
    }

    private func updateScale() {
        guard let layer else { return }
        let scaled = isPressed && feedbackDuration > 0
        animate(\.transform, "transform", to: scaled ? layer.scaleTransform(Self.pressedScale, about: CGPoint(x: 0.5, y: 0.5))
                                                     : CATransform3DIdentity)
    }

    /// Animates from what is on screen, so a quick exit or release never jumps.
    private func animate<Value>(_ path: ReferenceWritableKeyPath<CALayer, Value>, _ key: String, to value: Value) {
        guard let layer else { return }
        let from = (layer.presentation() ?? layer).value(forKey: key)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer[keyPath: path] = value
        if feedbackDuration > 0 {
            let animation = CABasicAnimation(keyPath: key)
            animation.fromValue = from
            animation.duration = feedbackDuration
            animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(animation, forKey: key)
        }
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.filter { $0.owner === self }.forEach { removeTrackingArea($0) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    // `super` tracks the mouse until it is released.
    override func mouseDown(with event: NSEvent) {
        isPressed = true
        super.mouseDown(with: event)
        isPressed = false
    }
    override func rightMouseDown(with event: NSEvent) {
        isPressed = true
        super.rightMouseDown(with: event)
        isPressed = false
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var needsPanelToBecomeKey: Bool { false }
}
