import Foundation

/// PRD F78: what Isotope can do on a drive, split by what it would do. An
/// assignment with nothing installed is an addition, never an update.
public struct PendingWork: Equatable, Sendable {
    public var updates: Int
    public var additions: Int
    /// A flashed drive that records no image: its first flash.
    public var flashes: Int

    public init(updates: Int = 0, additions: Int = 0, flashes: Int = 0) {
        self.updates = updates
        self.additions = additions
        self.flashes = flashes
    }

    public var total: Int { updates + additions + flashes }
    public var isEmpty: Bool { total == 0 }

    public mutating func add(_ other: PendingWork) {
        updates += other.updates
        additions += other.additions
        flashes += other.flashes
    }

    /// "2 updates available", "1 to add", "1 update available · 1 to add".
    /// Empty when there is nothing to do.
    public var summary: String {
        var parts: [String] = []
        if updates > 0 { parts.append("\(updates) update\(updates == 1 ? "" : "s") available") }
        if additions > 0 { parts.append("\(additions) to add") }
        if flashes > 0 { parts.append("\(flashes) to flash") }
        return parts.joined(separator: " · ")
    }

    /// The verb for a button or dialog that acts on everything counted here.
    public var verb: String {
        if additions > 0 { return updates > 0 ? "Add and Update" : "Add" }
        return "Update"
    }
}
