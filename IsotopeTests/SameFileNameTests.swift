import IsotopeCore
import XCTest
@testable import Isotope

/// PRD F83, F86: a file is overwritten only if the confirmation named it, or if
/// it is the same ISO.
@MainActor
final class SameFileNameTests: XCTestCase {
    private var fixture: MidUpdateDrive!

    override func setUp() async throws { fixture = try await MidUpdateDrive() }

    override func tearDown() async throws { fixture.tearDown() }

    /// Another assignment that holds a small file called `name`.
    private func hold(_ name: String) throws -> HeldISO {
        let installed = InstalledISO(fileName: name, version: .parse("1"), placedByApp: false,
                                     updatedAt: Date(timeIntervalSince1970: 0))
        let assignment = Assignment(entryID: "other", channelID: "main", installed: installed)
        try TestFiles.write(fixture.volume.appendingPathComponent(name), size: 16)
        var drive = fixture.drive
        drive.assignments.append(assignment)
        fixture.store.updateDrive(drive)
        return HeldISO(assignmentID: assignment.id, installed: installed)
    }

    private func assertRefused(_ assignmentID: UUID, file: StaticString = #filePath, line: UInt = #line) {
        let message = fixture.operation(assignmentID)?.errorMessage ?? "no error"
        XCTAssertTrue(message.contains("nothing was replaced"), message, file: file, line: line)
    }

    func testTheHeldISOThatTheConfirmationNamedIsReplaced() async throws {
        let a = try fixture.track("a")
        let held = try hold("a-2.iso")
        let plan = fixture.store.updatePlan(driveID: fixture.driveID, assignmentIDs: [a])
        XCTAssertEqual(plan.nameHolders.map(\.held), [[held]])
        fixture.provider.download("a-2.iso").open()
        await fixture.confirm(a)
        await fixture.finish()
        XCTAssertEqual(fixture.operation(a)?.phase, .completed)
        XCTAssertEqual(fixture.size("a-2.iso"), Int64(MidUpdateDrive.isoSize))
    }

    func testAHeldISOThatChangedSinceTheConfirmationIsKept() async throws {
        let a = try fixture.track("a")
        let held = try hold("a-2.iso")
        await fixture.confirm(a)
        var drive = fixture.drive
        let index = try XCTUnwrap(drive.assignments.firstIndex { $0.id == held.assignmentID })
        drive.assignments[index].installed?.version = .parse("3")
        fixture.store.updateDrive(drive)
        fixture.provider.download("a-2.iso").open()
        await fixture.finish()
        assertRefused(a)
        XCTAssertEqual(fixture.size("a-2.iso"), 16)
    }

    /// Another assignment took over the file that the confirmation named.
    func testAHeldISOThatChangedHandsIsKept() async throws {
        let a = try fixture.track("a")
        let held = try hold("a-2.iso")
        await fixture.confirm(a)
        var drive = fixture.drive
        drive.assignments.removeAll { $0.id == held.assignmentID }
        fixture.store.updateDrive(drive)
        _ = try hold("a-2.iso")
        fixture.provider.download("a-2.iso").open()
        await fixture.finish()
        assertRefused(a)
        XCTAssertEqual(fixture.size("a-2.iso"), 16)
    }

    func testTheSecondOfTwoUpdatesThatBringOneNameFails() async throws {
        let a = try fixture.track("a", fileName: "same.iso")
        let b = try fixture.track("b", fileName: "same.iso")
        let store = fixture.store
        let plan = store.updatePlan(driveID: fixture.driveID, assignmentIDs: [a, b])
        XCTAssertEqual(plan.nameRivals, [.init(fileName: "same.iso", title: "a", isInProgress: false)])
        XCTAssertEqual(plan.nameHolders, [])

        fixture.provider.download("same.iso").open()
        store.startUpdates(plan)
        await waitUntil { store.operations.count == 2 }
        await fixture.finish()
        XCTAssertEqual(store.operations.filter { $0.phase == .completed }.count, 1)
        XCTAssertEqual(store.operations.compactMap(\.errorMessage).count, 1)
        XCTAssertTrue(store.operations.contains { $0.errorMessage?.contains("nothing was replaced") == true })
        XCTAssertEqual(fixture.drive.assignments.compactMap(\.installed?.fileName), ["same.iso"])
    }

    func testAPlanNamesAnUpdateUnderWayThatBringsTheSameName() async throws {
        let a = try fixture.track("a", fileName: "same.iso")
        let b = try fixture.track("b", fileName: "SAME.iso")
        await fixture.confirm(a)
        func rivals() -> [UpdatePlanItem.NameRival] {
            fixture.store.updatePlan(driveID: fixture.driveID, assignmentIDs: [b]).nameRivals
        }
        XCTAssertEqual(rivals(), [.init(fileName: "SAME.iso", title: "a", isInProgress: true)])
        fixture.provider.download("same.iso").open()
        await fixture.finish()
        XCTAssertEqual(rivals(), [])
    }

