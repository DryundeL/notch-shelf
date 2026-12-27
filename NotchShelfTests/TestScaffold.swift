import XCTest
import ApplicationServices
@testable import NotchShelf

final class MenuBarReportTests: XCTestCase {
    func testUnknownSelectionCannotActivateAnItem() async {
        let scanner = MenuBarScanner()
        let result = await scanner.press(UUID())
        XCTAssertEqual(result, L("Элемент устарел. Повторите сканирование."))
        let candidates = await scanner.availableCandidates()
        XCTAssertTrue(candidates.isEmpty)
    }

    func testUntrustedTextCannotInsertReportLines() {
        XCTAssertEqual(MenuBarScanner.safe("Name\n\t\r\u{0}Injected"), "NameInjected")
        XCTAssertEqual(MenuBarScanner.safe(String(repeating: "я", count: 200)).count, 128)
    }

    func testStatusesDistinguishMissingValueFromFailure() {
        XCTAssertEqual(MenuBarScanner.status(.noValue), L("значение отсутствует") + " [-25212]")
        XCTAssertEqual(MenuBarScanner.status(.cannotComplete), L("запрос не завершён") + " [-25204]")
        XCTAssertEqual(MenuBarScanner.status(.success), "OK [0]")
    }
}

final class ShelfStateTests: XCTestCase {
    func testRepeatedRequestsAreIdempotent() {
        var state = ShelfState()
        for _ in 0..<100 { state.requestOpen() }
        XCTAssertEqual(state.phase, .opening)
        state.finishOpening()
        state.requestOpen()
        XCTAssertEqual(state.phase, .open)
        for _ in 0..<100 { state.requestClose() }
        XCTAssertEqual(state.phase, .closing)
        state.finishClosing()
        XCTAssertEqual(state.phase, .closed)
    }

    func testCancellationIgnoresLateCompletion() {
        var state = ShelfState()
        state.requestOpen()
        state.cancel()
        state.finishOpening()
        XCTAssertEqual(state.phase, .closed)
        state.requestOpen()
        state.requestClose()
        state.finishOpening()
        XCTAssertEqual(state.phase, .closing)
        state.finishClosing()
        XCTAssertEqual(state.phase, .closed)
    }

    func testStatusClickDoesNotDismissAndOpeningClickIsIgnored() {
        XCTAssertFalse(ShelfDismiss.shouldClose(armed: false, pointerOnStatusButton: false))
        XCTAssertFalse(ShelfDismiss.shouldClose(armed: true, pointerOnStatusButton: true))
        XCTAssertTrue(ShelfDismiss.shouldClose(armed: true, pointerOnStatusButton: false))
    }
}

final class GeometryTests: XCTestCase {
    func testNegativeOriginAndOffscreenSourceAreClamped() throws {
        let frame = CGRect(x: -1920, y: -400, width: 1920, height: 1080)
        let visible = CGRect(x: -1920, y: -360, width: 1920, height: 1010)
        let result = try XCTUnwrap(ShelfGeometry.placement(visibleFrame: visible, screenFrame: frame, hasNotch: false, sourceX: 10000))
        XCTAssertTrue(visible.contains(result.frame))
        XCTAssertEqual(result.frame.maxX, visible.maxX - 8)
    }

    func testNotchUsesScreenCenterInPoints() throws {
        let frame = CGRect(x: 200, y: 500, width: 1500, height: 900)
        let result = try XCTUnwrap(ShelfGeometry.placement(visibleFrame: frame, screenFrame: frame, hasNotch: true, sourceX: 300))
        XCTAssertEqual(result.frame.midX, frame.midX)
    }

    func testSmallDisplayRequiresScrollAndInvalidInputIsRejected() throws {
        let frame = CGRect(x: 0, y: 0, width: 200, height: 120)
        let result = try XCTUnwrap(ShelfGeometry.placement(visibleFrame: frame, screenFrame: frame, hasNotch: false, sourceX: 100))
        XCTAssertTrue(result.requiresScroll)
        XCTAssertTrue(frame.contains(result.frame))
        XCTAssertNil(ShelfGeometry.placement(visibleFrame: .zero, screenFrame: frame, hasNotch: false, sourceX: 0))
        XCTAssertNil(ShelfGeometry.placement(visibleFrame: frame, screenFrame: frame, hasNotch: false, sourceX: .nan))
    }
}

@MainActor
final class SettingsMigrationTests: XCTestCase {
    private func withStore(_ body: (UserDefaults, UserDefaultsSettingsStore) throws -> Void) throws {
        let suite = "NotchShelfTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults, UserDefaultsSettingsStore(defaults: defaults))
    }

    func testRoundTrip() throws {
        try withStore { _, store in
            var settings = ShelfSettings.defaults
            settings.animationsEnabled = false
            try store.save(settings)
            XCTAssertEqual(store.load(), settings)
        }
    }

    func testCorruptDataIsBackedUpAndUsesDefaults() throws {
        try withStore { defaults, store in
            let data = Data("broken".utf8)
            defaults.set(data, forKey: "shelf.settings")
            XCTAssertEqual(store.load(), .defaults)
            XCTAssertEqual(defaults.data(forKey: "shelf.settings.corruptBackup"), data)
        }
    }

    func testFutureVersionIsPreserved() throws {
        try withStore { defaults, store in
            let data = Data("{\"schemaVersion\":2}".utf8)
            defaults.set(data, forKey: "shelf.settings")
            XCTAssertEqual(store.load(), .defaults)
            XCTAssertThrowsError(try store.save(.defaults))
            XCTAssertEqual(defaults.data(forKey: "shelf.settings"), data)
        }
    }

    func testUnknownKeysAreIgnoredAndInvalidValuesRejected() throws {
        try withStore { defaults, store in
            let data = try JSONEncoder().encode(ShelfSettings.defaults)
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            object["autoHideNewItems"] = true
            defaults.set(try JSONSerialization.data(withJSONObject: object), forKey: "shelf.settings")
            XCTAssertEqual(store.load(), .defaults)
            for invalid in [0, -1, 1001, Int.max] {
                var settings = ShelfSettings.defaults
                settings.animationDurationMs = invalid
                XCTAssertThrowsError(try store.save(settings))
            }
            object["defaultDisplayMode"] = "unknown"
            defaults.set(try JSONSerialization.data(withJSONObject: object), forKey: "shelf.settings")
            XCTAssertEqual(store.load(), .defaults)
        }
    }
}

@MainActor
final class SettingsModelTests: XCTestCase {
    private final class MemoryStore: SettingsStore {
        var value = ShelfSettings.defaults
        var fail = false
        func load() -> ShelfSettings { value }
        func save(_ settings: ShelfSettings) throws {
            if fail { throw SettingsStoreError.unsupportedVersion }
            value = settings
        }
    }

    func testChangeIsSavedAndRestoredByNewModel() {
        let store = MemoryStore()
        let model = SettingsModel(store: store)
        model.update { $0.animationsEnabled = false }
        XCTAssertFalse(SettingsModel(store: store).settings.animationsEnabled)
        XCTAssertNil(model.errorMessage)
    }

    func testSaveFailureDoesNotChangeDisplayedSettings() {
        let store = MemoryStore()
        store.fail = true
        let model = SettingsModel(store: store)
        model.update { $0.animationsEnabled = false }
        XCTAssertEqual(model.settings, .defaults)
        XCTAssertEqual(store.value, .defaults)
        XCTAssertNotNil(model.errorMessage)
    }
}

final class ShelfAnimationPolicyTests: XCTestCase {
    func testAllMotionCombinations() {
        for enabled in [true, false] {
            for reduced in [true, false] {
                var settings = ShelfSettings.defaults
                settings.animationsEnabled = enabled
                XCTAssertEqual(ShelfAnimationPolicy.duration(settings: settings, reduceMotion: reduced),
                               enabled && !reduced ? 0.16 : 0)
            }
        }
    }

    func testInvalidDurationNeverStartsAnimation() {
        var settings = ShelfSettings.defaults
        settings.animationDurationMs = Int.max
        XCTAssertEqual(ShelfAnimationPolicy.duration(settings: settings, reduceMotion: false), 0)
    }
}

final class DisplayPolicyTests: XCTestCase {
    private let left = DisplaySnapshot(runtimeID: 1, frame: CGRect(x: -1000, y: 0, width: 1000, height: 800),
        visibleFrame: CGRect(x: -1000, y: 0, width: 1000, height: 770), scale: 1, hasNotch: false)
    private let right = DisplaySnapshot(runtimeID: 2, frame: CGRect(x: 0, y: 0, width: 1400, height: 900),
        visibleFrame: CGRect(x: 0, y: 0, width: 1400, height: 860), scale: 2, hasNotch: true)

    func testSourceWinsOverPointerAndMain() {
        XCTAssertEqual(DisplayPolicy.target(in: [left, right], sourceID: 1, pointer: .zero, mainID: 2), left)
    }

    func testMissingSourceFallsBackToPointerThenMain() {
        XCTAssertEqual(DisplayPolicy.target(in: [left, right], sourceID: 99, pointer: CGPoint(x: -500, y: 50), mainID: 2), left)
        XCTAssertEqual(DisplayPolicy.target(in: [left, right], sourceID: nil, pointer: CGPoint(x: 9999, y: 9999), mainID: 2), right)
        XCTAssertNil(DisplayPolicy.target(in: [], sourceID: 1, pointer: .zero, mainID: 1))
    }
}

final class DisplayProfileTests: XCTestCase {
    func testDuplicateKeysFallBackWithoutSharingProfile() {
        let first = DisplaySnapshot(profileKey: "duplicate", name: "Monitor", runtimeID: 1,
            frame: .zero, visibleFrame: .zero, scale: 1, hasNotch: false)
        var second = first
        second.name = "Another name"
        var settings = ShelfSettings.defaults
        settings.perDisplayModes["duplicate"] = .minimal
        XCTAssertEqual(DisplayProfilePolicy.mode(for: first, among: [first, second], settings: settings), .floating)
    }

    func testExternalDoesNotUseNotchAndMinimalIsPreserved() {
        let display = DisplaySnapshot(profileKey: "external", runtimeID: 1,
            frame: .zero, visibleFrame: .zero, scale: 2, hasNotch: false)
        var settings = ShelfSettings.defaults
        settings.perDisplayModes["external"] = .notch
        XCTAssertEqual(DisplayProfilePolicy.mode(for: display, among: [display], settings: settings), .floating)
        settings.perDisplayModes["external"] = .minimal
        XCTAssertEqual(DisplayProfilePolicy.mode(for: display, among: [display], settings: settings), .minimal)
    }

    func testOldSettingsWithoutProfilesPreserveValues() throws {
        var settings = ShelfSettings.defaults
        settings.animationsEnabled = false
        let data = try JSONEncoder().encode(settings)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "perDisplayModes")
        let restored = try JSONDecoder().decode(ShelfSettings.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(restored, settings)
    }
}

