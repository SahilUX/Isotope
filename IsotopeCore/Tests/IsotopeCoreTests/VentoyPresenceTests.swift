import XCTest
@testable import IsotopeCore

final class VentoyPresenceTests: XCTestCase {
    private let size: Int64 = 32 << 30

    private var ventoyShape: [PartitionInfo] {
        [PartitionInfo(index: 1, sizeBytes: size - (33 << 20), contentType: "Windows_NTFS", startBytes: 1 << 20),
         PartitionInfo(index: 2, sizeBytes: 32 << 20, contentType: "0xEF", startBytes: size - (32 << 20))]
    }

    private var plainStick: [PartitionInfo] {
        [PartitionInfo(index: 1, sizeBytes: size - (1 << 20), contentType: "Windows_FAT_32", startBytes: 1 << 20)]
    }

    private func presence(labels: [String] = ["DATA"], partitions: [PartitionInfo],
                          complete: Bool = true) -> VentoyPresence {
        VentoyLayout.presence(in: VentoyEvidence(volumeLabels: labels, partitions: partitions,
                                                 deviceSizeBytes: size, partitionsComplete: complete))
    }

    func testFoundByLayoutOrByName() {
        XCTAssertEqual(presence(partitions: ventoyShape), .found)
        XCTAssertEqual(presence(labels: ["Ventoy"], partitions: plainStick), .found)
        XCTAssertEqual(presence(labels: ["Ventoy"], partitions: [], complete: false), .found)
    }

    func testNotFoundOnlyWithTheWholePicture() {
        XCTAssertEqual(presence(partitions: plainStick), .notFound)
        XCTAssertEqual(presence(partitions: []), .notFound)        // no partition table at all
    }

    func testUnknownWhenTheDeviceOrItsPartitionsCannotBeSeen() {
        XCTAssertEqual(VentoyLayout.presence(in: nil), .unknown)
        XCTAssertEqual(presence(partitions: plainStick, complete: false), .unknown)
        var noOffset = plainStick
        noOffset[0].startBytes = nil
        XCTAssertEqual(presence(partitions: noOffset), .unknown)
    }

    func testDevicesThatDisagreeCannotBeJudged() {
        func stick(_ partitions: [PartitionInfo]) -> VentoyEvidence {
            VentoyEvidence(volumeLabels: ["DATA"], partitions: partitions,
                           deviceSizeBytes: size, partitionsComplete: true)
        }
        XCTAssertEqual(VentoyLayout.presence(across: [stick(ventoyShape), stick(plainStick)]), .unknown)
        XCTAssertEqual(VentoyLayout.presence(across: [stick(plainStick), stick(plainStick)]), .notFound)
        XCTAssertEqual(VentoyLayout.presence(across: []), .unknown)
    }
}