    /// Two channels that lead to one download are no rivals.
    func testOneISOForTwoAssignmentsIsNoRivalOfItself() async throws {
        let a = try fixture.track("a")
        let b = try fixture.track("b")
        let store = fixture.store
        store.setRelease(try XCTUnwrap(store.release(for: XCTUnwrap(fixture.assignment(a)))),
                         for: ReleaseKey(entryID: "b", channelID: "main"))
        XCTAssertEqual(store.updatePlan(driveID: fixture.driveID, assignmentIDs: [a, b]).nameRivals, [])
        await fixture.confirm(a)
        XCTAssertEqual(store.updatePlan(driveID: fixture.driveID, assignmentIDs: [b]).nameRivals, [])
        fixture.provider.download("a-2.iso").open()
        await fixture.finish()
    }

    /// After a relaunch the engine has no memory of having written the file.
    func testTheSameISOPlacedForAnotherChannelIsReplacedWithoutAWarning() async throws {
        let a = try fixture.track("a")
        let b = try fixture.track("b")
        let store = fixture.store
        let release = try XCTUnwrap(store.release(for: XCTUnwrap(fixture.assignment(a))))
        store.setRelease(release, for: ReleaseKey(entryID: "b", channelID: "main"))
        try TestFiles.write(fixture.volume.appendingPathComponent("a-2.iso"), size: 16)
        var drive = fixture.drive
        let index = try XCTUnwrap(drive.assignments.firstIndex { $0.id == b })
        drive.assignments[index].installed = InstalledISO(fileName: "a-2.iso", version: release.version,
                                                          placedByApp: true)
        store.updateDrive(drive)
        XCTAssertEqual(store.updatePlan(driveID: fixture.driveID, assignmentIDs: [a]).nameHolders, [])
        fixture.provider.download("a-2.iso").open()
        await fixture.confirm(a)
        await fixture.finish()
        XCTAssertEqual(fixture.operation(a)?.phase, .completed)
        XCTAssertEqual(fixture.size("a-2.iso"), Int64(MidUpdateDrive.isoSize))
    }

    // MARK: - The Windows routes

    func testAHandDownloadedISOReplacesAHeldOneOnlyWhenTheSheetSaidSo() async throws {
        let a = try fixture.track("a")
        let held = try hold("Win.iso")
        let store = fixture.store
        let item = try XCTUnwrap(store.updatePlan(driveID: fixture.driveID, assignmentIDs: [a]).items.first)
        let source = try TestFiles.write(fixture.root.appendingPathComponent("Win.iso"), size: 4096)
        let found = FoundISO(url: source, fileName: "Win.iso", sizeBytes: 4096, modifiedAt: Date())

        XCTAssertTrue(store.placeManualISO(found, for: item))
        await waitUntil { store.operations.last?.isActive == false }
        assertRefused(a)
        XCTAssertEqual(fixture.size("Win.iso"), 16)

        store.clearFinishedOperations()
        let holder = try XCTUnwrap(store.nameHolder(for: found, placedFor: item))
        XCTAssertEqual(holder.held, [held])
        XCTAssertTrue(store.placeManualISO(found, for: item, replacing: holder))
        await waitUntil { store.operations.last?.isActive == false }
        XCTAssertEqual(fixture.operation(a)?.phase, .completed)
        XCTAssertEqual(fixture.size("Win.iso"), 4096)
    }

    func testAResolvedWindowsDownloadReplacesAHeldISOOnlyWhenTheSheetSaidSo() async throws {
        let a = try fixture.track("a")
        let held = try hold("Win.iso")
        let store = fixture.store
        let item = try XCTUnwrap(store.updatePlan(driveID: fixture.driveID, assignmentIDs: [a]).items.first)
        let resolved = WindowsResolvedDownload(url: URL(string: "https://example.test/Win.iso?t=1")!,
                                               fileName: "Win.iso", sha256: nil)
        fixture.provider.download("Win.iso").open()

        XCTAssertTrue(store.startResolvedWindowsDownload(resolved, for: item))
        await waitUntil { store.operations.last?.isActive == false }
        assertRefused(a)
        XCTAssertEqual(fixture.size("Win.iso"), 16)

        store.clearFinishedOperations()
        let holder = try XCTUnwrap(store.nameHolder(for: resolved, placedFor: item))
        XCTAssertEqual(holder.held, [held])
        XCTAssertTrue(store.startResolvedWindowsDownload(resolved, for: item, replacing: holder))
        await waitUntil { store.operations.last?.isActive == false }
        XCTAssertEqual(fixture.operation(a)?.phase, .completed)
        XCTAssertEqual(fixture.size("Win.iso"), Int64(MidUpdateDrive.isoSize))
    }
}
