import Darwin
import IsotopeCore
import XCTest
@testable import Isotope

/// PRD F76: the on-demand, read-only read of Ventoy's version. Nothing here
/// opens a device or shows an administrator prompt: the partition lookup and the
/// privileged open are both fakes, and the bytes come from a small FAT16 image
/// built in memory.

// MARK: - Fixtures

/// A tiny FAT16 volume labelled VTOYEFI with `/grub/grub.cfg` in it. Small
/// (4 MiB) so tests are quick; the rule that partition 2 is 16-64 MB is about
/// the partition, not the filesystem inside it.
enum VTOYEFITestImage {
    static func make(grubConfig: String, label: String = "VTOYEFI") -> Data {
        let sectors = 8192, reserved = 1, fatSectors = 33, rootSectors = 32
        var image = [UInt8](repeating: 0, count: sectors * 512)
        func put16(_ at: Int, _ value: Int) { image[at] = UInt8(value & 0xFF); image[at + 1] = UInt8(value >> 8 & 0xFF) }
        func put32(_ at: Int, _ value: Int) { for i in 0..<4 { image[at + i] = UInt8(value >> (8 * i) & 0xFF) } }
        image[0] = 0xEB; image[1] = 0x3C; image[2] = 0x90
        put16(11, 512); image[13] = 1; put16(14, reserved); image[16] = 2; put16(17, 512)
        put16(19, sectors); image[21] = 0xF8; put16(22, fatSectors)
        image[38] = 0x29
        for (i, byte) in label.padding(toLength: 11, withPad: " ", startingAt: 0).utf8.enumerated() { image[43 + i] = byte }
        image[510] = 0x55; image[511] = 0xAA

        let text = Array(grubConfig.utf8)
        let fileClusters = max(1, (text.count + 511) / 512)
        // Clusters: 2 = the grub directory, 3... = grub.cfg.
        let fat = reserved * 512
        func setFAT(_ cluster: Int, _ value: Int) { put16(fat + cluster * 2, value); put16(fat + fatSectors * 512 + cluster * 2, value) }
        setFAT(0, 0xFFF8); setFAT(1, 0xFFFF); setFAT(2, 0xFFFF)
        for index in 0..<fileClusters { setFAT(3 + index, index + 1 == fileClusters ? 0xFFFF : 4 + index) }

        func entry(at offset: Int, name: String, attributes: UInt8, cluster: Int, size: Int) {
            for (i, byte) in name.utf8.enumerated() { image[offset + i] = byte }
            image[offset + 11] = attributes
            put16(offset + 26, cluster)
            put32(offset + 28, size)
        }
        let root = (reserved + 2 * fatSectors) * 512
        entry(at: root, name: "VTOYEFI    ", attributes: 0x08, cluster: 0, size: 0)
        entry(at: root + 32, name: "GRUB       ", attributes: 0x10, cluster: 2, size: 0)
        let data = (reserved + 2 * fatSectors + rootSectors) * 512
        entry(at: data, name: "GRUB    CFG", attributes: 0x20, cluster: 3, size: text.count)
        let file = data + 512
        image.replaceSubrange(file..<(file + text.count), with: text)
        return Data(image)
    }

    static func grubConfig(_ version: String) -> String {
        "# Ventoy\nset timeout=0\nset VENTOY_VERSION=\"\(version)\"\nset VTOY_PARAM_NO_ACPI=1\n"
    }
}

// MARK: - Fakes

final class FakeDisks: VentoyDiskInspecting, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    /// The snapshot for the n-th call (0-based), or nil.
    private let script: @Sendable (Int) -> VentoyDiskSnapshot?

    init(script: @escaping @Sendable (Int) -> VentoyDiskSnapshot?) { self.script = script }
    convenience init(_ snapshot: VentoyDiskSnapshot?) { self.init { _ in snapshot } }

    var callCount: Int { lock.withLock { calls } }

    func snapshot(forVolumeAt url: URL) -> VentoyDiskSnapshot? {
        let index = lock.withLock { () -> Int in defer { calls += 1 }; return calls }
        return script(index)
    }
}