@MainActor
final class LoginItemTests: XCTestCase {
    private final class Service: LoginItemService {
        var status: LoginItemStatus = .notRegistered
        var fail = false
        var changes = 0
        func setEnabled(_ enabled: Bool) throws {
            changes += 1
            if fail { throw SettingsStoreError.invalidSettings }
            status = enabled ? .requiresApproval : .notRegistered
        }
        func openSettings() {}
    }
    private final class Store: SettingsStore {
        var value = ShelfSettings.defaults
        func load() -> ShelfSettings { value }
        func save(_ settings: ShelfSettings) throws { value = settings }
    }
    func testInitializationNeverRegistersAndUsesSystemStatus() {
        let service = Service()
        let store = Store()
        store.value.launchAtLogin = true
        let model = SettingsModel(store: store, loginItem: service)
        XCTAssertEqual(model.loginItemStatus, .notRegistered)
        XCTAssertEqual(service.changes, 0)
        model.stop()
    }
    func testApprovalAndDisableAndExternalChange() {
        let service = Service()
        let store = Store()
        let model = SettingsModel(store: store, loginItem: service)
        model.setLaunchAtLogin(true)
        XCTAssertEqual(model.loginItemStatus, .requiresApproval)
        XCTAssertTrue(store.value.launchAtLogin)
        model.setLaunchAtLogin(false)
        XCTAssertEqual(model.loginItemStatus, .notRegistered)
        XCTAssertFalse(store.value.launchAtLogin)
        service.status = .enabled
        model.refreshLoginItem()
        XCTAssertEqual(model.loginItemStatus, .enabled)
        model.stop()
    }
    func testNotFoundAllowsExplicitRegistration() {
        let service = Service()
        service.status = .notFound
        let store = Store()
        let model = SettingsModel(store: store, loginItem: service)
        model.setLaunchAtLogin(true)
        XCTAssertEqual(service.changes, 1)
        XCTAssertEqual(model.loginItemStatus, .requiresApproval)
        XCTAssertTrue(store.value.launchAtLogin)
        model.stop()
    }

    func testFailureKeepsActualStatusAndPreference() {
        let service = Service()
        service.fail = true
        let store = Store()
        let model = SettingsModel(store: store, loginItem: service)
        model.setLaunchAtLogin(true)
        XCTAssertEqual(model.loginItemStatus, .notRegistered)
        XCTAssertFalse(store.value.launchAtLogin)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(service.changes, 1)
        model.stop()
    }
}


final class NativeVisibilityPolicyTests: XCTestCase {
    func testHidingIsAllowedOnEveryMacOS27Release() {
        func v(_ major: Int, _ minor: Int, _ patch: Int) -> OperatingSystemVersion {
            OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: patch)
        }
        XCTAssertTrue(NativeVisibilityPolicy.supportsHiding(on: v(27, 0, 1)))
        XCTAssertTrue(NativeVisibilityPolicy.supportsHiding(on: v(27, 3, 0)), "27.3 broke moving icons into the shelf")
        XCTAssertTrue(NativeVisibilityPolicy.supportsHiding(on: v(27, 9, 4)))
        XCTAssertFalse(NativeVisibilityPolicy.supportsHiding(on: v(26, 4, 0)))
        XCTAssertFalse(NativeVisibilityPolicy.supportsHiding(on: v(28, 0, 0)))
    }

    func testOnlySelectedAppIsExcludedAndManagerIsRetained() {
        XCTAssertEqual(NativeVisibilityPolicy.allowedBundleIDs(running: ["third.party", "another.app", "com.apple.controlcenter"], selected: "third.party", own: "local.notchshelf.app"),
                       ["another.app", "com.apple.controlcenter", "local.notchshelf.app"])
    }
    func testSystemSelfAndStaleSelectionsAreRejected() {
        for selected in ["com.apple.controlcenter", "local.notchshelf.app", "missing", ""] {
            XCTAssertNil(NativeVisibilityPolicy.allowedBundleIDs(running: ["com.apple.controlcenter", "local.notchshelf.app"], selected: selected, own: "local.notchshelf.app"))
        }
    }
}


@MainActor
final class MenuBarSelectionTests: XCTestCase {
    private final class Store: SettingsStore {
        func load() -> ShelfSettings { .defaults }
        func save(_ settings: ShelfSettings) throws {}
    }
    func testPermissionFailureClearsUnusableSelectionAndIsNotShownAsEmptyScan() {
        let model = SettingsModel(store: Store())
        let candidate = MenuBarScanner.Candidate(id: UUID(), pid: 1, bundleID: "first.app", label: "First")
        model.setMenuBarItems([candidate])
        model.beginInventoryRefresh(permissionGranted: false)
        XCTAssertEqual(model.inventoryState, .permissionRequired)
        XCTAssertTrue(model.menuBarItems.isEmpty)
        XCTAssertNil(model.selectedMenuBarItem)
        model.beginInventoryRefresh(permissionGranted: true)
        XCTAssertEqual(model.inventoryState, .scanning)
        model.setMenuBarItems([])
        XCTAssertEqual(model.inventoryState, .empty)
        model.setMenuBarItems([candidate])
        XCTAssertEqual(model.inventoryState, .ready)
        XCTAssertEqual(model.selectedMenuBarItem, candidate.id)
        model.stop()
    }

    func testApplicationsWithoutIconsCannotRemainSelectedForHiding() {
        let model = SettingsModel(store: Store(), iconAvailability: { $0.bundleID == "supported.app" })
        model.pendingHiddenBundleIDs = ["supported.app", "missing-icon.app"]
        model.setMenuBarItems([
            .init(id: UUID(), pid: 1, bundleID: "supported.app", label: "Supported"),
            .init(id: UUID(), pid: 2, bundleID: "missing-icon.app", label: "Missing")
        ])
        XCTAssertEqual(model.iconAvailableBundleIDs, ["supported.app"])
        XCTAssertEqual(model.pendingHiddenBundleIDs, ["supported.app"])
        XCTAssertEqual(model.menuBarItems.count, 2)
        model.stop()
    }

    func testRefreshRemovesSelectionWhenPreviouslyAvailableIconDisappears() {
        var available = true
        let model = SettingsModel(store: Store(), iconAvailability: { _ in available })
        let item = MenuBarScanner.Candidate(id: UUID(), pid: 1, bundleID: "changing.app", label: "Changing")
        model.setMenuBarItems([item])
        model.pendingHiddenBundleIDs = [item.bundleID]
        available = false
        model.setMenuBarItems([item])
        XCTAssertTrue(model.iconAvailableBundleIDs.isEmpty)
        XCTAssertTrue(model.pendingHiddenBundleIDs.isEmpty)
        model.stop()
    }

    func testRefreshPreservesSelectionOfSameLiveElement() {
        let model = SettingsModel(store: Store())
        let first = MenuBarScanner.Candidate(id: UUID(), pid: 1, bundleID: "first.app", label: "First")
        let second = MenuBarScanner.Candidate(id: UUID(), pid: 2, bundleID: "second.app", label: "Second")
        model.setMenuBarItems([first, second])
        model.selectedMenuBarItem = second.id
        model.setMenuBarItems([first, second])
        XCTAssertEqual(model.selectedMenuBarItem, second.id)
        model.setMenuBarItems([])
        XCTAssertNil(model.selectedMenuBarItem)
        model.stop()
    }
}

final class HiddenApplicationSettingsTests: XCTestCase {
    func testOversizedHiddenApplicationListIsRejected() throws {
        let encoded = try JSONEncoder().encode(ShelfSettings.defaults)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        json["hiddenBundleIDs"] = (0..<129).map { "example.app\($0)" }
        let data = try JSONSerialization.data(withJSONObject: json)
        XCTAssertFalse(try JSONDecoder().decode(ShelfSettings.self, from: data).isValid)
    }
}

