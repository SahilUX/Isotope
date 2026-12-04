import Foundation
import IsotopeCore

/// PRD F74: the Ventoy release on a registered Ventoy drive, read only when
/// the user asks (DESIGN §21).
extension AppStore {
    /// The reader runs here, not on the main actor and not on Swift's shared
    /// task threads: it can sit in the administrator prompt for minutes.
    nonisolated static let ventoyVersionQueue = DispatchQueue(label: "Isotope.VentoyVersion", qos: .userInitiated)

    /// What the last check found, or nil when none has been made for this
    /// connection. Never persisted.
    func ventoyVersion(for drive: ManagedDrive) -> VentoyVersionReading? { ventoyVersions[drive.id] }

    func isCheckingVentoyVersion(_ drive: ManagedDrive) -> Bool { ventoyChecks[drive.id] != nil }

    /// Why "Check Ventoy version" is unavailable for `drive` right now, or nil
    /// when it may run. The view disables the button and shows this as help.
    ///
    /// Delete and Eject are synchronous on the main actor, so neither can be
    /// running at the moment a check starts; an update, copy or flash is what
    /// marks a drive busy for longer.
    func ventoyCheckBlocker(for drive: ManagedDrive) -> String? {
        guard !drive.isFlashed else { return "Only a Ventoy drive has a Ventoy version" }
        guard volumeInfo(for: drive) != nil else { return "Connect the drive to check its Ventoy version" }
        if isCheckingVentoyVersion(drive) { return "Isotope is already checking this drive" }
        if hasOperationsInFlight(drive) { return "Wait for the drive's updates to finish" }
        // The same physical stick can also be registered as a flashed drive.
        let disk = attachedDevices.first { device in
            device.volumeUUIDs.contains { $0.caseInsensitiveCompare(drive.volumeUUID) == .orderedSame }
        }
        let flashing = drives.filter { $0.isFlashed && hasOperationsInFlight($0) }
        if let disk {
            if flashing.contains(where: { attachedDevice(for: $0)?.bsdName == disk.bsdName }) {
                return "Wait for the flash to finish"
            }
        } else if !flashing.isEmpty {
            return "Wait for the flash to finish"
        }
        return nil
    }

    /// Starts a check. The returned task finishes when the result has been
    /// recorded (tests await it); nil when the check is not allowed.
    @discardableResult
    func checkVentoyVersion(driveID: UUID) -> Task<Void, Never>? {
        guard let drive = drive(id: driveID), ventoyCheckBlocker(for: drive) == nil,
              let info = volumeInfo(for: drive) else { return nil }
        let token = UUID()
        ventoyChecks[driveID] = token
        ventoyVersions[driveID] = nil
        let reader = ventoyVersionReader
        let expected = VentoyExpectedIdentity(volumeUUID: drive.volumeUUID)
        let url = info.url
        return Task { [weak self] in
            let reading = await withCheckedContinuation { (continuation: CheckedContinuation<VentoyVersionReading, Never>) in
                Self.ventoyVersionQueue.async {
                    continuation.resume(returning: reader.readVersion(volumeURL: url, expected: expected))
                }
            }
            self?.finishVentoyCheck(driveID: driveID, token: token, url: url, reading: reading)
        }
    }

    private func finishVentoyCheck(driveID: UUID, token: UUID, url: URL, reading: VentoyVersionReading) {
        // Unplugged, unregistered or replaced while waiting: the result is for a
        // connection that no longer exists.
        guard ventoyChecks[driveID] == token else { return }
        ventoyChecks[driveID] = nil
        guard let drive = drive(id: driveID), volumeInfo(for: drive)?.url == url else { return }
        // An update that began while the prompt was open: the bytes may be from
        // before it, so say so rather than show a number.
        if hasOperationsInFlight(drive) {
            ventoyVersions[driveID] = .unknown("The drive became busy during the check. Check again when it is idle.")
        } else {
            ventoyVersions[driveID] = reading
        }
    }

    /// Drops readings and pending checks for drives that are gone or no longer
    /// connected.
    func pruneVentoyVersions() {
        func isLive(_ id: UUID) -> Bool {
            guard let drive = drive(id: id), !drive.isFlashed else { return false }
            return connectedVolumes[drive.volumeUUID] != nil
        }
        for id in ventoyVersions.keys where !isLive(id) { ventoyVersions[id] = nil }
        for id in ventoyChecks.keys where !isLive(id) { ventoyChecks[id] = nil }
    }
}
