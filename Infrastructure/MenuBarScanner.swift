import AppKit
import ApplicationServices

/// Диагностика: сканирование метаданных и отдельная явная проверка AXPress.
actor MenuBarScanner {
    struct Process: Sendable {
        let pid: pid_t
        let bundleID: String
        let name: String
    }

    struct Candidate: Sendable {
        let id: UUID
        let pid: pid_t
        let bundleID: String
        let label: String
        var identity = MenuItemIdentity(axIdentifier: nil, position: 0, ownerItemCount: 1)
    }
    private(set) var elements: [UUID: AXUIElement] = [:]
    var candidates: [Candidate] = []
    var menuActions: [UUID: (AXUIElement, String)] = [:]
    /// Tokens of a menu read while open (`openedMenuSnapshot`): the item and the exact path to press.
    var openedMenuActions: [UUID: (UUID, MenuIndexEntry)] = [:]
    /// Whether the last `pressAndWaitForMenu` delivered its press.
    var pressDelivered = false

    nonisolated static func scanOrder(_ processes: [Process]) -> [Process] {
        processes.sorted { ($0.bundleID, $0.pid) < ($1.bundleID, $1.pid) }
    }

    func availableCandidates() -> [Candidate] { candidates }

    /// AX uses a top-left origin; the presentation layer converts to AppKit coordinates.
    func menuBarItemFrames() -> [UUID: CGRect] {
        guard AXIsProcessTrusted() else { return [:] }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(350))
        var result: [UUID: CGRect] = [:]
        for candidate in candidates {
            guard !Task.isCancelled, ContinuousClock.now < deadline else { break }
            guard let element = elements[candidate.id] else { continue }
            result[candidate.id] = Self.frame(of: element)
        }
        return result
    }

    /// Current AX frame of one scanned item (top-left origin), or nil if it is gone or implausible.
    func itemFrame(_ id: UUID) -> CGRect? {
        guard AXIsProcessTrusted(), !Task.isCancelled, let element = elements[id] else { return nil }
        return Self.frame(of: element)
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        var position: CFTypeRef?, size: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &position) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &size) == .success,
              let position, let size, CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        let pointValue = unsafeDowncast(position, to: AXValue.self), sizeValue = unsafeDowncast(size, to: AXValue.self)
        var point = CGPoint.zero, dimensions = CGSize.zero
        guard AXValueGetType(pointValue) == .cgPoint, AXValueGetType(sizeValue) == .cgSize,
              AXValueGetValue(pointValue, .cgPoint, &point), AXValueGetValue(sizeValue, .cgSize, &dimensions) else { return nil }
        let frame = CGRect(origin: point, size: dimensions)
        return StatusItemClickPolicy.isPlausibleItemFrame(frame) ? frame : nil
    }

    func press(_ id: UUID) -> String {
        guard !Task.isCancelled else { return L("Проверка отменена.") }
        guard let element = elements[id] else { return L("Элемент устарел. Повторите сканирование.") }
        guard AXIsProcessTrusted() else { return L("Accessibility недоступен. Повторите сканирование после выдачи доступа.") }
        var role: CFTypeRef?
        let roleError = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
        guard roleError == .success, role as? String == kAXMenuBarItemRole else {
            return L("Элемент недоступен: %@. Повторите сканирование.", String(describing: Self.status(roleError)))
        }
        var actions: CFArray?
        let error = AXUIElementCopyActionNames(element, &actions)
        guard error == .success else { return L("Проверка действий: %@", String(describing: Self.status(error))) }
        guard (actions as? [String] ?? []).contains(kAXPressAction) else { return L("AXPress больше недоступен.") }
        guard !Task.isCancelled else { return L("Проверка отменена.") }
        let result = AXUIElementPerformAction(element, kAXPressAction as CFString)
        return L("AXPress: %@. Открытие меню подтвердите визуально.", String(describing: Self.status(result)))
    }

    func scan(_ processes: [Process]) async -> String {
        let previousElements = elements
        let previousByPID = Dictionary(grouping: candidates, by: \.pid)
        elements.removeAll()
        candidates.removeAll()
        menuActions.removeAll()
        guard AXIsProcessTrusted() else { return L("Нет разрешения Accessibility. Выдайте его приложению и повторите сканирование.") }
        // Глобально только для AX-вызовов нашего процесса; AppKit здесь не используется.
        let timeout = AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.2)
        guard timeout == .success else { return L("Не удалось задать AX timeout: %@", String(describing: timeout.rawValue)) }
        let overallDeadline = ContinuousClock.now.advanced(by: .seconds(64))
        var lines = [L("НАЙДЕННЫЕ ЭЛЕМЕНТЫ"), L("Наличие AXPress не подтверждает открытие меню.")]
        var diagnostics: [String] = []
        var unavailable: [String: Int] = [:]
        for process in Self.scanOrder(processes) {
            await Task.yield()
            let deadline = ContinuousClock.now.advanced(by: .milliseconds(800))
            let owner = "\(Self.safe(process.name)) [\(Self.safe(process.bundleID))] PID \(process.pid)"
            guard !Task.isCancelled, ContinuousClock.now < overallDeadline else {
                lines.append(L("Проход ограничен по времени; не все процессы проверены."))
                break
            }
            guard AXIsProcessTrusted() else { lines.append(L("Разрешение Accessibility отозвано.")); break }
            let app = AXUIElementCreateApplication(process.pid)
            var value: CFTypeRef?
            let error = AXUIElementCopyAttributeValue(app, kAXExtrasMenuBarAttribute as CFString, &value)
            guard error == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() else {
                let reason = error == .success ? L("неожиданный тип AX-значения") : Self.status(error)
                unavailable[reason, default: 0] += 1
                continue
            }
            let bar = unsafeDowncast(value, to: AXUIElement.self)
            var children: CFArray?
            let childrenError = AXUIElementCopyAttributeValues(bar, kAXChildrenAttribute as CFString, 0, 32, &children)
            guard childrenError == .success, let children else {
                diagnostics.append("\(owner): children — \(Self.status(childrenError))")
                continue
            }
            let items = children as [AnyObject]
            guard !items.isEmpty else { diagnostics.append(L("%@: элементов нет", String(describing: owner))); continue }
            lines.append(L("\n%@: %@ элементов (лимит 32)", String(describing: owner), String(describing: items.count)))
            let firstCandidate = candidates.count
            for (index, item) in items.enumerated() {
                guard !Task.isCancelled, ContinuousClock.now < deadline else { lines.append(L("Лимит времени внутри приложения.")); break }
                guard CFGetTypeID(item) == AXUIElementGetTypeID() else { continue }
                let element = unsafeDowncast(item, to: AXUIElement.self)
                var role: CFTypeRef?
                let roleError = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
                var identifier: CFTypeRef?
                let idError = AXUIElementCopyAttributeValue(element, kAXIdentifierAttribute as CFString, &identifier)
                var actions: CFArray?
                let actionsError = AXUIElementCopyActionNames(element, &actions)
                if roleError == .success, role as? String == kAXMenuBarItemRole,
                   actionsError == .success, (actions as? [String] ?? []).contains(kAXPressAction) {
                    var retainedID: UUID?
                    for previous in previousByPID[process.pid] ?? [] {
                        guard previous.pid == process.pid, previous.bundleID == process.bundleID,
                              let previousElement = previousElements[previous.id], elements[previous.id] == nil else { continue }
                        if CFEqual(previousElement, element) { retainedID = previous.id; break }
                    }
                    let id = retainedID ?? UUID()
                    elements[id] = element
                    // Clamped by UTF-8 bytes, the unit `MenuIndex.isValid` checks; `safe` alone counts scalars.
                    let axIdentifier = (identifier as? String).map { MenuIndex.clampedIdentifier(Self.safe($0)) }
                    // position = индекс среди значков владельца, прошедших проверку; ownerItemCount уточняется после цикла.
                    candidates.append(Candidate(id: id, pid: process.pid, bundleID: process.bundleID,
                                                label: "\(Self.safe(process.name)) — #\(index) (PID \(process.pid))",
                                                identity: MenuItemIdentity(axIdentifier: axIdentifier,
                                                                           position: candidates.count - firstCandidate,
                                                                           ownerItemCount: 1)))
                }
                // Чужие строки ограничены и очищены для текстового отчёта.
                let roleText = Self.safe(role as? String ?? "—")
                let actionText = (actions as? [String] ?? []).prefix(16).map(Self.safe).joined(separator: ", ")
                lines.append(L("  #%@: роль=%@ (%@); идентификатор=%@ (%@); действия=[%@] (%@)", String(describing: index), String(describing: roleText), String(describing: Self.status(roleError)), String(describing: identifier is String ? L("есть") : L("нет")), String(describing: Self.status(idError)), String(describing: actionText), String(describing: Self.status(actionsError))))
            }
            // При обрыве по таймауту счёт неполный: сопоставление тогда откажет (безопасный сбой).
            let ownerItemCount = candidates.count - firstCandidate
            for i in firstCandidate..<candidates.count { candidates[i].identity.ownerItemCount = ownerItemCount }
        }
        lines.append(L("\nСВОДКА НЕДОСТУПНЫХ ПРОЦЕССОВ"))
        lines.append(L("Отсутствие значения не доказывает отсутствие значка."))
        for reason in unavailable.keys.sorted() {
            lines.append("\(reason): \(unavailable[reason, default: 0])")
        }
        lines.append(contentsOf: diagnostics)
        return lines.joined(separator: "\n")
    }

    nonisolated static func status(_ error: AXError) -> String {
        let description: String
        switch error {
        case .success: description = "OK"
        case .noValue: description = L("значение отсутствует")
        case .attributeUnsupported: description = L("атрибут не поддерживается")
        case .cannotComplete: description = L("запрос не завершён")
        case .apiDisabled: description = L("AX API недоступен")
        case .invalidUIElement: description = L("элемент недействителен")
        default: description = L("ошибка AX")
        }
        return "\(description) [\(error.rawValue)]"
    }

    nonisolated static func safe(_ value: String) -> String {
        String(value.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(128))
    }
}