final class HiddenApplicationPersistenceTests: XCTestCase {
    func testOldSchemaAndMultipleApplicationsRoundTrip() throws {
        let encoded = try JSONEncoder().encode(ShelfSettings.defaults)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        json.removeValue(forKey: "hiddenBundleIDs")
        let old = try JSONDecoder().decode(ShelfSettings.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertTrue(old.hiddenBundleIDs.isEmpty)
        var changed = old
        changed.hiddenBundleIDs = ["org.example.one", "org.example.two"]
        XCTAssertEqual(try JSONDecoder().decode(ShelfSettings.self, from: JSONEncoder().encode(changed)), changed)
        changed.hiddenBundleIDs = ["org.example.one", "org.example.one"]
        XCTAssertFalse(changed.isValid)
        changed.hiddenBundleIDs = ["../invalid"]
        XCTAssertFalse(changed.isValid)
    }

    func testMultipleSelectionKeepsAllUnselectedApplications() {
        XCTAssertEqual(NativeVisibilityPolicy.allowedBundleIDs(running: ["a", "b", "c", "com.apple.controlcenter"], selected: Set(["a", "b"]), own: "manager"), ["c", "com.apple.controlcenter", "manager"])
        XCTAssertNil(NativeVisibilityPolicy.allowedBundleIDs(running: ["a"], selected: Set(["missing"]), own: "manager"))
    }
}

@MainActor
final class VisibilityRecoveryTests: XCTestCase {
    private final class Marker: VisibilityRecoveryStore {
        var requiresRecovery = true
        func markActive() { requiresRecovery = true }
        func clear() { requiresRecovery = false }
    }
    private final class Store: SettingsStore {
        func load() -> ShelfSettings { .defaults }
        func save(_ settings: ShelfSettings) throws {}
    }
    func testUncleanSessionPausesAutomaticReapplication() {
        let marker = Marker()
        let model = SettingsModel(store: Store(), recovery: marker)
        XCTAssertTrue(model.visibilityPausedAfterCrash)
        model.applyHiddenApplications(saveSelection: false)
        XCTAssertTrue(model.hiddenCandidates.isEmpty)
        model.restoreVisibility()
        XCTAssertFalse(marker.requiresRecovery)
        XCTAssertTrue(model.visibilityPausedAfterCrash)
        model.stop()
    }
}

final class HoverGeometryTests: XCTestCase {
    func testVirtualNotchOnMonitorWithNegativeOrigin() throws {
        let screen = CGRect(x: -1920, y: -300, width: 1920, height: 1080)
        let trigger = try XCTUnwrap(HoverGeometry.trigger(screen: screen, safeTop: 0, notchLeft: nil, notchRight: nil))
        XCTAssertTrue(screen.contains(trigger))
        XCTAssertEqual(trigger.midX, screen.midX)
        XCTAssertEqual(trigger.maxY, screen.maxY)
    }
    func testPhysicalNotchTriggerNeverCoversContentBelowMenuBar() throws {
        let frame = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let trigger = try XCTUnwrap(HoverGeometry.trigger(screen: frame, safeTop: 32, notchLeft: 650, notchRight: 862))
        XCTAssertEqual(trigger, CGRect(x: 650, y: 950, width: 212, height: 32))
        XCTAssertTrue(trigger.contains(CGPoint(x: 756, y: 951)))
        XCTAssertFalse(trigger.contains(CGPoint(x: 756, y: 949)))
        XCTAssertTrue(frame.contains(trigger))
    }
    func testInvalidFramesAreRejected() {
        XCTAssertNil(HoverGeometry.trigger(screen: .zero, safeTop: 0, notchLeft: nil, notchRight: nil))
        XCTAssertNil(HoverGeometry.trigger(screen: CGRect(x: 0, y: 0, width: CGFloat.infinity, height: 100), safeTop: 0, notchLeft: nil, notchRight: nil))
    }
}



final class LocalMenuSafetyTests: XCTestCase {
    func testUnknownItemCannotOpenNativeMenuOrSupplyActions() async {
        let scanner = MenuBarScanner()
        let entries = await scanner.menuSnapshot(UUID())
        XCTAssertTrue(entries.isEmpty)
        let result = await scanner.performMenuAction(UUID())
        XCTAssertEqual(result, L("Действие устарело или Accessibility недоступен. Откройте меню заново."))
    }
}

@MainActor
final class ShelfContextMenuTests: XCTestCase {
    func testLocalMenuPreservesDisabledCheckedAndSubmenuItems() {
        let shelf = ShelfPanelController(displays: ScreenDisplayProvider())
        let commandID = UUID()
        let submenu = MenuBarScanner.MenuEntry(actionID: commandID, title: "Действие", enabled: true, checked: true, separator: false, children: [])
        let menu = shelf.makeContextMenu([
            MenuBarScanner.MenuEntry(actionID: nil, title: "Недоступно", enabled: false, checked: false, separator: false, children: []),
            MenuBarScanner.MenuEntry(actionID: nil, title: "", enabled: false, checked: false, separator: true, children: []),
            MenuBarScanner.MenuEntry(actionID: nil, title: "Подменю", enabled: true, checked: false, separator: false, children: [submenu])
        ])
        XCTAssertFalse(menu.autoenablesItems)
        XCTAssertFalse(menu.items[0].isEnabled)
        XCTAssertTrue(menu.items[1].isSeparatorItem)
        let command = menu.items[2].submenu?.items.first
        XCTAssertEqual(command?.title, "Действие")
        XCTAssertEqual(command?.state, .on)
        XCTAssertEqual(command?.representedObject as? String, commandID.uuidString)
        XCTAssertNotNil(command?.action)
        shelf.stop()
    }
}

@MainActor
final class StatusMenuTests: XCTestCase {
    func testMenuBarIconIsATemplateWithASeparateNotchAndShelf() throws {
        let icon = StatusItemController.menuBarIcon()
        XCTAssertTrue(icon.isTemplate)
        XCTAssertEqual(icon.size, NSSize(width: 20, height: 18))
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 20, pixelsHigh: 18, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        icon.draw(in: NSRect(x: 0, y: 0, width: 20, height: 18))
        NSGraphicsContext.restoreGraphicsState()
        func alpha(_ x: Int, _ y: Int) -> CGFloat { bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0 }
        XCTAssertEqual(alpha(10, 4), 1, "notch at the top")
        XCTAssertEqual(alpha(3, 4), 0, "nothing beside the notch")
        XCTAssertEqual(alpha(10, 7), 0, "a clear gap at 1x")
        XCTAssertEqual(alpha(10, 8), 0, "a clear gap at 1x")
        XCTAssertEqual(alpha(4, 12), 1, "the shelf is wider than the notch")
    }

    func testStatusMenuListsApplicationsAndOffersSettingsAndQuitImmediately() {
        let menu = StatusItemController.makeStatusMenu(applicationNames: ["VPN", "Telegram", "VPN"], settingsTarget: nil)
        XCTAssertEqual(menu.items.map(\.title), [L("Приложения в шторке"), "Telegram", "VPN", "", L("Настройки…"), L("Выйти из Notch Shelf")])
        XCTAssertFalse(menu.items[1].isEnabled)
        XCTAssertTrue(menu.items[4].isEnabled)
        XCTAssertEqual(menu.items[5].action, #selector(NSApplication.terminate(_:)))
    }
    func testEmptyShelfStillHasSettingsAndQuit() {
        let menu = StatusItemController.makeStatusMenu(applicationNames: [], settingsTarget: nil)
        XCTAssertEqual(menu.items.first?.title, L("В шторке пока нет приложений"))
        XCTAssertEqual(menu.items.suffix(2).map(\.title), [L("Настройки…"), L("Выйти из Notch Shelf")])
    }
}



@MainActor
final class ShelfFirstClickTests: XCTestCase {
    func testItemButtonAcceptsClickWithoutFirstActivatingPanel() {
        let button = ShelfItemButton(title: "", target: nil, action: nil)
        XCTAssertTrue(button.acceptsFirstMouse(for: nil))
        XCTAssertFalse(button.needsPanelToBecomeKey)
    }
}

final class AttachedShelfGeometryTests: XCTestCase {
    func testBubbleExpandsBelowCameraWithoutCoveringMenuBar() throws {
        let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let notch = CGRect(x: 650, y: 950, width: 212, height: 32)
        let layout = try XCTUnwrap(NotchShelfGeometry.layout(screen: screen, cutout: notch, itemCount: 7))
        XCTAssertEqual(layout.collapsed, notch)
        XCTAssertEqual(layout.body.maxY, notch.minY - NotchShelfGeometry.gap)
        XCTAssertEqual(NotchShelfGeometry.gap, 8)
        XCTAssertEqual(layout.body.midX, notch.midX)
        XCTAssertTrue(screen.contains(layout.body))
    }
    func testBridgeSpansGapUnderTrigger() throws {
        let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let notch = CGRect(x: 650, y: 950, width: 212, height: 32)
        let layout = try XCTUnwrap(NotchShelfGeometry.layout(screen: screen, cutout: notch, itemCount: 3))
        XCTAssertEqual(layout.bridge.minY, layout.body.maxY)
        XCTAssertEqual(layout.bridge.maxY, notch.minY)
        XCTAssertEqual(layout.bridge.width, notch.width)
        XCTAssertEqual(layout.bridge.midX, notch.midX)
        XCTAssertEqual(layout.expanded, layout.body.union(layout.bridge))
    }
    func testVirtualShapeOnExternalMonitorAndInvalidScreen() throws {
        let screen = CGRect(x: -1920, y: -300, width: 1920, height: 1080)
        let layout = try XCTUnwrap(NotchShelfGeometry.layout(screen: screen, cutout: nil, itemCount: 30))
        XCTAssertLessThanOrEqual(layout.collapsed.width, 180)
        XCTAssertLessThan(layout.body.maxY, screen.maxY - 24)
        XCTAssertTrue(screen.contains(layout.body))
        XCTAssertNil(NotchShelfGeometry.layout(screen: .zero, cutout: nil, itemCount: 1))
    }
}

final class BubbleSizingTests: XCTestCase {
    func testBubbleGrowsWithIconCountAndCentersShortRows() throws {
        let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let notch = CGRect(x: 650, y: 950, width: 212, height: 32)
        let one = try XCTUnwrap(NotchShelfGeometry.layout(screen: screen, cutout: notch, itemCount: 1))
        let six = try XCTUnwrap(NotchShelfGeometry.layout(screen: screen, cutout: notch, itemCount: 6))
        let seven = try XCTUnwrap(NotchShelfGeometry.layout(screen: screen, cutout: notch, itemCount: 7))
        XCTAssertEqual(one.body.width, 76)
        XCTAssertLessThan(one.body.width, six.body.width)
        XCTAssertGreaterThan(seven.body.height, six.body.height)
        XCTAssertLessThan(seven.body.maxY, notch.minY)
        let width = seven.body.width - 32
        let frames = BubbleIconGrid.frames(itemCount: 7, width: width)
        XCTAssertEqual(frames.count, 7)
        let rows = Dictionary(grouping: frames, by: \.minY)
        XCTAssertEqual(rows.values.map(\.count).sorted(), [3, 4])
        for row in rows.values {
            let minX = try XCTUnwrap(row.map(\.minX).min())
            let maxX = try XCTUnwrap(row.map(\.maxX).max())
            XCTAssertEqual((minX + maxX) / 2, width / 2)
        }
    }
}


final class ShelfHoverExitPolicyTests: XCTestCase {
    private let bridge = CGRect(x: 100, y: 900, width: 200, height: 8)
    private let expanded = CGRect(x: 100, y: 800, width: 200, height: 108)

    private func decide(_ p: CGPoint, opening: Bool = false, bubble: Bool = false, trigger: Bool = false) -> ShelfHoverExitPolicy.Decision {
        ShelfHoverExitPolicy.decide(pointer: p, opening: opening, expanded: expanded, bridge: bridge,
                                    insideBubble: bubble, insideTrigger: trigger)
    }

    func testPointerOnBridgeRechecksInsteadOfStayingOpenForever() {
        XCTAssertEqual(decide(CGPoint(x: 150, y: 904)), .recheck)
    }

    func testPointerInBubbleOrTriggerKeepsOpen() {
        XCTAssertEqual(decide(CGPoint(x: 150, y: 850), bubble: true), .keep)
        XCTAssertEqual(decide(CGPoint(x: 150, y: 950), trigger: true), .keep)
        XCTAssertEqual(decide(CGPoint(x: 150, y: 850), opening: true), .keep)
    }

    func testPointerElsewhereCloses() {
        XCTAssertEqual(decide(CGPoint(x: 20, y: 850)), .close)
        XCTAssertEqual(decide(CGPoint(x: 150, y: 850)), .close, "inside the frame but outside the visible bubble")
    }
}

final class BubbleMenuBarBoundaryTests: XCTestCase {
    func testExternalBubbleStaysBelowActualMenuBarEvenWhenMarkerIsShorter() throws {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let layout = try XCTUnwrap(NotchShelfGeometry.layout(screen: screen, cutout: nil, itemCount: 4, menuBarHeight: 36))
        XCTAssertEqual(layout.body.maxY, screen.maxY - 36 - 8)
        // The bridge reaches the 24 pt virtual-notch trigger, not just the taller menu bar.
        XCTAssertEqual(layout.bridge.maxY, screen.maxY - 24)
        XCTAssertEqual(layout.bridge.minY, layout.body.maxY)
    }
}



@MainActor
final class ResourceStatusIconTests: XCTestCase {
    private func fixture(includeStatusIcon: Bool, owner: String = "ru.keepcoder.Telegram", resourcePath: String = "StatusIcon.png",
                         color: NSColor = .black, edge: NSColor? = nil) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("app")
        let resources = url.appendingPathComponent("Contents/Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let info: [String: String] = ["CFBundleIdentifier": owner, "CFBundlePackageType": "APPL", "CFBundleName": "Fixture", "CFBundleIconFile": "AppIcon"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: url.appendingPathComponent("Contents/Info.plist"))
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 16, pixelsHigh: 16,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        if let bytes = bitmap.bitmapData { memset(bytes, 0, bitmap.bytesPerRow * bitmap.pixelsHigh) }
        bitmap.setColor(color, atX: 8, y: 8)
        bitmap.setColor(edge ?? color.withAlphaComponent(0.5), atX: 9, y: 8)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: resources.appendingPathComponent("AppIcon.png"))
        if includeStatusIcon {
            let resourceURL = resources.appendingPathComponent(resourcePath)
            try FileManager.default.createDirectory(at: resourceURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try png.write(to: resourceURL)
        }
        return url
    }