final class FakePartition: VentoyReadOnlyPartition, @unchecked Sendable {
    private let lock = NSLock()
    private let data: Data
    private(set) var reads: [(offset: UInt64, length: Int)] = []
    private(set) var closeCount = 0
    private let failReads: Bool
    private let events: LockedBox<[String]>?

    init(_ data: Data, failReads: Bool = false, events: LockedBox<[String]>? = nil) {
        self.data = data
        self.failReads = failReads
        self.events = events
    }

    var totalBytesRead: Int { lock.withLock { reads.reduce(0) { $0 + $1.length } } }

    func read(offset: UInt64, length: Int) -> Data? {
        lock.withLock { reads.append((offset, length)) }
        events?.mutate { $0.append("read") }
        guard !failReads, offset + UInt64(length) <= UInt64(data.count) else { return nil }
        return data.subdata(in: Int(offset)..<(Int(offset) + length))
    }

    func close() {
        lock.withLock { closeCount += 1 }
        events?.mutate { $0.append("close") }
    }
}

/// Records what was opened. The protocol has no access-mode parameter, so
/// "never opened for write" is a property of the type; what is recorded here
/// is *which partition* and how often.
final class FakeOpener: VentoyPartitionOpening, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var opened: [String] = []
    let partition: FakePartition?
    let error: Error?
    let events: LockedBox<[String]>?

    init(partition: FakePartition?, error: Error? = nil, events: LockedBox<[String]>? = nil) {
        self.partition = partition
        self.error = error
        self.events = events
    }

    func openReadOnly(partitionBSDName: String) throws -> VentoyReadOnlyPartition {
        lock.withLock { opened.append(partitionBSDName) }
        events?.mutate { $0.append("open") }
        if let error { throw error }
        return partition!
    }
}

enum VentoySnapshots {
    static let uuid = "11111111-2222-3333-4444-555555555555"

    static func snapshot(whole: String = "disk4", partition: String? = nil, partitionWhole: String? = nil,
                         size: Int64 = 32 * 1024 * 1024, content: String? = "0xEF",
                         volumeUUID: String? = uuid, dataPartition: String? = nil,
                         isUSB: Bool = true, mediaUUID: String = "MEDIA-A") -> VentoyDiskSnapshot {
        let name = partition ?? "\(whole)s2"
        return VentoyDiskSnapshot(
            dataPartitionBSDName: dataPartition ?? "\(whole)s1",
            dataVolumeUUID: volumeUUID,
            wholeDisk: VentoyDiskIdentity(bsdName: whole, mediaUUID: mediaUUID, mediaPath: "path", devicePath: "dev",
                                          hardwareID: nil),
            partition: VentoyEFIPartitionCandidate(
                dataWholeDisk: whole, partitionBSDName: name, partitionWholeDisk: partitionWhole ?? whole,
                sizeBytes: size, content: content,
                disk: FlashDeviceDescription(bsdName: whole, displayName: "Stick", sizeBytes: 64_000_000_000,
                                             isExternal: true, isUSB: isUSB, isBootDisk: false),
                dataPartitionBSDName: dataPartition ?? "\(whole)s1", volumeName: nil))
    }
}

extension VentoyVersionReader {
    /// The reader with no reservation, for tests of the reader alone.
    func readVersion(volumeURL: URL, expected: VentoyExpectedIdentity) -> VentoyVersionReading {
        readVersion(volumeURL: volumeURL, expected: expected, gate: .none)
    }
}

// MARK: - The reader

final class VentoyVersionReaderTests: XCTestCase {
    private let url = URL(fileURLWithPath: "/Volumes/VENTOY")
    private let expected = VentoyExpectedIdentity(volumeUUID: VentoySnapshots.uuid)

    private func reader(disks: VentoyDiskInspecting, opener: VentoyPartitionOpening) -> VentoyVersionReader {
        VentoyVersionReader(disks: disks, opener: opener)
    }

