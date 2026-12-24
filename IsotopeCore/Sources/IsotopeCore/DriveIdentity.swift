import Foundation

/// PRD F88: a physical stick, as strictly as USB allows: its hardware identity
/// and the capacity of the whole device.
public struct StickIdentity: Codable, Hashable, Sendable {
    public var hardwareID: HardwareID
    public var sizeBytes: Int64

    public init(hardwareID: HardwareID, sizeBytes: Int64) {
        self.hardwareID = hardwareID
        self.sizeBytes = sizeBytes
    }

    /// Needs a serial number on both sides and the same capacity. Without a
    /// serial two sticks of one model look alike, and some cheap sticks share
    /// one serial across models.
    public func isSameStick(as other: StickIdentity) -> Bool {
        hardwareID.isStrongIdentity && other.hardwareID.isStrongIdentity
            && sizeBytes == other.sizeBytes
            && hardwareID.confirmsSameDevice(other.hardwareID)
    }
}

/// PRD F87/F88: telling registered drives apart.
public enum DriveIdentity {
    /// What the user typed as a drive's name, or nil to use the volume's own.
    public static func customName(from text: String, volumeName: String) -> String? {
        let name = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return name.isEmpty || name == volumeName ? nil : name
    }

    /// Whether another registered drive shows the same name.
    public static func sharesItsName(_ drive: ManagedDrive, among drives: [ManagedDrive]) -> Bool {
        drives.contains { $0.id != drive.id && sameName($0, drive) }
    }

    /// Whether a drive of the same name also has the same size, so that the size
    /// does not tell them apart either. An unknown size settles nothing.
    /// `size` turns bytes into what the user reads: 64.01 and 64.02 GB may both
    /// read "64 GB".
    public static func sharesItsNameAndSize(_ drive: ManagedDrive, among drives: [ManagedDrive],
                                            size: (Int64) -> String) -> Bool {
        let mine = drive.capacityBytes.map(size)
        return drives.contains {
            $0.id != drive.id && sameName($0, drive) && (mine == nil || $0.capacityBytes.map(size) == mine)
        }
    }

    private static func sameName(_ a: ManagedDrive, _ b: ManagedDrive) -> Bool {
        a.displayName.caseInsensitiveCompare(b.displayName) == .orderedSame
    }

    /// The registration a newly picked Ventoy volume most likely continues: a
    /// Ventoy drive last seen on this very stick. Ventoy gives the volume a new
    /// UUID when it is installed again, so the old entry no longer recognises
    /// it. With several, the one seen last. The caller leaves out drives that
    /// are connected or busy.
    public static func earlierRegistration(of stick: StickIdentity,
                                           among drives: [ManagedDrive]) -> ManagedDrive? {
        drives.filter { !$0.isFlashed && $0.stick?.isSameStick(as: stick) == true }
            .max { ($0.lastSeenAt ?? .distantPast) < ($1.lastSeenAt ?? .distantPast) }
    }
}