    func testLoadsOriginalNamedStatusResourceAsTemplate() throws {
        let url = try fixture(includeStatusIcon: true)
        defer { try? FileManager.default.removeItem(at: url) }
        let image = try XCTUnwrap(MenuBarResourceIconProvider().image(bundleID: "ru.keepcoder.Telegram", bundleURL: url))
        XCTAssertEqual(image.size, NSSize(width: 16, height: 16))
        XCTAssertTrue(image.isTemplate)
    }

    /// Vorssaint ships a near-black glyph with a slight blue tint: drawn as is, it vanishes on dark glass.
    func testNearBlackTintedStatusResourceIsTemplate() throws {
        let tinted = NSColor(deviceRed: 0.0, green: 0.04, blue: 0.1, alpha: 1)
        // Its antialiased rim is lighter but nearly transparent.
        let rim = NSColor(deviceRed: 0.3, green: 0.36, blue: 0.48, alpha: 0.2)
        let url = try fixture(includeStatusIcon: true, color: tinted, edge: rim)
        defer { try? FileManager.default.removeItem(at: url) }
        let image = try XCTUnwrap(MenuBarResourceIconProvider().image(bundleID: "ru.keepcoder.Telegram", bundleURL: url))
        XCTAssertTrue(image.isTemplate)
    }

    func testColouredStatusResourceKeepsItsColours() throws {
        let url = try fixture(includeStatusIcon: true, color: NSColor(deviceRed: 0.9, green: 0.2, blue: 0.1, alpha: 1))
        defer { try? FileManager.default.removeItem(at: url) }
        let image = try XCTUnwrap(MenuBarResourceIconProvider().image(bundleID: "ru.keepcoder.Telegram", bundleURL: url))
        XCTAssertFalse(image.isTemplate)
    }

    func testMissingStatusResourceDoesNotFallBackToDockIcon() throws {
        let url = try fixture(includeStatusIcon: false)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertNil(MenuBarResourceIconProvider().image(bundleID: "ru.keepcoder.Telegram", bundleURL: url))
    }

    func testUnknownOwnerCannotUseAnotherApplicationResource() throws {
        let url = try fixture(includeStatusIcon: true)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertNil(MenuBarResourceIconProvider().image(bundleID: "other.app", bundleURL: url))
    }
}

final class CapturePreferenceRemovalTests: XCTestCase {
    func testOldCapturePreferenceIsIgnoredWithoutLosingHiddenApplications() throws {
        var settings = ShelfSettings.defaults
        settings.hiddenBundleIDs = ["ru.keepcoder.Telegram"]
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])
        object["menuBarSnapshotsEnabled"] = true
        let restored = try JSONDecoder().decode(ShelfSettings.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(restored, settings)
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(restored)) as? [String: Any])
        XCTAssertNil(saved["menuBarSnapshotsEnabled"])
    }
}


@MainActor
extension ResourceStatusIconTests {
    func testLoadsAdditionalOwnersFromTheirRealResourceLayouts() throws {
        let layouts = ["com.vorssaint.utils": "MenuBarIcon.png", "com.jh.AWDLControl": "MenuIcon.png",
                       "pro.betterdisplay.BetterDisplay": "BetterDisplayStatus.png", "com.docker.docker": "statusItemIcon-0.png",
                       "com.todesktop.230313mzl4w4u92": "app/molten/dist/tray/darwin/trayTemplate.png"]
        for (owner, path) in layouts {
            let url = try fixture(includeStatusIcon: true, owner: owner, resourcePath: path)
            defer { try? FileManager.default.removeItem(at: url) }
            let image = try XCTUnwrap(MenuBarResourceIconProvider().image(bundleID: owner, bundleURL: url))
            XCTAssertEqual(image.size, NSSize(width: 16, height: 16))
            XCTAssertTrue(image.isTemplate)
        }
    }

    func testIdenticalNestedTrayCopiesAreNotAmbiguous() throws {
        let owner = "org.example.ElectronTool"
        let url = try fixture(includeStatusIcon: true, owner: owner, resourcePath: "app/resources/darwin/trayTemplate.png")
        defer { try? FileManager.default.removeItem(at: url) }
        let root = url.appendingPathComponent("Contents/Resources")
        let second = root.appendingPathComponent("app/molten/dist/tray/darwin/trayTemplate.png")
        try FileManager.default.createDirectory(at: second.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: root.appendingPathComponent("app/resources/darwin/trayTemplate.png"), to: second)
        XCTAssertNotNil(MenuBarResourceIconProvider().image(bundleID: owner, bundleURL: url))
    }

    func testUnsupportedVpnOwnersDoNotUseDockImage() throws {
        for owner in ["org.redshieldvpn.redshieldvpn", "org.openvpn.client.app"] {
            let url = try fixture(includeStatusIcon: false, owner: owner)
            defer { try? FileManager.default.removeItem(at: url) }
            XCTAssertNil(MenuBarResourceIconProvider().image(bundleID: owner, bundleURL: url))
        }
    }
}

@MainActor
extension ResourceStatusIconTests {
    func testPreviouslyUnknownOwnerIsDiscoveredWithoutBundleIDRegistration() throws {
        let url = try fixture(includeStatusIcon: true, owner: "org.example.NewMenuBarTool")
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertNotNil(MenuBarResourceIconProvider().image(bundleID: "org.example.NewMenuBarTool", bundleURL: url))
    }
}

@MainActor
final class ShelfDropDownDirectionTests: XCTestCase {
    func testDropDownUsesLowerEdgeWithoutHidingFirstApplicationCommand() {
        let menu = NSMenu()
        menu.addItem(withTitle: "First command", action: nil, keyEquivalent: "")
        let cell = ShelfPanelController.makeDropDownCell(menu: menu)
        XCTAssertEqual(cell.preferredEdge, .minY)
        XCTAssertTrue(cell.pullsDown)
        XCTAssertEqual(cell.menu?.items[1].title, "First command")
    }
}


final class CompleteApplicationInventoryTests: XCTestCase {
    func testMoreThan128OwnersRemainInScanOrder() {
        let processes = (1...200).map { MenuBarScanner.Process(pid: Int32($0), bundleID: "org.example.Tool\($0)", name: "Tool") }
        let ordered = MenuBarScanner.scanOrder(processes)
        XCTAssertEqual(ordered.count, 200)
        XCTAssertEqual(Set(ordered.map(\.pid)), Set(processes.map(\.pid)))
    }
}

@MainActor
final class ShelfContourHoverTests: XCTestCase {
    func testMovingIntoTransparentPaddingLeavesBubbleBeforeLeavingWindowFrame() throws {
        let view = ShelfBubbleView(frame: CGRect(x: 0, y: 0, width: 124, height: 120))
        view.bubbleRect = CGRect(x: 24, y: 24, width: 76, height: 64)
        var entered = 0
        var exited = 0
        view.onEnter = { entered += 1 }
        view.onExit = { exited += 1 }
        for point in [CGPoint(x: 62, y: 56), CGPoint(x: 20, y: 56), CGPoint(x: 10, y: 56), CGPoint(x: 62, y: 56)] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: point,
                modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                eventNumber: 0, clickCount: 0, pressure: 0))
            view.mouseMoved(with: event)
        }
        XCTAssertEqual(entered, 2)
        XCTAssertEqual(exited, 1)
        XCTAssertFalse(view.containsShelfPoint(CGPoint(x: 20, y: 56)), "shadow padding is click-through")
        XCTAssertFalse(view.containsShelfPoint(CGPoint(x: 25, y: 87)), "outside the rounded corner")
        XCTAssertTrue(view.containsShelfPoint(CGPoint(x: 62, y: 56)))
    }

    func testBubbleUsesNativeLiquidGlassWhereAvailable() throws {
        let view = ShelfBubbleView(frame: CGRect(x: 0, y: 0, width: 124, height: 120))
        view.bubbleRect = CGRect(x: 24, y: 24, width: 76, height: 64)
        if #available(macOS 26.0, *) {
            // Glass fills the bubble with the content above it as a sibling: only the glass becomes transparent.
            XCTAssertTrue(view.usesWindowGlass)
            let glass = try XCTUnwrap(view.liquidGlass as? NSGlassEffectView)
            XCTAssertTrue(glass.superview === view && view.content.superview === view)
            XCTAssertGreaterThan(try XCTUnwrap(view.subviews.firstIndex(of: view.content)), try XCTUnwrap(view.subviews.firstIndex(of: glass)))
            XCTAssertEqual(glass.frame, view.bubbleRect)
            XCTAssertEqual(glass.cornerRadius, ShelfBubbleView.cornerRadius)
            XCTAssertEqual(glass.style, .regular)
            view.glassOpacity = 0.6
            XCTAssertEqual(glass.alphaValue, 0.6, accuracy: 0.0001)
            XCTAssertEqual(view.content.alphaValue, 1)
        } else {
            XCTAssertFalse(view.usesWindowGlass)
            XCTAssertNil(view.liquidGlass)
        }
    }

    func testHiddenBubbleIsNotHitAndShowsAgain() {
        let view = ShelfBubbleView(frame: CGRect(x: 0, y: 0, width: 124, height: 120))
        view.bubbleRect = CGRect(x: 24, y: 24, width: 76, height: 64)
        view.setShown(false)
        XCTAssertFalse(view.containsShelfPoint(CGPoint(x: 62, y: 56)))
        view.setShown(true)
        XCTAssertTrue(view.containsShelfPoint(CGPoint(x: 62, y: 56)))
    }
}

@MainActor
final class ShelfReadinessTests: XCTestCase {
    private final class Displays: DisplayProvider {
        var snapshots: [DisplaySnapshot] = []
        func addObserver(_ handler: @escaping ([DisplaySnapshot]) -> Void) -> UUID { UUID() }
        func removeObserver(_ token: UUID) {}
        func refresh() {}
        func stop() {}
    }

    private func candidates(_ count: Int) -> [MenuBarScanner.Candidate] {
        (0..<count).map { .init(id: UUID(), pid: -1, bundleID: "org.example.Tool\($0)", label: "Tool \($0)") }
    }

    private func makeShelf() -> ShelfPanelController {
        ShelfPanelController(displays: Displays(), applicationNotifications: NotificationCenter(), workspaceNotifications: NotificationCenter())
    }