    private func goodPartition(version: String = "1.1.18") -> FakePartition {
        FakePartition(VTOYEFITestImage.make(grubConfig: VTOYEFITestImage.grubConfig(version)))
    }

    func testReadsTheVersionThroughAlignedBoundedReads() {
        let partition = goodPartition()
        let opener = FakeOpener(partition: partition)
        let disks = FakeDisks(VentoySnapshots.snapshot())
        let reading = reader(disks: disks, opener: opener).readVersion(volumeURL: url, expected: expected)

        XCTAssertEqual(reading, .known(VentoyVersion("1.1.18")!))
        XCTAssertEqual(opener.opened, ["disk4s2"])
        XCTAssertEqual(partition.closeCount >= 1, true)
        XCTAssertFalse(partition.reads.isEmpty)
        for read in partition.reads {
            XCTAssertEqual(read.offset % 512, 0)
            XCTAssertEqual(read.length % 512, 0)
            XCTAssertLessThanOrEqual(read.offset + UInt64(read.length), 4 * 1024 * 1024)
        }
        XCTAssertLessThanOrEqual(partition.totalBytesRead, VentoyVersionReader.maximumBytesRead)
        // The drive is looked at before the prompt, after it, and after the read.
        XCTAssertEqual(disks.callCount, 3)
    }

    func testAnOldVersionIsReportedAsRead() {
        let reading = reader(disks: FakeDisks(VentoySnapshots.snapshot()),
                             opener: FakeOpener(partition: goodPartition(version: "1.0.99")))
            .readVersion(volumeURL: url, expected: expected)
        XCTAssertEqual(reading.version?.description, "1.0.99")
        XCTAssertTrue(reading.needsSecureBootCANotice)
    }

    private func assertRefused(_ snapshot: VentoyDiskSnapshot?, file: StaticString = #filePath, line: UInt = #line) {
        let opener = FakeOpener(partition: goodPartition())
        let reading = reader(disks: FakeDisks(snapshot), opener: opener).readVersion(volumeURL: url, expected: expected)
        guard case .unknown = reading else { return XCTFail("expected unknown, got \(reading)", file: file, line: line) }
        XCTAssertTrue(opener.opened.isEmpty, "a refused partition must never be opened", file: file, line: line)
    }

    func testRefusesAWrongSizePartitionWithoutOpeningIt() {
        assertRefused(VentoySnapshots.snapshot(size: 8 * 1024 * 1024))
        assertRefused(VentoySnapshots.snapshot(size: 15 * 1024 * 1024))
        assertRefused(VentoySnapshots.snapshot(size: 65 * 1024 * 1024))
        assertRefused(VentoySnapshots.snapshot(size: 32 * 1024 * 1024 * 1024))
        assertRefused(VentoySnapshots.snapshot(size: 0))
    }

    func testRefusesAPartitionOnAnotherDiskWithoutOpeningIt() {
        assertRefused(VentoySnapshots.snapshot(partition: "disk5s2"))
        assertRefused(VentoySnapshots.snapshot(partitionWhole: "disk5"))
        assertRefused(VentoySnapshots.snapshot(partition: "disk4s3"))
        assertRefused(VentoySnapshots.snapshot(dataPartition: "disk5s1"))
    }

    func testRefusesNonEFITypesAndNonUSBDisksWithoutOpeningThem() {
        assertRefused(VentoySnapshots.snapshot(content: "Windows_NTFS"))
        assertRefused(VentoySnapshots.snapshot(content: "0x83"))
        assertRefused(VentoySnapshots.snapshot(content: nil))
        assertRefused(VentoySnapshots.snapshot(isUSB: false))
    }

    func testRefusesADifferentVolumeThanTheRegisteredOne() {
        assertRefused(VentoySnapshots.snapshot(volumeUUID: "FFFFFFFF-0000-0000-0000-000000000000"))
        assertRefused(VentoySnapshots.snapshot(volumeUUID: nil))
        assertRefused(nil)
    }

