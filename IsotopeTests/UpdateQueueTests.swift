import IsotopeCore
import XCTest
@testable import Isotope

/// Starting updates while others run, and one old ISO that two systems share.
@MainActor
final class UpdateQueueTests: XCTestCase {
    private var fixture: MidUpdateDrive!

    override func setUp() async throws { fixture = try await MidUpdateDrive() }

    override func tearDown() async throws { fixture.tearDown() }

    // MARK: - Update All while something runs

    func testUpdateAllLeavesOutWhatIsUnderWay() async throws {
        let a = try fixture.track("a", old: "a-1.iso")
        let b = try fixture.track("b", old: "b-1.iso")
        func all() -> [UUID] { fixture.store.updatePlanForAllStale(driveID: fixture.driveID).items.map(\.id) }
        XCTAssertEqual(all(), [a, b])
        fixture.store.startUpdates(fixture.store.updatePlan(driveID: fixture.driveID, assignmentIDs: [a]))
        XCTAssertTrue(fixture.store.operations.isEmpty, "it is only admitted")
        XCTAssertEqual(all(), [b])
        await waitUntil { self.fixture.operation(a) != nil }
        XCTAssertEqual(all(), [b])

        fixture.store.cancelOperation(id: try XCTUnwrap(fixture.operation(a)).id)
        await fixture.finish()
        XCTAssertEqual(all(), [a, b])
    }

    /// One confirmation left open while the same update starts from another.
    func testAConfirmationLeftOpenDoesNotStartAnUpdateAgain() async throws {
        let a = try fixture.track("a", old: "a-1.iso")
        let b = try fixture.track("b", old: "b-1.iso")
        let store = fixture.store
        let open = store.updatePlanForAllStale(driveID: fixture.driveID)
        store.startUpdates(store.updatePlan(driveID: fixture.driveID, assignmentIDs: [a]))
        store.startUpdates(open)
        await waitUntil { store.operations.count >= 2 }
        store.startUpdates(open)
        fixture.provider.download("a-2.iso").open()
        fixture.provider.download("b-2.iso").open()
        await waitUntil { store.admittedOperations.isEmpty }
        await fixture.finish()
        XCTAssertEqual(store.operations.map(\.assignmentID), [a, b])
        XCTAssertEqual(store.operations.map(\.phase), [.completed, .completed])
        XCTAssertEqual(try fixture.files(), ["a-2.iso", "b-2.iso"])
    }

    // MARK: - One old ISO for two systems

    /// `a` and `b` both have `old.iso`, and a new ISO of their own.
    private func shareOldISO() throws -> (a: UUID, b: UUID) {
        let a = try fixture.track("a")
        let b = try fixture.track("b")
        try TestFiles.write(fixture.volume.appendingPathComponent("old.iso"), size: MidUpdateDrive.isoSize)
        var drive = fixture.drive
        for index in drive.assignments.indices {
            drive.assignments[index].installed = InstalledISO(fileName: "old.iso", version: .parse("1"),
                                                              placedByApp: true)
        }
        fixture.store.updateDrive(drive)
        fixture.provider.download("a-2.iso").open()
        fixture.provider.download("b-2.iso").open()
        return (a, b)
    }

    func testASharedOldISOGoesWithTheLastOfThem() async throws {
        let (a, b) = try shareOldISO()
        let store = fixture.store
        let plan = store.updatePlanForAllStale(driveID: fixture.driveID)
        XCTAssertEqual(plan.items.map(\.sharedOldISO?.titles), [["b"], ["a"]])
        XCTAssertEqual(plan.items.map(\.replacesFileName), ["old.iso", "old.iso"])
        XCTAssertEqual(plan.items.first?.sharedOldISO?.message, "“old.iso” stays until b is updated too.")

        await fixture.confirm(a)
        await fixture.finish()
        XCTAssertEqual(try fixture.files(), ["a-2.iso", "old.iso"])
        XCTAssertNil(store.updatePlan(driveID: fixture.driveID, assignmentIDs: [b]).items.first?.sharedOldISO)
        await fixture.confirm(b)
        await fixture.finish()
        XCTAssertEqual(try fixture.files(), ["a-2.iso", "b-2.iso"])
    }

    func testASharedOldISOKeptAsAPinnedCopyOutlivesTheOthersUpdate() async throws {
        for isRescanned in [true, false] {
            fixture.tearDown()
            fixture = try await MidUpdateDrive()
            let (a, b) = try shareOldISO()
            await fixture.confirm(a, keepingOldAsPinned: true)
            await fixture.finish()
            func pins() -> [String?] { fixture.drive.assignments.filter(\.isPinned).map(\.installed?.fileName) }
            XCTAssertEqual(pins(), ["old.iso"])

            if isRescanned { fixture.rescan() }
            XCTAssertEqual(pins(), ["old.iso"])
            await fixture.confirm(b)
            await fixture.finish()
            XCTAssertEqual(fixture.operation(b)?.phase, .completed)
            XCTAssertEqual(try fixture.files(), ["a-2.iso", "b-2.iso", "old.iso"])
            XCTAssertEqual(pins(), ["old.iso"])
        }
    }

    func testASharedOldISOIsNotDeletedToMakeRoomAndTheMessageNamesTheOther() async throws {
        let (a, b) = try shareOldISO()
        fixture.writer.volumeCapacity = Int64(MidUpdateDrive.isoSize + 16 * 1024)
        await fixture.confirm(a)
        await fixture.finish()
        XCTAssertEqual(try fixture.files(), ["old.iso"])
        let message = try XCTUnwrap(fixture.operation(a)?.errorMessage)
        XCTAssertTrue(message.contains("“old.iso” stays until b is updated too."), message)

        XCTAssertTrue(fixture.store.setUpdatePolicy(.keepAsIs, forAssignment: b, on: fixture.driveID))
        let shared = fixture.store.updatePlan(driveID: fixture.driveID, assignmentIDs: [a]).items.first?.sharedOldISO
        XCTAssertEqual(shared?.message, "“old.iso” stays, because b uses it too and is set to “Keep as is”.")
    }

    func testNothingIsSaidAboutASharedISOWhenOldVersionsAreKept() throws {
        _ = try shareOldISO()
        var drive = fixture.drive
        drive.keepOldVersions = true
        fixture.store.updateDrive(drive)
        let plan = fixture.store.updatePlanForAllStale(driveID: fixture.driveID)
        XCTAssertEqual(plan.items.map(\.sharedOldISO), [nil, nil])
    }
}
