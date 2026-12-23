import XCTest
@testable import IsotopeCore

final class DataStickLayoutTests: XCTestCase {
    private let mib: Int64 = 1 << 20
    private let device: Int64 = 32 << 30

    private func found(_ partitions: [PartitionInfo]) -> Int? {
        DataStickLayout.dataPartition(in: partitions, deviceSizeBytes: device)?.index
    }

    func testAFormattedStickIsRecognised() {
        for type in ["Windows_FAT_32", "Windows_NTFS", "0x07", "ebd0a0a2-b9e5-4433-87c0-68b6b72699c7"] {
            XCTAssertEqual(found([PartitionInfo(index: 1, sizeBytes: device - mib, contentType: type,
                                                startBytes: mib)]), 1, type)
        }
    }

    func testAGPTStickFormattedByMacOSIsRecognised() {
        XCTAssertEqual(found([
            PartitionInfo(index: 1, sizeBytes: 200 * mib, contentType: "EFI", startBytes: 40 * 512),
            PartitionInfo(index: 2, sizeBytes: device - 330 * mib, contentType: "Apple_APFS", startBytes: 201 * mib)
        ]), 2)
    }

    func testAWrittenImageIsNotADataStick() {
        XCTAssertNil(found([
            PartitionInfo(index: 1, sizeBytes: 3_000 * mib, contentType: "0x00", startBytes: 0),
            PartitionInfo(index: 2, sizeBytes: 5 * mib, contentType: "0xEF", startBytes: 3_000 * mib)
        ]), "a hybrid ISO")
        XCTAssertNil(found([PartitionInfo(index: 1, sizeBytes: 8_000 * mib, contentType: "Windows_FAT_32",
                                          startBytes: mib)]), "a disk image with its own FAT volume")
        XCTAssertNil(found([
            PartitionInfo(index: 1, sizeBytes: 512 * mib, contentType: "Windows_FAT_32", startBytes: 8 * mib),
            PartitionInfo(index: 2, sizeBytes: device - 520 * mib, contentType: "Linux", startBytes: 520 * mib)
        ]), "an image whose Linux partition grew on first boot")
    }

    /// Ubuntu types its ISO partition as Microsoft Basic Data, so on a stick
    /// little larger than the image only the free space after it tells them apart.
    func testABasicDataISOThatNearlyFillsItsStickIsNotADataStick() {
        for (image, stick) in [(Int64(6_480_000_000), Int64(8_000_000_000)), (7_750_000_000, 8_000_000_000),
                               (780_000_000, 1_000_000_000)] {
            let iso = PartitionInfo(index: 1, sizeBytes: image - 64 * 512,
                                    contentType: "EBD0A0A2-B9E5-4433-87C0-68B6B72699C7", startBytes: 64 * 512)
            XCTAssertNil(DataStickLayout.dataPartition(in: [iso], deviceSizeBytes: stick), "\(image)")
        }
    }

    func testAPartitionThatCannotBePlacedProvesNothing() {
        XCTAssertNil(found([PartitionInfo(index: 1, sizeBytes: device - mib, contentType: "Windows_FAT_32")]))
        XCTAssertNil(found([PartitionInfo(index: 1, sizeBytes: device - mib, startBytes: mib)]))
        XCTAssertNil(found([]))
    }
}
