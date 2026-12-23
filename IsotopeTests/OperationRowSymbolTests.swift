import XCTest
@testable import Isotope

final class OperationRowSymbolTests: XCTestCase {
    func testOnlyAFinishedOperationShowsATick() {
        var operation = UpdateOperationState(id: UUID(), driveID: UUID(), driveName: "Stick",
                                             assignmentID: UUID(), entryID: "a", channelID: "b",
                                             title: "A", fileName: "a.iso", version: "1")
        XCTAssertEqual(operation.rowSymbol, "arrow.down.circle")
        operation.phase = .completed
        XCTAssertEqual(operation.rowSymbol, "checkmark.circle")
        operation.phase = .failed("The request timed out.")
        XCTAssertEqual(operation.rowSymbol, "xmark.octagon")
        operation.phase = .cancelled
        XCTAssertEqual(operation.rowSymbol, "minus.circle")
    }
}
