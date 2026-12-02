import XCTest
@testable import NotchShelf

final class MenuIndexTests: XCTestCase {
    private func entry(_ path: [String] = ["File", "Open"]) -> MenuIndexEntry {
        MenuIndexEntry(path: path, positions: Array(0..<path.count), enabled: true, checked: false)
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

        let mismatch = MenuIndexEntry(path: ["A", "B"], positions: [0], enabled: true, checked: false)
        XCTAssertFalse(index([owner("a.app", entries: [mismatch])]).isValid)

        XCTAssertFalse(index([owner("a/b")]).isValid)
        XCTAssertFalse(index([owner("")]).isValid)
        XCTAssertFalse(index([owner("pid:42")]).isValid)
        XCTAssertFalse(MenuIndex(schemaVersion: 2, owners: []).isValid)
    }
}

final class MenuSearchRankingTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000_000)

    private func entry(_ path: [String], enabled: Bool = true) -> MenuIndexEntry {
        MenuIndexEntry(path: path, positions: Array(0..<path.count), enabled: enabled, checked: false)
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
        let many = MenuIndex(schemaVersion: 1, owners: (0..<64).map { i in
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
        XCTAssertEqual(MenuPathMatching.step(expectedTitle: "Connect", expectedPosition: 0, isLeaf: true,
                                             children: [node("Disconnect")]), .refuse)
    }

    func testNoMatchRefuses() {
        XCTAssertEqual(MenuPathMatching.step(expectedTitle: "Open", expectedPosition: 0, isLeaf: false, children: []), .refuse)
        XCTAssertEqual(MenuPathMatching.step(expectedTitle: "Open", expectedPosition: 0, isLeaf: false,
                                             children: [node("Open", isMenuItem: false)]), .refuse)
    }

    func testDisabledLeafIsRefused() {
        XCTAssertEqual(MenuPathMatching.step(expectedTitle: "Open", expectedPosition: 0, isLeaf: true,
                                             children: [node("Open", enabled: false)]), .refuse)
    }

    func testDisabledSubmenuParentIsAllowed() {
        XCTAssertEqual(MenuPathMatching.step(expectedTitle: "More", expectedPosition: 0, isLeaf: false,
                                             children: [node("More", enabled: false)]), .descend(index: 0))
    }

    func testSingleTitleMatchIgnoresPosition() {
        XCTAssertEqual(MenuPathMatching.step(expectedTitle: "Open", expectedPosition: 5, isLeaf: true,
                                             children: [node("Quit"), node("Open")]), .descend(index: 1))
    }

    func testDuplicateTitlesUsePosition() {
        let children = [node("A"), node("Open"), node("B"), node("Open")]
        XCTAssertEqual(MenuPathMatching.step(expectedTitle: "Open", expectedPosition: 3, isLeaf: true, children: children), .descend(index: 3))
        XCTAssertEqual(MenuPathMatching.step(expectedTitle: "Open", expectedPosition: 2, isLeaf: true, children: children), .refuse)
    }

    func testLiveTitleIsSanitisedBeforeComparison() {
        XCTAssertEqual(MenuPathMatching.step(expectedTitle: "Open", expectedPosition: 0, isLeaf: true,
                                             children: [node("Op\u{0007}en")]), .descend(index: 0))
    }
}