extension MenuBarScanner {
    struct MenuEntry: Sendable {
        let actionID: UUID?
        let title: String
        let enabled: Bool
        let checked: Bool
        let separator: Bool
        let children: [MenuEntry]
        /// Index of this node among the `AXMenuItem` children of its parent `AXMenu` (separators, which are
        /// `AXMenuItem`s with an empty title, are counted). This is exactly the list returned by
        /// `MenuBarScanner.menuItemChildren(of:)` and passed to `MenuPathMatching.step`, where a child's
        /// position is its index. Intermediate `AXMenu` elements are flattened into the parent's list,
        /// but positions are counted inside that `AXMenu`, not across the flattening.
        ///
        /// Caveat: several sibling `AXMenu`s, or an `AXMenu` mixed with direct `AXMenuItem`s, are flattened
        /// and can produce overlapping positions. Task 9 matches inside a single `AXMenu`.
        var position: Int = 0
        /// The item has a submenu that was not read (depth/budget limit or an untrustworthy level).
        /// Such an item is not a leaf and is never indexed.
        var truncated: Bool = false
        /// This entry's level was not read completely (budget/deadline cut, children list possibly truncated
        /// at the requested limit, or a sibling skipped for title length): a same-title sibling may be unseen,
        /// so the index treats this level's title as duplicated (exact position required).
        var siblingsIncomplete: Bool = false
    }