    func testButtonsAreReadyBeforeOpeningAndReused() {
        let shelf = makeShelf()
        defer { shelf.stop() }
        shelf.setItems(candidates(3)) { _, _ in }
        let ready = shelf.itemButtons
        XCTAssertEqual(ready.map(\.toolTip), ["Tool 0", "Tool 1", "Tool 2"])
        shelf.layoutPanelContent(bubbleSize: CGSize(width: 164, height: 64))
        XCTAssertEqual(ready.map(\.frame), BubbleIconGrid.frames(itemCount: 3, width: 132))
        XCTAssertTrue(zip(ready, shelf.itemButtons).allSatisfy { $0 === $1 }, "opening must not rebuild the buttons")
        shelf.setItems(candidates(2)) { _, _ in }
        XCTAssertEqual(shelf.itemButtons.count, 2)
        XCTAssertFalse(shelf.itemButtons.contains { ready.contains($0) })
    }

    func testEmptyListCreatesNoButtons() {
        let shelf = makeShelf()
        defer { shelf.stop() }
        shelf.setItems([]) { _, _ in }
        XCTAssertTrue(shelf.itemButtons.isEmpty)
        XCTAssertFalse(shelf.isPanelPrepared)
        shelf.setItems(candidates(1)) { _, _ in }
        XCTAssertTrue(shelf.isPanelPrepared)
        shelf.setItems([]) { _, _ in }
        XCTAssertTrue(shelf.itemButtons.isEmpty)
    }
}

@MainActor
final class ShelfMotionTests: XCTestCase {
    private func makeView() -> ShelfBubbleView {
        let view = ShelfBubbleView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
        view.bubbleRect = view.bounds
        return view
    }

    /// Only the content moves: a transform on Liquid Glass or its ancestors makes it render flat.
    func testContentMovesWhileGlassStaysStill() throws {
        let view = makeView()
        let motion = try XCTUnwrap(view.motionLayer)
        view.setShown(false)
        let hidden = motion.transform
        XCTAssertEqual(hidden.m11, 0.92, accuracy: 0.0001)
        // The top centre of the content only lifts by 6 pt; everything else shrinks towards it.
        let anchor = CGPoint(x: motion.bounds.width * (0.5 - motion.anchorPoint.x), y: motion.bounds.height * (1 - motion.anchorPoint.y))
        XCTAssertEqual(anchor.x * hidden.m11 + hidden.m41, anchor.x, accuracy: 0.0001)
        XCTAssertEqual(anchor.y * hidden.m22 + hidden.m42, anchor.y + 6, accuracy: 0.0001)
        if let glass = view.liquidGlass {
            XCTAssertTrue(CATransform3DIsIdentity(glass.layer?.transform ?? CATransform3DIdentity))
            XCTAssertTrue(CATransform3DIsIdentity(view.layer?.transform ?? CATransform3DIdentity))
        }
        view.setShown(true)
        XCTAssertTrue(CATransform3DIsIdentity(motion.transform))
    }

    func testAnimationRunsOnTheMotionLayerAndSettlesShown() throws {
        let view = makeView()
        let motion = try XCTUnwrap(view.motionLayer)
        view.setShown(false)
        view.animate(shown: true, duration: 0.16)
        XCTAssertFalse(motion.animationKeys()?.isEmpty ?? true)
        XCTAssertTrue(CATransform3DIsIdentity(motion.transform))
        view.setShown(true)
        XCTAssertTrue(motion.animationKeys()?.isEmpty ?? true)
    }

    func testZeroDurationShowsWithoutAnimation() throws {
        let view = makeView()
        let motion = try XCTUnwrap(view.motionLayer)
        view.setShown(false)
        var completed = false
        view.animate(shown: true, duration: 0) { completed = true }
        XCTAssertTrue(completed)
        XCTAssertTrue(motion.animationKeys()?.isEmpty ?? true)
        XCTAssertTrue(CATransform3DIsIdentity(motion.transform))
    }
}

@MainActor
final class ShelfItemFeedbackTests: XCTestCase {
    private func makeButton(duration: TimeInterval) -> ShelfItemButton {
        let button = ShelfItemButton(title: "", target: nil, action: nil)
        button.frame = CGRect(x: 0, y: 0, width: 40, height: 40)
        button.feedbackDuration = duration
        return button
    }

    func testHoverFillsAndClears() throws {
        let button = makeButton(duration: 0.12)
        button.isHovered = true
        XCTAssertEqual(try XCTUnwrap(button.layer?.backgroundColor).alpha, 0.12, accuracy: 0.03)
        button.isHovered = false
        XCTAssertEqual(button.layer?.backgroundColor?.alpha ?? 0, 0)
    }

    func testPressScalesAboutTheCentre() throws {
        let button = makeButton(duration: 0.12)
        button.isPressed = true
        let layer = try XCTUnwrap(button.layer)
        XCTAssertEqual(layer.transform.m11, 0.9, accuracy: 0.0001)
        let centre = layer.bounds.width * (0.5 - layer.anchorPoint.x)
        XCTAssertEqual(centre * layer.transform.m11 + layer.transform.m41, centre, accuracy: 0.0001)
        button.isPressed = false
        XCTAssertTrue(CATransform3DIsIdentity(layer.transform))
    }

    func testPressDoesNotScaleWithoutAnimations() throws {
        let button = makeButton(duration: 0)
        button.isPressed = true
        XCTAssertTrue(CATransform3DIsIdentity(try XCTUnwrap(button.layer).transform))
    }

    func testResetClearsHoverAndPress() throws {
        let button = makeButton(duration: 0.12)
        button.isHovered = true
        button.isPressed = true
        button.resetFeedback()
        XCTAssertFalse(button.isHovered || button.isPressed)
        XCTAssertEqual(button.layer?.backgroundColor?.alpha ?? 0, 0)
        XCTAssertTrue(CATransform3DIsIdentity(try XCTUnwrap(button.layer).transform))
        XCTAssertTrue(button.layer?.animationKeys()?.isEmpty ?? true)
    }

    func testFeedbackIsShortAndFollowsTheAnimationPolicy() {
        var settings = ShelfSettings.defaults
        XCTAssertEqual(ShelfAnimationPolicy.feedbackDuration(settings: settings, reduceMotion: false), 0.12)
        settings.animationDurationMs = 50
        XCTAssertEqual(ShelfAnimationPolicy.feedbackDuration(settings: settings, reduceMotion: false), 0.05)
        XCTAssertEqual(ShelfAnimationPolicy.feedbackDuration(settings: settings, reduceMotion: true), 0)
    }
}

@MainActor
final class ShelfSleepWakeTests: XCTestCase {
    private final class Displays: DisplayProvider {
        var snapshots: [DisplaySnapshot] = []
        var observers: [UUID: ([DisplaySnapshot]) -> Void] = [:]
        var refreshCount = 0
        var stopped = false
        func addObserver(_ handler: @escaping ([DisplaySnapshot]) -> Void) -> UUID {
            let token = UUID()
            observers[token] = handler
            return token
        }
        func removeObserver(_ token: UUID) { observers[token] = nil }
        func notify(_ value: [DisplaySnapshot]) { observers.values.forEach { $0(value) } }
        func refresh() { refreshCount += 1 }
        func stop() { stopped = true; observers.removeAll() }
    }

    func testSleepSuspendsHoverUntilWakeAndRefreshesDisplaysOnce() {
        let displays = Displays()
        let notifications = NotificationCenter()
        let controller = ShelfPanelController(displays: displays, applicationNotifications: NotificationCenter(), workspaceNotifications: notifications)
        notifications.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertTrue(controller.isHoverSuspended)
        displays.notify([])
        XCTAssertTrue(controller.isHoverSuspended)
        notifications.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertFalse(controller.isHoverSuspended)
        XCTAssertEqual(displays.refreshCount, 1)
        notifications.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertEqual(displays.refreshCount, 1)
        controller.stop()
    }

    func testStopRemovesSleepWakeObservers() {
        let displays = Displays()
        let notifications = NotificationCenter()
        let controller = ShelfPanelController(displays: displays, applicationNotifications: NotificationCenter(), workspaceNotifications: notifications)
        controller.stop()
        notifications.post(name: NSWorkspace.willSleepNotification, object: nil)
        notifications.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertFalse(controller.isHoverSuspended)
        XCTAssertEqual(displays.refreshCount, 0)
        // The provider is shared: a consumer unsubscribes but never stops it.
        XCTAssertTrue(displays.observers.isEmpty)
        XCTAssertFalse(displays.stopped)
    }

    func testShelfAndSettingsShareOneProviderAndBothReceiveChanges() {
        struct Store: SettingsStore {
            func load() -> ShelfSettings { .defaults }
            func save(_ settings: ShelfSettings) throws {}
        }
        let displays = Displays()
        let controller = ShelfPanelController(displays: displays, applicationNotifications: NotificationCenter(), workspaceNotifications: NotificationCenter())
        let model = SettingsModel(store: Store(), displays: displays)
        XCTAssertEqual(displays.observers.count, 2)
        let snapshot = DisplaySnapshot(runtimeID: 7, frame: CGRect(x: 0, y: 0, width: 800, height: 600),
                                       visibleFrame: CGRect(x: 0, y: 0, width: 800, height: 576), scale: 2, hasNotch: false)
        displays.notify([snapshot])
        XCTAssertEqual(model.displays, [snapshot])
        model.stop()
        controller.stop()
        XCTAssertTrue(displays.observers.isEmpty)
        XCTAssertFalse(displays.stopped)
    }
}

@MainActor
final class AccessibilityRecoveryTests: XCTestCase {
    private final class Store: SettingsStore {
        var value = ShelfSettings.defaults
        init() { value.hiddenBundleIDs = ["org.example.Tool"] }
        func load() -> ShelfSettings { value }
        func save(_ settings: ShelfSettings) throws { value = settings }
    }
    private final class Marker: VisibilityRecoveryStore {
        var requiresRecovery = false
        func markActive() { requiresRecovery = true }
        func clear() { requiresRecovery = false }
    }

    func testPermissionLossRestoresVisibilityWithoutErasingUserPreferences() {
        var trusted = true
        let store = Store()
        let marker = Marker()
        let model = SettingsModel(store: store, recovery: marker, iconAvailability: { _ in true }, accessibilityTrusted: { trusted })
        model.setMenuBarItems([.init(id: UUID(), pid: 1, bundleID: "org.example.Tool", label: "Tool")])
        marker.markActive()
        var restored = false
        model.onHiddenItems = { restored = $0.isEmpty }
        trusted = false
        XCTAssertFalse(model.requireAccessibility())
        XCTAssertTrue(restored)
        XCTAssertFalse(marker.requiresRecovery)
        XCTAssertEqual(model.inventoryState, .permissionRequired)
        XCTAssertTrue(model.menuBarItems.isEmpty)
        XCTAssertTrue(model.hiddenCandidates.isEmpty)
        XCTAssertFalse(model.visibilityBusy)
        XCTAssertTrue(model.visibilityNeedsExplicitRetry)
        XCTAssertEqual(model.settings.hiddenBundleIDs, ["org.example.Tool"])
        XCTAssertEqual(model.pendingHiddenBundleIDs, ["org.example.Tool"])
        trusted = true
        XCTAssertTrue(model.requireAccessibility())
        XCTAssertTrue(model.visibilityNeedsExplicitRetry)
        let message = model.visibilityMessage
        model.applyHiddenApplications(saveSelection: false)
        XCTAssertEqual(model.visibilityMessage, message)
        model.stop()
    }

