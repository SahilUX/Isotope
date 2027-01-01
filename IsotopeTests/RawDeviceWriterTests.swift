import Darwin
import IsotopeCore
import XCTest
@testable import Isotope

/// The live write handle, on an ordinary file in place of a device.
final class RawDeviceWriterTests: XCTestCase {
    private var file: URL!

    override func setUpWithError() throws {
        file = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("IsotopeRawWriterTests-\(UUID().uuidString)")
        // One FAT32 partition, 64 sectors from sector 8.
        var disk = Data(count: 64 << 10)
        disk.replaceSubrange(450..<462, with: [0x0C, 0, 0, 0, 8, 0, 0, 0, 64, 0, 0, 0] as [UInt8])
        disk[510] = 0x55
        disk[511] = 0xAA
        try disk.write(to: file)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: file)
    }

    private func writer(flags: Int32) -> RawDeviceWriter {
        RawDeviceWriter(descriptor: Darwin.open(file.path, flags), blockSize: 4096, sectorSize: 512)
    }

    func testReadingThePartitionsDoesNotMoveTheFirstWrite() throws {
        let handle = writer(flags: O_RDWR)
        XCTAssertEqual(try handle.partitions(deviceSizeBytes: 64 << 10),
                       [PartitionInfo(index: 1, sizeBytes: 64 * 512, contentType: "Windows_FAT_32", startBytes: 8 * 512)])
        let image = Data(repeating: 7, count: 8192)
        try handle.write(image)
        try handle.finish()
        XCTAssertEqual(try Data(contentsOf: file).prefix(8192), image)
    }

    /// Nothing that stops the read may pass for "no partitions".
    func testPartitionsThatCannotBeReadAreAnError() throws {
        let writeOnly = writer(flags: O_WRONLY)
        XCTAssertThrowsError(try writeOnly.partitions(deviceSizeBytes: 64 << 10))
        writeOnly.abort()
        XCTAssertThrowsError(try writeOnly.partitions(deviceSizeBytes: 64 << 10), "closed")

        // A plain file has no sector size to ask for, as a device that is gone has none.
        let unsized = RawDeviceWriter(descriptor: Darwin.open(file.path, O_RDWR), blockSize: 4096)
        XCTAssertThrowsError(try unsized.partitions(deviceSizeBytes: 64 << 10))
        unsized.abort()
    }
}
