import Foundation
import IsotopeCore

/// PRD F87/F88: names of the user's own, telling same-named drives apart, and
/// carrying an entry over when Ventoy was installed again.
extension AppStore {
    /// An empty name goes back to the volume's own. The volume is never renamed.
    func setCustomName(_ text: String, for driveID: UUID) {
        guard var drive = drive(id: driveID) else { return }
        drive.customName = DriveIdentity.customName(from: text, volumeName: drive.volumeName)
        updateDrive(drive)
    }

    /// What tells `drive` from another of the same name: its size and, if that
    /// is the same too, when it was last connected. Nil when its name is unique.
    func distinction(of drive: ManagedDrive) -> String? {
        guard DriveIdentity.sharesItsName(drive, among: drives) else { return nil }
        let size = drive.capacityBytes.map(Self.sizeText)
        guard DriveIdentity.sharesItsNameAndSize(drive, among: drives, size: Self.sizeText) else { return size }
        let seen = isConnected(drive) ? "connected"
            : drive.lastSeenAt.map { "last seen \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "never seen"
        return [size, seen].compactMap { $0 }.joined(separator: " · ")
    }

    func unregisterMessage(for drive: ManagedDrive) -> String {
        // The title's name fits another drive as well, so say which this is.
        let which = distinction(of: drive).map { "Another drive has the same name. This is the one with: \($0). " } ?? ""
        return which + (drive.isFlashed
            ? "Isotope forgets this device. Nothing on it is erased or changed."
            : "Isotope forgets this drive and its assignments. Nothing on the drive is deleted or changed.")
    }

    static func sizeText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// The stick a mounted volume is on. Nil when no attached device, or more
    /// than one, reports that volume.
    func stickIdentity(forVolumeUUID uuid: String) -> StickIdentity? {
        let devices = attachedDevices.filter { device in
            device.volumeUUIDs.contains { $0.caseInsensitiveCompare(uuid) == .orderedSame }
        }
        guard devices.count == 1, let hardwareID = devices[0].hardwareID else { return nil }
        return StickIdentity(hardwareID: hardwareID, sizeBytes: devices[0].sizeBytes)
    }

    /// Notes which stick each connected Ventoy drive is on. A drive can mount
    /// before its device is listed, so the device sweep does this too.
    func recordSticks() {
        for drive in drives where !drive.isFlashed && isConnected(drive) {
            guard let stick = stickIdentity(forVolumeUUID: drive.volumeUUID), stick != drive.stick else { continue }
            var updated = drive
            updated.stick = stick
            updateDrive(updated)
        }
    }

    /// The entry that registering this volume could continue instead of adding
    /// a second one for the same stick.
    func earlierRegistration(forVolumeUUID uuid: String) -> ManagedDrive? {
        guard let stick = stickIdentity(forVolumeUUID: uuid) else { return nil }
        return DriveIdentity.earlierRegistration(of: stick, among: drives.filter {
            !isConnected($0) && unregisterBlocker(for: $0) == nil
        })
    }

    /// Points an earlier entry at the stick's new volume. Its assignments, name
    /// and settings stay; the next scan settles which ISOs are still there.
    func carryOver(_ earlierID: UUID, to info: VolumeInfo, volumeUUID: String, bookmark: Data,
                   stick: StickIdentity?) throws -> ManagedDrive {
        guard let stick, let earlier = drive(id: earlierID), !earlier.isFlashed,
              earlier.stick?.isSameStick(as: stick) == true, !isConnected(earlier),
              unregisterBlocker(for: earlier) == nil else { throw DriveRegistrationError.cannotCarryOver }
        var updated = earlier
        updated.volumeUUID = volumeUUID
        updated.bookmark = bookmark
        updateDrive(updated)
        markConnected(updated, info: info)
        return drive(id: earlierID) ?? updated
    }
}