    func testApplyingWithoutPermissionInvalidatesPreviouslyScannedItems() {
        let model = SettingsModel(store: Store(), iconAvailability: { _ in true }, accessibilityTrusted: { false })
        model.setMenuBarItems([.init(id: UUID(), pid: 1, bundleID: "org.example.Tool", label: "Tool")])
        model.applyHiddenApplications()
        XCTAssertEqual(model.inventoryState, .permissionRequired)
        XCTAssertTrue(model.menuBarItems.isEmpty)
        XCTAssertTrue(model.visibilityNeedsExplicitRetry)
        model.stop()
    }

    func testRecoveryMarkerSurvivesRecreatingStoreAndClearsExplicitly() throws {
        let suite = "NotchShelf.RecoveryTest." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        UserDefaultsVisibilityRecoveryStore(defaults: defaults).markActive()
        XCTAssertTrue(UserDefaultsVisibilityRecoveryStore(defaults: defaults).requiresRecovery)
        UserDefaultsVisibilityRecoveryStore(defaults: defaults).clear()
        XCTAssertFalse(UserDefaultsVisibilityRecoveryStore(defaults: defaults).requiresRecovery)
    }
}

@MainActor
final class LocalizationTests: XCTestCase {
    private func table(_ language: String) throws -> [String: String] {
        let path = try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj"))
        let url = URL(fileURLWithPath: path).appendingPathComponent("Localizable.strings")
        return try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: String])
    }
    func testBothLanguagesHaveCompleteMatchingKeysAndFormatArguments() throws {
        let ru = try table("ru"), en = try table("en")
        XCTAssertGreaterThan(ru.count, 120)
        XCTAssertEqual(Set(ru.keys), Set(en.keys))
        let format = try NSRegularExpression(pattern: "%(@|ld)")
        for key in ru.keys {
            let russian = try XCTUnwrap(ru[key]), english = try XCTUnwrap(en[key])
            XCTAssertFalse(english.isEmpty, key)
            func tokens(_ value: String) -> [String] {
                let string = value as NSString
                return format.matches(in: value, range: NSRange(location: 0, length: string.length)).map { string.substring(with: $0.range) }
            }
            XCTAssertEqual(tokens(russian), tokens(english), key)
        }
        XCTAssertEqual(en["Настройки…"], "Settings…")
        XCTAssertEqual(ru["Настройки…"], "Настройки…")
        XCTAssertEqual(en["Язык приложения"], "Application language")
    }
    func testFormattedTranslationKeepsUntrustedTextAsData() throws {
        let en = try table("en")
        let format = try XCTUnwrap(en["%@ — не найдено"])
        XCTAssertEqual(String(format: format, "app%@"), "app%@ — not found")
    }
}

@MainActor
final class MenuBarSectionModeTests: XCTestCase {
    private final class Store: SettingsStore {
        var value = ShelfSettings.defaults
        init() { value.menuBarSectionEnabled = true; value.hiddenBundleIDs = ["org.example.Shelf"]; value.menuBarSectionBundleIDs = ["org.example.Row"] }
        func load() -> ShelfSettings { value }
        func save(_ settings: ShelfSettings) throws { value = settings }
    }
    private final class Service: NativeVisibilityService {
        var allowed: [String] = []
        var restoreCount = 0
        var completion: (@Sendable (String?) -> Void)?
        func hide(withAllowedBundleIDs bundleIDs: [String], completion: @escaping @Sendable (String?) -> Void) {
            allowed = bundleIDs
            self.completion = completion
        }
        func restore() { restoreCount += 1 }
    }
    func testCollapseAndExpandKeepShelfHiddenAndReturnOriginalRowIcons() async {
        let service = Service(), store = Store()
        let own = Bundle.main.bundleIdentifier!
        let processes = [MenuBarScanner.Process(pid: 1, bundleID: "org.example.Shelf", name: "Shelf"),
                         .init(pid: 2, bundleID: "org.example.Row", name: "Row"),
                         .init(pid: 3, bundleID: "com.apple.controlcenter", name: "System"),
                         .init(pid: 4, bundleID: own, name: "Notch Shelf")]
        let model = SettingsModel(store: store, iconAvailability: { $0.bundleID == "org.example.Shelf" },
            accessibilityTrusted: { true }, nativeVisibility: service, installedApplication: { true }, runningProcesses: { processes })
        model.setMenuBarItems(processes.map { .init(id: UUID(), pid: $0.pid, bundleID: $0.bundleID, label: $0.name) })
        let collapsed = expectation(description: "Both groups hidden")
        model.onHiddenItems = { items in
            if model.menuBarSectionCollapsed && items.map(\.bundleID) == ["org.example.Shelf"] { collapsed.fulfill() }
        }
        model.applyHiddenApplications(saveSelection: false, sectionCollapsed: true)
        XCTAssertFalse(service.allowed.contains("org.example.Row"))
        XCTAssertFalse(service.allowed.contains("org.example.Shelf"))
        XCTAssertTrue(service.allowed.contains(own))
        XCTAssertTrue(service.allowed.contains("com.apple.controlcenter"))
        service.completion?(nil)
        await fulfillment(of: [collapsed], timeout: 2)
        XCTAssertTrue(model.menuBarSectionCollapsed)
        XCTAssertFalse(model.iconAvailableBundleIDs.contains("org.example.Row"))
        let rescanned = expectation(description: "Row collapse survives inventory refresh")
        model.onHiddenItems = { items in
            if model.menuBarSectionCollapsed && items.map(\.bundleID) == ["org.example.Shelf"] { rescanned.fulfill() }
        }
        model.setMenuBarItems(processes.map { .init(id: UUID(), pid: $0.pid, bundleID: $0.bundleID, label: $0.name) })
        model.applyHiddenApplications(saveSelection: false)
        XCTAssertFalse(service.allowed.contains("org.example.Row"))
        service.completion?(nil)
        await fulfillment(of: [rescanned], timeout: 2)
        let expanded = expectation(description: "Only shelf remains hidden")
        model.onHiddenItems = { items in
            if !model.menuBarSectionCollapsed && items.map(\.bundleID) == ["org.example.Shelf"] { expanded.fulfill() }
        }
        model.applyHiddenApplications(saveSelection: false, sectionCollapsed: false)
        XCTAssertTrue(service.allowed.contains("org.example.Row"))
        XCTAssertFalse(service.allowed.contains("org.example.Shelf"))
        service.completion?(nil)
        await fulfillment(of: [expanded], timeout: 2)
        XCTAssertEqual(store.value.hiddenBundleIDs, ["org.example.Shelf"])
        model.revealAll()
        XCTAssertFalse(model.menuBarSectionCollapsed)
        XCTAssertTrue(model.hiddenCandidates.isEmpty)
        XCTAssertTrue(store.value.hiddenBundleIDs.isEmpty)
        model.onHiddenItems = nil
        model.stop()
    }
    func testFailureRestoresBothGroupsAndPausesAutomaticRetry() async {
        let service = Service(), store = Store()
        let processes = [MenuBarScanner.Process(pid: 1, bundleID: "org.example.Shelf", name: "Shelf"), .init(pid: 2, bundleID: "org.example.Row", name: "Row")]
        let model = SettingsModel(store: store, iconAvailability: { _ in true }, accessibilityTrusted: { true }, nativeVisibility: service,
            installedApplication: { true }, runningProcesses: { processes })
        model.setMenuBarItems(processes.map { .init(id: UUID(), pid: $0.pid, bundleID: $0.bundleID, label: $0.name) })
        model.applyHiddenApplications(saveSelection: false, sectionCollapsed: true)
        let finished = expectation(description: "Failure handled")
        let observer = model.$visibilityNeedsExplicitRetry.dropFirst().sink { value in if value { finished.fulfill() } }
        service.completion?("Test failure")
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertFalse(model.menuBarSectionCollapsed)
        XCTAssertTrue(model.hiddenCandidates.isEmpty)
        XCTAssertFalse(model.visibilityBusy)
        XCTAssertGreaterThan(service.restoreCount, 0)
        observer.cancel()
        model.stop()
    }
    func testRowModeWorksWithoutShelfOrResourceImagesAndRejectsLateCompletion() async {
        let service = Service(), store = Store()
        store.value.hiddenBundleIDs = []
        let processes = [MenuBarScanner.Process(pid: 2, bundleID: "org.example.Row", name: "Row")]
        let model = SettingsModel(store: store, iconAvailability: { _ in false }, accessibilityTrusted: { true }, nativeVisibility: service,
            installedApplication: { true }, runningProcesses: { processes })
        model.setMenuBarItems(processes.map { .init(id: UUID(), pid: $0.pid, bundleID: $0.bundleID, label: $0.name) })
        let collapsed = expectation(description: "Original row icons hidden without copied images")
        model.onHiddenItems = { _ in if model.menuBarSectionCollapsed { collapsed.fulfill() } }
        model.applyHiddenApplications(saveSelection: false, sectionCollapsed: true)
        XCTAssertNotNil(service.completion)
        XCTAssertFalse(service.allowed.contains("org.example.Row"))
        service.completion?(nil)
        await fulfillment(of: [collapsed], timeout: 2)
        XCTAssertTrue(model.hiddenCandidates.isEmpty)
        model.applyHiddenApplications(saveSelection: false, sectionCollapsed: true)
        let late = service.completion
        model.revealAll()
        let mustNotRehide = expectation(description: "Cancelled completion cannot hide again")
        mustNotRehide.isInverted = true
        model.onHiddenItems = { _ in if model.menuBarSectionCollapsed { mustNotRehide.fulfill() } }
        late?(nil)
        await fulfillment(of: [mustNotRehide], timeout: 0.1)
        XCTAssertFalse(model.menuBarSectionCollapsed)
        model.onHiddenItems = nil
        model.stop()
    }

    func testOldSettingsKeepRowModeOffAndNewSettingsRoundTrip() throws {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(ShelfSettings.defaults)) as? [String: Any])
        json.removeValue(forKey: "menuBarSectionEnabled")
        let old = try JSONDecoder().decode(ShelfSettings.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertFalse(old.menuBarSectionEnabled)
        var new = old
        new.menuBarSectionEnabled = true
        new.hiddenBundleIDs = ["org.example.Shelf"]
        XCTAssertEqual(try JSONDecoder().decode(ShelfSettings.self, from: JSONEncoder().encode(new)), new)
    }
}

