import IsotopeCore
import XCTest
@testable import Isotope

/// Rescan, a mount and the scan after a catalog check may all come while an
/// update runs. None of them may cost the update anything.
@MainActor
final class RescanDuringCopyTests: XCTestCase {
    private var fixture: MidUpdateDrive!

    override func setUp() async throws { fixture = try await MidUpdateDrive() }

    override func tearDown() async throws { fixture.tearDown() }

    private let partFile = ".a-2.iso.part"

    /// Rescans in the middle of a copy that is about to happen, then lets it end.
    private func rescanDuringTheCopy(of assignmentID: UUID, file: StaticString = #filePath,
                                     line: UInt = #line) async throws {
        try await fixture.whileCopying(assignmentID) {
            let before = try fixture.files()
            fixture.rescan()
            XCTAssertEqual(try fixture.files(), before, file: file, line: line)
        }
        await fixture.finish()
        XCTAssertEqual(fixture.operation(assignmentID)?.phase, .completed, file: file, line: line)
    }

    func testARescanDuringACopyLeavesItsPartFile() async throws {
        let a = try fixture.track("a", old: "a-1.iso")
        fixture.provider.download("a-2.iso").open()
        await fixture.confirm(a)
        try await rescanDuringTheCopy(of: a)
        XCTAssertEqual(try fixture.files(), ["a-2.iso"])
        XCTAssertEqual(fixture.assignment(a)?.installed?.fileName, "a-2.iso")
    }

    func testARescanWhileAHandDownloadedISOIsPlacedLeavesItsPartFile() async throws {
        let a = try fixture.track("a", old: "a-1.iso")
        let item = try XCTUnwrap(fixture.store.updatePlan(driveID: fixture.driveID, assignmentIDs: [a]).items.first)
        let source = try TestFiles.write(fixture.root.appendingPathComponent("a-2.iso"), size: 4096)
        XCTAssertTrue(fixture.store.placeManualISO(
            FoundISO(url: source, fileName: "a-2.iso", sizeBytes: 4096, modifiedAt: Date()), for: item))
        try await rescanDuringTheCopy(of: a)
        XCTAssertEqual(try fixture.files(), ["a-2.iso"])
    }

    func testARescanWhileALocalFileIsCopiedLeavesItsPartFile() async throws {
        let source = try TestFiles.write(fixture.root.appendingPathComponent("notes.txt"), size: 4096)
        try fixture.store.copyLocalFile(LocalFile(url: source), to: fixture.driveID)
        await waitUntil { self.fixture.store.operations.count == 1 }
        try await rescanDuringTheCopy(of: try XCTUnwrap(fixture.store.operations.first).assignmentID)
        XCTAssertEqual(try fixture.files(), ["notes.txt"])
    }

    /// The last moment before the copy: a leftover may still go, and the copy
    /// makes its own file afterwards.
    func testARescanRightBeforeTheCopyDoesNotReachItsPartFile() async throws {
        let a = try fixture.track("a")
        try TestFiles.write(fixture.volume.appendingPathComponent(partFile), size: 16)
        let fixture = fixture!
        fixture.writer.onVolumeInfo = {
            DispatchQueue.main.sync { MainActor.assumeIsolated { fixture.rescan() } }
        }
        fixture.provider.download("a-2.iso").open()
        await fixture.confirm(a)
        await fixture.finish()
        XCTAssertGreaterThan(fixture.cleanUps, 0)
        XCTAssertEqual(fixture.operation(a)?.phase, .completed)
        XCTAssertEqual(try fixture.files(), ["a-2.iso"])
        XCTAssertEqual(fixture.size("a-2.iso"), Int64(MidUpdateDrive.isoSize))
    }

    /// PRD F35: the scan finds the new ISO before the update is recorded, and
    /// takes the old one for a file nobody tracks.
    func testARescanWhileAnUpdateFinishesStillPinsTheOldISO() async throws {
        let a = try fixture.track("a", old: "a-1.iso")
        let gate = fixture.provider.holdDrive(after: "a-2.iso")
        fixture.provider.download("a-2.iso").open()
        await fixture.confirm(a, keepingOldAsPinned: true)
        await waitUntil { gate.waiting == 1 }
        fixture.rescan()
        XCTAssertEqual(fixture.cleanUps, 0)
        gate.open()
        await fixture.finish()

        XCTAssertEqual(try fixture.files(), ["a-1.iso", "a-2.iso"])
        XCTAssertEqual(fixture.drive.assignments.map(\.installed?.fileName), ["a-2.iso", "a-1.iso"])
        XCTAssertEqual(fixture.drive.assignments.map(\.updatePolicy), [.trackLatest, .keepAsIs])
        XCTAssertEqual(fixture.drive.assignments.last?.installed?.version?.raw, "1")
        XCTAssertEqual(fixture.store.unknownISOFiles[fixture.driveID], [])
    }

    /// Without room for both, the update itself deletes the old ISO first.
    func testARescanDoesNotReportTheReplacedISOAsLost() async throws {
        let a = try fixture.track("a", old: "a-1.iso", size: MidUpdateDrive.isoSize)
        fixture.writer.volumeCapacity = Int64(MidUpdateDrive.isoSize + 1024)
        fixture.provider.download("a-2.iso").open()
        await fixture.confirm(a)
        try await rescanDuringTheCopy(of: a)
        XCTAssertEqual(try fixture.files(), ["a-2.iso"])
        XCTAssertEqual(fixture.store.history.map(\.outcome), [.succeeded])
    }

    /// PRD F76: from the button until the reader returns, nothing is written to
    /// the disk, a clean-up included.
    func testARescanDuringAVentoyReadDeletesNothing() async throws {
        try TestFiles.write(fixture.volume.appendingPathComponent(partFile), size: 16)
        let token = UUID()
        fixture.store.ventoyReadHolds[token] = VentoyReadHold(driveID: fixture.driveID)
        fixture.rescan()
        XCTAssertEqual(try fixture.files(), [partFile])

        fixture.store.ventoyReadHolds[token] = nil
        fixture.rescan()
        XCTAssertEqual(try fixture.files(), [])
    }
}
