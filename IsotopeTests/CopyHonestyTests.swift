import IsotopeCore
import XCTest
@testable import Isotope

/// PRD F65: what the progress display says has to be what is happening.
///
/// It was not. macOS absorbs writes into RAM, so a copy to a USB stick reported
/// 81.5 MB/s and then 202.6 MB/s while `iostat` had the device doing 10–17 MB/s,
/// and the ETA shortened as the lie grew. The copy then sat at 100% for minutes
/// in the final flush, which looked like a hang.
@MainActor
final class CopyHonestyTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("IsotopeCopyHonesty-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Writes reach the device, not the cache

    func testAnOpenFileCanBeTakenOutOfThePageCache() throws {
        let url = root.appendingPathComponent("scratch.bin")
        try Data(repeating: 0, count: 1024).write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        XCTAssertTrue(ChunkedCopy.bypassCache(handle.fileDescriptor))
    }

    func testARefusedDescriptorIsNotAFailedCopy() {
        // Worth saying no to without throwing: it means the numbers go back to
        // being optimistic, not that the data is at risk.
        XCTAssertFalse(ChunkedCopy.bypassCache(-1))
        XCTAssertFalse(ChunkedCopy.bypassCache(9_999))
    }

    func testTheCopyStillProducesAnIdenticalFile() throws {
        // The cache bypass changes when bytes land, never which bytes.
        let source = try TestFiles.write(root.appendingPathComponent("source.iso"), size: 512 * 1024)
        let destination = root.appendingPathComponent("dest.iso")
        try ChunkedCopy.run(from: source, to: destination, chunkSize: 64 * 1024,
                            control: { .proceed }, progress: { _ in })

        XCTAssertEqual(try Data(contentsOf: destination), try Data(contentsOf: source))
    }

    /// Pulled out between creating the partial file and opening it.
    func testADriveGoneBeforeTheFirstByteIsReportedAsDisconnected() {
        XCTAssertThrowsError(try ChunkedCopy.run(from: root.appendingPathComponent("missing.iso"),
                                                 to: root.appendingPathComponent("dest.iso"),
                                                 control: { .driveGone }, progress: { _ in })) { error in
            XCTAssertEqual(error as? ChunkedCopy.Failure, .driveGone)
        }
    }

    /// The path can lead to another stick by then.
    func testAWriteThatFailsDeletesNothingOnceTheDriveIsGone() throws {
        let source = try TestFiles.write(root.appendingPathComponent("source.iso"), size: 256 * 1024)
        let destination = root.appendingPathComponent("dest.iso")
        for isGone in [true, false] {
            let looks = LockedBox(0)
            XCTAssertThrowsError(try ChunkedCopy.run(from: source, to: destination, chunkSize: 64 * 1024, control: {
                looks.mutate { $0 += 1 }
                if looks.value == 2 { Self.breakWrites(to: destination) }
                return isGone && looks.value > 2 ? .driveGone : .proceed
            }, progress: { _ in })) { error in
                XCTAssertEqual(error as? ChunkedCopy.Failure == .driveGone, isGone, "\(error)")
            }
            XCTAssertEqual(looks.value, 3)
            XCTAssertEqual(FileManager.default.fileExists(atPath: destination.path), isGone)
        }
    }

    /// The folder is there, but on another stick.
    func testNothingIsDeletedThatMayNotBe() throws {
        let source = try TestFiles.write(root.appendingPathComponent("source.iso"), size: 256 * 1024)
        let missing = root.appendingPathComponent("missing.iso")
        let destination = root.appendingPathComponent("dest.iso")
        func fail(_ source: URL, _ end: ChunkedCopy.Control, breaking: Bool = false) -> ChunkedCopy.Failure? {
            try? FileManager.default.removeItem(at: destination)
            let looks = LockedBox(0)
            do {
                try ChunkedCopy.run(from: source, to: destination, chunkSize: 64 * 1024, control: {
                    looks.mutate { $0 += 1 }
                    if breaking, looks.value == 2 { Self.breakWrites(to: destination) }
                    return looks.value == 1 ? .proceed : end
                }, mayRemove: { !FileManager.default.fileExists(atPath: destination.path) }, progress: { _ in })
                return nil
            } catch { return error as? ChunkedCopy.Failure }
        }
        XCTAssertEqual(fail(missing, .proceed), .driveGone)
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertEqual(fail(source, .proceed, breaking: true), .driveGone)
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertEqual(fail(source, .cancel), .cancelled)
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
    }

    /// Puts a read-only descriptor in place of the one the copy writes to.
    private nonisolated static func breakWrites(to file: URL) {
        var wanted = stat()
        guard stat(file.path, &wanted) == 0 else { return XCTFail("no file") }
        let readOnly = open("/dev/null", O_RDONLY)
        defer { close(readOnly) }
        let writing = (3..<getdtablesize()).filter { descriptor in
            var found = stat()
            return fstat(descriptor, &found) == 0 && found.st_dev == wanted.st_dev && found.st_ino == wanted.st_ino
        }
        XCTAssertEqual(writing.count, 1)
        for descriptor in writing { dup2(readOnly, descriptor) }
    }

    // MARK: - The flush is part of the copy

    func testTheFlushIsAnnouncedBeforeItHappens() throws {
        let source = try TestFiles.write(root.appendingPathComponent("source.iso"), size: 256 * 1024)
        let destination = root.appendingPathComponent("dest.iso")

        let order = Recorder()
        try ChunkedCopy.run(from: source, to: destination, chunkSize: 64 * 1024,
                            control: { .proceed },
                            progress: { written in order.record("wrote \(written)") },
                            willSynchronize: { order.record("flush") })

        // Every byte is reported before the flush is announced, and the flush is
        // announced exactly once — the UI switches to "Finishing" there rather
        // than sitting at 100% under "Copying".
        let events = order.events
        XCTAssertEqual(events.filter { $0 == "flush" }.count, 1)
        XCTAssertEqual(events.last, "flush")
        XCTAssertEqual(events.first, "wrote 65536")
    }

    func testACopyWithoutTheFlushHookStillWorks() throws {
        // The callback is optional; the flash pipeline and the tests that
        // predate it pass nothing.
        let source = try TestFiles.write(root.appendingPathComponent("source.iso"), size: 128 * 1024)
        let destination = root.appendingPathComponent("dest.iso")
        try ChunkedCopy.run(from: source, to: destination, chunkSize: 64 * 1024,
                            control: { .proceed }, progress: { _ in })
        XCTAssertEqual(TestFiles.size(destination), 128 * 1024)
    }

    // MARK: - One chunk in memory, not the whole file

    func testACopyHoldsOneChunkNotTheWholeFile() throws {
        // Copying a 9 GB Windows ISO to Ventoy held every 4 MB chunk it had read
        // — 8.3 GB of RAM at 8.67 GB in — because `FileHandle.read` returns
        // autoreleased data and nothing drained the pool until the copy ended.
        let size: UInt64 = 256 * 1024 * 1024
        let source = root.appendingPathComponent("source.iso")
        XCTAssertTrue(FileManager.default.createFile(atPath: source.path, contents: nil))
        let handle = try FileHandle(forWritingTo: source)
        try handle.truncate(atOffset: size) // sparse: no 256 MB buffer in the test itself
        try handle.close()
        let destination = root.appendingPathComponent("dest.iso")

        let baseline = Footprint.current()
        let peak = Recorder()
        try ChunkedCopy.run(from: source, to: destination, chunkSize: 4 * 1024 * 1024,
                            control: { .proceed },
                            progress: { _ in peak.record(String(Footprint.current())) })

        let growth = (peak.events.compactMap(UInt64.init).max() ?? 0) &- baseline
        XCTAssertEqual(TestFiles.size(destination), Int64(size))
        // Leaking, this is ~256 MB; draining per chunk, a handful of chunks.
        XCTAssertLessThan(growth, 64 * 1024 * 1024, "grew \(growth / 1_048_576) MB")
    }

    // MARK: - A full drive, named (PRD F68)

    func testAFullVolumeIsRecognisedHoweverItArrives() {
        // FileHandle reports it as Cocoa, a raw flush as POSIX, and Cocoa
        // sometimes only wraps the POSIX one.
        XCTAssertTrue(ChunkedCopy.isOutOfSpace(
            NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError)))
        XCTAssertTrue(ChunkedCopy.isOutOfSpace(
            NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))))
        XCTAssertTrue(ChunkedCopy.isOutOfSpace(
            NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError, userInfo: [
                NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
            ])))
        // And nothing else is mistaken for it — "the drive filled up" is a
        // claim, not a shrug.
        XCTAssertFalse(ChunkedCopy.isOutOfSpace(
            NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))))
        XCTAssertFalse(ChunkedCopy.isOutOfSpace(
            NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError)))
    }

    func testAShortCopySaysTheDriveFilledUp() {
        // What the user actually saw was "The copied file is not the same size
        // as the source. It was discarded; try again." — after twelve minutes.
        let message = UpdateEngine.shortCopyMessage(copied: 8_410_000_000,
                                                    expected: 8_471_603_200,
                                                    driveName: "Ventoy")
        XCTAssertTrue(message.contains("8.41 GB"), message)
        XCTAssertTrue(message.contains("8.47 GB"), message)
        XCTAssertTrue(message.contains("filled up"), message)
        XCTAssertTrue(message.contains("Ventoy"), message)
    }

    func testACopyThatCameOutLongIsNotBlamedOnSpace() {
        let message = UpdateEngine.shortCopyMessage(copied: 9_000_000_000,
                                                    expected: 8_471_603_200,
                                                    driveName: "Ventoy")
        XCTAssertFalse(message.contains("filled up"), message)
    }

    // MARK: - Saying the same number twice

    func testTheRowSpellsOutThePercentage() {
        // Activity's bar is the width of the window and the drive row's is 70pt,
        // so the same 10% looked like two different amounts of progress.
        XCTAssertEqual(TransferSummary.phaseAndPercent("Copying to drive", fraction: 0.096),
                       "Copying to drive · 10%")
        XCTAssertEqual(TransferSummary.phaseAndPercent("Copying to drive", fraction: 1),
                       "Copying to drive · 100%")
        // Nothing to quote for an indeterminate transfer.
        XCTAssertEqual(TransferSummary.phaseAndPercent("Downloading", fraction: nil), "Downloading")
        XCTAssertEqual(TransferSummary.phaseAndPercent("Downloading", fraction: .nan), "Downloading")
    }
}

/// Records callback order across the copy's concurrency boundary.
private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [String] = []

    func record(_ event: String) {
        lock.lock()
        _events.append(event)
        lock.unlock()
    }

    var events: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _events
    }
}

/// The process's physical footprint, as Activity Monitor's Memory column shows it.
private enum Footprint {
    static func current() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }
}
