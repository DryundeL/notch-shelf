import ApplicationServices
import Foundation

/// The one wrapper used to pass an `AXUIElement` across actor boundaries.
/// `@unchecked Sendable`: `AXUIElement` is an immutable, thread-safe CF reference; the AX API may be
/// called on it from any thread.
struct AXElementRef: @unchecked Sendable {
    let element: AXUIElement
    init(_ element: AXUIElement) { self.element = element }
}

/// Strict execution of an indexed menu item. Every path that cannot prove it reached exactly the
/// indexed item ends in a refusal that presses nothing.
extension MenuBarScanner {
    /// Presses the scanned status item to open its menu. Never presses anything else.
    /// Returns true only if the press was delivered; false (no AXPress action, AXPress error) means nothing
    /// reached the app. `.cannotComplete` counts as delivered: an app that enters menu tracking often answers late.
    func pressStatusItem(_ id: UUID) -> Bool {
        guard AXIsProcessTrusted(), !Task.isCancelled, let element = elements[id] else { return false }
        var role: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role) == .success,
              role as? String == kAXMenuBarItemRole else { return false }
        var actions: CFArray?
        guard AXUIElementCopyActionNames(element, &actions) == .success,
              (actions as? [String] ?? []).contains(kAXPressAction), !Task.isCancelled else { return false }
        let result = AXUIElementPerformAction(element, kAXPressAction as CFString)
        return result == .success || result == .cannotComplete
    }

    enum OpenedMenu: Sendable {
        case notDelivered
        case noMenu
        case menu([MenuEntry])
    }

    /// For an item whose menu exists only while open (its children cannot be read when closed): presses it, the icon
    /// itself staying hidden, reads the menu that opens and closes it again. Every enabled leaf gets a token for
    /// `performMenuAction`, which reopens the menu and presses exactly that path.
    func openedMenuSnapshot(_ id: UUID) async -> OpenedMenu {
        menuActions.removeAll()
        openedMenuActions.removeAll()
        guard let menu = await pressAndWaitForMenu(id) else { return pressDelivered ? .noMenu : .notDelivered }
        let read = readIndexMenu(menu)
        _ = AXUIElementPerformAction(menu, kAXCancelAction as CFString)
        let (entries, actions) = Self.attachOpenedMenuActions(read)
        openedMenuActions = actions.mapValues { (id, $0) }
        return .menu(entries)
    }

    /// Reopens the menu of the item a token came from and presses the token's path (see `perform(_:in:)`).
    func performOpenedMenuAction(_ token: UUID) async -> String? {
        guard let (id, entry) = openedMenuActions[token] else { return nil }
        openedMenuActions.removeAll()
        guard let menu = await pressAndWaitForMenu(id) else { return L("Меню значка не открылось. Ничего не нажато.") }
        switch await perform(entry, in: AXElementRef(menu)) {
        case .performed: return L("Пункт выполнен.")
        case .refused, .itemNotFound: return L("Меню изменилось. Откройте его снова.")
        case .disabled: return L("Пункт сейчас недоступен.")
        case .unavailable(let message): return message
        }
    }

    /// Tags every leaf that `indexEntries` would index, and that is enabled, with a fresh token mapped to its entry.
    nonisolated static func attachOpenedMenuActions(_ menu: [MenuEntry]) -> (entries: [MenuEntry], actions: [UUID: MenuIndexEntry]) {
        struct Key: Hashable { let path: [String]; let positions: [Int] }
        var byKey: [Key: MenuIndexEntry] = [:]
        for entry in indexEntries(from: menu) where entry.enabled { byKey[Key(path: entry.path, positions: entry.positions)] = entry }
        var actions: [UUID: MenuIndexEntry] = [:]
        func tag(_ nodes: [MenuEntry], path: [String], positions: [Int]) -> [MenuEntry] {
            nodes.map { node in
                let key = Key(path: path + [node.title], positions: positions + [node.position])
                var token: UUID?
                if node.children.isEmpty, let entry = byKey[key] {
                    token = UUID()
                    actions[token!] = entry
                }
                return MenuEntry(actionID: token, title: node.title, enabled: node.enabled, checked: node.checked,
                                 separator: node.separator, children: tag(node.children, path: key.path, positions: key.positions),
                                 position: node.position, truncated: node.truncated, siblingsIncomplete: node.siblingsIncomplete)
            }
        }
        return (tag(menu, path: [], positions: []), actions)
    }

    /// Presses the item (short AX timeout: an app in menu tracking answers late) and waits up to 1 s for its `AXMenu`:
    /// a child of the item, or failing that a menu of the owner's application that was not there before the press.
    private func pressAndWaitForMenu(_ id: UUID) async -> AXUIElement? {
        pressDelivered = false
        guard let element = elements[id], let pid = candidates.first(where: { $0.id == id })?.pid else { return nil }
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, 0.5)
        AXUIElementSetMessagingTimeout(application, 0.5)
        defer { AXUIElementSetMessagingTimeout(element, 0); AXUIElementSetMessagingTimeout(application, 0) }
        let before = Self.menus(of: application)
        guard pressStatusItem(id) else { return nil }
        pressDelivered = true
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while ContinuousClock.now < deadline, !Task.isCancelled {
            if let menu = Self.submenu(of: element) { return menu }
            if let menu = Self.menus(of: application).first(where: { candidate in !before.contains { CFEqual($0, candidate) } }) {
                return menu
            }
            do { try await Task.sleep(for: .milliseconds(40)) } catch { return nil }
        }
        return nil
    }

    private nonisolated static func menus(of application: AXUIElement) -> [AXUIElement] {
        var value: CFArray?
        guard AXUIElementCopyAttributeValues(application, kAXChildrenAttribute as CFString, 0, 64, &value) == .success,
              let children = value as? [AnyObject] else { return [] }
        return children.compactMap { object in
            guard CFGetTypeID(object) == AXUIElementGetTypeID() else { return nil }
            let element = unsafeDowncast(object, to: AXUIElement.self)
            var role: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role) == .success
                && role as? String == kAXMenuRole ? element : nil
        }
    }

    /// `indexSnapshot(menu:)` for a menu handed over from the main actor.
    func indexSnapshot(menu: AXElementRef) -> [MenuIndexEntry] { indexSnapshot(menu: menu.element) }

    /// True if `menu` is the `AXMenu` of the scanned status item `id` (its parent or one of its children).
    /// A menu of the same process opened from elsewhere must never be walked.
    func isMenu(_ menu: AXElementRef, of id: UUID) -> Bool {
        guard AXIsProcessTrusted(), let item = elements[id] else { return false }
        var role: CFTypeRef?
        guard AXUIElementCopyAttributeValue(menu.element, kAXRoleAttribute as CFString, &role) == .success,
              role as? String == kAXMenuRole else { return false }
        var parent: CFTypeRef?
        if AXUIElementCopyAttributeValue(menu.element, kAXParentAttribute as CFString, &parent) == .success,
           let parent, CFGetTypeID(parent) == AXUIElementGetTypeID(), CFEqual(parent, item) { return true }
        var children: CFArray?
        guard AXUIElementCopyAttributeValues(item, kAXChildrenAttribute as CFString, 0, 16, &children) == .success,
              let list = children as? [AnyObject] else { return false }
        return list.contains { CFGetTypeID($0) == AXUIElementGetTypeID() && CFEqual($0, menu.element) }
    }

    /// Walks `entry` inside the already open status item menu `root` and presses the leaf.
    ///
    /// Each level is matched with `MenuPathMatching.step` over exactly `menuItemChildren(of:)` (the list
    /// the stored positions index). Only the leaf is ever pressed, and only after re-reading its role,
    /// title, enabled state and absence of a submenu right before the press. Parents are never pressed:
    /// indexed paths were read from submenus exposed without opening them, so a missing submenu means the
    /// structure changed (pressing a parent that became an action would run a different item).
    func perform(_ entry: MenuIndexEntry, in root: AXElementRef) async -> MenuExecutionOutcome {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        guard AXIsProcessTrusted() else {
            return .unavailable(L("Accessibility недоступен. Повторите сканирование после выдачи доступа."))
        }
        guard !entry.path.isEmpty, entry.path.count == entry.positions.count, entry.duplicatedTitle.count == entry.path.count,
              entry.path.count <= MenuIndex.maxDepth else {
            return refuse(root)
        }
        var menu = root.element
        for level in entry.path.indices {
            guard !Task.isCancelled else { return cancel(root, L("Операция отменена.")) }
            guard ContinuousClock.now < deadline else { return refuse(root) }
            guard let children = Self.menuItemChildren(of: menu) else {
                return cancel(root, L("Меню недоступно для чтения. Ничего не нажато."))
            }
            let nodes = children.map { child in
                LiveMenuNode(title: Self.title(of: child) ?? "", enabled: Self.isEnabled(child), isMenuItem: true)
            }
            let isLeaf = level == entry.path.count - 1
            // `isLeaf: false` identifies the item only; the leaf's enabled state is checked below so a
            // disabled leaf gets its own outcome instead of "item changed".
            let step = MenuPathMatching.step(expectedTitle: entry.path[level], expectedPosition: entry.positions[level],
                                             isLeaf: false, requireExactPosition: entry.duplicatedTitle[level], children: nodes)
            guard case .descend(let index) = step else { return refuse(root) }
            let item = children[index]
            if isLeaf {
                guard nodes[index].enabled else { return refuse(root, disabled: true) }
                return press(item, expectedTitle: entry.path[level], root: root, deadline: deadline)
            }
            guard let submenu = Self.submenu(of: item) else { return refuse(root) }
            menu = submenu
        }
        return refuse(root)
    }

    /// The single AXPress on a menu item in this file. Re-reads everything right before pressing.
    private func press(_ item: AXUIElement, expectedTitle: String, root: AXElementRef,
                       deadline: ContinuousClock.Instant) -> MenuExecutionOutcome {
        var role: CFTypeRef?
        guard AXUIElementCopyAttributeValue(item, kAXRoleAttribute as CFString, &role) == .success,
              role as? String == kAXMenuItemRole,
              let title = Self.title(of: item), Self.safe(title) == expectedTitle,
              Self.hasNoSubmenu(item) else { return refuse(root) }
        guard Self.isEnabled(item) else { return refuse(root, disabled: true) }
        guard !Task.isCancelled else { return cancel(root, L("Операция отменена.")) }
        guard ContinuousClock.now < deadline else { return refuse(root) }
        switch AXUIElementPerformAction(item, kAXPressAction as CFString) {
        case .success:
            return .performed
        case .cannotComplete:
            // The action may have run (e.g. it opened a modal window): never report it as refused/retryable.
            return .unavailable(L("Пункт нажат, но приложение не подтвердило выполнение."))
        case let error:
            return cancel(root, L("Пункт не нажат: %@.", Self.status(error)))
        }
    }

    /// Path mismatch (or a disabled leaf): re-read the open menu, then close it. Nothing is pressed.
    private func refuse(_ root: AXElementRef, disabled: Bool = false) -> MenuExecutionOutcome {
        let refreshed = Task.isCancelled ? [] : Self.indexEntries(from: readIndexMenu(root.element))
        closeMenu(root)
        if disabled { return .disabled(refreshed: refreshed) }
        guard !refreshed.isEmpty else {
            return .unavailable(L("Пункт изменился, а меню не удалось перечитать. Откройте меню значка заново."))
        }
        return .refused(refreshed: refreshed)
    }

    private func cancel(_ root: AXElementRef, _ message: String) -> MenuExecutionOutcome {
        closeMenu(root)
        return .unavailable(message)
    }

    /// Escape for the root menu; errors are ignored (the menu may already be closed).
    private func closeMenu(_ root: AXElementRef) {
        _ = AXUIElementPerformAction(root.element, kAXCancelAction as CFString)
    }

    /// The `AXMenu` child of a menu item, or nil if it has none or the children could not be read.
    nonisolated static func submenu(of item: AXUIElement) -> AXUIElement? {
        var value: CFArray?
        guard AXUIElementCopyAttributeValues(item, kAXChildrenAttribute as CFString, 0, 16, &value) == .success,
              let children = value as? [AnyObject] else { return nil }
        let menus = children.filter { object in
            guard CFGetTypeID(object) == AXUIElementGetTypeID() else { return false }
            var role: CFTypeRef?
            return AXUIElementCopyAttributeValue(unsafeDowncast(object, to: AXUIElement.self), kAXRoleAttribute as CFString, &role) == .success
                && role as? String == kAXMenuRole
        }
        // Several sibling menus would make positions ambiguous: refuse.
        return menus.count == 1 ? unsafeDowncast(menus[0], to: AXUIElement.self) : nil
    }

    /// Same semantics as `isTruncated`: `.noValue`/`.attributeUnsupported` or zero children mean a leaf;
    /// any other error means unknown, which is not a leaf.
    private nonisolated static func hasNoSubmenu(_ item: AXUIElement) -> Bool {
        var count: CFIndex = 0
        switch AXUIElementGetAttributeValueCount(item, kAXChildrenAttribute as CFString, &count) {
        case .success: return count == 0
        case .noValue, .attributeUnsupported: return true
        default: return false
        }
    }

    /// Raw title, nil if unreadable or implausibly long (such items are never indexed).
    private nonisolated static func title(of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &value) == .success,
              let title = value as? String, title.utf8.count <= 4096 else { return nil }
        return title
    }

    private nonisolated static func isEnabled(_ element: AXUIElement) -> Bool {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXEnabledAttribute as CFString, &value) == .success else { return false }
        return value as? Bool == true
    }
}
