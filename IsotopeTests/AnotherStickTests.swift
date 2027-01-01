import IsotopeCore
import XCTest
@testable import Isotope

/// Another stick is mounted where the drive was. Nothing on it is the drive's,
/// so nothing there is deleted, replaced or renamed.
@MainActor
final class AnotherStickTests: XCTestCase {
    private var fixture: MidUpdateDrive!

    override func setUp() async throws { fixture = try await MidUpdateDrive() }

    override func tearDown() async throws { fixture.tearDown() }

    /// Updates `a`, with the other stick in place from the `look`-th check on.
    private func update(old: String = "a-1.iso", tight: Bool = false, copied: Int? = nil, leftover: Int = 0, swappedAtLook look: Int,
                        duringCopy: ((MidUpdateDrive) -> Void)? = nil) async throws -> UUID {
        fixture.tearDown()
        fixture = try await MidUpdateDrive()
        let fixture = fixture!
        let a = try fixture.track("a", old: old, size: MidUpdateDrive.isoSize - 1)
        if tight { fixture.writer.volumeCapacity = Int64(MidUpdateDrive.isoSize + 16 * 1024) }
        if let copied { try TestFiles.write(fixture.root.appendingPathComponent("cache/a-2.iso"), size: copied) }
        if leftover > 0 { try TestFiles.write(fixture.volume.appendingPathComponent(partFile), size: leftover) }
        let looks = LockedBox(0)
        fixture.writer.onIsVolume = { uuid in
            XCTAssertEqual(uuid, "UUID-A")
            looks.mutate { $0 += 1 }
            return looks.value < look
        }
        await fixture.engine.setCopyChunkSize(4096)
        await fixture.confirm(a)
        fixture.provider.download("a-2.iso").open()
        if let duringCopy { try await fixture.whileCopying(a) { duringCopy(fixture) } }
        await fixture.finish()
        XCTAssertEqual(looks.value, look, "nothing goes on after the mismatch")
        XCTAssertEqual(fixture.provider.unbalancedHolds, [:])
        XCTAssertEqual(fixture.writer.accessBalance, 0)
        return a
    }

    private func assertFailed(_ assignmentID: UUID, _ error: UpdateError,
                              file: StaticString = #filePath, line: UInt = #line) {
        let message = fixture.operation(assignmentID)?.errorMessage ?? "no error"
        XCTAssertTrue(message.hasPrefix(error.localizedDescription), message, file: file, line: line)
    }

    private let partFile = DownloadArtifact.partFileName(for: "a-2.iso")

    func testNothingIsDownloadedForAnotherStick() async throws {
        let a = try await update(swappedAtLook: 1)
        assertFailed(a, .driveNotConnected("VENTOY"))
        XCTAssertEqual(fixture.provider.events, [])
        XCTAssertEqual(try fixture.files(), ["a-1.iso"])
    }

    func testAStickSwappedDuringTheDownloadIsNotWritten() async throws {
        let a = try await update(swappedAtLook: 2)
        assertFailed(a, .driveNotConnected("VENTOY"))
        XCTAssertEqual(try fixture.files(), ["a-1.iso"])
    }

    func testNothingIsDeletedToMakeRoomOnAnotherStick() async throws {
        let a = try await update(tight: true, swappedAtLook: 3)
        assertFailed(a, .driveNotConnected("VENTOY"))
        XCTAssertEqual(try fixture.files(), ["a-1.iso"])
        XCTAssertEqual(fixture.operation(a)?.isMakingRoom, false)
    }

    /// The partial file stays too: it is not on this stick.
    func testAStickSwappedDuringTheCopyIsLeftAsItIs() async throws {
        for (old, look) in [("a-1.iso", 4), ("a-2.iso", 4), ("a-1.iso", 5), ("a-2.iso", 5)] {
            let a = try await update(old: old, swappedAtLook: look) { $0.store.setISOFolder("new", for: $0.driveID) }
            assertFailed(a, .driveVanished("VENTOY"))
            XCTAssertEqual(try fixture.files(), [partFile, old].sorted())
            XCTAssertEqual(fixture.size(old), Int64(MidUpdateDrive.isoSize - 1))
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.volume.appendingPathComponent("new").path))
        }
        for look in [5, 6] {
            let a = try await update(tight: true, swappedAtLook: look)
            assertFailed(a, .driveVanished("VENTOY"))
            XCTAssertEqual(try fixture.files(), [partFile])
        }
    }

    /// A short copy is deleted, but not one on another stick.
    func testAShortCopyOnAnotherStickIsLeftAsItIs() async throws {
        let a = try await update(copied: 100, swappedAtLook: 4)
        assertFailed(a, .driveVanished("VENTOY"))
        XCTAssertEqual(try fixture.files(), [partFile, "a-1.iso"])
        XCTAssertEqual(fixture.size(partFile), 100)
    }

    /// Nor is a partial file of the other stick's own.
    func testACopyThatIsAboutToStartTouchesNothingOnAnotherStick() async throws {
        for leftover in [0, 16] {
            let a = try await update(leftover: leftover, swappedAtLook: 3)
            assertFailed(a, .driveVanished("VENTOY"))
            XCTAssertEqual(try fixture.files(), leftover == 0 ? ["a-1.iso"] : [partFile, "a-1.iso"])
            if leftover > 0 { XCTAssertEqual(fixture.size(partFile), Int64(leftover)) }
        }
    }

    func testACancelledCopyOnAnotherStickIsLeftAsItIs() async throws {
        // Takes long enough to copy for the cancel to arrive meanwhile.
        let a = try await update(copied: 32 << 20, swappedAtLook: 4) { fixture in
            fixture.store.cancelOperation(id: fixture.store.operations[0].id)
        }
        XCTAssertEqual(fixture.operation(a)?.phase, .cancelled)
        XCTAssertEqual(try fixture.files(), [partFile, "a-1.iso"])
    }
}
