import IsotopeCore
import XCTest
@testable import Isotope

/// Ways an update could lose an ISO that nobody asked it to.
@MainActor
final class LostISOTests: XCTestCase {
    private var f: MidUpdateDrive!
    override func setUp() async throws { f = try await MidUpdateDrive() }
    override func tearDown() async throws { f.tearDown() }

    private func setInstalled(_ id: UUID, _ name: String) throws {
        try TestFiles.write(f.volume.appendingPathComponent(name), size: 16)
        var d = f.drive
        let i = d.assignments.firstIndex { $0.id == id }!
        d.assignments[i].installed = InstalledISO(fileName: name, version: .parse("1"), placedByApp: true,
                                                  updatedAt: Date(timeIntervalSince1970: 0))
        f.store.updateDrive(d)
    }

    func testAnOverwrittenISOIsNoLongerTheOtherSystems() async throws {
        let b = try f.track("b")            // first in the list, holds same.iso
        let a = try f.track("a", fileName: "same.iso")
        try setInstalled(b, "same.iso")
        f.provider.download("same.iso").open()
        await f.confirm(a); await f.finish()
        XCTAssertEqual(f.operation(a)?.phase, .completed)
        f.rescan()
        XCTAssertEqual(f.assignment(a)?.installed?.fileName, "same.iso", "A lost its record")
        f.provider.download("b-2.iso").open()
        await f.confirm(b); await f.finish()
        XCTAssertEqual(f.operation(b)?.phase, .completed)
        XCTAssertEqual(try f.files(), ["b-2.iso", "same.iso"], "A's new ISO was deleted")
    }

    /// The scan gave the new ISO to `b`, and the user kept it, before the update
    /// of `a` was recorded.
    func testAPinSetWhileAnUpdateFinishesIsKept() async throws {
        let b = try f.track("b", fileName: "a-2.iso")
        let a = try f.track("a")
        let gate = f.provider.holdDrive(after: "a-2.iso")
        f.provider.download("a-2.iso").open()
        await f.confirm(a)
        await waitUntil { gate.waiting == 1 }
        f.rescan()
        XCTAssertEqual(f.assignment(b)?.installed?.fileName, "a-2.iso")
        XCTAssertTrue(f.store.setUpdatePolicy(.keepAsIs, forAssignment: b, on: f.driveID))
        gate.open()
        await f.finish()
        XCTAssertEqual(f.operation(a)?.phase, .completed)
        XCTAssertEqual(f.assignment(b)?.installed?.fileName, "a-2.iso")
        XCTAssertEqual(f.assignment(b)?.isPinned, true)

        f.store.setRelease(Release(version: .parse("3")!, isoURL: URL(string: "https://example.test/a-3.iso"),
                                   fileName: "a-3.iso", sha256: nil, sizeBytes: Int64(MidUpdateDrive.isoSize)),
                           for: ReleaseKey(entryID: "a", channelID: "main"))
        f.store.clearFinishedOperations()
        f.provider.download("a-3.iso").open()
        await f.confirm(a)
        await f.finish()
        XCTAssertEqual(f.operation(a)?.phase, .completed)
        XCTAssertEqual(try f.files(), ["a-2.iso", "a-3.iso"])
        XCTAssertEqual(f.assignment(b)?.installed?.fileName, "a-2.iso")
    }

    func testTheNewISOIsPlacedUnderAnotherNameWhenItsNameWasTakenAfterTheOldOneWent() async throws {
        let a = try f.track("a", old: "a-1.iso", size: 32 * 1024)
        let b = try f.track("b")
        try setInstalled(b, "a-2.iso")
        f.writer.availableBytes = 40 * 1024
        await f.confirm(a)
        f.provider.download("a-2.iso").open()
        try await f.whileCopying(a) { XCTAssertTrue(self.f.store.setUpdatePolicy(.keepAsIs, forAssignment: b, on: self.f.driveID)) }
        await f.finish()
        XCTAssertEqual(f.operation(a)?.phase, .completed)
        XCTAssertEqual(try f.files(), ["a-2 (2).iso", "a-2.iso"])
        XCTAssertEqual(f.assignment(a)?.installed?.fileName, "a-2 (2).iso")
        XCTAssertEqual(f.assignment(b)?.installed?.fileName, "a-2.iso")
        XCTAssertEqual(f.size("a-2.iso"), 16)
        f.rescan()
        XCTAssertEqual(f.assignment(a)?.installed?.fileName, "a-2 (2).iso")
        XCTAssertEqual(f.assignment(b)?.installed?.fileName, "a-2.iso")
    }

    func testABuildReadAfterTheConfirmationChangesNothing() async throws {
        let a = try f.track("a")
        let b = try f.track("b")
        try setInstalled(b, "a-2.iso")
        await f.confirm(a)
        f.store.recordWindowsBuild("26200.1", forAssignment: b, on: f.driveID, fileName: "a-2.iso")
        f.provider.download("a-2.iso").open()
        await f.finish()
        XCTAssertEqual(f.operation(a)?.phase, .completed)
    }

    func testAFailedCopySaysThatTheOldISOIsGone() async throws {
        let a = try f.track("a", old: "a-1.iso", size: 32 * 1024)
        f.writer.availableBytes = 40 * 1024
        await f.confirm(a)
        f.provider.download("a-2.iso").open()
        try await f.whileCopying(a) {
            self.f.rescan()
            try FileManager.default.removeItem(at: self.f.volume.appendingPathComponent(DownloadArtifact.partFileName(for: "a-2.iso")))
        }
        await f.finish()
        f.rescan()
        XCTAssertTrue(f.store.history.contains { ($0.message ?? "").contains("a-1.iso") })
    }

