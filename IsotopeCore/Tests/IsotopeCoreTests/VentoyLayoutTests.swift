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
}
