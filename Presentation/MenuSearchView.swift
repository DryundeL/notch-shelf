import AppKit

/// Search field and results shown inside the shelf in search mode.
/// Only reports user intent through callbacks; executing items is the owner's job.
/// Menu titles are displayed only, never logged.
@MainActor
final class MenuSearchView: NSView, NSTextFieldDelegate {
    enum KeyCode {
        static let up: UInt16 = 126
        static let down: UInt16 = 125
        static let enter: UInt16 = 36
        static let keypadEnter: UInt16 = 76
        static let escape: UInt16 = 53
    }

    var onQueryChanged: ((String) -> Void)?
    var onExecute: ((MenuSearchResult) -> Void)?
    var onOpenMenu: ((MenuBarScanner.Candidate) -> Void)?
    var onCancel: (() -> Void)?
    /// The button of the explanation shown without Accessibility.
    var onRequestAccessibility: (() -> Void)?

    private(set) var selectedIndex = 0
    private var results: [MenuSearchResult] = []
    private var unindexed: [MenuBarScanner.Candidate] = []
    private var rows: [MenuSearchRowView] = []
    private var accessibilityRequired = false

    private let field = NSTextField()
    private let scroll = NSScrollView()
    private let document = FlippedView()
    private let messageLabel = NSTextField(wrappingLabelWithString: "")
    private let accessibilityButton = NSButton()

    private static let rowHeight: CGFloat = 24
    private static let headerHeight: CGFloat = 22
    private static let unindexedRowHeight: CGFloat = 28

    /// The view that should be first responder when search mode starts.
    var initialFirstResponder: NSView { accessibilityRequired ? accessibilityButton : field }

    var query: String { field.stringValue }

