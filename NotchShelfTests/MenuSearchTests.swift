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
