import XCTest
@testable import IsotopeCore

/// PRD F74: what counts as "this device is a Ventoy drive".
final class VentoyLayoutTests: XCTestCase {
    func testBothVentoyPartitionsAreRecognised() {
        XCTAssertTrue(VentoyLayout.looksLikeVentoy(volumeLabels: ["Ventoy", "VTOYEFI"]))
    }

    func testEitherPartitionAloneIsEnough() {
        // macOS does not always mount the small EFI partition, and the data
        // volume is the one that carries the ISOs.
        XCTAssertTrue(VentoyLayout.looksLikeVentoy(volumeLabels: ["Ventoy"]))
        XCTAssertTrue(VentoyLayout.looksLikeVentoy(volumeLabels: ["VTOYEFI"]))
    }

    func testCaseAndSurroundingWhitespaceDoNotMatter() {
        XCTAssertTrue(VentoyLayout.looksLikeVentoy(volumeLabels: ["VENTOY"]))
        XCTAssertTrue(VentoyLayout.looksLikeVentoy(volumeLabels: ["vtoyefi "]))
        XCTAssertTrue(VentoyLayout.looksLikeVentoy(volumeLabels: ["UNTITLED", " Ventoy\n"]))
    }

    func testOtherLabelsAreNot() {
        XCTAssertFalse(VentoyLayout.looksLikeVentoy(volumeLabels: []))
        XCTAssertFalse(VentoyLayout.looksLikeVentoy(volumeLabels: [""]))
        XCTAssertFalse(VentoyLayout.looksLikeVentoy(volumeLabels: ["UNTITLED", "3.3.3-37-amd64"]))
        // A label that merely mentions the word is not the layout.
        XCTAssertFalse(VentoyLayout.looksLikeVentoy(volumeLabels: ["Ventoy backup", "MyVentoy"]))
    }

    // MARK: - Structure (names alone do not show up on a real stick)

    private let mib: Int64 = 1024 * 1024
    private let espGUID = "C12A7328-F81F-11D2-BA4B-00A0C93EC93B"
    /// A 16 GiB stick.
    private let device: Int64 = 16 * 1024 * 1024 * 1024

    /// Ventoy's shape on `device`: data from 1 MiB, then a 32 MiB EFI partition
    /// ending where the device ends.
    private func ventoy(efiType: String = "0xEF", efiSize: Int64 = 32 * 1024 * 1024,
                        gap: Int64 = 0, endShort: Int64 = 0) -> [PartitionInfo] {
        let efiStart = device - efiSize - endShort
        let dataEnd = efiStart - gap
        return [PartitionInfo(index: 1, sizeBytes: dataEnd - mib, contentType: "Windows_FAT_32", startBytes: mib),
                PartitionInfo(index: 2, sizeBytes: efiSize, contentType: efiType, startBytes: efiStart)]
    }

    /// Measured: an MBR image with a 64 MiB FAT32 "Ventoy" slice 1 and a 32 MiB
    /// 0xEF slice 2 reports no volume name for slice 2.
    func testAnMBRVentoyLayoutIsRecognisedWithoutAnyName() {
        XCTAssertTrue(VentoyLayout.looksLikeVentoy(partitions: ventoy(), deviceSizeBytes: device))
        XCTAssertTrue(VentoyLayout.looksLikeVentoy(volumeLabels: [], partitions: ventoy(),
                                                   deviceSizeBytes: device))
    }

    func testAGPTVentoyLayoutIsRecognisedWithoutAnyName() {
        XCTAssertTrue(VentoyLayout.looksLikeVentoy(partitions: ventoy(efiType: espGUID.lowercased()),
                                                   deviceSizeBytes: device))
    }

    func testTheSizeWindowAroundThirtyTwoMiBIsNarrow() {
        for size in [32, 31, 33] as [Int64] {
            XCTAssertTrue(VentoyLayout.looksLikeVentoy(partitions: ventoy(efiSize: size * mib),
                                                       deviceSizeBytes: device), "\(size) MiB")
        }
        for size in [30, 16, 64, 109] as [Int64] {
            XCTAssertFalse(VentoyLayout.looksLikeVentoy(partitions: ventoy(efiSize: size * mib),
                                                        deviceSizeBytes: device), "\(size) MiB")
        }
    }

