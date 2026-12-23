import XCTest
@testable import IsotopeCore

final class MirrorSwitchTests: XCTestCase {
    private let policy = MirrorSwitchPolicy.standard
    private let current = URL(string: "https://slow.test/a.iso")!
    private let other = URL(string: "https://quick.test/a.iso")!
    private let total: Int64 = 4_000_000_000

    private func result(_ url: URL, speed: Double, size: Int64? = nil) -> MirrorProbeResult {
        MirrorProbeResult(url: url, statusCode: 206, contentRangeTotal: size ?? total,
                          bytesReceived: 1 << 20, elapsed: Double(1 << 20) / speed)
    }

    private func probeAgain(recent: Double?, probed: Double? = 10_000_000, remaining: Int64 = 3_000_000_000,
                            since: TimeInterval? = nil, switches: Int = 0) -> Bool {
        policy.shouldProbeAgain(recentSpeed: recent, probedSpeed: probed, remainingBytes: remaining,
                                sinceLastProbe: since, switches: switches)
    }

    func testRecentSpeedNeedsAFullWindowAndForgetsOlderSamples() {
        var speed = RecentSpeed(window: 60)
        speed.record(bytes: 0, at: 0)
        speed.record(bytes: 600, at: 30)
        XCTAssertNil(speed.bytesPerSecond)
        speed.record(bytes: 1200, at: 60)
        XCTAssertEqual(speed.bytesPerSecond, 20)
        // The fast first minute drops out of the average.
        speed.record(bytes: 1260, at: 120)
        XCTAssertEqual(speed.bytesPerSecond, 1)
    }

    func testProbesAgainOnlyWhenSlowWithTimeLeft() {
        XCTAssertTrue(probeAgain(recent: 2_000_000))
        XCTAssertTrue(probeAgain(recent: 0))
        XCTAssertFalse(probeAgain(recent: 2_500_000), "a quarter is not under a quarter")
        XCTAssertFalse(probeAgain(recent: 2_000_000, remaining: 240_000_000), "two minutes left is not more than two")
        XCTAssertFalse(probeAgain(recent: nil))
        XCTAssertFalse(probeAgain(recent: 1, probed: nil))
    }

    func testProbeAndSwitchLimits() {
        XCTAssertFalse(probeAgain(recent: 1, since: 299))
        XCTAssertTrue(probeAgain(recent: 1, since: 300))
        XCTAssertFalse(probeAgain(recent: 1, switches: 2))
    }

    func testSwitchesOnlyWhenStartingOverTakesUnderHalfTheTimeLeft() {
        // 2,000 s left at 1 MB/s; the whole file must take under 1,000 s: over 4 MB/s.
        let remaining: Int64 = 2_000_000_000
        func target(_ speed: Double) -> URL? {
            policy.target(in: [result(other, speed: speed)], current: current, totalBytes: total,
                          remainingBytes: remaining, recentSpeed: 1_000_000)?.url
        }
        XCTAssertNil(target(3_900_000))
        XCTAssertEqual(target(4_100_000), other)
    }

    func testTheCurrentServerAndADifferentFileAreNeverChosen() {
        let results = [result(current, speed: 50_000_000), result(other, speed: 50_000_000, size: total - 1)]
        XCTAssertNil(policy.target(in: results, current: current, totalBytes: total,
                                   remainingBytes: total, recentSpeed: 100))
    }
}
