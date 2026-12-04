import Foundation
import IsotopeCore

/// PRD F75: the Ventoy release on a registered Ventoy drive, read only when
/// the user asks (DESIGN §22).
extension AppStore {
    /// The reader runs here, not on the main actor and not on Swift's shared
    /// task threads: it can sit in the administrator prompt for minutes.
    nonisolated static let ventoyVersionQueue = DispatchQueue(label: "Isotope.VentoyVersion", qos: .userInitiated)

    static let ventoyReadHoldReason = "Isotope is reading this drive's Ventoy version. Try again in a moment."

    /// What the last check found, or nil when none has been made for this
    /// connection. Never persisted.
    func ventoyVersion(for drive: ManagedDrive) -> VentoyVersionReading? { ventoyVersions[drive.id] }

    func isCheckingVentoyVersion(_ drive: ManagedDrive) -> Bool { ventoyChecks[drive.id] != nil }

    // MARK: Which physical disk

    /// The whole disk this registration is on right now, when the device list
    /// can say: a Ventoy drive by its volume UUID, a flashed drive by hardware
    /// identity.
    func wholeDiskName(for drive: ManagedDrive) -> String? {
        if drive.isFlashed { return attachedDevice(for: drive)?.bsdName }
        return attachedDevices.first { device in
            device.volumeUUIDs.contains { $0.caseInsensitiveCompare(drive.volumeUUID) == .orderedSame }
        }?.bsdName
    }

    // MARK: Reservation (the descriptor is open)

    /// A read holds `wholeDisk`.
    func isVentoyReadHolding(wholeDisk: String) -> Bool { ventoyReadReservations[wholeDisk] != nil }

    /// A read holds the physical disk this registration is on. When the device
    /// list cannot say which disk that is, any read counts: a refusal that
    /// clears in seconds is better than a write next to an open descriptor.
    func isVentoyReadHolding(_ drive: ManagedDrive) -> Bool {
        guard !ventoyReadReservations.isEmpty else { return false }
        guard let disk = wholeDiskName(for: drive) else { return true }
        return isVentoyReadHolding(wholeDisk: disk)
    }

    /// Why an update, copy or flash for `drive` (or for `wholeDisk`, when the
    /// caller knows it) must not start now because of a read, or nil.
    func ventoyReadRefusal(for drive: ManagedDrive? = nil, wholeDisk: String? = nil) -> String? {
        if let wholeDisk, isVentoyReadHolding(wholeDisk: wholeDisk) { return Self.ventoyReadHoldReason }
        if let drive, isVentoyReadHolding(drive) { return Self.ventoyReadHoldReason }
        return nil
    }

    /// Records, in Activity, that something was not started because of a read.
    /// The user retries once the read is over.
    func recordRefusedStart(driveID: UUID, driveName: String, entryID: String, channelID: String, title: String) {
        appendHistory(HistoryEvent(driveID: driveID, driveName: driveName, entryID: entryID,
                                   channelID: channelID, fileName: title, outcome: .failed,
                                   message: "Not started: \(Self.ventoyReadHoldReason)"))
    }

    // MARK: When the button is available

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
        if isBusyWithOperations(drive) { return "Wait for the drive's updates to finish" }
        if !ventoyReadReservations.isEmpty { return Self.ventoyReadHoldReason }
        return flashBlocker(forVentoyDrive: drive)
    }

    /// The same physical stick can also be registered as a flashed drive.
    private func flashBlocker(forVentoyDrive drive: ManagedDrive) -> String? {
        let flashing = drives.filter { $0.isFlashed && isBusyWithOperations($0) }
        guard !flashing.isEmpty else { return nil }
        if let disk = wholeDiskName(for: drive),
           !flashing.contains(where: { attachedDevice(for: $0)?.bsdName == disk }) { return nil }
        return "Wait for the flash to finish"
    }

    // MARK: Running a check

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
        let gate = VentoyReadGate(
            begin: { [weak self] disk in
                // Not `?? "…"` on the optional chain: nil from the call means "go ahead".
                Self.onMainActor { () -> String? in
                    guard let store = self else { return "Isotope is quitting." }
                    return store.beginVentoyRead(driveID: driveID, wholeDisk: disk, token: token)
                }
            },
            end: { [weak self] disk in
                Self.onMainActor { self?.endVentoyRead(wholeDisk: disk, token: token) }
            })
        let url = info.url
        return Task { [weak self] in
            let reading = await withCheckedContinuation { (continuation: CheckedContinuation<VentoyVersionReading, Never>) in
                Self.ventoyVersionQueue.async {
                    continuation.resume(returning: reader.readVersion(volumeURL: url, expected: expected, gate: gate))
                }
            }
            self?.finishVentoyCheck(driveID: driveID, token: token, url: url, reading: reading)
        }
    }

    /// Runs `work` on the main actor and waits for it. Called from the reader's
    /// own queue, which nothing on the main actor ever waits for.
    nonisolated static func onMainActor<T: Sendable>(_ work: @MainActor @Sendable () -> T) -> T {
        if Thread.isMainThread { return MainActor.assumeIsolated(work) }
        return DispatchQueue.main.sync { MainActor.assumeIsolated(work) }
    }

    /// The descriptor is open and nothing has been read: take the disk, unless
    /// the drive has become busy (an update that began while the prompt was
    /// open), is gone, or the disk is already held.
    func beginVentoyRead(driveID: UUID, wholeDisk: String, token: UUID) -> String? {
        guard ventoyChecks[driveID] == token, let drive = drive(id: driveID), volumeInfo(for: drive) != nil else {
            return "The drive was unplugged during the check."
        }
        if isBusyWithOperations(drive) { return "The drive became busy during the check. Check again when it is idle." }
        if let flash = flashBlocker(forVentoyDrive: drive) { return flash }
        guard ventoyReadReservations[wholeDisk] == nil else { return Self.ventoyReadHoldReason }
        ventoyReadReservations[wholeDisk] = token
        return nil
    }

    /// The descriptor is closed. Releases only the disk this check took, even
    /// if the check itself was forgotten (an unplug) in the meantime.
    func endVentoyRead(wholeDisk: String, token: UUID) {
        if ventoyReadReservations[wholeDisk] == token { ventoyReadReservations[wholeDisk] = nil }
    }

    private func finishVentoyCheck(driveID: UUID, token: UUID, url: URL, reading: VentoyVersionReading) {
        // Unplugged, unregistered or replaced while waiting: the result is for a
        // connection that no longer exists.
        guard ventoyChecks[driveID] == token else { return }
        ventoyChecks[driveID] = nil
        guard let drive = drive(id: driveID), volumeInfo(for: drive)?.url == url else { return }
        // An update that began while the prompt was open: the bytes may be from
        // before it, so say so rather than show a number.
        if isBusyWithOperations(drive) {
            ventoyVersions[driveID] = .unknown("The drive became busy during the check. Check again when it is idle.")
        } else {
            ventoyVersions[driveID] = reading
        }
    }

    /// Drops readings and pending checks for drives that are gone or no longer
    /// connected. A reservation is not dropped here: it belongs to the reader
    /// and ends when the reader closes its descriptor.
    func pruneVentoyVersions() {
        func isLive(_ id: UUID) -> Bool {
            guard let drive = drive(id: id), !drive.isFlashed else { return false }
            return connectedVolumes[drive.volumeUUID] != nil
        }
        for id in ventoyVersions.keys where !isLive(id) { ventoyVersions[id] = nil }
        for id in ventoyChecks.keys where !isLive(id) { ventoyChecks[id] = nil }
    }
}
