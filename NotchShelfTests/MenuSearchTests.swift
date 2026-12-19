import ApplicationServices
import XCTest
@testable import NotchShelf

final class MenuIndexTests: XCTestCase {
    private func entry(_ path: [String] = ["File", "Open"]) -> MenuIndexEntry {
        MenuIndexEntry(path: path, positions: Array(0..<path.count), enabled: true, checked: false,
                       duplicatedTitle: Array(repeating: false, count: path.count))
    }

    private func owner(_ bundleID: String, position: Int = 0, observedAt: Date = Date(timeIntervalSince1970: 0),
                       entries: [MenuIndexEntry]? = nil) -> MenuIndexOwner {
        MenuIndexOwner(bundleID: bundleID,
                       item: MenuItemIdentity(axIdentifier: nil, position: position, ownerItemCount: 2),
                       entries: entries ?? [entry()], observedAt: observedAt, lastExecutedAt: [:])
    }

    private func index(_ owners: [MenuIndexOwner]) -> MenuIndex {
        MenuIndex(schemaVersion: MenuIndex.schemaVersion, owners: owners)
    }

    func testReplacingSwapsOnlySameItem() {
        let first = owner("a.app", position: 0)
        let second = owner("a.app", position: 1)
        var updated = second
        updated.entries = [entry(["Edit"])]
        let result = index([first, second]).replacing(updated)
        XCTAssertEqual(result.owners.count, 2)
        XCTAssertEqual(result.owners.first { $0.item.position == 0 }, first)
        XCTAssertEqual(result.owners.first { $0.item.position == 1 }, updated)
    }

    func testReplacingAppendsWhenAbsent() {
        let result = MenuIndex.empty.replacing(owner("a.app"))
        XCTAssertEqual(result.owners.count, 1)
    }

    func testRemovingDropsAllItemsOfBundle() {
        let result = index([owner("a.app", position: 0), owner("a.app", position: 1), owner("b.app")]).removing(bundleID: "a.app")
        XCTAssertEqual(result.owners.map(\.bundleID), ["b.app"])
    }

    func testPersistableDropsPidOwnersAndExcluded() {
        let result = index([owner("pid:42"), owner("a.app"), owner("b.app")]).persistable(excluding: ["b.app"])
        XCTAssertEqual(result.owners.map(\.bundleID), ["a.app"])
    }

    func testPersistableDropsOnlyInvalidOwnersAndEntries() {
        var badIdentifier = owner("b.app")
        badIdentifier.item.axIdentifier = String(repeating: "x", count: 129)
        let good = entry(["Edit", "Copy"])
        let mixed = owner("c.app", entries: [good, entry(["File", ""]), entry((0..<7).map { "m\($0)" })])
        var badKey = owner("d.app")
        badKey.lastExecutedAt = [String(repeating: "k", count: MenuIndex.maxExecutionKeyLength + 1): Date(timeIntervalSince1970: 0)]
        let result = index([owner("a/b"), owner("a.app"), badIdentifier, mixed, badKey]).persistable(excluding: [])
        XCTAssertTrue(result.isValid)
        XCTAssertEqual(Set(result.owners.map(\.bundleID)), ["a.app", "c.app", "d.app"])
        XCTAssertEqual(result.owners.first { $0.bundleID == "c.app" }?.entries, [good])
        XCTAssertEqual(result.owners.first { $0.bundleID == "d.app" }?.lastExecutedAt, [:])
    }

    func testClampedIdentifierFitsValidationAtCharacterBoundary() {
        let cyrillic = String(repeating: "я", count: 128)
        let clamped = MenuIndex.clampedIdentifier(cyrillic)
        XCTAssertEqual(clamped, String(repeating: "я", count: 64))
        XCTAssertEqual(MenuIndex.clampedIdentifier("ab" + String(repeating: "я", count: 63) + "z"),
                       "ab" + String(repeating: "я", count: 63))
        XCTAssertEqual(MenuIndex.clampedIdentifier("short"), "short")
        var long = owner("a.app")
        long.item.axIdentifier = clamped
        XCTAssertTrue(index([long]).isValid)
    }

    func testPersistableKeepsNewest64() {
        let owners = (0..<70).map { owner("app\($0).x", observedAt: Date(timeIntervalSince1970: Double($0))) }
        let result = index(owners).persistable(excluding: [])
        XCTAssertEqual(result.owners.count, 64)
        XCTAssertFalse(result.owners.contains { $0.bundleID == "app0.x" })
        XCTAssertTrue(result.owners.contains { $0.bundleID == "app69.x" })
    }

    func testValidityRejectsLimits() {
        XCTAssertTrue(MenuIndex.empty.isValid)
        XCTAssertTrue(index([owner("a.app")]).isValid)

        let many = (0..<129).map { _ in entry() }
        XCTAssertFalse(index([owner("a.app", entries: many)]).isValid)
        XCTAssertTrue(index([owner("a.app", entries: Array(many.prefix(128)))]).isValid)

        let deep = entry((0..<7).map { "m\($0)" })
        XCTAssertFalse(index([owner("a.app", entries: [deep])]).isValid)

        let mismatch = MenuIndexEntry(path: ["A", "B"], positions: [0], enabled: true, checked: false, duplicatedTitle: [false, false])
        XCTAssertFalse(index([owner("a.app", entries: [mismatch])]).isValid)

        var flagMismatch = entry(["A", "B"])
        flagMismatch.duplicatedTitle = [false]
        XCTAssertFalse(index([owner("a.app", entries: [flagMismatch])]).isValid)

        XCTAssertFalse(index([owner("a/b")]).isValid)
        XCTAssertFalse(index([owner("")]).isValid)
        XCTAssertFalse(index([owner("pid:42")]).isValid)
        XCTAssertFalse(MenuIndex(schemaVersion: MenuIndex.schemaVersion + 1, owners: []).isValid)
    }

    func testValidityRejectsPathElementLimits() {
        XCTAssertTrue(index([owner("a.app", entries: [entry([String(repeating: "a", count: 128)])])]).isValid)
        XCTAssertFalse(index([owner("a.app", entries: [entry([String(repeating: "a", count: 129)])])]).isValid)
        XCTAssertFalse(index([owner("a.app", entries: [entry(["File", ""])])]).isValid)
    }

    func testValidityRejectsNegativeNumbers() {
        let negative = MenuIndexEntry(path: ["A", "B"], positions: [0, -1], enabled: true, checked: false, duplicatedTitle: [false, false])
        XCTAssertFalse(index([owner("a.app", entries: [negative])]).isValid)

        var badPosition = owner("a.app")
        badPosition.item.position = -1
        XCTAssertFalse(index([badPosition]).isValid)

        var zeroCount = owner("a.app")
        zeroCount.item.ownerItemCount = 0
        XCTAssertFalse(index([zeroCount]).isValid)
    }

    func testValidityLimitsLastExecutedAt() {
        var ok = owner("a.app")
        ok.lastExecutedAt = Dictionary(uniqueKeysWithValues: (0..<128).map { ("k\($0)", Date(timeIntervalSince1970: 0)) })
        XCTAssertTrue(index([ok]).isValid)

        var tooMany = ok
        tooMany.lastExecutedAt["extra"] = Date(timeIntervalSince1970: 0)
        XCTAssertFalse(index([tooMany]).isValid)

        var longKey = owner("a.app")
        longKey.lastExecutedAt = [String(repeating: "k", count: 6 * 129 + 1): Date(timeIntervalSince1970: 0)]
        XCTAssertFalse(index([longKey]).isValid)
    }
}

final class FileMenuIndexStoreTests: XCTestCase {
    private var directory: URL!
    private var store: FileMenuIndexStore!
    private var fileURL: URL { directory.appendingPathComponent("menu-index.json") }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FileMenuIndexStoreTests-\(UUID().uuidString)", isDirectory: true)
        store = FileMenuIndexStore(directory: directory)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func entry() -> MenuIndexEntry {
        MenuIndexEntry(path: ["File", "Open"], positions: [0, 1], enabled: true, checked: false, duplicatedTitle: [false, false])
    }

    private func owner(entries: [MenuIndexEntry]? = nil) -> MenuIndexOwner {
        MenuIndexOwner(bundleID: "a.app", item: MenuItemIdentity(axIdentifier: "x", position: 0, ownerItemCount: 1),
                       entries: entries ?? [entry()], observedAt: Date(timeIntervalSince1970: 1_000),
                       lastExecutedAt: [MenuIndexOwner.executionKey(["File", "Open"]): Date(timeIntervalSince1970: 2_000)])
    }

    private func sample() -> MenuIndex { MenuIndex(schemaVersion: MenuIndex.schemaVersion, owners: [owner()]) }

