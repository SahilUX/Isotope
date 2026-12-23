import XCTest
@testable import IsotopeCore

final class PendingWorkTests: XCTestCase {
    func testSummaryNamesEachKindOnItsOwn() {
        XCTAssertEqual(PendingWork(updates: 1).summary, "1 update available")
        XCTAssertEqual(PendingWork(updates: 2).summary, "2 updates available")
        XCTAssertEqual(PendingWork(additions: 1).summary, "1 to add")
        XCTAssertEqual(PendingWork(flashes: 1).summary, "1 to flash")
        XCTAssertEqual(PendingWork().summary, "")
    }

    func testSummaryOfAMixListsUpdatesFirst() {
        XCTAssertEqual(PendingWork(updates: 1, additions: 1).summary, "1 update available · 1 to add")
    }

    func testVerbFollowsTheMix() {
        XCTAssertEqual(PendingWork(updates: 2).verb, "Update")
        XCTAssertEqual(PendingWork(additions: 2).verb, "Add")
        XCTAssertEqual(PendingWork(updates: 1, additions: 1).verb, "Add and Update")
    }

    func testAddingUpSeveralDrives() {
        var total = PendingWork(updates: 1)
        total.add(PendingWork(additions: 2, flashes: 1))
        XCTAssertEqual(total, PendingWork(updates: 1, additions: 2, flashes: 1))
        XCTAssertEqual(total.total, 4)
        XCTAssertFalse(total.isEmpty)
    }
}
