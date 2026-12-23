import Foundation
import XCTest
@testable import IsotopeCore

/// PRD F85.
final class DownloadRetryTests: XCTestCase {
    private let enough = DownloadRetry.progressThatResets

    func testTheWaitsGrowAndThenRunOut() {
        var retry = DownloadRetry()
        let waits = (0..<5).map { _ in retry.nextWait(afterFailureAt: 0) }
        XCTAssertEqual(waits, [5, 15, 45, 120, nil])
    }

    func testRealProgressStartsTheCountAgain() {
        var retry = DownloadRetry()
        for _ in 0..<4 { _ = retry.nextWait(afterFailureAt: 100) }
        XCTAssertEqual(retry.nextWait(afterFailureAt: 100 + enough), 5)
        XCTAssertEqual(retry.nextWait(afterFailureAt: 100 + enough), 15)
    }

    func testATrickleDoesNotStartTheCountAgain() {
        var retry = DownloadRetry()
        var bytes: Int64 = 0
        var waits: [TimeInterval?] = []
        for _ in 0..<5 {
            waits.append(retry.nextWait(afterFailureAt: bytes))
            bytes += enough - 1
        }
        XCTAssertEqual(waits, [5, 15, 45, 120, nil])
    }

    /// A server that restarts the file leaves fewer bytes than before; progress
    /// is measured from there.
    func testProgressIsMeasuredFromTheLastFailureAlsoWhenTheFileStartedOver() {
        var retry = DownloadRetry()
        _ = retry.nextWait(afterFailureAt: 10 * enough)
        XCTAssertEqual(retry.nextWait(afterFailureAt: 10), 15)
        XCTAssertEqual(retry.nextWait(afterFailureAt: 10 + enough), 5)
    }

    func testOnlyLostConnectionsAreRetried() {
        let lost: [URLError.Code] = [.timedOut, .networkConnectionLost, .notConnectedToInternet,
                                     .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed]
        for code in lost {
            XCTAssertTrue(DownloadRetry.isLostConnection(urlErrorCode: code.rawValue), "\(code)")
        }
        let other: [URLError.Code] = [.cancelled, .badServerResponse, .cannotWriteToFile,
                                      .serverCertificateUntrusted, .unknown]
        for code in other {
            XCTAssertFalse(DownloadRetry.isLostConnection(urlErrorCode: code.rawValue), "\(code)")
        }
    }
}