    func testAcceptsTheGPTEFIType() {
        let reading = reader(disks: FakeDisks(VentoySnapshots.snapshot(content: "C12A7328-F81F-11D2-BA4B-00A0C93EC93B")),
                             opener: FakeOpener(partition: goodPartition()))
            .readVersion(volumeURL: url, expected: expected)
        XCTAssertEqual(reading.version?.description, "1.1.18")
    }

    func testVolumeUUIDComparisonIgnoresCase() {
        let reading = reader(disks: FakeDisks(VentoySnapshots.snapshot(volumeUUID: VentoySnapshots.uuid.lowercased())),
                             opener: FakeOpener(partition: goodPartition()))
            .readVersion(volumeURL: url,
                         expected: VentoyExpectedIdentity(volumeUUID: VentoySnapshots.uuid.uppercased()))
        XCTAssertNotNil(reading.version)
    }

    func testAFailedOpenIsUnknownAndReadsNothing() {
        let opener = FakeOpener(partition: nil, error: VentoyOpenError.failed("Isotope was not given permission to read the partition."))
        let reading = reader(disks: FakeDisks(VentoySnapshots.snapshot()), opener: opener)
            .readVersion(volumeURL: url, expected: expected)
        XCTAssertEqual(reading, .unknown("Isotope was not given permission to read the partition."))
    }

    func testADriveSwappedDuringThePromptIsNeverRead() {
        let partition = goodPartition()
        // Same BSD names, different disk underneath.
        let disks = FakeDisks { $0 == 0 ? VentoySnapshots.snapshot() : VentoySnapshots.snapshot(mediaUUID: "MEDIA-B") }
        let reading = reader(disks: disks, opener: FakeOpener(partition: partition))
            .readVersion(volumeURL: url, expected: expected)
        guard case .unknown = reading else { return XCTFail("expected unknown, got \(reading)") }
        XCTAssertTrue(partition.reads.isEmpty)
        XCTAssertGreaterThanOrEqual(partition.closeCount, 1)
    }

    func testADriveThatVanishesDuringThePromptIsNeverRead() {
        let partition = goodPartition()
        let disks = FakeDisks { $0 == 0 ? VentoySnapshots.snapshot() : nil }
        let reading = reader(disks: disks, opener: FakeOpener(partition: partition))
            .readVersion(volumeURL: url, expected: expected)
        guard case .unknown = reading else { return XCTFail("expected unknown, got \(reading)") }
        XCTAssertTrue(partition.reads.isEmpty)
        XCTAssertGreaterThanOrEqual(partition.closeCount, 1)
    }

    func testADriveSwappedAfterTheReadKeepsNothing() {
        let partition = goodPartition()
        let disks = FakeDisks { $0 < 2 ? VentoySnapshots.snapshot() : VentoySnapshots.snapshot(mediaUUID: "MEDIA-B") }
        let reading = reader(disks: disks, opener: FakeOpener(partition: partition))
            .readVersion(volumeURL: url, expected: expected)
        guard case .unknown = reading else { return XCTFail("expected unknown, got \(reading)") }
    }

    func testUnreadableOrForeignContentsAreUnknownAndClosed() {
        for image in [Data(count: 4 * 1024 * 1024),
                      VTOYEFITestImage.make(grubConfig: "set timeout=5\n"),
                      VTOYEFITestImage.make(grubConfig: VTOYEFITestImage.grubConfig("1.1.18"), label: "BOOTCAMP")] {
            let partition = FakePartition(image)
            let reading = reader(disks: FakeDisks(VentoySnapshots.snapshot()), opener: FakeOpener(partition: partition))
                .readVersion(volumeURL: url, expected: expected)
            guard case .unknown = reading else { return XCTFail("expected unknown, got \(reading)") }
            XCTAssertGreaterThanOrEqual(partition.closeCount, 1)
        }
    }

    func testAFailingDeviceReadIsUnknownAndClosed() {
        let partition = FakePartition(VTOYEFITestImage.make(grubConfig: VTOYEFITestImage.grubConfig("1.1.18")),
                                      failReads: true)
        let reading = reader(disks: FakeDisks(VentoySnapshots.snapshot()), opener: FakeOpener(partition: partition))
            .readVersion(volumeURL: url, expected: expected)
        guard case .unknown = reading else { return XCTFail("expected unknown, got \(reading)") }
        XCTAssertGreaterThanOrEqual(partition.closeCount, 1)
    }

