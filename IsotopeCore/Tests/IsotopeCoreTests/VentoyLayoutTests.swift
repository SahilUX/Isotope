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

    /// Measured: an MBR image with a 64 MiB FAT32 "Ventoy" slice 1 and a 32 MiB
    /// 0xEF slice 2 reports no volume name for slice 2.
    func testAnMBRVentoyLayoutIsRecognisedWithoutAnyName() {
        let layout = [PartitionInfo(index: 1, sizeBytes: 64 * mib, contentType: "Windows_FAT_32"),
                      PartitionInfo(index: 2, sizeBytes: 32 * mib, contentType: "0xEF")]
        XCTAssertTrue(VentoyLayout.looksLikeVentoy(partitions: layout))
        XCTAssertTrue(VentoyLayout.looksLikeVentoy(volumeLabels: [], partitions: layout))
    }

    func testAGPTVentoyLayoutIsRecognisedWithoutAnyName() {
        let layout = [PartitionInfo(index: 1, sizeBytes: 29_000 * mib, contentType: "EBD0A0A2-B9E5-4433-87C0-68B6B72699C7"),
                      PartitionInfo(index: 2, sizeBytes: 32 * mib, contentType: espGUID.lowercased())]
        XCTAssertTrue(VentoyLayout.looksLikeVentoy(partitions: layout))
    }

    func testTheWindowAroundThirtyTwoMiBIsNarrow() {
        func layout(_ size: Int64) -> [PartitionInfo] {
            [PartitionInfo(index: 1, sizeBytes: 4096 * mib, contentType: "Windows_FAT_32"),
             PartitionInfo(index: 2, sizeBytes: size, contentType: "0xEF")]
        }
        XCTAssertTrue(VentoyLayout.looksLikeVentoy(partitions: layout(32 * mib)))
        XCTAssertTrue(VentoyLayout.looksLikeVentoy(partitions: layout(31 * mib)))
        XCTAssertTrue(VentoyLayout.looksLikeVentoy(partitions: layout(33 * mib)))
        XCTAssertFalse(VentoyLayout.looksLikeVentoy(partitions: layout(30 * mib)))
        XCTAssertFalse(VentoyLayout.looksLikeVentoy(partitions: layout(64 * mib)))
        XCTAssertFalse(VentoyLayout.looksLikeVentoy(partitions: layout(16 * mib)))
    }

    /// Illustrative hybrid-ISO shapes — an ISO in slice 1 and a small EFI
    /// partition appended as slice 2. The sizes are round numbers of the right
    /// order, **not measurements** of any release. They pin down that the
    /// structural check is about slot, type, relative size and a 32 MiB size
    /// together, so none of these matches.
    func testHybridISOShapesAreNotVentoy() {
        let shapes: [(String, [PartitionInfo])] = [
            ("Debian-like, MBR, ~3 MB EFI",
             [PartitionInfo(index: 1, sizeBytes: 650 * mib, contentType: "0x00"),
              PartitionInfo(index: 2, sizeBytes: 3 * mib, contentType: "0xEF")]),
            ("Ubuntu-like, GPT, ~5 MB EFI",
             [PartitionInfo(index: 1, sizeBytes: 5800 * mib, contentType: "EBD0A0A2-B9E5-4433-87C0-68B6B72699C7"),
              PartitionInfo(index: 2, sizeBytes: 5 * mib, contentType: espGUID)]),
            ("Fedora-like, MBR, ~10 MB EFI",
             [PartitionInfo(index: 1, sizeBytes: 2000 * mib, contentType: "0x00"),
              PartitionInfo(index: 2, sizeBytes: 10 * mib, contentType: "0xEF")]),
            ("Clonezilla-like, ~16 MB EFI",
             [PartitionInfo(index: 1, sizeBytes: 450 * mib, contentType: "0x00"),
              PartitionInfo(index: 2, sizeBytes: 16 * mib, contentType: "0xEF")]),
        ]
        for (name, layout) in shapes {
            XCTAssertFalse(VentoyLayout.looksLikeVentoy(partitions: layout), name)
        }
    }

    func testTheStructureNeedsSlotTypeAndOrder() {
        let data = PartitionInfo(index: 1, sizeBytes: 4096 * mib, contentType: "Windows_FAT_32")
        let esp = PartitionInfo(index: 2, sizeBytes: 32 * mib, contentType: "0xEF")
        XCTAssertFalse(VentoyLayout.looksLikeVentoy(partitions: []))
        XCTAssertFalse(VentoyLayout.looksLikeVentoy(partitions: [data]))
        // The EFI partition in slot 1, or in slot 3, is not the Ventoy shape.
        XCTAssertFalse(VentoyLayout.looksLikeVentoy(partitions: [
            PartitionInfo(index: 1, sizeBytes: 32 * mib, contentType: "0xEF"), data]))
        XCTAssertFalse(VentoyLayout.looksLikeVentoy(partitions: [
            data, PartitionInfo(index: 2, sizeBytes: 32 * mib, contentType: "Windows_FAT_32"),
            PartitionInfo(index: 3, sizeBytes: 32 * mib, contentType: "0xEF")]))
        // Slot 1 must be the bigger, non-EFI one.
        XCTAssertFalse(VentoyLayout.looksLikeVentoy(partitions: [
            PartitionInfo(index: 1, sizeBytes: 16 * mib, contentType: "Windows_FAT_32"), esp]))
        XCTAssertFalse(VentoyLayout.looksLikeVentoy(partitions: [
            PartitionInfo(index: 1, sizeBytes: 4096 * mib, contentType: "0xEF"), esp]))
        XCTAssertTrue(VentoyLayout.looksLikeVentoy(partitions: [data, esp]))
    }
}
