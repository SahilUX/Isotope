import IsotopeCore
import XCTest
@testable import Isotope

/// PRD F83: an old ISO and a new one whose names differ only in case, on disk
/// images that the tests create. exFAT and FAT32 take the two for one file, and
/// case-sensitive APFS does not.
@MainActor
final class NameCaseTests: XCTestCase {
    private var folder: URL!
    private var mount: URL { folder.appendingPathComponent("mount", isDirectory: true) }
    private var fixture: MidUpdateDrive!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("IsotopeNameCase-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        fixture?.tearDown()
        _ = try? hdiutil(["detach", "-force", mount.path])
        try? FileManager.default.removeItem(at: folder)
    }

    private func hdiutil(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    private func mountImage(_ fileSystem: String) throws {
        let image = folder.appendingPathComponent("image.dmg").path
        try hdiutil(["create", "-size", "60m", "-fs", fileSystem, "-volname", "CASE", image])
        try hdiutil(["attach", "-nobrowse", "-mountpoint", mount.path, image])
    }

    /// `A-2.iso` is the tracked ISO of a system whose release is called `a-2.iso`.
    private func track(tight: Bool) async throws -> UUID {
        fixture?.tearDown()
        fixture = try await MidUpdateDrive(in: mount)
        let a = try fixture.track("a", old: "A-2.iso", size: MidUpdateDrive.isoSize - 1)
        if tight { fixture.writer.volumeCapacity = Int64(MidUpdateDrive.isoSize + 16 * 1024) }
        return a
    }

    /// Without the "._" files that macOS adds on exFAT and FAT.
    private func isos() throws -> [String] { try fixture.files().filter { !$0.hasPrefix("._") } }

    private func assertReplaces(tight: Bool, leaving files: [String], _ fileSystem: String) async throws {
        let a = try await track(tight: tight)
        await fixture.confirm(a)
        fixture.provider.download("a-2.iso").open()
        await fixture.finish()
        XCTAssertEqual(fixture.operation(a)?.phase, .completed, fileSystem)
        XCTAssertEqual(try isos(), files, fileSystem)
        XCTAssertEqual(fixture.size("a-2.iso"), Int64(MidUpdateDrive.isoSize), fileSystem)
    }

    func testTheOldISOIsReplacedWhereCaseDoesNotCount() async throws {
        for fileSystem in ["ExFAT", "MS-DOS FAT32"] {
            try mountImage(fileSystem)
            for tight in [false, true] {
                try await assertReplaces(tight: tight, leaving: ["a-2.iso"], fileSystem)
            }
            fixture.tearDown()
            try hdiutil(["detach", "-force", mount.path])
            try FileManager.default.removeItem(at: folder.appendingPathComponent("image.dmg"))
        }
    }

    func testAnotherFileThatDiffersOnlyInCaseIsNotReplaced() async throws {
        try mountImage("Case-sensitive APFS")
        for tight in [false, true] {
            let a = try await track(tight: tight)
            try TestFiles.write(fixture.volume.appendingPathComponent("a-2.iso"), size: 16)
            await fixture.confirm(a)
            fixture.provider.download("a-2.iso").open()
            await fixture.finish()
            let message = fixture.operation(a)?.errorMessage ?? "no error"
            XCTAssertTrue(message.contains("nothing was replaced"), message)
            XCTAssertEqual(try isos(), ["A-2.iso", "a-2.iso"])
            XCTAssertEqual(fixture.size("A-2.iso"), Int64(MidUpdateDrive.isoSize - 1))
            XCTAssertEqual(fixture.size("a-2.iso"), 16)
        }
        // It appears during the copy.
        let a = try await track(tight: false)
        await fixture.confirm(a)
        fixture.provider.download("a-2.iso").open()
        let fixture = fixture!
        try await fixture.whileCopying(a) { try TestFiles.write(fixture.volume.appendingPathComponent("a-2.iso"), size: 16) }
        await fixture.finish()
        XCTAssertEqual(try isos(), ["A-2.iso", "a-2.iso"])
        XCTAssertEqual(fixture.size("a-2.iso"), 16)
        // With nothing in its place, the new ISO is added beside the old one.
        try await assertReplaces(tight: false, leaving: ["A-2.iso", "a-2.iso"], "APFS")
    }
}