    /// Accessibility labels of the result rows, in display order.
    var resultAccessibilityLabels: [String] { rows.map { $0.accessibilityLabel() ?? "" } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        field.placeholderString = L("Поиск по меню")
        field.setAccessibilityLabel(L("Поиск по меню"))
        field.isBezeled = true
        field.bezelStyle = .roundedBezel
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.delegate = self
        addSubview(field)

        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = document
        addSubview(scroll)

        messageLabel.font = .systemFont(ofSize: 11)
        messageLabel.textColor = .secondaryLabelColor
        addSubview(messageLabel)

        accessibilityButton.title = L("Открыть настройки Accessibility")
        accessibilityButton.bezelStyle = .rounded
        accessibilityButton.target = self
        accessibilityButton.action = #selector(requestAccessibility)
        accessibilityButton.isHidden = true
        addSubview(accessibilityButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: Content

    /// Clears the query and leaves the explanation mode; call before entering search mode.
    func reset() {
        field.stringValue = ""
        accessibilityRequired = false
        field.isHidden = false
        scroll.isHidden = false
        accessibilityButton.isHidden = true
        results = []
        show(results: [], unindexed: [], appNames: [:])
    }

    /// Search is unavailable without Accessibility: an explanation and a button instead of the field.
    func showAccessibilityRequired() {
        accessibilityRequired = true
        field.stringValue = ""
        results = []
        unindexed = []
        rebuildRows(appNames: [:])
        field.isHidden = true
        scroll.isHidden = true
        accessibilityButton.isHidden = false
        messageLabel.stringValue = L("Поиску по меню нужен доступ Accessibility: без него нельзя прочитать и нажать пункты меню значков.")
        needsLayout = true
    }

    /// Keeps the selected result selected if it is still listed (a background index update must not
    /// move the selection under the user); otherwise selects the first row.
    func show(results: [MenuSearchResult], unindexed: [MenuBarScanner.Candidate], appNames: [String: String]) {
        let previous = self.results.indices.contains(selectedIndex) ? self.results[selectedIndex] : nil
        self.results = results
        self.unindexed = unindexed
        if let previous, let kept = results.firstIndex(where: { Self.sameResult($0, previous) }) {
            selectedIndex = kept
        } else {
            selectedIndex = 0
        }
        rebuildRows(appNames: appNames)
        if !accessibilityRequired {
            if !results.isEmpty { messageLabel.stringValue = "" }
            else if field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                messageLabel.stringValue = L("Введите название пункта меню.")
            } else { messageLabel.stringValue = L("Ничего не найдено.") }
        }
        needsLayout = true
    }

    private static func sameResult(_ a: MenuSearchResult, _ b: MenuSearchResult) -> Bool {
        a.bundleID == b.bundleID && a.item == b.item && a.entry.path == b.entry.path && a.entry.positions == b.entry.positions
    }

    /// `App › Submenu › Item`, prefixed with ✓ for a checked item. Unknown app names fall back to the bundle ID.
    static func rowText(_ result: MenuSearchResult, appNames: [String: String]) -> String {
        let app = appNames[result.bundleID] ?? result.bundleID
        let text = ([app] + result.entry.path).joined(separator: " › ")
        return result.entry.checked ? "✓ " + text : text
    }

    private func rebuildRows(appNames: [String: String]) {
        document.subviews.forEach { $0.removeFromSuperview() }
        rows = results.enumerated().map { index, result in
            let row = MenuSearchRowView(text: Self.rowText(result, appNames: appNames), enabled: result.entry.enabled)
            row.onClick = { [weak self] in self?.clickRow(index) }
            document.addSubview(row)
            return row
        }
        if !unindexed.isEmpty {
            let header = NSTextField(labelWithString: L("Ещё не изучено"))
            header.font = .systemFont(ofSize: 10, weight: .semibold)
            header.textColor = .tertiaryLabelColor
            document.addSubview(header)
            for candidate in unindexed {
                let row = MenuSearchUnindexedRow(name: appNames[candidate.bundleID] ?? candidate.bundleID)
                row.onOpen = { [weak self] in self?.onOpenMenu?(candidate) }
                document.addSubview(row)
            }
        }
        updateSelection()
    }

    private func updateSelection() {
        for (index, row) in rows.enumerated() { row.isSelected = index == selectedIndex }
        guard rows.indices.contains(selectedIndex) else { return }
        rows[selectedIndex].scrollToVisible(rows[selectedIndex].bounds)
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        let width = bounds.width
        var top = bounds.height
        if accessibilityRequired {
            messageLabel.preferredMaxLayoutWidth = width
            let height = messageLabel.intrinsicContentSize.height
            messageLabel.frame = CGRect(x: 0, y: top - height, width: width, height: height)
            top -= height + 10
            let size = accessibilityButton.intrinsicContentSize
            accessibilityButton.frame = CGRect(x: 0, y: top - size.height, width: min(width, size.width), height: size.height)
            return
        }
        field.frame = CGRect(x: 0, y: top - 24, width: width, height: 24)
        top -= 30
        let messageHeight: CGFloat = messageLabel.stringValue.isEmpty ? 0 : 16
        messageLabel.frame = CGRect(x: 4, y: top - messageHeight, width: max(0, width - 8), height: messageHeight)
        top -= messageHeight
        scroll.frame = CGRect(x: 0, y: 0, width: width, height: max(0, top))
        layoutDocument(width: scroll.contentSize.width)
    }

    private func layoutDocument(width: CGFloat) {
        var y: CGFloat = 0
        for view in document.subviews {
            switch view {
            case let row as MenuSearchRowView:
                row.frame = CGRect(x: 0, y: y, width: width, height: Self.rowHeight)
                y += Self.rowHeight
            case let row as MenuSearchUnindexedRow:
                row.frame = CGRect(x: 0, y: y, width: width, height: Self.unindexedRowHeight)
                y += Self.unindexedRowHeight
            default:
                y += 4
                view.frame = CGRect(x: 8, y: y, width: max(0, width - 16), height: Self.headerHeight - 4)
                y += Self.headerHeight - 4
            }
        }
        document.frame = CGRect(x: 0, y: 0, width: width, height: max(y, scroll.contentSize.height))
    }

    // MARK: Keys

    /// Handles navigation keys; returns false for keys the field should process itself.
    func handleKey(_ keyCode: UInt16) -> Bool {
        if keyCode == KeyCode.escape {
            onCancel?()
            return true
        }
        guard !accessibilityRequired else { return false }
        switch keyCode {
        case KeyCode.up:
            if !results.isEmpty { selectedIndex = max(0, selectedIndex - 1); updateSelection() }
            return true
        case KeyCode.down:
            if !results.isEmpty { selectedIndex = min(results.count - 1, selectedIndex + 1); updateSelection() }
            return true
        case KeyCode.enter, KeyCode.keypadEnter:
            executeSelected()
            return true
        default:
            return false
        }
    }

    override func keyDown(with event: NSEvent) {
        if !handleKey(event.keyCode) { super.keyDown(with: event) }
    }

    override func cancelOperation(_ sender: Any?) { onCancel?() }

    /// A disabled item is never executed.
    private func executeSelected() {
        guard results.indices.contains(selectedIndex), results[selectedIndex].entry.enabled else { return }
        onExecute?(results[selectedIndex])
    }

    private func clickRow(_ index: Int) {
        guard results.indices.contains(index) else { return }
        selectedIndex = index
        updateSelection()
        executeSelected()
    }

    @objc private func requestAccessibility() { onRequestAccessibility?() }

    // MARK: NSTextFieldDelegate

    func controlTextDidChange(_ notification: Notification) {
        onQueryChanged?(field.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveUp(_:)): return handleKey(KeyCode.up)
        case #selector(NSResponder.moveDown(_:)): return handleKey(KeyCode.down)
        case #selector(NSResponder.insertNewline(_:)): return handleKey(KeyCode.enter)
        case #selector(NSResponder.cancelOperation(_:)):
            // Leave Esc to the input method while it is composing.
            return textView.hasMarkedText() ? false : handleKey(KeyCode.escape)
        default: return false
        }
    }
}

