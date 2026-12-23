import Foundation

/// One partition of a whole disk as the system describes it, without anything
/// being mounted or read (PRD F74). `index` is the slice number ("disk4s2" is 2).
public struct PartitionInfo: Hashable, Sendable {
    public var index: Int
    public var sizeBytes: Int64
    /// The partition's type as DiskArbitration reports it: "0xEF" for an MBR EFI
    /// partition, the GUID "C12A7328-F81F-11D2-BA4B-00A0C93EC93B" for a GPT EFI
    /// System Partition, "Windows_FAT_32" and similar for others.
    public var contentType: String?
    /// The volume name, when the system names one without mounting.
    public var volumeName: String?
    /// Byte offset of the partition from the start of the device (IOKit's
    /// "Base"). Nil when it could not be read, in which case the structural
    /// Ventoy check cannot be evaluated and does not match.
    public var startBytes: Int64?

    public init(index: Int, sizeBytes: Int64, contentType: String? = nil, volumeName: String? = nil,
                startBytes: Int64? = nil) {
        self.index = index
        self.sizeBytes = sizeBytes
        self.contentType = contentType
        self.volumeName = volumeName
        self.startBytes = startBytes
    }

    /// Offset of the first byte after the partition, when the start is known.
    public var endBytes: Int64? { startBytes.map { $0 + sizeBytes } }

    public var isEFISystemPartition: Bool {
        guard let type = contentType?.trimmingCharacters(in: .whitespaces).uppercased() else { return false }
        return type == "0XEF" || type == "EFI" || type == "C12A7328-F81F-11D2-BA4B-00A0C93EC93B"
    }
}

/// Whether a device is a Ventoy drive (PRD F74), from two independent signals.
/// Foundation only and no device access: everything is handed in.
///
/// **Names.** A Ventoy install leaves a data volume labelled "Ventoy" by
/// default (the user can rename it) and a small EFI partition labelled
/// "VTOYEFI". Measured on disk images with `-nomount`, DiskArbitration names a
/// FAT or exFAT data partition without mounting it but reports **no** name for
/// an EFI-type partition, so "VTOYEFI" does not show up on a real stick and the
/// name check alone misses a Ventoy drive whose data volume was renamed.
///
/// **Structure.** Ventoy's EFI partition (`VTOYEFI`, its payload
/// `ventoy.disk.img`) is exactly 32 MiB and is written **at the end of the
/// device**, directly after the data partition, which starts at 1 MiB. A
/// dd-flashed hybrid ISO is shaped differently: it covers only the image's own
/// size, so its partitions end long before the end of a stick, and its EFI
/// partition either lies inside the ISO partition (Void and Debian-family
/// images put a `0xEF` partition inside the ISO's own range) or is a different
/// size (Ubuntu 5 MiB, Fedora 30 MiB, Arch 109 MiB, Linux Mint 5 MiB,
/// Debian 3.6 MiB; the measured tables are test fixtures). The check therefore
/// needs all of: partition 2 EFI-typed (MBR 0xEF or the GPT ESP GUID) and 32 MiB
/// give or take 1 MiB; partition 1 a larger non-EFI partition; partition 2
/// starting where partition 1 ends (no overlap, at most 1 MiB gap); and
/// partition 2 ending within 4 MiB of the end of the device.
///
/// A Ventoy stick installed with "reserve space at the end of the disk" leaves
/// free space after partition 2 and is not matched by the structure; the names
/// still catch it unless its data volume was renamed too.
///
/// Either signal alone is enough. A false positive only withholds a flash offer;
/// a miss would offer to erase a Ventoy install and the ISOs on it.
public enum VentoyLayout {
    public static let dataVolumeLabel = "Ventoy"
    public static let efiVolumeLabel = "VTOYEFI"
    /// Ventoy's EFI partition size, and how far either way still counts.
    public static let efiPartitionBytes: Int64 = 32 * 1024 * 1024
    public static let efiPartitionTolerance: Int64 = 1024 * 1024
    /// How far past the end of partition 1 partition 2 may start (alignment).
    public static let maxGapBeforeEFIPartition: Int64 = 1024 * 1024
    /// How far short of the end of the device partition 2 may end (the GPT
    /// backup table and alignment).
    public static let deviceEndTolerance: Int64 = 4 * 1024 * 1024
    /// What a banner or history line says when only the structure gave it away.
    public static let structuralDescription = "32 MB EFI partition (Ventoy layout)"