@MainActor
final class RunningApplicationsReconcileTests: XCTestCase {
    private final class Store: SettingsStore {
        var value = ShelfSettings.defaults
        init() { value.hiddenBundleIDs = ["org.example.Shelf"] }
        func load() -> ShelfSettings { value }
        func save(_ settings: ShelfSettings) throws { value = settings }
    }
    private final class Service: NativeVisibilityService {
        var allowed: [String] = []
        var hideCount = 0
        var restoreCount = 0
        var completion: (@Sendable (String?) -> Void)?
        func hide(withAllowedBundleIDs bundleIDs: [String], completion: @escaping @Sendable (String?) -> Void) {
            hideCount += 1
            allowed = bundleIDs
            self.completion = completion
        }
        func restore() { restoreCount += 1 }
    }
    private final class Processes {
        var value = [MenuBarScanner.Process(pid: 1, bundleID: "org.example.Shelf", name: "Shelf"),
                     .init(pid: 2, bundleID: "org.example.Other", name: "Other")]
    }

    private func hiddenModel(_ service: Service, _ processes: Processes) async -> SettingsModel {
        let model = SettingsModel(store: Store(), iconAvailability: { _ in true }, accessibilityTrusted: { true },
            nativeVisibility: service, installedApplication: { true }, runningProcesses: { processes.value })
        model.setMenuBarItems(processes.value.map { .init(id: UUID(), pid: $0.pid, bundleID: $0.bundleID, label: $0.name) })
        let hidden = expectation(description: "Hidden")
        model.onHiddenItems = { if !$0.isEmpty { hidden.fulfill() } }
        model.applyHiddenApplications(saveSelection: false)
        service.completion?(nil)
        await fulfillment(of: [hidden], timeout: 2)
        model.onHiddenItems = nil
        return model
    }

    func testUnrelatedLaunchUpdatesAllowListWithoutRevealingHiddenIcons() async {
        let service = Service(), processes = Processes()
        let model = await hiddenModel(service, processes)
        let restoresBefore = service.restoreCount
        var rescans = 0
        model.onInventoryChanged = { rescans += 1 }
        processes.value.append(.init(pid: 3, bundleID: "org.example.New", name: "New"))
        model.runningApplicationsDidChange()
        XCTAssertEqual(service.restoreCount, restoresBefore, "Hidden icons must not be revealed")
        XCTAssertEqual(service.hideCount, 2)
        XCTAssertTrue(service.allowed.contains("org.example.New"))
        XCTAssertFalse(service.allowed.contains("org.example.Shelf"))
        XCTAssertEqual(rescans, 0)
        service.completion?(nil)
        // The completion hops to the main actor.
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(model.hiddenCandidates.map(\.bundleID), ["org.example.Shelf"])
        XCTAssertTrue(model.isVisibilityActive)
        XCTAssertEqual(service.restoreCount, restoresBefore)
        // The same process set again is a no-op.
        model.runningApplicationsDidChange()
        XCTAssertEqual(service.hideCount, 2)
        model.stop()
    }

    func testRelaunchOfHiddenOwnerFallsBackToRescan() async {
        let service = Service(), processes = Processes()
        let model = await hiddenModel(service, processes)
        var rescans = 0
        model.onInventoryChanged = { rescans += 1 }
        processes.value[0] = .init(pid: 10, bundleID: "org.example.Shelf", name: "Shelf")
        model.runningApplicationsDidChange()
        XCTAssertEqual(rescans, 1)
        XCTAssertFalse(model.isVisibilityActive)
        XCTAssertEqual(service.hideCount, 1)
        model.stop()
    }

    func testSwapFailureRevealsEverythingAndRequiresExplicitRetry() async {
        let service = Service(), processes = Processes()
        let model = await hiddenModel(service, processes)
        processes.value.append(.init(pid: 3, bundleID: "org.example.New", name: "New"))
        model.runningApplicationsDidChange()
        let failed = expectation(description: "Failure handled")
        let observer = model.$visibilityNeedsExplicitRetry.dropFirst().sink { if $0 { failed.fulfill() } }
        service.completion?("Test failure")
        await fulfillment(of: [failed], timeout: 2)
        XCTAssertTrue(model.hiddenCandidates.isEmpty)
        XCTAssertFalse(model.isVisibilityActive)
        observer.cancel()
        model.stop()
    }
}

final class CommandDragPolicyTests: XCTestCase {
    private let anchor = CGRect(x: 500, y: 950, width: 32, height: 24)
    func testMovingAcrossManagerAssignsAndRemovesMembership() {
        let before = CGRect(x: 600, y: 950, width: 20, height: 24)
        let after = CGRect(x: 400, y: 950, width: 20, height: 24)
        XCTAssertEqual(MenuBarDragPolicy.membership(source: CGPoint(x: 610, y: 960), before: before, after: after, anchor: anchor), true)
        XCTAssertEqual(MenuBarDragPolicy.membership(source: CGPoint(x: 410, y: 960), before: after, after: before, anchor: anchor), false)
    }
    func testClicksUnrelatedItemsAndOffBarDropsDoNotChangeMembership() {
        let frame = CGRect(x: 400, y: 950, width: 20, height: 24)
        XCTAssertNil(MenuBarDragPolicy.membership(source: CGPoint(x: 410, y: 960), before: frame, after: frame, anchor: anchor))
        XCTAssertNil(MenuBarDragPolicy.membership(source: CGPoint(x: 100, y: 960), before: frame, after: frame.offsetBy(dx: 200, dy: 0), anchor: anchor))
        XCTAssertNil(MenuBarDragPolicy.membership(source: CGPoint(x: 410, y: 960), before: frame, after: frame.offsetBy(dx: 0, dy: -100), anchor: anchor))
        XCTAssertNil(MenuBarDragPolicy.membership(source: CGPoint(x: 410, y: 960), before: frame, after: CGRect(x: 510, y: 950, width: 10, height: 24), anchor: anchor))
    }
}

@MainActor
final class ExplicitRowMembershipTests: XCTestCase {
    private final class Store: SettingsStore {
        var value = ShelfSettings.defaults
        init() { value.menuBarSectionEnabled = true }
        func load() -> ShelfSettings { value }
        func save(_ settings: ShelfSettings) throws { value = settings }
    }
    func testOnlyExplicitMembersJoinTheGroupAndRevealAllClearsThem() {
        let model = SettingsModel(store: Store(), iconAvailability: { _ in true })
        let items = [MenuBarScanner.Candidate(id: UUID(), pid: 1, bundleID: "org.example.One", label: "One"),
                     .init(id: UUID(), pid: 2, bundleID: "org.example.Two", label: "Two")]
        model.setMenuBarItems(items)
        XCTAssertTrue(model.availableSectionBundleIDs.isEmpty)
        XCTAssertTrue(model.setSectionMembership(bundleID: items[0].bundleID, hidden: true))
        XCTAssertEqual(model.availableSectionBundleIDs, [items[0].bundleID])
        XCTAssertFalse(model.setSectionMembership(bundleID: "com.apple.controlcenter", hidden: true))
        XCTAssertTrue(model.setSectionMembership(bundleID: items[0].bundleID, hidden: false))
        XCTAssertTrue(model.availableSectionBundleIDs.isEmpty)
        XCTAssertTrue(model.setSectionMembership(bundleID: items[1].bundleID, hidden: true))
        model.revealAll()
        XCTAssertTrue(model.settings.menuBarSectionBundleIDs.isEmpty)
        model.stop()
    }
    func testOldEnabledModeDoesNotImplicitlySelectAllApplications() throws {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(ShelfSettings.defaults)) as? [String: Any])
        json["menuBarSectionEnabled"] = true
        json.removeValue(forKey: "menuBarSectionBundleIDs")
        let settings = try JSONDecoder().decode(ShelfSettings.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertTrue(settings.menuBarSectionEnabled)
        XCTAssertTrue(settings.menuBarSectionBundleIDs.isEmpty)
        var invalid = settings
        invalid.menuBarSectionBundleIDs = ["org.example.One", "org.example.One"]
        XCTAssertFalse(invalid.isValid)
    }
}

final class StatusItemClickPolicyTests: XCTestCase {
    private typealias Window = StatusItemClickPolicy.WindowInfo
    private let item = CGRect(x: 1200, y: 0, width: 30, height: 24)

    func testMatchesOnlyTheOwnersSingleStatusWindowAtTheItemFrame() {
        let own = Window(id: 7, pid: 42, layer: 25, bounds: item)
        let windows = [own,
                       Window(id: 8, pid: 43, layer: 25, bounds: item),          // other owner
                       Window(id: 9, pid: 42, layer: 0, bounds: item),           // document window
                       Window(id: 10, pid: 42, layer: 25, bounds: item.offsetBy(dx: 40, dy: 0))]
        XCTAssertEqual(StatusItemClickPolicy.statusWindow(for: item, pid: 42, windows: windows), own)
        XCTAssertNil(StatusItemClickPolicy.statusWindow(for: item, pid: 44, windows: windows))
    }

    func testAmbiguousOrImplausibleFramesAreRefused() {
        let twin = [Window(id: 1, pid: 42, layer: 25, bounds: item), Window(id: 2, pid: 42, layer: 25, bounds: item)]
        XCTAssertNil(StatusItemClickPolicy.statusWindow(for: item, pid: 42, windows: twin))
        let huge = CGRect(x: 0, y: 0, width: 5000, height: 24)
        XCTAssertNil(StatusItemClickPolicy.statusWindow(for: huge, pid: 42, windows: [Window(id: 1, pid: 42, layer: 25, bounds: huge)]))
        XCTAssertNil(StatusItemClickPolicy.clickPoint(frame: CGRect(x: CGFloat.nan, y: 0, width: 10, height: 10), menuBars: [], blocked: []))
    }

    func testTargetUsesTheMatchingStatusWindow() {
        let own = Window(id: 7, pid: 42, layer: 25, bounds: item)
        XCTAssertEqual(StatusItemClickPolicy.target(for: item, pid: 42, windows: [own], ownerAtCenter: nil),
                       .init(pid: 42, windowID: 7))
    }

    /// macOS 27.3 lists no status item windows of other apps: the AX owner under the item's centre attributes the click.
    func testTargetFallsBackToTheAccessibilityOwnerWhenNoStatusWindowsAreListed() {
        let unrelated = [Window(id: 3, pid: 42, layer: 0, bounds: .zero), Window(id: 8, pid: 43, layer: 25, bounds: item)]
        XCTAssertEqual(StatusItemClickPolicy.target(for: item, pid: 42, windows: unrelated, ownerAtCenter: 42),
                       .init(pid: 42, windowID: nil))
        XCTAssertNil(StatusItemClickPolicy.target(for: item, pid: 42, windows: unrelated, ownerAtCenter: 43), "another app is there")
        XCTAssertNil(StatusItemClickPolicy.target(for: item, pid: 42, windows: unrelated, ownerAtCenter: nil), "nothing attributable")
    }

