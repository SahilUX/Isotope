import Foundation

/// PRD F83: whether an ISO may start downloading while another operation on the
/// same drive is still unfinished.
///
/// The first operation on a drive always may, so a full disk or a small cache
/// limit only costs the head start. Everything here errs towards waiting.
public enum DownloadAhead {
    /// One operation's download, from the moment it is considered until its ISO
    /// is on the drive.
    public struct Plan: Sendable, Equatable {
        public var driveID: UUID
        /// Nil when the release has no link; such a download never goes ahead.
        public var cacheKey: String?
        /// Bytes the finished download takes on the Mac. Nil when unknown.
        public var footprintBytes: Int64?
        /// Finished: its bytes are already missing from the free space.
        public var isOnDisk: Bool

        public init(driveID: UUID, cacheKey: String?, footprintBytes: Int64?, isOnDisk: Bool = false) {
            self.driveID = driveID
            self.cacheKey = cacheKey
            self.footprintBytes = footprintBytes
            self.isOnDisk = isOnDisk
        }
    }

    /// What the Mac can hold right now.
    public struct Room: Sendable, Equatable {
        /// `<= 0` means no limit, as in `CacheIndex`.
        public var cacheCapacityBytes: Int64
        public var freeBytes: Int64

        public init(cacheCapacityBytes: Int64, freeBytes: Int64) {
            self.cacheCapacityBytes = cacheCapacityBytes
            self.freeBytes = freeBytes
        }
    }

    /// Free space on the Mac a download ahead may never eat into.
    public static let freeSpaceMarginBytes: Int64 = 2 * 1024 * 1024 * 1024

    /// How much larger than its archive an unpacked ISO is assumed to be, since
    /// no source publishes that size.
    static let unpackedSizeFactor: Int64 = 10

    /// The Mac space a download needs: the file, plus the ISO inside it when it
    /// is an archive, because both are kept until the ISO has been placed.
    public static func footprint(fileName: String, publishedBytes: Int64?) -> Int64? {
        guard let publishedBytes, publishedBytes > 0 else { return nil }
        guard DownloadArtifact.isZipArchive(fileName) else { return publishedBytes }
        let (total, overflow) = publishedBytes.multipliedReportingOverflow(by: 1 + unpackedSizeFactor)
        return overflow ? nil : total
    }

    /// `admitted` is every download already let through and not yet placed, on
    /// every drive. `room` is nil when it is not known, which allows only the
    /// first operation on a drive.
    ///
    /// Bytes a running download has already written are counted again, as still
    /// to come: they are missing from the free space too, so the answer can be
    /// "wait" too often but never "go" wrongly.
    public static func mayStart(_ candidate: Plan, alongside admitted: [Plan], room: Room?) -> Bool {
        let onSameDrive = admitted.filter { $0.driveID == candidate.driveID }
        guard !onSameDrive.isEmpty else { return true }
        guard let room, candidate.cacheKey != nil,
              !onSameDrive.contains(where: { $0.cacheKey == candidate.cacheKey }) else { return false }

        // Two drives wanting one ISO share one file (PRD F20).
        var files: [String: Plan] = [:]
        for plan in admitted + [candidate] {
            guard let key = plan.cacheKey else { return false }
            files[key] = files[key].map { shared($0, plan) } ?? plan
        }
        var cached: Int64 = 0
        var toWrite: Int64 = 0
        for file in files.values {
            guard let bytes = file.footprintBytes, bytes >= 0 else { return false }
            let (total, overflow) = cached.addingReportingOverflow(bytes)
            guard !overflow else { return false }
            cached = total
            // Never more than `cached`, so it cannot overflow.
            if !file.isOnDisk { toWrite += bytes }
        }
        if room.cacheCapacityBytes > 0, cached > room.cacheCapacityBytes { return false }
        return toWrite <= room.freeBytes - freeSpaceMarginBytes
    }

    /// One file wanted twice. A finished copy knows its real size; between two
    /// estimates the larger counts.
    private static func shared(_ first: Plan, _ second: Plan) -> Plan {
        if first.isOnDisk != second.isOnDisk { return first.isOnDisk ? first : second }
        var merged = first
        merged.footprintBytes = [first.footprintBytes, second.footprintBytes].compactMap { $0 }.max()
        return merged
    }
}
