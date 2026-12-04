import Foundation

/// Whether a device's volume labels say it is a Ventoy drive (PRD F74).
///
/// A Ventoy install leaves two partitions: a large data volume, exFAT and
/// labelled "Ventoy" by default (the user can rename it), and a small EFI
/// partition labelled "VTOYEFI", which macOS normally does not mount. Either
/// label is enough on its own, so the caller must pass every partition's name
/// as DiskArbitration reports it, mounted or not, and not only the mounted
/// volumes. Foundation only and no device access: the labels are handed in as
/// plain strings.
///
/// A renamed data volume is recognised through "VTOYEFI"; a stick whose
/// partition names DiskArbitration does not report at all is not recognised,
/// and the label match is all this checks (partition types and sizes are not).
///
/// A false positive only withholds a flash offer (a stick someone happened to
/// label "Ventoy"), while a miss would offer to erase a Ventoy install and the
/// ISOs on it, so the check errs towards refusing.
public enum VentoyLayout {
    public static let dataVolumeLabel = "Ventoy"
    public static let efiVolumeLabel = "VTOYEFI"

    public static func looksLikeVentoy(volumeLabels: [String]) -> Bool {
        volumeLabels.contains { label in
            let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.caseInsensitiveCompare(dataVolumeLabel) == .orderedSame
                || trimmed.caseInsensitiveCompare(efiVolumeLabel) == .orderedSame
        }
    }
}
