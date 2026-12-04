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

    public init(index: Int, sizeBytes: Int64, contentType: String? = nil, volumeName: String? = nil) {
        self.index = index
        self.sizeBytes = sizeBytes
        self.contentType = contentType
        self.volumeName = volumeName
    }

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
/// **Structure.** Ventoy's EFI partition is its own, and always exactly 32 MiB
/// (`VENTOY_EFI_PART_SIZE`): partition 2, EFI-typed (MBR 0xEF or the GPT ESP
/// GUID), after a larger partition 1. That is what the second check looks for,
/// with a window of 1 MiB either way. The window is deliberately narrow: the
/// EFI partition of a dd-flashed hybrid ISO also sits in slot 2, but its size
/// follows its contents and is nowhere near a round 32 MiB in the layouts we
/// know of (a few MB for Debian and Ubuntu style images, around 10 MB for
/// Fedora style ones). That is from memory, not measured here, and a hybrid
/// image that did land inside the window would be held back from flashing
/// until the user unregisters it, never flashed wrongly.
///
/// Either signal alone is enough. A false positive only withholds a flash offer;
/// a miss would offer to erase a Ventoy install and the ISOs on it.
public enum VentoyLayout {
    public static let dataVolumeLabel = "Ventoy"
    public static let efiVolumeLabel = "VTOYEFI"
    /// Ventoy's EFI partition size, and how far either way still counts.
    public static let efiPartitionBytes: Int64 = 32 * 1024 * 1024
    public static let efiPartitionTolerance: Int64 = 1024 * 1024
    /// What a banner or history line says when only the structure gave it away.
    public static let structuralDescription = "32 MB EFI partition (Ventoy layout)"

    public static func looksLikeVentoy(volumeLabels: [String]) -> Bool {
        volumeLabels.contains { label in
            let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.caseInsensitiveCompare(dataVolumeLabel) == .orderedSame
                || trimmed.caseInsensitiveCompare(efiVolumeLabel) == .orderedSame
        }
    }

    /// Partition 2 is an EFI partition of Ventoy's size and partition 1 is a
    /// larger, non-EFI one.
    public static func looksLikeVentoy(partitions: [PartitionInfo]) -> Bool {
        guard let first = partitions.first(where: { $0.index == 1 }),
              let second = partitions.first(where: { $0.index == 2 }) else { return false }
        return second.isEFISystemPartition
            && abs(second.sizeBytes - efiPartitionBytes) <= efiPartitionTolerance
            && !first.isEFISystemPartition
            && first.sizeBytes > second.sizeBytes
    }

    /// Either signal.
    public static func looksLikeVentoy(volumeLabels: [String], partitions: [PartitionInfo]) -> Bool {
        looksLikeVentoy(volumeLabels: volumeLabels) || looksLikeVentoy(partitions: partitions)
    }
}
