import IsotopeCore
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

    @MainActor
    func testPausingForgetsTheServerUntilBytesArriveAgain() {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("IsotopeServer-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AppStore(locations: StoreLocations(root: root), catalogResourceURL: nil)
        let id = UUID()
        var operation = UpdateOperationState(id: id, driveID: UUID(), driveName: "Stick",
                                             assignmentID: UUID(), entryID: "a", channelID: "b",
                                             title: "A", fileName: "a.iso", version: "1")
        operation.phase = .downloading
        store.operations = [operation]
        let arriving = TransferProgress(completedBytes: 1, serverHost: "old.test")
        store.updateOperationProgress(id: id, stage: .downloading, progress: arriving)
        XCTAssertEqual(store.operations.first?.downloadServer, "old.test")

        store.markOperationPaused(id: id, paused: true)
        store.updateOperationProgress(id: id, stage: .downloading, progress: arriving)
        store.markOperationPaused(id: id, paused: false)

        XCTAssertNil(store.operations.first?.downloadServer)
    }
}