    public static func looksLikeVentoy(volumeLabels: [String]) -> Bool {
        volumeLabels.contains { label in
            let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.caseInsensitiveCompare(dataVolumeLabel) == .orderedSame
                || trimmed.caseInsensitiveCompare(efiVolumeLabel) == .orderedSame
        }
    }

    /// The structural check: see the type's documentation. `deviceSizeBytes` is
    /// the whole device's size.
    public static func looksLikeVentoy(partitions: [PartitionInfo], deviceSizeBytes: Int64) -> Bool {
        guard let first = partitions.first(where: { $0.index == 1 }),
              let second = partitions.first(where: { $0.index == 2 }),
              let firstEnd = first.endBytes, let secondStart = second.startBytes,
              let secondEnd = second.endBytes, deviceSizeBytes > 0 else { return false }
        return second.isEFISystemPartition
            && abs(second.sizeBytes - efiPartitionBytes) <= efiPartitionTolerance
            && !first.isEFISystemPartition
            && first.sizeBytes > second.sizeBytes
            && secondStart >= firstEnd
            && secondStart - firstEnd <= maxGapBeforeEFIPartition
            && secondEnd <= deviceSizeBytes
            && deviceSizeBytes - secondEnd <= deviceEndTolerance
    }

    /// Either signal.
    public static func looksLikeVentoy(volumeLabels: [String], partitions: [PartitionInfo],
                                       deviceSizeBytes: Int64) -> Bool {
        looksLikeVentoy(volumeLabels: volumeLabels)
            || looksLikeVentoy(partitions: partitions, deviceSizeBytes: deviceSizeBytes)
    }
}

/// PRD F81: what registering a volume as a Ventoy drive can say about it.
public enum VentoyPresence: Equatable, Sendable {
    case found
    /// Looked and did not find it. Not the same as "is not Ventoy": see
    /// `VentoyLayout` on reserved space plus a renamed data volume.
    case notFound
    /// The system could not say enough about the device to look.
    case unknown
}

/// What the system says about a device without reading from it.
public struct VentoyEvidence: Sendable {
    public var volumeLabels: [String]
    public var partitions: [PartitionInfo]
    public var deviceSizeBytes: Int64
    /// The partition list was read, all of it.
    public var partitionsComplete: Bool

    public init(volumeLabels: [String], partitions: [PartitionInfo], deviceSizeBytes: Int64,
                partitionsComplete: Bool) {
        self.volumeLabels = volumeLabels
        self.partitions = partitions
        self.deviceSizeBytes = deviceSizeBytes
        self.partitionsComplete = partitionsComplete
    }
}

public extension VentoyLayout {
    /// Either signal finds Ventoy even on a partial scan. "Not found" needs the
    /// whole picture. Nil evidence: the device is not listed.
    static func presence(in evidence: VentoyEvidence?) -> VentoyPresence {
        guard let evidence else { return .unknown }
        if looksLikeVentoy(volumeLabels: evidence.volumeLabels, partitions: evidence.partitions,
                           deviceSizeBytes: evidence.deviceSizeBytes) { return .found }
        guard evidence.partitionsComplete, evidence.deviceSizeBytes > 0,
              evidence.partitions.allSatisfy({ $0.startBytes != nil }) else { return .unknown }
        return .notFound
    }

    /// Every listed device carrying the volume's UUID (a cloned stick shares
    /// it). Unless they agree there is no telling which one was picked.
    static func presence(across devices: [VentoyEvidence]) -> VentoyPresence {
        let answers = devices.map { presence(in: $0) }
        guard let first = answers.first, answers.allSatisfy({ $0 == first }) else { return .unknown }
        return first
    }
}
