import Foundation

// PRD F82: leaving a server that has turned slow in the middle of a download.

/// Average speed over the last `window` seconds of one transfer. Nil until that
/// much of it has been seen, so a slow start is never judged.
public struct RecentSpeed: Sendable {
    public let window: TimeInterval
    private var samples: [(time: TimeInterval, bytes: Int64)] = []

    public init(window: TimeInterval) { self.window = window }

    /// `bytes` is cumulative; `time` is any monotonic clock, in seconds.
    public mutating func record(bytes: Int64, at time: TimeInterval) {
        samples.append((time, bytes))
        // Keep one sample at or before the start of the window as its baseline.
        while samples.count > 1, samples[1].time <= time - window { samples.removeFirst() }
    }

    public var bytesPerSecond: Double? {
        guard let first = samples.first, let last = samples.last,
              last.time - first.time >= window, last.time > first.time else { return nil }
        return Double(max(0, last.bytes - first.bytes)) / (last.time - first.time)
    }
}

public struct MirrorSwitchPolicy: Sendable, Equatable {
    public var window: TimeInterval
    /// Slow means under this share of what the server showed when probed.
    public var slowFraction: Double
    /// Below this much time left, switching is not worth looking into.
    public var minimumRemaining: TimeInterval
    public var reprobeInterval: TimeInterval
    public var maximumSwitches: Int
    /// The whole file from the other server must take less than this share of
    /// the time left on the current one.
    public var gainFactor: Double

    public init(window: TimeInterval = 60, slowFraction: Double = 0.25,
                minimumRemaining: TimeInterval = 120, reprobeInterval: TimeInterval = 300,
                maximumSwitches: Int = 2, gainFactor: Double = 0.5) {
        self.window = window
        self.slowFraction = slowFraction
        self.minimumRemaining = minimumRemaining
        self.reprobeInterval = reprobeInterval
        self.maximumSwitches = maximumSwitches
        self.gainFactor = gainFactor
    }

    public static let standard = MirrorSwitchPolicy()

    /// Whether to time the other servers again. `probedSpeed` is what the
    /// current one showed; without it (a resume after a relaunch) nothing is judged.
    public func shouldProbeAgain(recentSpeed: Double?, probedSpeed: Double?, remainingBytes: Int64,
                                 sinceLastProbe: TimeInterval?, switches: Int) -> Bool {
        guard switches < maximumSwitches,
              let recentSpeed, let probedSpeed, probedSpeed > 0, remainingBytes > 0,
              recentSpeed < probedSpeed * slowFraction,
              Double(remainingBytes) > recentSpeed * minimumRemaining
        else { return false }
        if let sinceLastProbe, sinceLastProbe < reprobeInterval { return false }
        return true
    }

    /// The server to start again on, or nil to stay. `results` must already be
    /// limited to the candidates that may be used; only one serving part of a
    /// file of exactly `totalBytes` counts.
    public func target(in results: [MirrorProbeResult], current: URL, totalBytes: Int64,
                       remainingBytes: Int64, recentSpeed: Double) -> (url: URL, speed: Double)? {
        guard totalBytes > 0, remainingBytes > 0 else { return nil }
        let best = results
            .filter { $0.url != current && MirrorRanking.isEligible($0, referenceSize: totalBytes,
                                                                    requestedBytes: MirrorProbeLimits.standard.requestedBytes) }
            .compactMap { result in result.bytesPerSecond.map { (url: result.url, speed: $0) } }
            .max { $0.speed < $1.speed }
        guard let best,
              // Compared as products, so a current speed of zero needs no special case.
              Double(totalBytes) * recentSpeed < gainFactor * Double(remainingBytes) * best.speed
        else { return nil }
        return best
    }
}