    // MARK: - The reservation (PRD F76)

    private func gate(_ events: LockedBox<[String]>, refusing reason: String? = nil) -> VentoyReadGate {
        VentoyReadGate(begin: { disk in
            events.mutate { $0.append("begin:\(disk.bsdName)") }
            return reason
        })
    }

    func testTheStoreIsAskedBeforeAnythingIsOpened() {
        let events = LockedBox<[String]>([])
        let partition = FakePartition(VTOYEFITestImage.make(grubConfig: VTOYEFITestImage.grubConfig("1.1.18")),
                                      events: events)
        let reading = reader(disks: FakeDisks(VentoySnapshots.snapshot()),
                             opener: FakeOpener(partition: partition, events: events))
            .readVersion(volumeURL: url, expected: expected, gate: gate(events))
        XCTAssertNotNil(reading.version)
        let log = events.value
        // The disk is reserved before the prompt (which is inside `open`), then read, then closed.
        XCTAssertEqual(Array(log.prefix(2)), ["begin:disk4", "open"])
        XCTAssertEqual(log.filter { $0.hasPrefix("begin") }.count, 1)
        XCTAssertLessThan(log.firstIndex(of: "read")!, log.firstIndex(of: "close")!)
        XCTAssertEqual(log.last, "close")
    }

    func testARefusedReservationOpensNothingAndReadsNothing() {
        let events = LockedBox<[String]>([])
        let partition = FakePartition(VTOYEFITestImage.make(grubConfig: VTOYEFITestImage.grubConfig("1.1.18")),
                                      events: events)
        let opener = FakeOpener(partition: partition, events: events)
        let reading = reader(disks: FakeDisks(VentoySnapshots.snapshot()), opener: opener)
            .readVersion(volumeURL: url, expected: expected, gate: gate(events, refusing: "The drive became busy."))
        XCTAssertEqual(reading, .unknown("The drive became busy."))
        XCTAssertEqual(events.value, ["begin:disk4"])
        XCTAssertTrue(opener.opened.isEmpty, "no administrator prompt for a read that was refused")
        XCTAssertTrue(partition.reads.isEmpty)
    }

    func testTheStoreIsNeverAskedAboutAPartitionThatIsRefused() {
        let events = LockedBox<[String]>([])
        let reading = reader(disks: FakeDisks(VentoySnapshots.snapshot(size: 8 * 1024 * 1024)),
                             opener: FakeOpener(partition: goodPartition(), events: events))
            .readVersion(volumeURL: url, expected: expected, gate: gate(events))
        guard case .unknown = reading else { return XCTFail("expected unknown") }
        XCTAssertTrue(events.value.isEmpty)
    }

    func testEveryFailureAfterTheAskStillClosesTheDescriptor() {
        // A cancelled prompt, a swap during the prompt, a garbage partition, a failing read.
        let cases: [(VentoyDiskInspecting, FakeOpener, FakePartition?)] = {
            let swapped = FakeDisks { $0 == 0 ? VentoySnapshots.snapshot() : VentoySnapshots.snapshot(mediaUUID: "MEDIA-B") }
            let garbage = FakePartition(Data(count: 4 * 1024 * 1024))
            let failing = FakePartition(VTOYEFITestImage.make(grubConfig: VTOYEFITestImage.grubConfig("1.1.18")),
                                        failReads: true)
            let good = FakeDisks(VentoySnapshots.snapshot())
            return [
                (good, FakeOpener(partition: nil, error: VentoyOpenError.failed("Isotope was not given permission to read the partition.")), nil),
                (swapped, FakeOpener(partition: goodPartition()), nil),
                (good, FakeOpener(partition: garbage), garbage),
                (good, FakeOpener(partition: failing), failing),
            ]
        }()
        for (disks, opener, partition) in cases {
            let events = LockedBox<[String]>([])
            let reading = reader(disks: disks, opener: opener).readVersion(volumeURL: url, expected: expected,
                                                                          gate: gate(events))
            guard case .unknown = reading else { return XCTFail("expected unknown, got \(reading)") }
            XCTAssertEqual(events.value, ["begin:disk4"])
            XCTAssertEqual(opener.opened.count, 1)
            let closed = (partition ?? opener.partition)?.closeCount ?? 1
            XCTAssertGreaterThanOrEqual(closed, 1, "the descriptor is closed on this path")
        }
    }