    func testChoosingTheISOOnTheDriveIsRefused() async throws {
        let a = try f.track("a", old: "a-1.iso", size: 32 * 1024)
        f.writer.availableBytes = 8 * 1024
        let item = try XCTUnwrap(f.store.updatePlan(driveID: f.driveID, assignmentIDs: [a]).items.first)
        let url = f.volume.appendingPathComponent("a-1.iso")
        XCTAssertTrue(f.store.placeManualISO(FoundISO(url: url, fileName: "a-1.iso", sizeBytes: 32 * 1024, modifiedAt: Date()), for: item))
        await waitUntil { self.f.store.operations.last?.isActive == false }
        XCTAssertEqual(try f.files(), ["a-1.iso"], "the only copy was deleted")
    }

    func testAConfirmedOverwriteCoversEveryRecordOfTheFile() async throws {
        let a = try f.track("a")
        let b = try f.track("b"); let c = try f.track("c")
        try setInstalled(b, "a-2.iso"); try setInstalled(c, "a-2.iso")
        f.provider.download("a-2.iso").open()
        await f.confirm(a); await f.finish()
        XCTAssertEqual(f.operation(a)?.phase, .completed)
    }

    func testAHandPlacedISOIsNotStartedTwice() async throws {
        let a = try f.track("a")
        let item = try XCTUnwrap(f.store.updatePlan(driveID: f.driveID, assignmentIDs: [a]).items.first)
        await f.confirm(a)
        let url = try TestFiles.write(f.root.appendingPathComponent("picked.iso"), size: 16)
        let found = FoundISO(url: url, fileName: "picked.iso", sizeBytes: 16, modifiedAt: Date())
        XCTAssertFalse(f.store.placeManualISO(found, for: item))
        XCTAssertTrue(f.store.startRefusal(of: item).contains("already under way"))
        f.provider.download("a-2.iso").open()
        await f.finish()
        XCTAssertEqual(try f.files(), ["a-2.iso"])
    }

    private func updateChangingTheFolder(_ prepare: () throws -> Void) async throws -> UUID {
        let a = try f.track("a", old: "a-1.iso", size: 32 * 1024)
        f.writer.availableBytes = 40 * 1024
        try prepare()
        await f.confirm(a)
        f.provider.download("a-2.iso").open()
        try await f.whileCopying(a) { self.f.store.setISOFolder("new", for: self.f.driveID) }
        await f.finish()
        XCTAssertEqual(f.operation(a)?.phase, .completed)
        return a
    }

    func testANewFolderThatHasTheNameKeepsItsOwnISO() async throws {
        let b = try f.track("b", fileName: "a-2.iso")
        let a = try await updateChangingTheFolder {
            let new = f.volume.appendingPathComponent("new")
            try FileManager.default.createDirectory(at: new, withIntermediateDirectories: true)
            try TestFiles.write(new.appendingPathComponent("a-2.iso"), size: 16)
        }
        f.rescan()
        XCTAssertEqual(try f.files(), [])
        XCTAssertEqual(try f.files(in: "new"), ["a-2 (2).iso", "a-2.iso"])
        XCTAssertEqual(f.size("new/a-2.iso"), 16)
        XCTAssertEqual(f.assignment(a)?.installed?.fileName, "a-2 (2).iso")
        XCTAssertEqual(f.assignment(b)?.installed?.fileName, "a-2.iso")
    }

    /// A file is in the way of the new folder, so the ISO stays in the old one.
    func testAnISOOutsideTheDrivesFolderIsNotRecorded() async throws {
        let a = try await updateChangingTheFolder {
            try TestFiles.write(f.volume.appendingPathComponent("new"), size: 1)
        }
        XCTAssertEqual(try f.files(), ["a-2.iso", "new"])
        XCTAssertNil(f.assignment(a)?.installed)
        XCTAssertTrue(f.store.history.contains { ($0.message ?? "").contains("earlier ISO folder") })
    }

    /// PRD F93: with room for both, the old ISO goes after the copy.
    func testAnOldISOThatIsStillThereAfterTheCopyIsNamed() async throws {
        let a = try f.track("a", old: "a-1.iso")
        await f.confirm(a)
        f.provider.download("a-2.iso").open()
        // A folder with something in a locked folder can't be deleted.
        let old = f.volume.appendingPathComponent("a-1.iso"), manager = FileManager.default
        try manager.removeItem(at: old)
        try TestFiles.write(old.appendingPathComponent("locked/file"), size: 1)
        let locked = old.appendingPathComponent("locked").path
        try manager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked)
        defer { try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked) }
        await f.finish()
        XCTAssertEqual(f.operation(a)?.phase, .completed)
        let message = f.store.history.first?.message ?? ""
        XCTAssertTrue(message.contains("“a-1.iso” is still on the drive"), message)
        XCTAssertFalse(message.contains("replaced"), message)
    }

    func testAnOldISOThatCannotBeDeletedIsNotReportedAsGone() async throws {
        let a = try f.track("a", old: "a-1.iso", size: 32 * 1024)
        f.writer.availableBytes = 40 * 1024
        let manager = FileManager.default
        try manager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: f.volume.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.volume.path) }
        await f.confirm(a)
        f.provider.download("a-2.iso").open()
        await f.finish()
        guard case .failed(let message)? = f.operation(a)?.phase else { return XCTFail("it did not fail") }
        XCTAssertTrue(message.contains("could not be deleted to make room"), message)
        XCTAssertEqual(try f.files(), ["a-1.iso"])
        XCTAssertEqual(f.assignment(a)?.installed?.fileName, "a-1.iso")
    }
}
