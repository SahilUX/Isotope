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

    func testAPartitionThatCannotBePlacedProvesNothing() {
        XCTAssertNil(found([PartitionInfo(index: 1, sizeBytes: device - mib, contentType: "Windows_FAT_32")]))
        XCTAssertNil(found([PartitionInfo(index: 1, sizeBytes: device - mib, startBytes: mib)]))
        XCTAssertNil(found([]))
    }
}