    func testTargetRefusesWhenTheOwnersStatusWindowsDoNotMatch() {
        let elsewhere = [Window(id: 10, pid: 42, layer: 25, bounds: item.offsetBy(dx: 40, dy: 0))]
        XCTAssertNil(StatusItemClickPolicy.target(for: item, pid: 42, windows: elsewhere, ownerAtCenter: 42))
        let huge = CGRect(x: 0, y: 0, width: 5000, height: 24)
        XCTAssertNil(StatusItemClickPolicy.target(for: huge, pid: 42, windows: [], ownerAtCenter: 42))
    }

    func testShelfPressFollowUp() {
        typealias F = ShelfPressFollowUp
        XCTAssertEqual(F.decide(delivered: false, menuFound: false, ownerOpenedWindows: false), .forwardClick)
        XCTAssertEqual(F.decide(delivered: true, menuFound: true, ownerOpenedWindows: true), .showMenu)
        // The press opened the app's own panel: a second (forwarded) click would close it again.
        XCTAssertEqual(F.decide(delivered: true, menuFound: false, ownerOpenedWindows: true), .leaveOpen)
        XCTAssertEqual(F.decide(delivered: true, menuFound: false, ownerOpenedWindows: false), .forwardClick)
    }

    func testClickPointRequiresMenuBarAndAvoidsTheNotch() {
        let bar = CGRect(x: 0, y: 0, width: 1512, height: 38)
        let notch = CGRect(x: 662, y: 0, width: 188, height: 38)
        XCTAssertEqual(StatusItemClickPolicy.clickPoint(frame: item, menuBars: [bar], blocked: [notch]), CGPoint(x: 1215, y: 12))
        let underNotch = CGRect(x: 840, y: 0, width: 30, height: 24)
        XCTAssertNil(StatusItemClickPolicy.clickPoint(frame: underNotch, menuBars: [bar], blocked: [notch]))
        XCTAssertNil(StatusItemClickPolicy.clickPoint(frame: item.offsetBy(dx: 0, dy: 300), menuBars: [bar], blocked: []))
    }

    func testOpenedWindowsIgnoreExistingAndDocumentWindows() {
        let now = [Window(id: 1, pid: 42, layer: 25, bounds: item),
                   Window(id: 2, pid: 42, layer: 101, bounds: .zero),
                   Window(id: 3, pid: 42, layer: 0, bounds: .zero),
                   Window(id: 4, pid: 43, layer: 101, bounds: .zero)]
        XCTAssertEqual(StatusItemClickPolicy.openedWindows(before: [1], now: now, pid: 42), [2])
    }

    func testTopLeftConversion() {
        let converted = StatusItemClickPolicy.topLeftRect(CGRect(x: 10, y: 944, width: 100, height: 38), primaryScreenMaxY: 982)
        XCTAssertEqual(converted, CGRect(x: 10, y: 0, width: 100, height: 38))
    }
}

@MainActor
final class TemporaryRevealTests: XCTestCase {
    private final class Store: SettingsStore {
        var value = ShelfSettings.defaults
        init(hidden: [String]) { value.hiddenBundleIDs = hidden }
        func load() -> ShelfSettings { value }
        func save(_ settings: ShelfSettings) throws { value = settings }
    }
    private final class Service: NativeVisibilityService {
        var allowed: [String] = []
        var hideCount = 0
        var restoreCount = 0
        var completion: (@Sendable (String?) -> Void)?
        func hide(withAllowedBundleIDs bundleIDs: [String], completion: @escaping @Sendable (String?) -> Void) {
            hideCount += 1
            allowed = bundleIDs
            self.completion = completion
        }
        func restore() { restoreCount += 1 }
    }
    private let processes = [MenuBarScanner.Process(pid: 1, bundleID: "org.example.A", name: "A"),
                             .init(pid: 2, bundleID: "org.example.B", name: "B"),
                             .init(pid: 3, bundleID: "org.example.Other", name: "Other")]

    private func hiddenModel(_ service: Service, hidden: [String]) async -> SettingsModel {
        let processes = self.processes
        let model = SettingsModel(store: Store(hidden: hidden), iconAvailability: { _ in true }, accessibilityTrusted: { true },
            nativeVisibility: service, installedApplication: { true }, runningProcesses: { processes })
        model.setMenuBarItems(processes.map { .init(id: UUID(), pid: $0.pid, bundleID: $0.bundleID, label: $0.name) })
        let applied = expectation(description: "Hidden")
        model.onHiddenItems = { if !$0.isEmpty { applied.fulfill() } }
        model.applyHiddenApplications(saveSelection: false)
        service.completion?(nil)
        await fulfillment(of: [applied], timeout: 2)
        model.onHiddenItems = nil
        return model
    }

    private func reveal(_ model: SettingsModel, _ bundleID: String, _ service: Service) async -> String? {
        let done = expectation(description: "Revealed")
        var result: String? = "pending"
        model.revealTemporarily(bundleID) { result = $0; done.fulfill() }
        service.completion?(nil)
        await fulfillment(of: [done], timeout: 2)
        return result
    }

    func testRevealAllowsOnlyTheTargetAndReHidesWithoutRestoring() async {
        let service = Service()
        let model = await hiddenModel(service, hidden: ["org.example.A", "org.example.B"])
        let restores = service.restoreCount
        let result = await reveal(model, "org.example.A", service)
        XCTAssertNil(result)
        XCTAssertTrue(service.allowed.contains("org.example.A"))
        XCTAssertFalse(service.allowed.contains("org.example.B"))
        XCTAssertEqual(model.revealedBundleID, "org.example.A")
        model.endTemporaryReveal()
        XCTAssertNil(model.revealedBundleID)
        XCTAssertFalse(service.allowed.contains("org.example.A"))
        XCTAssertFalse(service.allowed.contains("org.example.B"))
        XCTAssertEqual(service.restoreCount, restores, "Swaps must never drop the restriction (no flash)")
        XCTAssertEqual(model.hiddenCandidates.count, 2, "The shelf keeps its items while one is revealed")
        model.stop()
    }

    func testRevealingTheOnlyHiddenOwnerKeepsTheAssertion() async {
        let service = Service()
        let model = await hiddenModel(service, hidden: ["org.example.A"])
        let restores = service.restoreCount
        let result = await reveal(model, "org.example.A", service)
        XCTAssertNil(result)
        XCTAssertTrue(service.allowed.contains("org.example.A"))
        XCTAssertEqual(service.restoreCount, restores)
        XCTAssertTrue(model.isVisibilityActive)
        model.endTemporaryReveal()
        XCTAssertFalse(service.allowed.contains("org.example.A"))
        model.stop()
    }

    func testRefusesUnknownOwnerAndConcurrentReveal() async {
        let service = Service()
        let model = await hiddenModel(service, hidden: ["org.example.A", "org.example.B"])
        var refusal: String?
        model.revealTemporarily("org.example.Other") { refusal = $0 }
        XCTAssertNotNil(refusal)
        model.revealTemporarily("org.example.A") { _ in }
        var second: String?
        model.revealTemporarily("org.example.B") { second = $0 }
        XCTAssertNotNil(second)
        model.stop()
    }

    func testFailedRevealSwapRestoresAndReportsOnce() async {
        let service = Service()
        let model = await hiddenModel(service, hidden: ["org.example.A"])
        let done = expectation(description: "Reported")
        var calls = 0
        var result: String?
        model.revealTemporarily("org.example.A") { calls += 1; result = $0; done.fulfill() }
        service.completion?("Test failure")
        await fulfillment(of: [done], timeout: 2)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(result, "Test failure")
        XCTAssertNil(model.revealedBundleID)
        XCTAssertFalse(model.isVisibilityActive)
        model.stop()
    }

    func testResetDuringRevealStillCompletes() async {
        let service = Service()
        let model = await hiddenModel(service, hidden: ["org.example.A"])
        let done = expectation(description: "Completed")
        model.revealTemporarily("org.example.A") { XCTAssertNotNil($0); done.fulfill() }
        model.restoreVisibility()
        service.completion?(nil)
        await fulfillment(of: [done], timeout: 2)
        model.endTemporaryReveal()
        model.stop()
    }
}

@MainActor
final class SectionToggleFlickerTests: XCTestCase {
    private final class Store: SettingsStore {
        var value = ShelfSettings.defaults
        init() { value.menuBarSectionEnabled = true; value.hiddenBundleIDs = ["org.example.Shelf"]; value.menuBarSectionBundleIDs = ["org.example.Row"] }
        func load() -> ShelfSettings { value }
        func save(_ settings: ShelfSettings) throws { value = settings }
    }
    private final class Service: NativeVisibilityService {
        var allowed: [String] = []
        var restoreCount = 0
        var completion: (@Sendable (String?) -> Void)?
        func hide(withAllowedBundleIDs bundleIDs: [String], completion: @escaping @Sendable (String?) -> Void) {
            allowed = bundleIDs
            self.completion = completion
        }
        func restore() { restoreCount += 1 }
    }

    /// Expanding or collapsing the row must swap the restriction in place: dropping it first
    /// shows the shelf's icons in the menu bar for a moment (the reported flicker).
    func testTogglingRowSectionNeverDropsTheRestriction() async {
        let service = Service()
        let processes = [MenuBarScanner.Process(pid: 1, bundleID: "org.example.Shelf", name: "Shelf"),
                         .init(pid: 2, bundleID: "org.example.Row", name: "Row")]
        let model = SettingsModel(store: Store(), iconAvailability: { _ in true }, accessibilityTrusted: { true },
            nativeVisibility: service, installedApplication: { true }, runningProcesses: { processes })
        model.setMenuBarItems(processes.map { .init(id: UUID(), pid: $0.pid, bundleID: $0.bundleID, label: $0.name) })
        for collapsed in [true, false, true] {
            let done = expectation(description: "Applied \(collapsed)")
            model.onHiddenItems = { if !$0.isEmpty { done.fulfill() } }
            model.applyHiddenApplications(saveSelection: false, sectionCollapsed: collapsed)
            XCTAssertEqual(model.menuBarSectionCollapsed, false, "State is confirmed only by the system")
            XCTAssertFalse(service.allowed.contains("org.example.Shelf"), "Shelf icons stay hidden during every swap")
            XCTAssertEqual(service.allowed.contains("org.example.Row"), !collapsed)
            service.completion?(nil)
            await fulfillment(of: [done], timeout: 2)
            XCTAssertEqual(model.menuBarSectionCollapsed, collapsed)
        }
        XCTAssertEqual(service.restoreCount, 1, "Only the initial inventory reset may drop the restriction")
        model.stop()
    }
}