@MainActor
private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// One result: an accessibility element of its own, labelled with the row text.
@MainActor
private final class MenuSearchRowView: NSView {
    var onClick: (() -> Void)?
    var isSelected = false { didSet { updateAppearance() } }
    private let enabled: Bool
    private let label: NSTextField

    init(text: String, enabled: Bool) {
        self.enabled = enabled
        label = NSTextField(labelWithString: text)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        label.font = .systemFont(ofSize: 12)
        label.lineBreakMode = .byTruncatingMiddle
        label.setAccessibilityElement(false)
        addSubview(label)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(text)
        setAccessibilityEnabled(enabled)
        toolTip = text
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        let height = label.intrinsicContentSize.height
        label.frame = CGRect(x: 8, y: (bounds.height - height) / 2, width: max(0, bounds.width - 16), height: height)
    }

    private func updateAppearance() {
        label.textColor = !enabled ? .tertiaryLabelColor : isSelected ? .alternateSelectedControlTextColor : .labelColor
        // A layer colour is resolved once: resolve it in this view's appearance and again when that changes.
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = isSelected ? NSColor.selectedContentBackgroundColor.cgColor : NSColor.clear.cgColor
        }
        setAccessibilitySelected(isSelected)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onClick?()
    }

    override func accessibilityPerformPress() -> Bool {
        guard enabled else { return false }
        onClick?()
        return true
    }
}

/// An owner without an indexed menu, with the «open menu» action.
@MainActor
private final class MenuSearchUnindexedRow: NSView {
    var onOpen: (() -> Void)?
    private let label: NSTextField
    private let button: NSButton

    init(name: String) {
        label = NSTextField(labelWithString: L("%@ — ещё не изучено", name))
        button = NSButton(title: L("Открыть меню"), target: nil, action: nil)
        super.init(frame: .zero)
        label.font = .systemFont(ofSize: 12)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.font = .systemFont(ofSize: 11)
        button.target = self
        button.action = #selector(open)
        button.setAccessibilityLabel(L("Открыть меню %@", name))
        addSubview(label)
        addSubview(button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let size = button.intrinsicContentSize
        button.frame = CGRect(x: bounds.width - size.width - 4, y: (bounds.height - size.height) / 2,
                              width: size.width, height: size.height)
        let height = label.intrinsicContentSize.height
        label.frame = CGRect(x: 8, y: (bounds.height - height) / 2, width: max(0, button.frame.minX - 12), height: height)
    }

    @objc private func open() { onOpen?() }
}
