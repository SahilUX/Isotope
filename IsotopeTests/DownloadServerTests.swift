import XCTest
@testable import Isotope

/// PRD F82: the server is named only while bytes are arriving from it.
final class DownloadServerTests: XCTestCase {
    func testTheServerShowsOnlyWhileDownloading() {
        var operation = UpdateOperationState(id: UUID(), driveID: UUID(), driveName: "Stick",
                                             assignmentID: UUID(), entryID: "a", channelID: "b",
                                             title: "A", fileName: "a.iso", version: "1")
        operation.serverHost = "mirror.test"
        operation.phase = .downloading
        XCTAssertEqual(operation.downloadServer, "mirror.test")

        operation.isPaused = true
        XCTAssertNil(operation.downloadServer)
        operation.isPaused = false
        operation.isCancelling = true
        XCTAssertNil(operation.downloadServer)
        operation.isCancelling = false
        operation.phase = .verifying
        XCTAssertNil(operation.downloadServer)
    }
}