    private func seed(_ data: Data, mode: Int = 0o600) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        XCTAssertTrue(FileManager.default.createFile(atPath: fileURL.path, contents: data,
                                                     attributes: [.posixPermissions: mode]))
    }

    private func assertThrows(_ expected: MenuIndexStoreError, _ body: () throws -> Void,
                              file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try body(), file: file, line: line) {
            XCTAssertEqual($0 as? MenuIndexStoreError, expected, file: file, line: line)
        }
    }

    func testRoundTripAndPermissions() throws {
        try store.save(sample())
        XCTAssertEqual(try store.load(), sample())
        let file = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        XCTAssertEqual((file[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let dir = try FileManager.default.attributesOfItem(atPath: directory.path)
        XCTAssertEqual((dir[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["menu-index.json"])
    }

    func testCyrillicLongIdentifierPersists() throws {
        var cyrillic = owner()
        cyrillic.item.axIdentifier = MenuIndex.clampedIdentifier(String(repeating: "Ж", count: 128))
        var invalid = owner()
        invalid.bundleID = "b.app"
        invalid.item.axIdentifier = String(repeating: "Ж", count: 128)
        let index = MenuIndex(schemaVersion: MenuIndex.schemaVersion, owners: [cyrillic, invalid]).persistable(excluding: [])
        try store.save(index)
        XCTAssertEqual(try store.load().owners, [cyrillic])
    }

    func testFifoAtIndexPathIsRefusedWithoutBlocking() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        XCTAssertEqual(mkfifo(fileURL.path, 0o600), 0)
        assertThrows(.insecurePermissions) { _ = try store.load() }
    }

    func testSaveOverwritesExisting() throws {
        try store.save(sample())
        try store.save(.empty)
        XCTAssertEqual(try store.load(), .empty)
    }

    func testMissingFileLoadsEmpty() throws {
        XCTAssertEqual(try store.load(), .empty)
    }

    func testCorruptFileIsNotOverwritten() throws {
        let garbage = Data("not json {".utf8)
        try seed(garbage)
        assertThrows(.unreadable) { _ = try store.load() }
        XCTAssertEqual(try Data(contentsOf: fileURL), garbage)
    }

    func testFutureSchemaIsRefused() throws {
        try seed(Data(#"{"schemaVersion":\#(MenuIndex.schemaVersion + 1),"owners":[],"extra":"x"}"#.utf8))
        assertThrows(.unsupportedVersion) { _ = try store.load() }
    }

    func testDecodedButInvalidIndexIsUnreadable() throws {
        let bad = MenuIndex(schemaVersion: MenuIndex.schemaVersion, owners: [owner(entries: [MenuIndexEntry(
            path: ["A"], positions: [-1], enabled: true, checked: false, duplicatedTitle: [false])])])
        try seed(try JSONEncoder().encode(bad))
        assertThrows(.unreadable) { _ = try store.load() }
    }

    func testOversizedFileIsUnreadable() throws {
        try seed(Data(count: 8 * 1024 * 1024 + 1))
        assertThrows(.unreadable) { _ = try store.load() }
    }

    func testWorldReadableFileIsRefused() throws {
        try store.save(sample())
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fileURL.path)
        assertThrows(.insecurePermissions) { _ = try store.load() }
    }

    func testSymlinkIsRefused() throws {
        try store.save(sample())
        let target = directory.appendingPathComponent("target.json")
        try FileManager.default.moveItem(at: fileURL, to: target)
        try FileManager.default.createSymbolicLink(at: fileURL, withDestinationURL: target)
        assertThrows(.insecurePermissions) { _ = try store.load() }
    }

    func testSaveRejectsInvalidIndex() throws {
        let invalid = MenuIndex(schemaVersion: MenuIndex.schemaVersion, owners: [owner(entries: Array(repeating: entry(), count: 129))])
        assertThrows(.writeFailed) { try store.save(invalid) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testSaveRefusesToOverwriteFutureSchemaFile() throws {
        let future = Data(#"{"schemaVersion":\#(MenuIndex.schemaVersion + 1),"owners":[]}"#.utf8)
        try seed(future)
        assertThrows(.unsupportedVersion) { try store.save(sample()) }
        XCTAssertEqual(try Data(contentsOf: fileURL), future)
    }

    func testDeleteIsIdempotent() throws {
        try store.delete()
        try store.save(sample())
        try store.delete()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        try store.delete()
    }
}

final class MenuSearchRankingTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000_000)

    private func entry(_ path: [String], enabled: Bool = true) -> MenuIndexEntry {
        MenuIndexEntry(path: path, positions: Array(0..<path.count), enabled: enabled, checked: false,
                       duplicatedTitle: Array(repeating: false, count: path.count))
    }

    private func index(_ entries: [MenuIndexEntry], bundleID: String = "a.app",
                       executed: [String: Date] = [:]) -> MenuIndex {
        let owner = MenuIndexOwner(bundleID: bundleID,
                                   item: MenuItemIdentity(axIdentifier: nil, position: 0, ownerItemCount: 1),
                                   entries: entries, observedAt: now, lastExecutedAt: executed)
        return MenuIndex(schemaVersion: MenuIndex.schemaVersion, owners: [owner])
    }

    private func rank(_ query: String, _ index: MenuIndex, names: [String: String] = ["a.app": "App"]) -> [MenuSearchResult] {
        MenuSearchRanking.rank(query, in: index, appNames: names, now: now)
    }

    func testSubsequenceMatchesAcrossPath() {
        let idx = index([entry(["Disconnect"]), entry(["Other"])], bundleID: "ts.app")
        let result = rank("tsdisc", idx, names: ["ts.app": "Tailscale"])
        XCTAssertEqual(result.map(\.entry.path), [["Disconnect"]])
    }

    func testLeafMatchBeatsPathMatch() {
        let idx = index([entry(["Pause", "Menu"]), entry(["Menu", "Pause"])])
        let result = rank("pause", idx)
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result.first?.entry.path, ["Menu", "Pause"])
    }

    func testExactWordPrefersWordStartAlignment() {
        // Greedy puts the first "p" inside "app" and scores "app pause zz" at 20 (below "app aused zz" at 30);
        // best alignment uses the word-start "p" and scores 35.
        let idx = index([entry(["aused", "zz"]), entry(["Pause", "zz"])])
        let result = rank("pause", idx, names: ["a.app": "app"])
        XCTAssertEqual(result.map(\.entry.path), [["Pause", "zz"], ["aused", "zz"]])
        XCTAssertGreaterThan(result[0].score, result[1].score)
    }

    func testContiguousWordBeatsScatteredWordStarts() {
        let idx = index([entry(["Show All Versions Enabled"]), entry(["Autosave"]), entry(["Save As…"]), entry(["Save"])])
        let result = rank("save", idx)
        XCTAssertEqual(result.map(\.entry.path), [["Save"], ["Save As…"], ["Autosave"], ["Show All Versions Enabled"]])
    }

    func testAcronymStillFindsScatteredWordStarts() {
        let idx = index([entry(["Show All Versions Enabled"]), entry(["Other"])])
        XCTAssertEqual(rank("save", idx).map(\.entry.path), [["Show All Versions Enabled"]])
    }

    func testWordPrefixInsideTitleBeatsSubstring() {
        let idx = index([entry(["Preferences"]), entry(["Open Preferences…"]), entry(["Xpref"])])
        let result = rank("pref", idx)
        XCTAssertEqual(result.last?.entry.path, ["Xpref"])
    }

    func testRecentExecutionBoosts() {
        let a = entry(["Tools", "Run"]), b = entry(["Tools", "Rum"])
        let key = MenuIndexOwner.executionKey(b.path)
        let idx = index([a, b], executed: [key: now.addingTimeInterval(-86_400)])
        let result = rank("tools", idx)
        XCTAssertEqual(result.first?.entry.path, b.path)
    }

    func testDisabledRankBelowEnabled() {
        let idx = index([entry(["Pause"], enabled: false), entry(["Pause options", "Resume x"])])
        let result = rank("pause", idx)
        XCTAssertEqual(result.map(\.entry.enabled), [true, false])
    }

    func testBlankAndHugeQueries() {
        let entries = (0..<128).map { entry(["Menu", "aaaa item \($0)"]) }
        let many = MenuIndex(schemaVersion: MenuIndex.schemaVersion, owners: (0..<64).map { i in
            MenuIndexOwner(bundleID: "app\(i).x", item: MenuItemIdentity(axIdentifier: nil, position: i, ownerItemCount: 64),
                           entries: entries, observedAt: now, lastExecutedAt: [:])
        })
        XCTAssertEqual(rank("", many), [])
        XCTAssertEqual(rank("   ", many), [])
        XCTAssertEqual(rank("item", many).count, MenuSearchRanking.maxResults)

        let long = index([entry([String(repeating: "a", count: 130)])])
        let huge = String(repeating: "a", count: MenuSearchRanking.maxQueryLength) + String(repeating: "b", count: 9_872)
        XCTAssertEqual(rank(huge, long).count, 1)
    }

    func testCaseAndDiacriticsInsensitive() {
        let idx = index([entry(["елка"])])
        XCTAssertEqual(rank("ЁЛКА", idx).count, 1)
    }
}

final class MenuPathMatchingTests: XCTestCase {
    private func live(_ identifier: String?, position: Int, count: Int) -> LiveStatusItem {
        LiveStatusItem(candidateID: UUID(),
                       identity: MenuItemIdentity(axIdentifier: identifier, position: position, ownerItemCount: count))
    }

    private func stored(_ identifier: String?, position: Int, count: Int) -> MenuItemIdentity {
        MenuItemIdentity(axIdentifier: identifier, position: position, ownerItemCount: count)
    }

    private func node(_ title: String, enabled: Bool = true, isMenuItem: Bool = true) -> LiveMenuNode {
        LiveMenuNode(title: title, enabled: enabled, isMenuItem: isMenuItem)
    }

    func testIdentifierWinsOverPosition() {
        let items = [live("y", position: 0, count: 2), live("x", position: 1, count: 2)]
        XCTAssertEqual(MenuPathMatching.resolve(stored("x", position: 0, count: 2), among: items), items[1].candidateID)
    }

    func testPositionIdentityRequiresSameItemCount() {
        let items = (0..<3).map { live(nil, position: $0, count: 3) }
        XCTAssertNil(MenuPathMatching.resolve(stored(nil, position: 0, count: 2), among: items))
    }

    func testPositionIdentityMatchesWhenCountEqual() {
        let items = (0..<2).map { live(nil, position: $0, count: 2) }
        XCTAssertEqual(MenuPathMatching.resolve(stored(nil, position: 1, count: 2), among: items), items[1].candidateID)
    }

    func testDuplicatePositionIsAmbiguous() {
        let items = [live(nil, position: 1, count: 2), live(nil, position: 1, count: 2)]
        XCTAssertNil(MenuPathMatching.resolve(stored(nil, position: 1, count: 2), among: items))
    }

    func testDuplicateIdentifierIsAmbiguous() {
        let items = [live("x", position: 0, count: 2), live("x", position: 1, count: 2)]
        XCTAssertNil(MenuPathMatching.resolve(stored("x", position: 0, count: 2), among: items))
    }

    func testMissingIdentifierDoesNotFallBackToPosition() {
        let items = [live("other", position: 0, count: 2), live(nil, position: 1, count: 2)]
        XCTAssertNil(MenuPathMatching.resolve(stored("x", position: 0, count: 2), among: items))
    }

    func testRenamedTargetIsRefused() {
        XCTAssertEqual(MenuPathMatching.step(expectedTitle: "Connect", expectedPosition: 0, isLeaf: true, requireExactPosition: false,
                                             children: [node("Disconnect")]), .refuse)
    }

    func testNoMatchRefuses() {
        XCTAssertEqual(MenuPathMatching.step(expectedTitle: "Open", expectedPosition: 0, isLeaf: false, requireExactPosition: false, children: []), .refuse)
        XCTAssertEqual(MenuPathMatching.step(expectedTitle: "Open", expectedPosition: 0, isLeaf: false, requireExactPosition: false,
                                             children: [node("Open", isMenuItem: false)]), .refuse)
    }

    func testDisabledLeafIsRefused() {
        XCTAssertEqual(MenuPathMatching.step(expectedTitle: "Open", expectedPosition: 0, isLeaf: true, requireExactPosition: false,
                                             children: [node("Open", enabled: false)]), .refuse)
    }

    func testDisabledSubmenuParentIsAllowed() {
        XCTAssertEqual(MenuPathMatching.step(expectedTitle: "More", expectedPosition: 0, isLeaf: false, requireExactPosition: false,
                                             children: [node("More", enabled: false)]), .descend(index: 0))
    }

    func testSingleTitleMatchIgnoresPosition() {
        XCTAssertEqual(MenuPathMatching.step(expectedTitle: "Open", expectedPosition: 5, isLeaf: true, requireExactPosition: false,
                                             children: [node("Quit"), node("Open")]), .descend(index: 1))
    }

    func testDuplicateTitlesUsePosition() {
        let children = [node("A"), node("Open"), node("B"), node("Open")]
        XCTAssertEqual(MenuPathMatching.step(expectedTitle: "Open", expectedPosition: 3, isLeaf: true, requireExactPosition: false, children: children), .descend(index: 3))
        XCTAssertEqual(MenuPathMatching.step(expectedTitle: "Open", expectedPosition: 2, isLeaf: true, requireExactPosition: false, children: children), .refuse)
    }

    func testDuplicatedTitleRequiresExactPosition() {
        // Two "Connect" items were indexed; one profile is gone. The remaining one belongs to another profile.
        XCTAssertEqual(MenuPathMatching.step(expectedTitle: "Connect", expectedPosition: 3, isLeaf: true, requireExactPosition: true,
                                             children: [node("Work"), node("Connect")]), .refuse)
        XCTAssertEqual(MenuPathMatching.step(expectedTitle: "Connect", expectedPosition: 1, isLeaf: true, requireExactPosition: true,
                                             children: [node("Work"), node("Connect")]), .descend(index: 1))
        // Still duplicated now: exactly one match is required even at the expected position.
        XCTAssertEqual(MenuPathMatching.step(expectedTitle: "Connect", expectedPosition: 1, isLeaf: true, requireExactPosition: true,
                                             children: [node("Work"), node("Connect"), node("Home"), node("Connect")]), .refuse)
    }

    func testLiveTitleIsSanitisedBeforeComparison() {
        XCTAssertEqual(MenuPathMatching.step(expectedTitle: "Open", expectedPosition: 0, isLeaf: true, requireExactPosition: false,
                                             children: [node("Op\u{0007}en")]), .descend(index: 0))
    }
}

final class MenuSearchSettingsTests: XCTestCase {
    func testOldSettingsDecodeWithSearchDefaults() throws {
        let json = """
        {"schemaVersion":1,"launchAtLogin":false,"animationsEnabled":true,"animationDurationMs":160,\
        "dismissDelayMs":700,"fallbackMode":"ownPanel","defaultDisplayMode":"automatic"}
        """
        let settings = try JSONDecoder().decode(ShelfSettings.self, from: Data(json.utf8))
        XCTAssertTrue(settings.menuSearchEnabled)
        // ⌃⌥⌘Space: ⌃⌥Space is the system "Select next source in Input menu" shortcut.
        XCTAssertEqual(settings.menuSearchHotKey, HotKey(keyCode: 49, carbonModifiers: 0x1000 | 0x0800 | 0x0100))
        XCTAssertEqual(settings.menuSearchHotKey.displayString, "⌃⌥⌘Space")
        XCTAssertTrue(settings.menuIndexPersistenceEnabled)
        XCTAssertEqual(settings.menuIndexExcludedBundleIDs, [])
        XCTAssertEqual(settings.bubbleTransparencyPercent, 0, "old settings keep the system glass")
        XCTAssertTrue(settings.isValid)
    }

    func testBubbleTransparencyRoundTripsAndIsBounded() throws {
        var settings = ShelfSettings.defaults
        settings.bubbleTransparencyPercent = 40
        XCTAssertEqual(try JSONDecoder().decode(ShelfSettings.self, from: JSONEncoder().encode(settings)), settings)
        for invalid in [-1, 81, Int.max] {
            settings.bubbleTransparencyPercent = invalid
            XCTAssertFalse(settings.isValid, "\(invalid)")
        }
    }

    func testGlassOpacityFollowsTransparency() {
        XCTAssertEqual(ShelfAnimationPolicy.glassOpacity(transparencyPercent: 0), 1)
        XCTAssertEqual(ShelfAnimationPolicy.glassOpacity(transparencyPercent: 40), 0.6, accuracy: 0.0001)
        XCTAssertEqual(ShelfAnimationPolicy.glassOpacity(transparencyPercent: 80), 0.2, accuracy: 0.0001)
        XCTAssertEqual(ShelfAnimationPolicy.glassOpacity(transparencyPercent: 500), 0.2, accuracy: 0.0001, "clamped")
        XCTAssertEqual(ShelfAnimationPolicy.glassOpacity(transparencyPercent: -5), 1, "clamped")
    }

    func testSearchSettingsRoundTrip() throws {
        var settings = ShelfSettings.defaults
        settings.menuSearchEnabled = false
        settings.menuSearchHotKey = HotKey(keyCode: 0, carbonModifiers: 0x0100 | 0x0200)
        settings.menuIndexPersistenceEnabled = false
        settings.menuIndexExcludedBundleIDs = ["com.example.app"]
        let decoded = try JSONDecoder().decode(ShelfSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(decoded, settings)
    }

    func testInvalidExcludedBundleIDRejected() {
        for bad in ["", "bad id", "a/b", String(repeating: "a", count: 256)] {
            var settings = ShelfSettings.defaults
            settings.menuIndexExcludedBundleIDs = [bad]
            XCTAssertFalse(settings.isValid, bad)
        }
        var duplicates = ShelfSettings.defaults
        duplicates.menuIndexExcludedBundleIDs = ["a.b", "a.b"]
        XCTAssertFalse(duplicates.isValid)
    }

    func testHotKeyWithoutModifiersRejected() {
        var settings = ShelfSettings.defaults
        settings.menuSearchHotKey = HotKey(keyCode: 49, carbonModifiers: 0)
        XCTAssertFalse(settings.isValid)
    }

    func testHotKeyWithUnsupportedModifierOrKeyCodeRejected() {
        var settings = ShelfSettings.defaults
        settings.menuSearchHotKey = HotKey(keyCode: 49, carbonModifiers: 0x1000 | 0x0001)
        XCTAssertFalse(settings.isValid)
        settings.menuSearchHotKey = HotKey(keyCode: 0x80, carbonModifiers: 0x1000)
        XCTAssertFalse(settings.isValid)
    }

    func testShiftOnlyHotKeyRejected() {
        var settings = ShelfSettings.defaults
        settings.menuSearchHotKey = HotKey(keyCode: 0, carbonModifiers: 0x0200)
        XCTAssertFalse(settings.isValid)
        settings.menuSearchHotKey = HotKey(keyCode: 0, carbonModifiers: 0x0200 | 0x0100)
        XCTAssertTrue(settings.isValid)
    }
}

final class MenuSnapshotIndexTests: XCTestCase {
    private func entry(_ title: String, position: Int, enabled: Bool = true, checked: Bool = false,
                       separator: Bool = false, children: [MenuBarScanner.MenuEntry] = []) -> MenuBarScanner.MenuEntry {
        MenuBarScanner.MenuEntry(actionID: nil, title: title, enabled: enabled, checked: checked,
                                 separator: separator, children: children, position: position)
    }

    func testNestedLeavesBecomePaths() {
        let doc = entry("Doc", position: 2, checked: true)
        let recent = entry("Recent", position: 1, children: [doc])
        let file = entry("File", position: 0, children: [recent])
        let result = MenuBarScanner.indexEntries(from: [file])
        XCTAssertEqual(result, [MenuIndexEntry(path: ["File", "Recent", "Doc"], positions: [0, 1, 2], enabled: true, checked: true,
                                                     duplicatedTitle: [false, false, false])])
    }

    func testDuplicatedSiblingTitlesAreFlagged() {
        let work = entry("Work", position: 0, children: [entry("Connect", position: 0), entry("Quit", position: 1)])
        let result = MenuBarScanner.indexEntries(from: [
            entry("Connect", position: 0), entry("Home", position: 1), entry("Connect", position: 2), work,
        ])
        XCTAssertEqual(result.map(\.path), [["Connect"], ["Home"], ["Connect"], ["Work", "Connect"], ["Work", "Quit"]])
        XCTAssertEqual(result.map(\.duplicatedTitle), [[true], [false], [true], [false, false], [false, false]])
    }

    func testIncompleteLevelRequiresExactPosition() {
        var connect = entry("Connect", position: 4)
        connect.siblingsIncomplete = true
        let work = entry("Work", position: 0, children: [entry("Quit", position: 0)])
        let result = MenuBarScanner.indexEntries(from: [connect, work])
        XCTAssertEqual(result.map(\.path), [["Connect"], ["Work", "Quit"]])
        XCTAssertEqual(result.map(\.duplicatedTitle), [[true], [false, false]])
    }

    /// A menu that exists only while open is shown in the shelf; each enabled leaf gets a token that maps
    /// to its exact path, re-found in the reopened menu at execution.
    func testOpenedMenuTokensMapEnabledLeavesToTheirPaths() {
        let menu = [entry("Connect", position: 0), entry("", position: 1, separator: true),
                    entry("Off", position: 2, enabled: false),
                    entry("Work", position: 3, children: [entry("Quit", position: 0), entry("Quit", position: 1)])]
        let (entries, actions) = MenuBarScanner.attachOpenedMenuActions(menu)
        XCTAssertEqual(entries.map(\.title), ["Connect", "", "Off", "Work"])
        XCTAssertNil(entries[1].actionID, "separator")
        XCTAssertNil(entries[2].actionID, "disabled leaf")
        XCTAssertNil(entries[3].actionID, "submenu parent")
        let connect = try! XCTUnwrap(entries[0].actionID)
        XCTAssertEqual(actions[connect]?.path, ["Connect"])
        let second = try! XCTUnwrap(entries[3].children[1].actionID)
        XCTAssertEqual(actions[second], MenuIndexEntry(path: ["Work", "Quit"], positions: [3, 1], enabled: true, checked: false,
                                                       duplicatedTitle: [false, true]))
        XCTAssertEqual(actions.count, 3)
    }

    func testDisabledLeafIsKeptWithEnabledFlag() {
        let result = MenuBarScanner.indexEntries(from: [entry("Off", position: 3, enabled: false)])
        XCTAssertEqual(result.count, 1)
        XCTAssertFalse(result[0].enabled)
        XCTAssertEqual(result[0].positions, [3])
    }

    func testSeparatorsAndEmptyTitlesSkipped() {
        let result = MenuBarScanner.indexEntries(from: [
            entry("A", position: 0),
            entry("", position: 1, separator: true),
            entry("", position: 2),
            entry("B", position: 3)
        ])
        XCTAssertEqual(result.map(\.path), [["A"], ["B"]])
        XCTAssertEqual(result.map(\.positions), [[0], [3]])
    }

    func testSubmenuWithEmptyTitleIsSkipped() {
        let hidden = entry("", position: 0, children: [entry("Leaf", position: 0)])
        let result = MenuBarScanner.indexEntries(from: [hidden, entry("B", position: 1)])
        XCTAssertEqual(result.map(\.path), [["B"]])
    }

    func testEntryLimit() {
        let leaves = (0..<200).map { entry("Item \($0)", position: $0) }
        let result = MenuBarScanner.indexEntries(from: leaves)
        XCTAssertEqual(result.count, MenuIndex.maxEntries)
        XCTAssertEqual(result.first?.path, ["Item 0"])
    }

    func testDepthLimit() {
        var node = entry("L7", position: 0)
        for level in stride(from: 6, through: 1, by: -1) { node = entry("L\(level)", position: 0, children: [node]) }
        XCTAssertTrue(MenuBarScanner.indexEntries(from: [node]).isEmpty)
        var ok = entry("L6", position: 0)
        for level in stride(from: 5, through: 1, by: -1) { ok = entry("L\(level)", position: 0, children: [ok]) }
        XCTAssertEqual(MenuBarScanner.indexEntries(from: [ok]).first?.path.count, 6)
    }

    func testTruncatedParentIsNotIndexedAsLeaf() {
        var cut = entry("Cut", position: 0)
        cut.truncated = true
        let result = MenuBarScanner.indexEntries(from: [cut, entry("Ok", position: 1)])
        XCTAssertEqual(result.map(\.path), [["Ok"]])
    }

    func testLevelTrustworthiness() {
        XCTAssertTrue(MenuBarScanner.isTrustworthyLevel(roles: []))
        XCTAssertTrue(MenuBarScanner.isTrustworthyLevel(roles: [kAXMenuItemRole, "AXMenu", ""]))
        XCTAssertFalse(MenuBarScanner.isTrustworthyLevel(roles: [kAXMenuItemRole, nil, kAXMenuItemRole]))
    }

    func testLevelLimitKeepsLeavesPastDepthAndBudget() {
        let max = MenuIndex.maxDepth
        // Third-level leaves used to be cut because intermediate AXMenu elements counted as levels.
        XCTAssertEqual(MenuBarScanner.levelLimit(depth: 3, remaining: 10, childCount: 1), .read)
        XCTAssertEqual(MenuBarScanner.levelLimit(depth: max - 1, remaining: 10, childCount: 1), .read)
        // At the limit a submenu is cut (its parent is never indexed), but a childless item stays a leaf.
        XCTAssertEqual(MenuBarScanner.levelLimit(depth: max, remaining: 10, childCount: 1), .cut)
        XCTAssertEqual(MenuBarScanner.levelLimit(depth: max, remaining: 10, childCount: 0), .leaf)
        // Budget exhausted by the item itself: still a leaf when it has no children.
        XCTAssertEqual(MenuBarScanner.levelLimit(depth: 1, remaining: 0, childCount: 0), .leaf)
        XCTAssertEqual(MenuBarScanner.levelLimit(depth: 1, remaining: 0, childCount: 3), .cut)
    }

    func testIsTruncatedDecision() {
        func t(_ e: AXError, _ n: Int, cut: Bool = false, produced: Bool = false) -> Bool {
            MenuBarScanner.isTruncated(childrenError: e, childCount: n, cut: cut, producedEntries: produced)
        }
        XCTAssertFalse(t(.noValue, 0))
        XCTAssertFalse(t(.attributeUnsupported, 0))
        XCTAssertFalse(t(.success, 0))
        XCTAssertTrue(t(.success, 2))
        XCTAssertFalse(t(.success, 2, produced: true))
        XCTAssertTrue(t(.cannotComplete, 0))
        XCTAssertTrue(t(.failure, 0))
        XCTAssertTrue(t(.success, 0, cut: true))
        XCTAssertTrue(t(.noValue, 0, cut: true))
    }
}

@MainActor
final class GlobalHotKeyTests: XCTestCase {
    func testDisplayString() {
        XCTAssertEqual(GlobalHotKey.displayString(HotKey(keyCode: 49, carbonModifiers: 0x1000 | 0x0800)), "⌃⌥Space")
        XCTAssertEqual(GlobalHotKey.displayString(HotKey(keyCode: 0, carbonModifiers: 0x0100 | 0x0200)), "⇧⌘A")
    }

    func testInvalidHotKeyRejectedWithoutRegistration() {
        let hotKey = GlobalHotKey()
        XCTAssertThrowsError(try hotKey.register(HotKey(keyCode: 49, carbonModifiers: 0))) {
            guard case .failed = $0 as? GlobalHotKey.RegistrationError else { return XCTFail("expected .failed, got \($0)") }
        }
    }
}

private final class FakeMenuIndexStore: MenuIndexStore, @unchecked Sendable {
    private let lock = NSLock()
    private var _saves: [MenuIndex] = []
    private var _deletes = 0
    var loadResult: Result<MenuIndex, MenuIndexStoreError> = .success(.empty)
    var saveError: MenuIndexStoreError?

    var saves: [MenuIndex] { lock.lock(); defer { lock.unlock() }; return _saves }
    var deletes: Int { lock.lock(); defer { lock.unlock() }; return _deletes }

    func load() throws -> MenuIndex { try loadResult.get() }
    func save(_ index: MenuIndex) throws {
        lock.lock(); defer { lock.unlock() }
        if let saveError { throw saveError }
        _saves.append(index)
    }
    func delete() throws { lock.lock(); _deletes += 1; lock.unlock() }
}

@MainActor
private final class FakeSnapshotSource: MenuSnapshotSource {
    var list: [MenuBarScanner.Candidate] = []
    var snapshots: [UUID: [MenuIndexEntry]] = [:]
    private(set) var reads: [UUID] = []
    func candidates() async -> [MenuBarScanner.Candidate] { list }
    func indexSnapshot(_ id: UUID) async -> [MenuIndexEntry] { reads.append(id); return snapshots[id] ?? [] }
    func resetReads() { reads = [] }
}

@MainActor
final class MenuSearchControllerTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000)
    private var store = FakeMenuIndexStore()
    private var source = FakeSnapshotSource()
    private var settings = ShelfSettings.defaults

    private func makeController(store: FakeMenuIndexStore? = nil) -> MenuSearchController {
        MenuSearchController(store: store ?? self.store, source: source, settings: { [unowned self] in self.settings },
                             now: { [unowned self] in self.t0 }, appName: { $0 == "com.a" ? "Alpha" : nil },
                             saveDelay: .zero)
    }

    private func entry(_ path: [String], enabled: Bool = true) -> MenuIndexEntry {
        MenuIndexEntry(path: path, positions: Array(0..<path.count), enabled: enabled, checked: false,
                       duplicatedTitle: Array(repeating: false, count: path.count))
    }

    private func item(_ position: Int = 0, ax: String? = nil, count: Int = 2) -> MenuItemIdentity {
        MenuItemIdentity(axIdentifier: ax, position: position, ownerItemCount: count)
    }

    func testRecordReplacesOwnerAndSavesPersistable() {
        let c = makeController()
        c.record(bundleID: "com.a", item: item(), entries: [entry(["File", "Open"])])
        c.record(bundleID: "com.a", item: item(), entries: [entry(["File", "Close"])])
        c.record(bundleID: "pid:42", item: item(1), entries: [entry(["Foo"])])
        c.flushPendingSave()
        XCTAssertEqual(c.index.owners.count, 2)
        XCTAssertEqual(store.saves.count, 1)
        XCTAssertEqual(store.saves[0].owners.map(\.bundleID), ["com.a"])
        XCTAssertEqual(store.saves[0].owners[0].entries, [entry(["File", "Close"])])
        XCTAssertEqual(store.saves[0].owners[0].observedAt, t0)
    }

    func testExcludedOwnerNeverRecorded() {
        settings.menuIndexExcludedBundleIDs = ["com.a"]
        let c = makeController()
        c.record(bundleID: "com.a", item: item(), entries: [entry(["File"])])
        c.flushPendingSave()
        XCTAssertEqual(c.index, .empty)
        XCTAssertTrue(store.saves.isEmpty)
    }

    func testPersistenceOffDeletesFileKeepsMemory() {
        let c = makeController()
        c.record(bundleID: "com.a", item: item(), entries: [entry(["File"])])
        settings.menuIndexPersistenceEnabled = false
        c.settingsChanged()
        c.flushPendingSave()
        XCTAssertEqual(store.deletes, 1)
        XCTAssertTrue(store.saves.isEmpty)
        XCTAssertEqual(c.index.owners.count, 1)
    }

    func testExclusionRemovesOwnerAndSaves() {
        let c = makeController()
        c.record(bundleID: "com.a", item: item(), entries: [entry(["File"])])
        c.record(bundleID: "com.b", item: item(), entries: [entry(["Edit"])])
        c.flushPendingSave()
        settings.menuIndexExcludedBundleIDs = ["com.a"]
        c.settingsChanged()
        c.flushPendingSave()
        XCTAssertEqual(c.index.owners.map(\.bundleID), ["com.b"])
        XCTAssertEqual(store.saves.last?.owners.map(\.bundleID), ["com.b"])
    }

    func testClearDeletesBoth() {
        let c = makeController()
        c.record(bundleID: "com.a", item: item(), entries: [entry(["File"])])
        c.clear()
        XCTAssertEqual(c.index, .empty)
        XCTAssertEqual(store.deletes, 1)
        c.flushPendingSave()
        XCTAssertTrue(store.saves.isEmpty)
    }

    func testAccessibilityRevocationClearsMemoryOnly() {
        let c = makeController()
        c.record(bundleID: "com.a", item: item(), entries: [entry(["File"])])
        c.flushPendingSave()
        c.accessibilityRevoked()
        c.flushPendingSave()
        XCTAssertEqual(c.index, .empty)
        XCTAssertEqual(store.deletes, 0)
        XCTAssertEqual(store.saves.count, 1)
    }

    func testRevokedIndexIsNeverSavedUntilReload() {
        let c = makeController()
        c.record(bundleID: "com.a", item: item(), entries: [entry(["File"])])
        c.flushPendingSave()
        let saved = store.saves[0]
        c.accessibilityRevoked()
        // A settings change that empties nothing, then one that would have triggered a save before.
        settings.menuIndexExcludedBundleIDs = ["com.z"]
        c.settingsChanged()
        c.flushPendingSave()
        c.record(bundleID: "com.b", item: item(), entries: [entry(["Edit"])])
        c.flushPendingSave()
        XCTAssertEqual(store.saves.count, 1)
        XCTAssertEqual(store.deletes, 0)

        store.loadResult = .success(saved)
        c.loadPersisted()
        XCTAssertEqual(c.index.owners.map(\.bundleID), ["com.a"])
        c.record(bundleID: "com.b", item: item(), entries: [entry(["Edit"])])
        c.flushPendingSave()
        XCTAssertEqual(store.saves.count, 2)
        XCTAssertEqual(store.saves.last?.owners.map(\.bundleID), ["com.a", "com.b"])
    }

    func testExclusionWhileRevokedPurgesOnlyThatAppFromFile() {
        let c = makeController()
        c.record(bundleID: "com.a", item: item(), entries: [entry(["File"])])
        c.record(bundleID: "com.b", item: item(), entries: [entry(["Edit"])])
        c.flushPendingSave()
        store.loadResult = .success(store.saves[0])
        c.accessibilityRevoked()
        settings.menuIndexExcludedBundleIDs = ["com.a"]
        c.settingsChanged()
        c.flushPendingSave()
        XCTAssertEqual(store.saves.count, 2)
        XCTAssertEqual(store.saves.last?.owners.map(\.bundleID), ["com.b"])
        XCTAssertEqual(c.index, .empty, "memory stays empty until access is granted again")
        XCTAssertEqual(store.deletes, 0)

        // Same exclusions again: nothing new to purge, no write.
        c.settingsChanged()
        XCTAssertEqual(store.saves.count, 2)
    }

    func testExclusionWhileRevokedNeverWritesAfterLoadFailure() {
        store.loadResult = .failure(.unreadable)
        let c = makeController()
        c.loadPersisted()
        c.accessibilityRevoked()
        settings.menuIndexExcludedBundleIDs = ["com.a"]
        c.settingsChanged()
        XCTAssertTrue(store.saves.isEmpty)
    }

    func testLoadRewritesFileWithoutExcludedApps() {
        var file = MenuIndex.empty
        let owner = { (id: String) in MenuIndexOwner(bundleID: id, item: self.item(), entries: [self.entry(["File"])],
                                                     observedAt: self.t0, lastExecutedAt: [:]) }
        file = file.replacing(owner("com.a")).replacing(owner("com.b"))
        store.loadResult = .success(file)
        settings.menuIndexExcludedBundleIDs = ["com.a"]
        let c = makeController()
        c.loadPersisted()
        c.flushPendingSave()
        XCTAssertEqual(c.index.owners.map(\.bundleID), ["com.b"])
        XCTAssertEqual(store.saves.last?.owners.map(\.bundleID), ["com.b"])
    }

    func testUnrelatedSettingsChangeDoesNotRewriteFile() {
        let c = makeController()
        c.record(bundleID: "com.a", item: item(), entries: [entry(["File"])])
        c.flushPendingSave()
        settings.menuIndexExcludedBundleIDs = ["com.other"]
        settings.animationsEnabled.toggle()
        c.settingsChanged()
        c.flushPendingSave()
        XCTAssertEqual(store.saves.count, 1)
    }

    func testTurningPersistenceOnSavesMemoryIndex() {
        settings.menuIndexPersistenceEnabled = false
        let c = makeController()
        c.record(bundleID: "com.a", item: item(), entries: [entry(["File"])])
        c.flushPendingSave()
        XCTAssertTrue(store.saves.isEmpty)
        settings.menuIndexPersistenceEnabled = true
        c.settingsChanged()
        c.flushPendingSave()
        XCTAssertEqual(store.saves.last?.owners.map(\.bundleID), ["com.a"])
    }

    func testRefusalRefreshesOwnerEntries() {
        let c = makeController()
        c.record(bundleID: "com.a", item: item(), entries: [entry(["VPN", "Connect"])])
        XCTAssertEqual(c.search("connect").count, 1)
        c.record(bundleID: "com.a", item: item(), entries: [entry(["VPN", "Disconnect"])])
        let results = c.search("connect")
        XCTAssertEqual(results.map(\.entry.path), [["VPN", "Disconnect"]])
    }

    func testLoadFailureKeepsEmptyIndexAndReportsError() {
        store.loadResult = .failure(.unreadable)
        let c = makeController()
        c.loadPersisted()
        XCTAssertEqual(c.index, .empty)
        XCTAssertEqual(c.storageError, .unreadable)
        XCTAssertTrue(store.saves.isEmpty)
    }

    func testLoadErrorBlocksSavesUntilClear() {
        store.loadResult = .failure(.unsupportedVersion)
        let c = makeController()
        c.loadPersisted()
        c.record(bundleID: "com.a", item: item(), entries: [entry(["File"])])
        c.flushPendingSave()
        settings.menuIndexPersistenceEnabled = false
        c.settingsChanged()
        XCTAssertTrue(store.saves.isEmpty)
        XCTAssertEqual(store.deletes, 0)
        settings.menuIndexPersistenceEnabled = true
        c.clear()
        XCTAssertEqual(store.deletes, 1)
        XCTAssertNil(c.storageError)
        c.record(bundleID: "com.a", item: item(), entries: [entry(["File"])])
        c.flushPendingSave()
        XCTAssertEqual(store.saves.count, 1)
    }

    func testLoadedIndexDropsExcludedOwners() {
        store.loadResult = .success(MenuIndex(schemaVersion: MenuIndex.schemaVersion, owners: [
            MenuIndexOwner(bundleID: "com.a", item: item(), entries: [entry(["File"])], observedAt: t0, lastExecutedAt: [:]),
            MenuIndexOwner(bundleID: "com.b", item: item(), entries: [entry(["Edit"])], observedAt: t0, lastExecutedAt: [:]),
        ]))
        settings.menuIndexExcludedBundleIDs = ["com.a"]
        let c = makeController()
        c.loadPersisted()
        XCTAssertEqual(c.index.owners.map(\.bundleID), ["com.b"])
    }

    func testRecordReplacesSameItemWhenCountChanged() {
        let c = makeController()
        c.record(bundleID: "com.a", item: item(1, count: 1), entries: [entry(["File"])])
        c.record(bundleID: "com.a", item: item(1, count: 2), entries: [entry(["Edit"])])
        XCTAssertEqual(c.index.owners.count, 1)
        XCTAssertEqual(c.index.owners[0].entries, [entry(["Edit"])])
    }

    func testRecordReplacesByAXIdentifier() {
        let c = makeController()
        c.record(bundleID: "com.a", item: item(0, ax: "x"), entries: [entry(["File"])])
        c.record(bundleID: "com.a", item: item(3, ax: "x"), entries: [entry(["Edit"])])
        c.record(bundleID: "com.a", item: item(4, ax: "y"), entries: [entry(["View"])])
        XCTAssertEqual(c.index.owners.count, 2)
    }

    func testRecordKeepsLastExecutedOnlyForExistingPaths() {
        let c = makeController()
        let keep = entry(["File", "Open"]), gone = entry(["File", "Old"])
        c.record(bundleID: "com.a", item: item(), entries: [keep, gone])
        c.markExecuted(c.search("open")[0])
        c.markExecuted(c.search("old")[0])
        XCTAssertEqual(c.index.owners[0].lastExecutedAt.count, 2)
        c.record(bundleID: "com.a", item: item(), entries: [keep])
        XCTAssertEqual(Array(c.index.owners[0].lastExecutedAt.keys), [MenuIndexOwner.executionKey(keep.path)])
    }

    func testEntriesCapped() {
        let c = makeController()
        let many = (0..<(MenuIndex.maxEntries + 20)).map { entry(["M", "I\($0)"]) }
        c.record(bundleID: "com.a", item: item(), entries: many)
        XCTAssertEqual(c.index.owners[0].entries.count, MenuIndex.maxEntries)
    }

    func testEmptySnapshotDoesNotWipeLearnedOwner() async {
        let c = makeController()
        var cand = MenuBarScanner.Candidate(id: UUID(), pid: 1, bundleID: "com.a", label: "A")
        cand.identity = item()
        source.list = [cand]
        c.record(bundleID: "com.a", item: item(), entries: [entry(["File"])])
        await c.refreshFromCandidates()
        XCTAssertEqual(c.index.owners[0].entries, [entry(["File"])])
    }

    func testRefreshRecordsAndUnindexedOwners() async {
        let c = makeController()
        var a = MenuBarScanner.Candidate(id: UUID(), pid: 1, bundleID: "com.a", label: "A")
        a.identity = item(0)
        var b = MenuBarScanner.Candidate(id: UUID(), pid: 2, bundleID: "com.b", label: "B")
        b.identity = item(0)
        var x = MenuBarScanner.Candidate(id: UUID(), pid: 3, bundleID: "com.x", label: "X")
        x.identity = item(0)
        source.list = [a, b, x]
        source.snapshots[a.id] = [entry(["File"])]
        settings.menuIndexExcludedBundleIDs = ["com.x"]
        await c.refreshFromCandidates()
        XCTAssertEqual(c.index.owners.map(\.bundleID), ["com.a"])
        XCTAssertEqual(c.unindexedOwners().map(\.bundleID), ["com.b"])
    }

    func testRefreshOnlyReadsNewOrUnindexedCandidates() async {
        let c = makeController()
        var a = MenuBarScanner.Candidate(id: UUID(), pid: 1, bundleID: "com.a", label: "A")
        a.identity = item(0)
        var lazy = MenuBarScanner.Candidate(id: UUID(), pid: 2, bundleID: "com.b", label: "B")
        lazy.identity = item(0)
        source.list = [a, lazy]
        source.snapshots[a.id] = [entry(["File"])]
        await c.refreshFromCandidates()
        XCTAssertEqual(Set(source.reads), [a.id, lazy.id])

        var added = MenuBarScanner.Candidate(id: UUID(), pid: 3, bundleID: "com.c", label: "C")
        added.identity = item(0)
        source.list = [a, lazy, added]
        source.resetReads()
        await c.refreshFromCandidates(onlyNewOrUnindexed: true)
        // `a` is known and indexed: not re-read. `lazy` has no owner, `added` is new.
        XCTAssertEqual(Set(source.reads), [lazy.id, added.id])

        source.resetReads()
        await c.refreshFromCandidates()
        XCTAssertEqual(Set(source.reads), [a.id, lazy.id, added.id])
    }

    func testRefreshNeverReadsExcludedCandidates() async {
        let c = makeController()
        var x = MenuBarScanner.Candidate(id: UUID(), pid: 3, bundleID: "com.x", label: "X")
        x.identity = item(0)
        source.list = [x]
        source.snapshots[x.id] = [entry(["File"])]
        settings.menuIndexExcludedBundleIDs = ["com.x"]
        await c.refreshFromCandidates()
        await c.refreshFromCandidates(onlyNewOrUnindexed: true)
        XCTAssertEqual(source.reads, [])
    }

    func testSearchDisabledReturnsEmpty() {
        let c = makeController()
        c.record(bundleID: "com.a", item: item(), entries: [entry(["File"])])
        XCTAssertEqual(c.search("file").count, 1)
        settings.menuSearchEnabled = false
        XCTAssertTrue(c.search("file").isEmpty)
    }

    func testSearchUsesAppNameAndFindsPidOwners() {
        let c = makeController()
        c.record(bundleID: "com.a", item: item(), entries: [entry(["File"])])
        c.record(bundleID: "pid:7", item: item(), entries: [entry(["Zebra"])])
        XCTAssertEqual(c.search("alpha").count, 1)
        XCTAssertEqual(c.search("zebra").count, 1)
    }

    func testSaveErrorDoesNotBlockNextSave() {
        store.saveError = .writeFailed
        let c = makeController()
        c.record(bundleID: "com.a", item: item(), entries: [entry(["File"])])
        c.flushPendingSave()
        XCTAssertEqual(c.storageError, .writeFailed)
        store.saveError = nil
        c.record(bundleID: "com.a", item: item(), entries: [entry(["Edit"])])
        c.flushPendingSave()
        XCTAssertEqual(store.saves.count, 1)
        XCTAssertNil(c.storageError)
    }

    func testRevokeDuringRefreshStopsRecording() async {
        let slow = SlowSnapshotSource()
        let c = MenuSearchController(store: store, source: slow, settings: { [unowned self] in self.settings },
                                     now: { [unowned self] in self.t0 }, appName: { _ in nil }, saveDelay: .zero)
        var a = MenuBarScanner.Candidate(id: UUID(), pid: 1, bundleID: "com.a", label: "A")
        a.identity = item(0)
        var b = MenuBarScanner.Candidate(id: UUID(), pid: 2, bundleID: "com.b", label: "B")
        b.identity = item(1)
        slow.list = [a, b]
        let refresh = Task { await c.refreshFromCandidates() }
        await slow.waitUntilSuspended()
        c.accessibilityRevoked()
        slow.resume([entry(["File"])])
        await refresh.value
        XCTAssertEqual(c.index, .empty)
        c.flushPendingSave()
        XCTAssertTrue(store.saves.isEmpty)
    }

    func testCancelledRefreshDoesNotRecordPendingSnapshot() async {
        let slow = SlowSnapshotSource()
        let c = MenuSearchController(store: store, source: slow, settings: { [unowned self] in self.settings },
                                     now: { [unowned self] in self.t0 }, appName: { _ in nil }, saveDelay: .zero)
        var a = MenuBarScanner.Candidate(id: UUID(), pid: 1, bundleID: "com.a", label: "A")
        a.identity = item(0)
        slow.list = [a]
        let refresh = Task { await c.refreshFromCandidates() }
        await slow.waitUntilSuspended()
        refresh.cancel()
        slow.resume([entry(["File"])])
        await refresh.value
        XCTAssertEqual(c.index, .empty)
    }

    func testDisablingSearchDuringRefreshDoesNotRecord() async {
        let slow = SlowSnapshotSource()
        let c = MenuSearchController(store: store, source: slow, settings: { [unowned self] in self.settings },
                                     now: { [unowned self] in self.t0 }, appName: { _ in nil }, saveDelay: .zero)
        var a = MenuBarScanner.Candidate(id: UUID(), pid: 1, bundleID: "com.a", label: "A")
        a.identity = item(0)
        slow.list = [a]
        let refresh = Task { await c.refreshFromCandidates() }
        await slow.waitUntilSuspended()
        settings.menuSearchEnabled = false
        slow.resume([entry(["File"])])
        await refresh.value
        XCTAssertEqual(c.index, .empty)
    }

    func testUnindexedIgnoresMovedIdentifiedItem() async {
        let c = makeController()
        c.record(bundleID: "com.a", item: item(0, ax: "x"), entries: [entry(["File"])])
        var moved = MenuBarScanner.Candidate(id: UUID(), pid: 1, bundleID: "com.a", label: "A")
        moved.identity = item(5, ax: "x", count: 3)
        var resized = MenuBarScanner.Candidate(id: UUID(), pid: 2, bundleID: "com.b", label: "B")
        resized.identity = item(0, count: 3)
        c.record(bundleID: "com.b", item: item(0, count: 2), entries: [entry(["Edit"])])
        source.list = [moved, resized]
        await c.refreshFromCandidates()
        XCTAssertEqual(c.unindexedOwners().map(\.bundleID), ["com.b"])
    }
}

@MainActor
private final class SlowSnapshotSource: MenuSnapshotSource {
    var list: [MenuBarScanner.Candidate] = []
    private var continuation: CheckedContinuation<[MenuIndexEntry], Never>?
    private var waiter: CheckedContinuation<Void, Never>?

    func candidates() async -> [MenuBarScanner.Candidate] { list }
    func indexSnapshot(_ id: UUID) async -> [MenuIndexEntry] {
        await withCheckedContinuation { cont in
            continuation = cont
            waiter?.resume()
            waiter = nil
        }
    }
    func waitUntilSuspended() async {
        if continuation != nil { return }
        await withCheckedContinuation { waiter = $0 }
    }
    func resume(_ entries: [MenuIndexEntry]) { continuation?.resume(returning: entries); continuation = nil }
}

final class MenuExecutionPolicyTests: XCTestCase {
    private typealias Action = MenuExecutionPolicy.Action

    private func next(resolved: Bool = true, hiddenIn: HiddenPlace = .visible, hasIndexedMenu: Bool = true,
                      menuOpened: Bool = false, triggerDelivered: Bool = false, attempt: Int = 0) -> Action {
        MenuExecutionPolicy.nextAction(resolved: resolved, hiddenIn: hiddenIn, hasIndexedMenu: hasIndexedMenu,
                                       menuOpened: menuOpened, triggerDelivered: triggerDelivered, attempt: attempt)
    }

    func testUnresolvedRefusesBeforeAnyPress() {
        for place in [HiddenPlace.visible, .shelf, .section] {
            for attempt in 0...2 {
                XCTAssertEqual(next(resolved: false, hiddenIn: place, attempt: attempt), .refuseChanged)
                XCTAssertEqual(next(resolved: false, hiddenIn: place, menuOpened: true, attempt: attempt), .refuseChanged)
            }
        }
    }

    func testSectionHiddenRefuses() {
        XCTAssertEqual(next(hiddenIn: .section), .refuseSection)
        XCTAssertEqual(next(hiddenIn: .section, menuOpened: true, attempt: 1), .refuseSection)
    }

    func testShelfHiddenRevealsBeforePress() {
        XCTAssertEqual(next(hiddenIn: .shelf), .reveal)
        XCTAssertEqual(next(hiddenIn: .visible), .press)
    }

    func testForwardOnlyWhenMenuWasIndexed() {
        XCTAssertEqual(next(hasIndexedMenu: true, attempt: 1), .forwardClick)
        XCTAssertEqual(next(hasIndexedMenu: false, attempt: 1), .giveUp)
    }

    /// A delivered AXPress may already have run the icon's primary action: never send a second trigger.
    func testDeliveredPressWithoutMenuNeverForwardsClick() {
        XCTAssertEqual(next(hasIndexedMenu: true, triggerDelivered: true, attempt: 1), .giveUp)
        XCTAssertEqual(next(hasIndexedMenu: false, triggerDelivered: true, attempt: 1), .giveUp)
    }

    func testUndeliveredPressAllowsFallbackClick() {
        XCTAssertEqual(next(hasIndexedMenu: true, triggerDelivered: false, attempt: 1), .forwardClick)
    }

    func testGiveUpAfterSecondAttempt() {
        XCTAssertEqual(next(attempt: 2), .giveUp)
        XCTAssertEqual(next(attempt: 5), .giveUp)
        XCTAssertEqual(next(hiddenIn: .shelf, attempt: 1), .giveUp)
    }

    func testMenuInteractionEndsWhenOpenedWindowCloses() {
        let policy = StatusItemClickPolicy.self
        XCTAssertFalse(policy.isInteractionOver(everOpened: false, openNow: false, elapsed: .milliseconds(1000)))
        XCTAssertTrue(policy.isInteractionOver(everOpened: false, openNow: false, elapsed: .milliseconds(1600)))
        XCTAssertFalse(policy.isInteractionOver(everOpened: true, openNow: true, elapsed: .seconds(30)))
        XCTAssertTrue(policy.isInteractionOver(everOpened: true, openNow: false, elapsed: .milliseconds(400)))
        XCTAssertTrue(policy.isInteractionOver(everOpened: true, openNow: true, elapsed: .seconds(601)))
    }

    func testOpenedMenuIsPerformed() {
        XCTAssertEqual(next(menuOpened: true, attempt: 1), .perform)
        XCTAssertEqual(next(menuOpened: true, attempt: 2), .perform)
    }
}

@MainActor
private final class FakeExecutionEnvironment: MenuExecutionEnvironment {
    var busy = false
    var live: [LiveStatusItem] = []
    var pid: pid_t? = 42
    var place: HiddenPlace = .visible
    var revealError: String?
    /// Triggers after which a menu "opens".
    var opensOn: Set<MenuOpenTrigger> = [.press]
    /// Triggers that reach the app without opening a menu; the rest of the non-opening ones are not delivered.
    var deliveredWithoutMenu: Set<MenuOpenTrigger> = []
    var outcome: MenuExecutionOutcome = .performed
    /// Cancels the running operation right after the trigger, as a user's Esc would.
    var cancelAfterTrigger = false
    let menu = AXElementRef(AXUIElementCreateApplication(getpid()))

    private(set) var triggers: [MenuOpenTrigger] = []
    private(set) var performed: [MenuIndexEntry] = []
    private(set) var reveals: [String] = []
    private(set) var endReveals = 0
    private(set) var operations = 0
    private(set) var operationEnds = 0
    private(set) var closeWaits = 0

    func beginOperation() -> Bool {
        guard !busy else { return false }
        operations += 1
        return true
    }
    func endOperation() { operationEnds += 1 }
    func liveItems(bundleID: String) async -> [LiveStatusItem] { live }
    func pid(for candidateID: UUID) -> pid_t? { pid }
    func hiddenPlace(bundleID: String) -> HiddenPlace { place }
    func reveal(bundleID: String) async -> String? { reveals.append(bundleID); return revealError }
    func endReveal() { endReveals += 1 }
    func waitForMenu(of candidateID: UUID, after trigger: MenuOpenTrigger, timeout: Duration) async -> MenuOpenResult {
        triggers.append(trigger)
        if cancelAfterTrigger { withUnsafeCurrentTask { $0?.cancel() } }
        if opensOn.contains(trigger) { return .opened(menu) }
        return deliveredWithoutMenu.contains(trigger) ? .delivered : .notDelivered
    }
    func perform(_ entry: MenuIndexEntry, in menu: AXElementRef) async -> MenuExecutionOutcome {
        performed.append(entry)
        return outcome
    }
    func waitUntilClosed(_ menu: AXElementRef) async { closeWaits += 1 }
}

@MainActor
final class MenuSearchControllerExecutionTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000)
    private var settings = ShelfSettings.defaults
    private let env = FakeExecutionEnvironment()
    private let identity = MenuItemIdentity(axIdentifier: "x", position: 0, ownerItemCount: 1)
    private let target = MenuIndexEntry(path: ["VPN", "Connect"], positions: [0, 0], enabled: true, checked: false,
                                             duplicatedTitle: [false, false])

    private func makeController() -> MenuSearchController {
        settings.menuSearchEnabled = true
        let c = MenuSearchController(store: nil, source: FakeSnapshotSource(), settings: { [unowned self] in self.settings },
                                     now: { [unowned self] in self.t0 }, appName: { _ in "Alpha" }, saveDelay: .zero)
        c.environment = env
        c.record(bundleID: "com.a", item: identity, entries: [target])
        env.live = [LiveStatusItem(candidateID: UUID(), identity: identity)]
        return c
    }

    private var result: MenuSearchResult { MenuSearchResult(bundleID: "com.a", item: identity, entry: target, score: 1) }

    private func assertNothingPressed(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(env.triggers.isEmpty, file: file, line: line)
        XCTAssertTrue(env.performed.isEmpty, file: file, line: line)
    }

    func testUnresolvedDoesNotPress() async {
        let c = makeController()
        env.live = [LiveStatusItem(candidateID: UUID(), identity: MenuItemIdentity(axIdentifier: "other", position: 0, ownerItemCount: 1))]
        let message = await c.execute(result)
        XCTAssertEqual(message, L("Значок изменился. Откройте его меню, чтобы обновить индекс."))
        assertNothingPressed()
        XCTAssertEqual(env.endReveals, 1)
        XCTAssertEqual(env.operationEnds, 1)
    }

    func testExitedOwnerDoesNotPress() async {
        let c = makeController()
        env.pid = nil
        _ = await c.execute(result)
        assertNothingPressed()
    }

    func testSectionHiddenRefusesWithoutPress() async {
        let c = makeController()
        env.place = .section
        let message = await c.execute(result)
        XCTAssertEqual(message, L("Раскройте секцию строки меню и повторите."))
        assertNothingPressed()
        XCTAssertTrue(env.reveals.isEmpty)
        XCTAssertEqual(env.endReveals, 1)
    }

    func testRefusedOutcomeRecordsRefreshedEntries() async {
        let c = makeController()
        let renamed = MenuIndexEntry(path: ["VPN", "Disconnect"], positions: [0, 0], enabled: true, checked: false,
                                     duplicatedTitle: [false, false])
        env.outcome = .refused(refreshed: [renamed])
        let message = await c.execute(result)
        XCTAssertEqual(message, L("Пункт изменился, индекс обновлён. Выберите пункт снова."))
        XCTAssertEqual(c.index.owners.first?.entries, [renamed])
        XCTAssertTrue(c.index.owners.first?.lastExecutedAt.isEmpty ?? false)
        XCTAssertEqual(env.endReveals, 1)
    }

    func testPerformedMarksExecuted() async {
        let c = makeController()
        let message = await c.execute(result)
        XCTAssertEqual(message, L("Пункт выполнен."))
        XCTAssertEqual(env.triggers, [.press])
        XCTAssertEqual(env.performed, [target])
        XCTAssertEqual(c.index.owners.first?.lastExecutedAt[MenuIndexOwner.executionKey(target.path)], t0)
        XCTAssertEqual(env.endReveals, 1)
    }

    func testShelfHiddenRevealsAndAlwaysEndsReveal() async {
        let c = makeController()
        env.place = .shelf
        _ = await c.execute(result)
        XCTAssertEqual(env.reveals, ["com.a"])
        XCTAssertEqual(env.performed, [target])
        XCTAssertEqual(env.endReveals, 1)

        env.revealError = "nope"
        let message = await c.execute(result)
        XCTAssertEqual(message, "nope")
        XCTAssertEqual(env.performed.count, 1)
        XCTAssertEqual(env.endReveals, 2)
    }

    func testMenuDidNotOpenAfterForwardedAttempt() async {
        let c = makeController()
        env.opensOn = []
        let message = await c.execute(result)
        XCTAssertEqual(message, L("Меню значка не открылось. Ничего не нажато."))
        XCTAssertEqual(env.triggers, [.press, .forwardClick])
        XCTAssertTrue(env.performed.isEmpty)
        XCTAssertEqual(env.endReveals, 1)
    }

    func testDeliveredPressWithoutMenuDoesNotClickAndSaysSo() async {
        let c = makeController()
        env.opensOn = []
        env.deliveredWithoutMenu = [.press]
        let message = await c.execute(result)
        XCTAssertEqual(message, L("Значок нажат, но меню не открылось."))
        XCTAssertEqual(env.triggers, [.press])
        XCTAssertTrue(env.performed.isEmpty)
        XCTAssertEqual(env.endReveals, 1)
    }

    func testCancelAfterDeliveredPressSaysIconWasPressed() async {
        let c = makeController()
        env.opensOn = []
        env.deliveredWithoutMenu = [.press]
        env.cancelAfterTrigger = true
        let message = await c.execute(result)
        XCTAssertEqual(message, L("Значок нажат, операция отменена."))
        XCTAssertEqual(env.triggers, [.press])
        XCTAssertTrue(env.performed.isEmpty)
    }

    func testCancelBeforeDeliveryKeepsPlainCancelMessage() async {
        let c = makeController()
        env.opensOn = []
        env.cancelAfterTrigger = true
        let message = await c.execute(result)
        XCTAssertEqual(message, L("Операция отменена."))
        XCTAssertTrue(env.performed.isEmpty)
    }

    func testDeliveredFallbackClickWithoutMenuSaysPressed() async {
        let c = makeController()
        env.opensOn = []
        env.deliveredWithoutMenu = [.forwardClick]
        let message = await c.execute(result)
        XCTAssertEqual(message, L("Значок нажат, но меню не открылось."))
        XCTAssertEqual(env.triggers, [.press, .forwardClick])
        XCTAssertTrue(env.performed.isEmpty)
    }

    func testOpenMenuDeliveredWithoutMenuSaysPressed() async {
        let c = makeController()
        env.opensOn = []
        env.deliveredWithoutMenu = [.press]
        let candidate = MenuBarScanner.Candidate(id: UUID(), pid: 42, bundleID: "com.b", label: "B")
        let message = await c.openMenu(of: candidate)
        XCTAssertEqual(message, L("Значок нажат, но меню не открылось."))
        XCTAssertEqual(env.triggers, [.press])
    }

    func testForwardedClickOpensMenu() async {
        let c = makeController()
        env.opensOn = [.forwardClick]
        _ = await c.execute(result)
        XCTAssertEqual(env.triggers, [.press, .forwardClick])
        XCTAssertEqual(env.performed, [target])
    }

    func testDisabledLeafHasDistinctMessageAndRefreshesIndex() async {
        let c = makeController()
        var off = target
        off.enabled = false
        env.outcome = .disabled(refreshed: [off])
        let message = await c.execute(result)
        XCTAssertEqual(message, L("Пункт сейчас недоступен."))
        XCTAssertNotEqual(message, L("Пункт изменился, индекс обновлён. Выберите пункт снова."))
        XCTAssertEqual(c.index.owners.first?.entries, [off])
        XCTAssertEqual(env.endReveals, 1)
    }

    func testUnavailableOutcomeIsReportedWithoutRecording() async {
        let c = makeController()
        env.outcome = .unavailable("gone")
        let message = await c.execute(result)
        XCTAssertEqual(message, "gone")
        XCTAssertEqual(c.index.owners.first?.entries, [target])
        XCTAssertTrue(c.index.owners.first?.lastExecutedAt.isEmpty ?? false)
    }

    func testBusyRefusesEverything() async {
        let c = makeController()
        env.busy = true
        let message = await c.execute(result)
        XCTAssertEqual(message, L("Предыдущая операция ещё выполняется."))
        assertNothingPressed()
        XCTAssertEqual(env.endReveals, 0)
    }

    func testDisabledSearchRefuses() async {
        let c = makeController()
        settings.menuSearchEnabled = false
        _ = await c.execute(result)
        assertNothingPressed()
    }

    func testOpenMenuPressesWithoutPerforming() async {
        let c = makeController()
        let candidate = MenuBarScanner.Candidate(id: UUID(), pid: 42, bundleID: "com.b", label: "B")
        let message = await c.openMenu(of: candidate)
        XCTAssertEqual(message, L("Меню открыто."))
        XCTAssertEqual(env.triggers, [.press])
        XCTAssertTrue(env.performed.isEmpty)
        XCTAssertEqual(env.closeWaits, 0)
        XCTAssertEqual(env.endReveals, 1)
    }

    func testOpenMenuUnindexedHasNoForwardFallback() async {
        let c = makeController()
        env.opensOn = []
        let candidate = MenuBarScanner.Candidate(id: UUID(), pid: 42, bundleID: "com.b", label: "B")
        let message = await c.openMenu(of: candidate)
        XCTAssertEqual(message, L("Меню не открылось."))
        XCTAssertEqual(env.triggers, [.press])
    }

    func testOpenMenuKeepsRevealUntilMenuCloses() async {
        let c = makeController()
        env.place = .shelf
        let candidate = MenuBarScanner.Candidate(id: UUID(), pid: 42, bundleID: "com.b", label: "B")
        _ = await c.openMenu(of: candidate)
        XCTAssertEqual(env.reveals, ["com.b"])
        XCTAssertEqual(env.closeWaits, 1)
        XCTAssertEqual(env.endReveals, 1)
    }

    func testOpenMenuSectionRefuses() async {
        let c = makeController()
        env.place = .section
        let candidate = MenuBarScanner.Candidate(id: UUID(), pid: 42, bundleID: "com.b", label: "B")
        let message = await c.openMenu(of: candidate)
        XCTAssertEqual(message, L("Раскройте секцию строки меню и повторите."))
        XCTAssertTrue(env.triggers.isEmpty)
    }
}

@MainActor
final class MenuSearchViewTests: XCTestCase {
    private func result(_ path: [String], bundleID: String = "a.app", enabled: Bool = true, checked: Bool = false) -> MenuSearchResult {
        MenuSearchResult(bundleID: bundleID, item: MenuItemIdentity(axIdentifier: nil, position: 0, ownerItemCount: 1),
                         entry: MenuIndexEntry(path: path, positions: Array(0..<path.count), enabled: enabled, checked: checked,
                                               duplicatedTitle: Array(repeating: false, count: path.count)),
                         score: 0)
    }

    private func makeView(_ results: [MenuSearchResult]) -> MenuSearchView {
        let view = MenuSearchView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        view.show(results: results, unindexed: [], appNames: ["a.app": "App"])
        return view
    }

    func testInitialSelectionIsFirstRow() {
        XCTAssertEqual(makeView([result(["One"]), result(["Two"])]).selectedIndex, 0)
    }

    func testArrowAndEnterExecuteSelected() {
        let results = [result(["One"]), result(["Two"]), result(["Three"])]
        let view = makeView(results)
        var executed: [MenuSearchResult] = []
        view.onExecute = { executed.append($0) }
        XCTAssertTrue(view.handleKey(MenuSearchView.KeyCode.down))
        XCTAssertTrue(view.handleKey(MenuSearchView.KeyCode.down))
        XCTAssertEqual(view.selectedIndex, 2)
        // Clamped at the last row.
        XCTAssertTrue(view.handleKey(MenuSearchView.KeyCode.down))
        XCTAssertEqual(view.selectedIndex, 2)
        XCTAssertTrue(view.handleKey(MenuSearchView.KeyCode.enter))
        XCTAssertEqual(executed, [results[2]])
    }

    func testDisabledRowNotExecuted() {
        let view = makeView([result(["Off"], enabled: false)])
        var executed = 0
        view.onExecute = { _ in executed += 1 }
        _ = view.handleKey(MenuSearchView.KeyCode.enter)
        XCTAssertEqual(executed, 0)
    }

    func testEscapeCancels() {
        let view = makeView([result(["One"])])
        var cancelled = 0
        var executed = 0
        view.onCancel = { cancelled += 1 }
        view.onExecute = { _ in executed += 1 }
        XCTAssertTrue(view.handleKey(MenuSearchView.KeyCode.escape))
        XCTAssertEqual(cancelled, 1)
        XCTAssertEqual(executed, 0)
    }

    func testNewResultsResetSelection() {
        let view = makeView([result(["One"]), result(["Two"])])
        _ = view.handleKey(MenuSearchView.KeyCode.down)
        view.show(results: [result(["Three"])], unindexed: [], appNames: [:])
        XCTAssertEqual(view.selectedIndex, 0)
    }

    func testRowTextFormatting() {
        let names = ["a.app": "Tailscale"]
        XCTAssertEqual(MenuSearchView.rowText(result(["Exit Node", "None"]), appNames: names), "Tailscale › Exit Node › None")
        XCTAssertEqual(MenuSearchView.rowText(result(["Connected"], checked: true), appNames: names), "✓ Tailscale › Connected")
        // Unknown name falls back to the bundle ID.
        XCTAssertEqual(MenuSearchView.rowText(result(["Quit"], bundleID: "b.app"), appNames: names), "b.app › Quit")
    }

    func testRowsAreAccessibilityElementsLabelledWithRowText() {
        let view = makeView([result(["One"]), result(["Two"], enabled: false)])
        let labels = view.resultAccessibilityLabels
        XCTAssertEqual(labels, ["App › One", "App › Two"])
    }
}

final class SearchShelfGeometryTests: XCTestCase {
    func testSearchBodyReplacesIconGridAndIsClampedToScreen() throws {
        let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let cutout = CGRect(x: 666, y: 950, width: 180, height: 32)
        let search = try XCTUnwrap(NotchShelfGeometry.layout(screen: screen, cutout: cutout, itemCount: 2,
                                                             bodySize: CGSize(width: 460, height: 320)))
        XCTAssertEqual(search.body.width, 460)
        XCTAssertEqual(search.body.height, 320)
        XCTAssertEqual(search.expanded.midX, cutout.midX, accuracy: 0.5)

        let small = CGRect(x: 0, y: 0, width: 300, height: 200)
        let clamped = try XCTUnwrap(NotchShelfGeometry.layout(screen: small, cutout: nil, itemCount: 0,
                                                              bodySize: CGSize(width: 460, height: 320)))
        XCTAssertLessThanOrEqual(clamped.expanded.width, small.width)
        XCTAssertLessThanOrEqual(clamped.expanded.height, small.height)
    }
}
