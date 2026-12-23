import Foundation

/// PRD F85: when a download that lost its connection tries again by itself.
/// One value per download run.
public struct DownloadRetry: Sendable {
    /// Seconds before each retry.
    public static let waits: [TimeInterval] = [5, 15, 45, 120]
    /// Bytes past the last failure that make the next one a new problem.
    public static let progressThatResets: Int64 = 16 << 20

    private var used = 0
    private var bytesAtLastFailure: Int64 = 0

    public init() {}

    /// Whether an `NSURLErrorDomain` code means the line or the server went
    /// away, which a later attempt can get past.
    public static func isLostConnection(urlErrorCode code: Int) -> Bool {
        switch URLError.Code(rawValue: code) {
        case .timedOut, .networkConnectionLost, .notConnectedToInternet,
             .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed:
            return true
        default:
            return false
        }
    }

    /// Counts a failure with `bytes` of the file on disk. Nil once every retry
    /// is used up without real progress.
    public mutating func nextWait(afterFailureAt bytes: Int64) -> TimeInterval? {
        if bytes - bytesAtLastFailure >= Self.progressThatResets { used = 0 }
        bytesAtLastFailure = bytes
        guard used < Self.waits.count else { return nil }
        defer { used += 1 }
        return Self.waits[used]
    }
}
