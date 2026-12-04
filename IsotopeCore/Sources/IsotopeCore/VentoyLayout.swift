import Foundation

/// Whether a device's volume labels say it is a Ventoy drive (PRD F74).
///
/// A Ventoy install leaves two partitions: a large data volume, exFAT and
/// labelled "Ventoy" by default, and a small hidden EFI partition labelled
/// "VTOYEFI". macOS does not always mount the second one, so either label is
/// enough on its own. Foundation only and no device access: the labels come
/// from DiskArbitration in the app layer and are handed in as plain strings.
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