    func testTheTotalReadStaysUnderTheBudget() {
        // A grub.cfg with no version line: the whole file is read, and still under the cap.
        let big = String(repeating: "# filler line\n", count: 100)
        let partition = FakePartition(VTOYEFITestImage.make(grubConfig: big))
        _ = reader(disks: FakeDisks(VentoySnapshots.snapshot()), opener: FakeOpener(partition: partition))
            .readVersion(volumeURL: url, expected: expected)
        XCTAssertLessThanOrEqual(partition.totalBytesRead, VentoyVersionReader.maximumBytesRead)
    }
}

// MARK: - The live opener and the descriptor

final class VentoyOpenerTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("IsotopeVentoyOpenerTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testOnlyAPartitionNameBecomesADevicePath() {
        XCTAssertEqual(LiveVentoyPartitionOpener.devicePath(forPartition: "disk4s2"), "/dev/rdisk4s2")
        XCTAssertEqual(LiveVentoyPartitionOpener.devicePath(forPartition: "disk12s2"), "/dev/rdisk12s2")
        for bad in ["disk4", "rdisk4s2", "/dev/disk4s2", "disk4s", "disk4s2 ", "disk4s2; rm -rf /", "../disk4s2",
                    "disk4s2/../../etc", "", "disks2", "disk4s2\n"] {
            XCTAssertNil(LiveVentoyPartitionOpener.devicePath(forPartition: bad), bad.debugDescription)
        }
    }

    func testTheLiveOpenerAsksForTheRawPartitionAndNothingElse() throws {
        let file = directory.appendingPathComponent("image.bin")
        let image = VTOYEFITestImage.make(grubConfig: VTOYEFITestImage.grubConfig("1.1.18"))
        try image.write(to: file)
        let requested = LockedBox<[String]>([])
        let opener = LiveVentoyPartitionOpener(authopen: { path, _ in
            requested.mutate { $0.append(path) }
            return Darwin.open(file.path, O_RDONLY)
        })

        // End to end through the real pread-based handle.
        let reader = VentoyVersionReader(disks: FakeDisks(VentoySnapshots.snapshot()), opener: opener)
        let reading = reader.readVersion(volumeURL: URL(fileURLWithPath: "/Volumes/V"),
                                         expected: VentoyExpectedIdentity(volumeUUID: VentoySnapshots.uuid))
        XCTAssertEqual(reading.version?.description, "1.1.18")
        XCTAssertEqual(requested.value, ["/dev/rdisk4s2"])

        XCTAssertThrowsError(try opener.openReadOnly(partitionBSDName: "disk4"))
        XCTAssertEqual(requested.value, ["/dev/rdisk4s2"], "a bad name must not reach authopen")
    }

    func testTheHandleClosesItsDescriptorAndRefusesAfterwards() throws {
        let file = directory.appendingPathComponent("x.bin")
        try Data(repeating: 7, count: 8192).write(to: file)
        let descriptor = Darwin.open(file.path, O_RDONLY)
        let handle = RawPartitionHandle(descriptor: descriptor)
        XCTAssertEqual(handle.read(offset: 512, length: 512), Data(repeating: 7, count: 512))
        XCTAssertNil(handle.read(offset: 8192, length: 512), "end of device is a failure, not a short read")
        XCTAssertNil(handle.read(offset: 0, length: 0))
        XCTAssertFalse(handle.isClosed)
        handle.close()
        XCTAssertTrue(handle.isClosed)
        XCTAssertNil(handle.read(offset: 0, length: 512))
        handle.close()   // idempotent
        XCTAssertTrue(handle.isClosed)
    }

    func testAnAuthopenFailureBecomesAReadSpecificError() {
        let failures: [AuthopenError] = [.authorizationCancelled, .toolMissing, .invalidDevicePath("/dev/rdisk4s2"),
                                         .spawnFailed("boom"), .noDescriptorReceived, .notReadOnly, .timedOut]
        for failure in failures {
            let opener = LiveVentoyPartitionOpener(authopen: { _, _ in throw failure })
            XCTAssertThrowsError(try opener.openReadOnly(partitionBSDName: "disk4s2")) { error in
                guard case .failed(let message)? = error as? VentoyOpenError else { return XCTFail("\(error)") }
                XCTAssertFalse(message.isEmpty)
                // None of authopen's flash-time wording ("authorised the write", "write access") leaks through.
                XCTAssertFalse(message.lowercased().contains("write to the device"), message)
                XCTAssertFalse(message.lowercased().contains("write access"), message)
                XCTAssertFalse(message.lowercased().contains("authorised the write"), message)
            }
        }
        let opener = LiveVentoyPartitionOpener(authopen: { _, _ in throw AuthopenError.authorizationCancelled })
        XCTAssertThrowsError(try opener.openReadOnly(partitionBSDName: "disk4s2")) { error in
            XCTAssertEqual(error as? VentoyOpenError, .failed("Isotope was not given permission to read the partition."))
        }
    }

    // MARK: - Read-only is structural

    func testTheReadOnlyOpenRequestsExactlyORDONLY() {
        XCTAssertEqual(AuthopenClient.readOnlyFlags, O_RDONLY)
        XCTAssertEqual(AuthopenClient.readOnlyFlags & O_ACCMODE, O_RDONLY)
        XCTAssertEqual(AuthopenClient.readOnlyFlags & (O_WRONLY | O_RDWR | O_CREAT | O_TRUNC | O_APPEND), 0)
        XCTAssertEqual(AuthopenClient.arguments(devicePath: "/dev/rdisk4s2", flags: AuthopenClient.readOnlyFlags),
                       ["-stdoutpipe", "-o", "0", "/dev/rdisk4s2"])
    }

    func testTheReadOnlyPromptWaitGivesUpButSeesAnAnswerOrAnExit() {
        var pair: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        defer { close(pair[0]); close(pair[1]) }
        let started = Date()
        XCTAssertFalse(AuthopenClient.waitReadable(socket: pair[0], timeout: 0.15), "nothing sent: times out")
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.1)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        XCTAssertEqual(write(pair[1], "x", 1), 1)
        XCTAssertTrue(AuthopenClient.waitReadable(socket: pair[0], timeout: 1), "a descriptor (or byte) arrived")
        var byte: UInt8 = 0
        XCTAssertEqual(read(pair[0], &byte, 1), 1)
        close(pair[1])
        XCTAssertTrue(AuthopenClient.waitReadable(socket: pair[0], timeout: 1), "authopen exited without answering")
        pair[1] = -1
    }

    func testStoppingAChildNeverWaitsForeverOnOneThatIgnoresTerm() throws {
        let stubborn = Process()
        stubborn.executableURL = URL(fileURLWithPath: "/bin/sh")
        stubborn.arguments = ["-c", "trap '' TERM; while :; do :; done"]     // ignores SIGTERM
        try stubborn.run()
        Thread.sleep(forTimeInterval: 0.5)          // let the shell install its trap
        let started = Date()
        AuthopenClient.stop(stubborn, grace: 0.2)
        XCTAssertFalse(stubborn.isRunning)
        XCTAssertEqual(stubborn.terminationReason, .uncaughtSignal)
        XCTAssertEqual(stubborn.terminationStatus, SIGKILL)
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)

        let polite = Process()
        polite.executableURL = URL(fileURLWithPath: "/bin/sleep")
        polite.arguments = ["30"]
        try polite.run()
        let politeStart = Date()
        AuthopenClient.stop(polite, grace: 5)
        XCTAssertFalse(polite.isRunning)
        XCTAssertEqual(polite.terminationStatus, SIGTERM, "a child that honours SIGTERM is not killed")
        XCTAssertLessThan(Date().timeIntervalSince(politeStart), 2)
    }

    /// Starts now and is `seconds` further on at every later look.
    private func clock(jumping seconds: Double) -> () -> ContinuousClock.Instant {
        let start = ContinuousClock.now, looks = LockedBox(0)
        return {
            looks.mutate { $0 += 1 }
            return looks.value == 1 ? start : start.advanced(by: .seconds(seconds))
        }
    }

    func testTheWaitsGoByTheClockTheyAreGiven() throws {
        var pair: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        defer { close(pair[0]); close(pair[1]) }
        let started = ContinuousClock.now
        XCTAssertFalse(AuthopenClient.waitReadable(socket: pair[0], timeout: 180, now: clock(jumping: 181)))
        XCTAssertEqual(write(pair[1], "x", 1), 1)
        XCTAssertTrue(AuthopenClient.waitReadable(socket: pair[0], timeout: 180, now: clock(jumping: 179)))

        let stubborn = Process()
        stubborn.executableURL = URL(fileURLWithPath: "/bin/sh")
        stubborn.arguments = ["-c", "trap '' TERM; while :; do :; done"]
        try stubborn.run()
        Thread.sleep(forTimeInterval: 0.5)          // let the shell install its trap
        AuthopenClient.stop(stubborn, grace: 60, now: clock(jumping: 61))
        XCTAssertEqual(stubborn.terminationStatus, SIGKILL)
        XCTAssertLessThan(started.duration(to: .now), .seconds(10))
    }

    func testTheFlashPathStillWaitsAsLongAsTheUserDoes() {
        // `open` has no timeout unless asked: the flash call sites pass none.
        XCTAssertEqual(AuthopenClient.readOnlyPromptTimeout, 180)
        let source = try? String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Isotope/Services/FlashDeviceIO.swift"), encoding: .utf8)
        if let source {
            XCTAssertTrue(source.contains("AuthopenClient.open(devicePath: path, flags: O_WRONLY)"))
            XCTAssertFalse(source.contains("timeout"))
        }
    }

    func testAWritableDescriptorIsNotReadOnly() throws {
        let file = directory.appendingPathComponent("w.bin")
        try Data(count: 16).write(to: file)
        let readOnly = Darwin.open(file.path, O_RDONLY)
        let readWrite = Darwin.open(file.path, O_RDWR)
        let writeOnly = Darwin.open(file.path, O_WRONLY)
        defer { close(readOnly); close(readWrite); close(writeOnly) }
        XCTAssertTrue(AuthopenClient.isReadOnly(descriptor: readOnly))
        XCTAssertFalse(AuthopenClient.isReadOnly(descriptor: readWrite))
        XCTAssertFalse(AuthopenClient.isReadOnly(descriptor: writeOnly))
        XCTAssertFalse(AuthopenClient.isReadOnly(descriptor: -1))
    }

    /// A tripwire on the source: the Ventoy read path names no write mode and
    /// calls no open that takes flags. (The protocol has no flags parameter, so
    /// this is belt and braces, for a future edit that adds one.)
    func testTheReadPathSourceNamesNoWriteAccess() throws {
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Isotope/Services/VentoyVersionReader.swift")
        let text: String
        do { text = try String(contentsOf: source, encoding: .utf8) } catch { throw XCTSkip("source not readable: \(error)") }
        let code = text.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
        for forbidden in ["O_WRONLY", "O_RDWR", "O_CREAT", "O_TRUNC", "O_APPEND", "openForWriting",
                          "AuthopenClient.open(", "pwrite", "Darwin.write(", "ftruncate"] {
            XCTAssertFalse(code.contains(forbidden), "VentoyVersionReader.swift must not contain \(forbidden)")
        }
    }
}

final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func mutate(_ change: (inout Value) -> Void) { lock.withLock { change(&stored) } }
}