    func testTheEFIPartitionMustSitAtTheEndOfTheDevice() {
        // Within the GPT backup table and alignment: still Ventoy.
        XCTAssertTrue(VentoyLayout.looksLikeVentoy(partitions: ventoy(endShort: 1 * mib), deviceSizeBytes: device))
        XCTAssertTrue(VentoyLayout.looksLikeVentoy(partitions: ventoy(endShort: 4 * mib), deviceSizeBytes: device))
        // A layout that ends well short of the device is a dd-flashed image on a
        // bigger stick, not a Ventoy install ("reserve space" installs are left to the names).
        XCTAssertFalse(VentoyLayout.looksLikeVentoy(partitions: ventoy(endShort: 5 * mib), deviceSizeBytes: device))
        XCTAssertFalse(VentoyLayout.looksLikeVentoy(partitions: ventoy(endShort: 2048 * mib), deviceSizeBytes: device))
        // And not past the end of it.
        XCTAssertFalse(VentoyLayout.looksLikeVentoy(partitions: ventoy(endShort: -1 * mib), deviceSizeBytes: device))
    }

    func testTheEFIPartitionMustFollowPartitionOneWithoutOverlapOrAGap() {
        XCTAssertTrue(VentoyLayout.looksLikeVentoy(partitions: ventoy(gap: 1 * mib), deviceSizeBytes: device))
        XCTAssertFalse(VentoyLayout.looksLikeVentoy(partitions: ventoy(gap: 2 * mib), deviceSizeBytes: device))
        // Overlap: partition 1 runs on past the start of partition 2.
        var overlap = ventoy()
        overlap[0].sizeBytes += 8 * mib
        XCTAssertFalse(VentoyLayout.looksLikeVentoy(partitions: overlap, deviceSizeBytes: device))
    }

    func testWithoutOffsetsOrADeviceSizeTheStructureDoesNotMatch() {
        var noOffsets = ventoy()
        noOffsets[1].startBytes = nil
        XCTAssertFalse(VentoyLayout.looksLikeVentoy(partitions: noOffsets, deviceSizeBytes: device))
        noOffsets = ventoy()
        noOffsets[0].startBytes = nil
        XCTAssertFalse(VentoyLayout.looksLikeVentoy(partitions: noOffsets, deviceSizeBytes: device))
        XCTAssertFalse(VentoyLayout.looksLikeVentoy(partitions: ventoy(), deviceSizeBytes: 0))
    }

    func testTheStructureNeedsSlotTypeAndOrder() {
        let good = ventoy()
        XCTAssertFalse(VentoyLayout.looksLikeVentoy(partitions: [], deviceSizeBytes: device))
        XCTAssertFalse(VentoyLayout.looksLikeVentoy(partitions: [good[0]], deviceSizeBytes: device))
        // Slot 2 not EFI-typed.
        XCTAssertFalse(VentoyLayout.looksLikeVentoy(partitions: ventoy(efiType: "Windows_FAT_32"),
                                                    deviceSizeBytes: device))
        // Slot 1 EFI-typed.
        var firstEFI = ventoy()
        firstEFI[0].contentType = "0xEF"
        XCTAssertFalse(VentoyLayout.looksLikeVentoy(partitions: firstEFI, deviceSizeBytes: device))
        // The EFI partition in slot 3 is not the Ventoy shape.
        var third = ventoy()
        third[1].index = 3
        XCTAssertFalse(VentoyLayout.looksLikeVentoy(partitions: third, deviceSizeBytes: device))
        // Slot 1 must be the bigger one.
        var small = ventoy()
        small[0].sizeBytes = 16 * mib
        XCTAssertFalse(VentoyLayout.looksLikeVentoy(partitions: small, deviceSizeBytes: device))
    }
}
