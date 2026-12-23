import Foundation

/// Whether a device is laid out as an ordinary data stick (PRD F74): a FAT,
/// exFAT, NTFS, HFS+ or APFS partition that reaches the end of the device.
///
/// A written image covers only its own size, so its partitions end long before
/// the end of a stick, and what an image grows on first boot is a Linux
/// partition. An image as large as the stick it is on is the exception; there a
/// match only withholds a flash offer.
public enum DataStickLayout {
    /// How far short of the end of the device the partition may stop. macOS
    /// leaves 128 MiB free after a volume on a GPT device.
    static func endTolerance(deviceSizeBytes: Int64) -> Int64 {
        max(256 * 1024 * 1024, deviceSizeBytes / 100)
    }

    /// Partition types as DiskArbitration reports them: a name or hex byte on an
    /// MBR device, a name or GUID on a GPT one.
    private static let dataTypes: Set<String> = [
        "WINDOWS_FAT_32", "WINDOWS_FAT_16", "WINDOWS_NTFS", "DOS_FAT_32", "DOS_FAT_16",
        "MICROSOFT BASIC DATA", "APPLE_HFS", "APPLE_APFS",
        "0X06", "0X07", "0X0B", "0X0C", "0X0E", "0XAF",
        "EBD0A0A2-B9E5-4433-87C0-68B6B72699C7",
        "48465300-0000-11AA-AA11-00306543ECAC",
        "7C3457EF-0000-11AA-AA11-00306543ECAC",
    ]

    /// The data partition that fills the device, or nil when there is none or
    /// the partitions could not be placed.
    public static func dataPartition(in partitions: [PartitionInfo],
                                     deviceSizeBytes: Int64) -> PartitionInfo? {
        guard deviceSizeBytes > 0 else { return nil }
        let tolerance = endTolerance(deviceSizeBytes: deviceSizeBytes)
        return partitions.first { partition in
            guard let type = partition.contentType?.trimmingCharacters(in: .whitespaces).uppercased(),
                  dataTypes.contains(type), let end = partition.endBytes else { return false }
            return partition.sizeBytes > deviceSizeBytes / 2
                && end <= deviceSizeBytes && deviceSizeBytes - end <= tolerance
        }
    }
}
