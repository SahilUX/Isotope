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

    // MARK: - An ISO that is being kept (PRD F35)

    /// `a` has `a-1.iso`, and the new ISO of `b` is called that too.
    private func trackKeptAndRival() throws -> (a: UUID, b: UUID) {
        (try fixture.track("a", old: "a-1.iso"), try fixture.track("b", old: "b-1.iso", fileName: "a-1.iso"))
    }

    private func assertIsPinned(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
        let holders = fixture.drive.assignments.filter { $0.installed?.fileName == name }
        XCTAssertEqual(holders.map(\.isPinned), [true], file: file, line: line)
        XCTAssertEqual(fixture.size(name), 16, file: file, line: line)
    }

    /// Confirmed on its own, before the user chose to keep the file.
    func testAnISOThatIsBeingKeptIsNotReplacedByAnUpdateUnderWay() async throws {
        let (a, b) = try trackKeptAndRival()
        await fixture.confirm(b)
        await waitUntil { fixture.provider.hasStarted("a-1.iso") }
        await fixture.confirm(a, keepingOldAsPinned: true)
        await waitUntil { fixture.provider.hasStarted("a-2.iso") }
        fixture.provider.download("a-1.iso").open()
        await waitUntil { fixture.operation(b)?.isActive == false }
        assertRefused(b)
        XCTAssertEqual(try fixture.files(), ["a-1.iso", "b-1.iso"])
        XCTAssertEqual(fixture.size("a-1.iso"), 16)

        fixture.provider.download("a-2.iso").open()
        await fixture.finish()
        XCTAssertEqual(fixture.operation(a)?.phase, .completed)
        XCTAssertEqual(try fixture.files(), ["a-1.iso", "a-2.iso", "b-1.iso"])
        assertIsPinned("a-1.iso")
    }

    func testAnUpdateThatNeedsTheNameOfAKeptISOIsNotStarted() async throws {
        let (a, b) = try trackKeptAndRival()
        let store = fixture.store
        var plan = store.updatePlanForAllStale(driveID: fixture.driveID)
        XCTAssertEqual(plan.automatableItems.map(\.id), [a, b])
        XCTAssertEqual(plan.nameHolders.map(\.isBeingKept), [false])
        plan.items[0].keepReplacedAsPinned = true
        XCTAssertEqual(plan.automatableItems.map(\.id), [a])
        XCTAssertEqual(plan.nameHolders.map(\.isBeingKept), [true])
        XCTAssertEqual(plan.nameHolders.map(\.title), ["a"])
        let message = plan.nameHolders.first?.message ?? "no message"
        XCTAssertTrue(message.contains("so b is skipped. To update both, untick “Keep current version” under a."), message)

        for name in ["a-1.iso", "a-2.iso"] { fixture.provider.download(name).open() }
        store.startUpdates(plan)
        await waitUntil { fixture.operation(a) != nil }
        await fixture.finish()
        XCTAssertNil(fixture.operation(b))
        XCTAssertEqual(fixture.operation(a)?.phase, .completed)
        XCTAssertEqual(try fixture.files(), ["a-1.iso", "a-2.iso", "b-1.iso"])
        assertIsPinned("a-1.iso")
    }

    func testWithoutKeepingItBothUpdatesComplete() async throws {
        let (a, b) = try trackKeptAndRival()
        fixture.provider.download("a-1.iso").open()
        fixture.store.startUpdates(fixture.store.updatePlanForAllStale(driveID: fixture.driveID))
        await waitUntil { fixture.operation(b)?.isActive == false }
        fixture.provider.download("a-2.iso").open()
        await fixture.finish()
        XCTAssertEqual([a, b].map { fixture.operation($0)?.phase }, [.completed, .completed])
        XCTAssertEqual(try fixture.files(), ["a-1.iso", "a-2.iso"])
        XCTAssertEqual(fixture.size("a-1.iso"), Int64(MidUpdateDrive.isoSize))
    }

    func testALaterConfirmationSaysThatTheISOIsBeingKept() async throws {
        let (a, b) = try trackKeptAndRival()
        func holders() -> [UpdatePlanItem.NameHolder] {
            fixture.store.updatePlan(driveID: fixture.driveID, assignmentIDs: [b]).nameHolders
        }
        XCTAssertEqual(holders().map(\.isBeingKept), [false])
        await fixture.confirm(a, keepingOldAsPinned: true)
        XCTAssertEqual(holders().map(\.isBeingKept), [true])
        let message = try XCTUnwrap(holders().first).message
        XCTAssertTrue(message.contains("“a-1.iso” is already on the drive and belongs to a. You chose to keep it"), message)
        XCTAssertEqual(fixture.store.updatePlan(driveID: fixture.driveID, assignmentIDs: [b]).automatableItems.count, 0)
        fixture.provider.download("a-2.iso").open()
        await fixture.finish()
        XCTAssertEqual(holders().map(\.isKeptAsIs), [true])

        // What the message says to do.
        let elsewhere = fixture.volume.appendingPathComponent("Old", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: fixture.volume.appendingPathComponent("a-1.iso"),
                                         to: elsewhere.appendingPathComponent("a-1.iso"))
        fixture.rescan()
        await waitUntil { holders().isEmpty }
        XCTAssertEqual(holders(), [])
    }

    // MARK: - A drive that keeps old versions

    /// A system whose release has the file name of the ISO on the drive, as the
    /// NixOS channels do.
    private func trackFixedName(_ name: String) throws -> UUID {
        let id = try fixture.track(name, old: "\(name)-1.iso", fileName: "\(name)-1.iso")
        // A scan takes the release's file name for the release itself.
        var drive = fixture.drive
        let index = try XCTUnwrap(drive.assignments.firstIndex { $0.id == id })
        drive.assignments[index].installed?.version = .parse("1")
        fixture.store.updateDrive(drive)
        return id
    }

    private func assertSaysHowToMakeRoom(_ message: String?, for name: String,
                                         file: StaticString = #filePath, line: UInt = #line) {
        for part in [name, "VENTOY", "Move the old one to another folder on the drive", "Keep old versions after an update"] {
            XCTAssertTrue(message?.contains(part) == true, message ?? "no message", file: file, line: line)
        }
    }

    func testSeveralHeldUpISOsGetOneMessage() throws {
        let a = try trackFixedName("a")
        let b = try trackFixedName("b")
        fixture.store.setKeepOldVersions(true, for: fixture.driveID)
        func summary(_ ids: [UUID]) -> String? {
            fixture.store.updatePlan(driveID: fixture.driveID, assignmentIDs: ids).keptNameSummary
        }
        assertSaysHowToMakeRoom(summary([a]), for: "a-1.iso")
        let both = try XCTUnwrap(summary([a, b]))
        XCTAssertTrue(both.hasPrefix("2 old versions on “VENTOY” have the same file names"), both)
        XCTAssertTrue(both.contains("Keep old versions after an update"), both)
    }

    func testUpdateAllShowsAndLeavesOutAnISOThatCannotStayBesideTheNewOne() async throws {
        let a = try trackFixedName("a")
        let b = try fixture.track("b", old: "b-1.iso")
        let store = fixture.store
        XCTAssertEqual(store.updatePlanForAllStale(driveID: fixture.driveID).automatableItems.map(\.id), [a, b])
        store.setKeepOldVersions(true, for: fixture.driveID)

        let plan = store.updatePlanForAllStale(driveID: fixture.driveID)
        XCTAssertEqual(plan.items.map(\.id), [a, b])
        XCTAssertEqual(plan.automatableItems.map(\.id), [b])
        XCTAssertEqual(plan.keptNameMessages.count, 1)
        assertSaysHowToMakeRoom(plan.keptNameMessages.first, for: "a-1.iso")

        fixture.provider.download("b-2.iso").open()
        store.startUpdates(plan)
        await waitUntil { fixture.operation(b) != nil }
        await fixture.finish()
        XCTAssertNil(fixture.operation(a))
        XCTAssertEqual(fixture.operation(b)?.phase, .completed)
        XCTAssertEqual(try fixture.files(), ["a-1.iso", "b-1.iso", "b-2.iso"])
        XCTAssertEqual(fixture.size("a-1.iso"), 16)
    }

    func testAWindowsISOWithTheNameOfTheKeptOneIsNotPlacedByEitherRoute() async throws {
        let a = try fixture.track("a", old: "a-1.iso")
        let store = fixture.store
        let source = try TestFiles.write(fixture.root.appendingPathComponent("A-1.iso"), size: 4096)
        let found = FoundISO(url: source, fileName: "A-1.iso", sizeBytes: 4096, modifiedAt: Date())
        let resolved = WindowsResolvedDownload(url: URL(string: "https://example.test/a-1.iso?t=1")!,
                                               fileName: "a-1.iso", sha256: nil)
        for turnedOffSince in [false, true] {
            store.setKeepOldVersions(true, for: fixture.driveID)
            let item = try XCTUnwrap(store.updatePlan(driveID: fixture.driveID, assignmentIDs: [a]).items.first)
            // What the sheet says instead of offering to start.
            assertSaysHowToMakeRoom(item.keptNameMessage(for: found.fileName), for: "a-1.iso")
            assertSaysHowToMakeRoom(item.keptNameMessage(for: resolved.fileName), for: "a-1.iso")
            XCTAssertNil(item.keptNameMessage(for: "a-2.iso"))
            if turnedOffSince { store.setKeepOldVersions(false, for: fixture.driveID) }

            XCTAssertTrue(store.placeManualISO(found, for: item))
            await waitUntil { store.operations.last?.isActive == false }
            assertRefused(a)
            store.clearFinishedOperations()
            XCTAssertTrue(store.startResolvedWindowsDownload(resolved, for: item))
            await waitUntil { store.operations.last?.isActive == false }
            assertRefused(a)
            store.clearFinishedOperations()
            XCTAssertEqual(fixture.provider.events, [])
            XCTAssertEqual(fixture.size("a-1.iso"), 16)
        }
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