    /// A menu level is trustworthy only if the role of every element child was read: a failed read
    /// would silently shift the positions of the following items. `nil` = the role read failed.
    nonisolated static func isTrustworthyLevel(roles: [String?]) -> Bool {
        roles.allSatisfy { $0 != nil }
    }

    /// `AXMenuItem` children of an `AXMenu` element in AX order (separators included): the list that
    /// `MenuEntry.position` indexes into. For a status item, pass its `AXMenu` child.
    /// Returns nil if the children or the role of any child could not be read: the list would be
    /// untrustworthy (shifted positions), so the caller must refuse.
    nonisolated static func menuItemChildren(of menu: AXUIElement) -> [AXUIElement]? {
        var value: CFArray?
        guard AXUIElementCopyAttributeValues(menu, kAXChildrenAttribute as CFString, 0, 512, &value) == .success,
              let children = value as? [AnyObject] else { return nil }
        let elements = children.filter { CFGetTypeID($0) == AXUIElementGetTypeID() }
            .map { unsafeDowncast($0, to: AXUIElement.self) }
        let roles: [String?] = elements.map { element in
            var role: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role) == .success else { return nil }
            return role as? String ?? ""
        }
        guard isTrustworthyLevel(roles: roles) else { return nil }
        return zip(elements, roles).compactMap { $1 == kAXMenuItemRole ? $0 : nil }
    }

    /// Leaves only (no children, not a separator, non-empty title), enabled or not; at most
    /// `MenuIndex.maxEntries` entries and `MenuIndex.maxDepth` path elements.
    nonisolated static func indexEntries(from menu: [MenuEntry]) -> [MenuIndexEntry] {
        var result: [MenuIndexEntry] = []
        func walk(_ nodes: [MenuEntry], path: [String], positions: [Int], duplicated: [Bool]) {
            var titleCounts: [String: Int] = [:]
            for node in nodes { titleCounts[node.title, default: 0] += 1 }
            for node in nodes {
                guard result.count < MenuIndex.maxEntries else { return }
                guard path.count < MenuIndex.maxDepth else { return }
                let nodePath = path + [node.title], nodePositions = positions + [node.position]
                let nodeDuplicated = duplicated + [titleCounts[node.title, default: 0] > 1 || node.siblingsIncomplete]
                // An empty title cannot be matched at execution: skip the leaf or the whole submenu.
                guard !node.title.isEmpty else { continue }
                if node.children.isEmpty {
                    guard !node.separator, !node.truncated else { continue }
                    result.append(MenuIndexEntry(path: nodePath, positions: nodePositions, enabled: node.enabled,
                                                 checked: node.checked, duplicatedTitle: nodeDuplicated))
                } else {
                    walk(node.children, path: nodePath, positions: nodePositions, duplicated: nodeDuplicated)
                }
            }
        }
        walk(menu, path: [], positions: [], duplicated: [])
        return result
    }

    /// Like `menuSnapshot` but registers no action tokens and leaves `menuActions` untouched.
    func indexSnapshot(_ id: UUID) -> [MenuIndexEntry] {
        guard AXIsProcessTrusted(), let element = elements[id], !Task.isCancelled else { return [] }
        return Self.indexEntries(from: readIndexMenu(element))
    }

    /// Same, starting from an already open `AXMenu` element.
    func indexSnapshot(menu element: AXUIElement) -> [MenuIndexEntry] {
        guard AXIsProcessTrusted(), !Task.isCancelled else { return [] }
        return Self.indexEntries(from: readIndexMenu(element))
    }

    func liveItems(bundleID: String) -> [LiveStatusItem] {
        candidates.filter { $0.bundleID == bundleID }.map { LiveStatusItem(candidateID: $0.id, identity: $0.identity) }
    }

    func readIndexMenu(_ root: AXUIElement) -> [MenuEntry] {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        var remaining = MenuIndex.maxEntries
        return readMenu(root, depth: 0, remaining: &remaining, deadline: deadline, registerActions: false).entries
    }

    /// Reads only the selected item's exposed menu. Never opens it at the old location.
    func menuSnapshot(_ id: UUID) -> [MenuEntry] {
        menuActions.removeAll()
        openedMenuActions.removeAll()
        guard AXIsProcessTrusted(), let element = elements[id], !Task.isCancelled else { return [] }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        var remaining = 128
        return readMenu(element, depth: 0, remaining: &remaining, deadline: deadline, registerActions: true).entries
    }

    /// Result of reading one level. `cut` = the level was not (fully) read because of the depth limit,
    /// `remaining` budget, deadline, cancellation or an untrusted level; `childrenError`/`childCount`
    /// describe this element's own kAXChildren read, so callers need no separate probe.
    private struct Level {
        var entries: [MenuEntry] = []
        var cut = false
        var childrenError: AXError = .success
        var childCount = 0
    }

    /// An item is not a leaf (must not be indexed) if its submenu was cut, or children exist but no
    /// entries came out of them. `.noValue`/`.attributeUnsupported` mean "no submenu" (a real leaf);
    /// any other error means the answer is unknown and is treated as truncated.
    nonisolated static func isTruncated(childrenError: AXError, childCount: Int, cut: Bool, producedEntries: Bool) -> Bool {
        if cut { return true }
        switch childrenError {
        case .noValue, .attributeUnsupported: return false
        case .success: return childCount > 0 && !producedEntries
        default: return true
        }
    }

    /// What to do with an element whose children were (or will be) read. `depth` counts menu-item levels
    /// above the element's children (the root's items are level 1), so a submenu under an item at
    /// `MenuIndex.maxDepth` is beyond the limit. An element without children is a leaf whatever the limits.
    enum LevelLimit: Equatable, Sendable { case read, leaf, cut }

    nonisolated static func levelLimit(depth: Int, remaining: Int, childCount: Int) -> LevelLimit {
        if childCount == 0 { return .leaf }
        return depth >= MenuIndex.maxDepth || remaining <= 0 ? .cut : .read
    }

    /// Guards against pathological `AXMenu`-in-`AXMenu` nesting, which does not add item levels.
    private static let maxElementNesting = 16

    /// `depth` = item levels above this element's children (see `levelLimit`); an intermediate `AXMenu`
    /// keeps the depth, an item's submenu adds one. `nesting` counts every recursion.
    private func readMenu(_ root: AXUIElement, depth: Int, nesting: Int = 0, remaining: inout Int,
                          deadline: ContinuousClock.Instant, registerActions: Bool) -> Level {
        guard nesting < Self.maxElementNesting, ContinuousClock.now < deadline, !Task.isCancelled else { return Level(cut: true) }
        var value: CFArray?
        // Past the limits only probe for a child: an item without one is still a leaf and is indexed.
        let canDescend = Self.levelLimit(depth: depth, remaining: remaining, childCount: 1) == .read
        let requested = canDescend ? min(remaining, 128) : 1
        let childrenError = AXUIElementCopyAttributeValues(root, kAXChildrenAttribute as CFString, 0, requested, &value)
        guard childrenError == .success, let children = value as? [AnyObject] else {
            return Level(childrenError: childrenError == .success ? .failure : childrenError)
        }
        switch Self.levelLimit(depth: depth, remaining: remaining, childCount: children.count) {
        case .leaf: return Level(childCount: 0)
        case .cut: return Level(cut: true, childCount: children.count)
        case .read: break
        }
        var level = Level(childCount: children.count)
        // Index mode: roles are read once, here. An unreadable role (or a tripped deadline) could shift
        // positions, so the whole level is dropped.
        var roles: [String?] = []
        if !registerActions {
            for object in children where CFGetTypeID(object) == AXUIElementGetTypeID() {
                guard ContinuousClock.now < deadline, !Task.isCancelled else { return Level(cut: true) }
                var role: CFTypeRef?
                let ok = AXUIElementCopyAttributeValue(unsafeDowncast(object, to: AXUIElement.self), kAXRoleAttribute as CFString, &role) == .success
                roles.append(ok ? (role as? String ?? "") : nil)
            }
            guard Self.isTrustworthyLevel(roles: roles) else { return Level(cut: true, childCount: children.count) }
        }
        var itemIndex = 0, elementIndex = 0
        // A full page may mean more children exist than were requested.
        var incomplete = children.count >= requested
        for object in children {
            guard CFGetTypeID(object) == AXUIElementGetTypeID() else { continue }
            let child = unsafeDowncast(object, to: AXUIElement.self)
            let prepassRole = registerActions ? nil : roles[elementIndex]
            elementIndex += 1
            guard remaining > 0, ContinuousClock.now < deadline, !Task.isCancelled else { level.cut = true; break }
            remaining -= 1
            let role: String?
            if registerActions {
                var roleValue: CFTypeRef?
                guard AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString, &roleValue) == .success else { continue }
                role = roleValue as? String
            } else {
                role = prepassRole
            }
            if role == kAXMenuRole {
                let sub = readMenu(child, depth: depth, nesting: nesting + 1, remaining: &remaining, deadline: deadline, registerActions: registerActions)
                level.entries += sub.entries
                level.cut = level.cut || sub.cut
                continue
            }
            guard role == kAXMenuItemRole else { continue }
            let position = itemIndex
            itemIndex += 1
            var titleValue: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(child, kAXTitleAttribute as CFString, &titleValue)
            let rawTitle = titleValue as? String ?? ""
            guard rawTitle.utf8.count <= 4096 else { incomplete = true; continue }
            let title = Self.safe(rawTitle)
            var enabledValue: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(child, kAXEnabledAttribute as CFString, &enabledValue)
            let enabled = enabledValue as? Bool ?? false
            var mark: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(child, "AXMenuItemMarkChar" as CFString, &mark)
            let nestedLevel = readMenu(child, depth: depth + 1, nesting: nesting + 1, remaining: &remaining, deadline: deadline, registerActions: registerActions)
            let nested = nestedLevel.entries
            let truncated = !registerActions && Self.isTruncated(childrenError: nestedLevel.childrenError, childCount: nestedLevel.childCount,
                                                                 cut: nestedLevel.cut, producedEntries: !nested.isEmpty)
            var actions: CFArray?
            _ = AXUIElementCopyActionNames(child, &actions)
            let actionable = enabled && (actions as? [String] ?? []).contains(kAXPressAction)
            let token = registerActions && actionable && !title.isEmpty ? UUID() : nil
            if let token { menuActions[token] = (child, rawTitle) }
            level.entries.append(MenuEntry(actionID: token, title: title, enabled: enabled && (actionable || !nested.isEmpty),
                checked: !(mark as? String ?? "").isEmpty, separator: title.isEmpty && nested.isEmpty, children: nested, position: position, truncated: truncated))
        }
        if incomplete || level.cut {
            for i in level.entries.indices { level.entries[i].siblingsIncomplete = true }
        }
        return level
    }

    func performMenuAction(_ id: UUID) async -> String {
        if AXIsProcessTrusted(), !Task.isCancelled, let message = await performOpenedMenuAction(id) { return message }
        guard AXIsProcessTrusted(), !Task.isCancelled, let (element, expectedTitle) = menuActions[id] else {
            return L("Действие устарело или Accessibility недоступен. Откройте меню заново.")
        }
        var currentTitle: CFTypeRef?
        var enabled: CFTypeRef?
        var role: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role) == .success,
              role as? String == kAXMenuItemRole,
              AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &currentTitle) == .success,
              currentTitle as? String == expectedTitle,
              AXUIElementCopyAttributeValue(element, kAXEnabledAttribute as CFString, &enabled) == .success,
              enabled as? Bool == true else { return L("Пункт меню изменился или недоступен. Откройте меню заново.") }
        menuActions.removeAll()
        return L("Действие меню: %@.", String(describing: Self.status(AXUIElementPerformAction(element, kAXPressAction as CFString))))
    }
}
