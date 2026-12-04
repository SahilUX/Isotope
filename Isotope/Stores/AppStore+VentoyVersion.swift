import Foundation
import IsotopeCore

/// A Ventoy read's claim on a physical disk (PRD F75, DESIGN §22).
struct VentoyReadHold: Equatable, Sendable {
    var driveID: UUID
    /// "disk4", when the device list could say at the start, or once the reader
    /// has described the disk. Nil means "some disk of this drive": treated as
    /// any disk that cannot be told apart from it.
    var wholeDisk: String?
    /// The stick's USB identity, so a replugged stick (a new BSD name) is still
    /// the held one. Filled in when the reader describes the disk.
    var hardwareID: HardwareID?
}

/// An update, copy or flash that passed its start check and is on its way to
/// the engine, which has not yet marked it in flight.
struct OperationAdmission: Equatable, Sendable {
    var driveID: UUID
    var wholeDisk: String?
}

/// PRD F75: the Ventoy release on a registered Ventoy drive, read only when
/// the user asks (DESIGN §22).
extension AppStore {
    /// The reader runs here, not on the main actor and not on Swift's shared
    /// task threads: it can sit in the administrator prompt for minutes.
    ///
    /// Concurrent, so one drive's check never waits behind another drive's
    /// prompt; the gate refuses two reads of the same disk.
    nonisolated static let ventoyVersionQueue = DispatchQueue(label: "Isotope.VentoyVersion", qos: .userInitiated,
                                                              attributes: .concurrent)

    /// Shown as help text and in Activity, and after "The ISO was not deleted:".
    static let ventoyReadHoldReason = "Isotope is checking this drive's Ventoy version. Finish or cancel the password prompt first"
    static let admissionPendingReason = "An update or flash is starting on this drive. Try again in a moment"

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

    /// Whether `a` and `b` may be the same disk: equal, or either unknown.
    private func mayBeSameDisk(_ a: String?, _ b: String?) -> Bool {
        guard let a, let b else { return true }
        return a == b
    }

    // MARK: The hold (from the button until the reader returns)

    /// The USB identity of the stick a registration is on, when known.
    private func hardwareID(for drive: ManagedDrive) -> HardwareID? {
        if drive.isFlashed { return drive.hardwareID }
        return attachedDevices.first { device in
            device.volumeUUIDs.contains { $0.caseInsensitiveCompare(drive.volumeUUID) == .orderedSame }
        }?.hardwareID
    }

    /// Whether `hold` is, or may be, on the disk described by `disk` and
    /// `hardware`: the same USB identity (a replugged stick), the same BSD name,
    /// or either side unable to say.
    private func holdCovers(_ hold: VentoyReadHold, _ disk: String?, _ hardware: HardwareID?) -> Bool {
        if let mine = hold.hardwareID, let theirs = hardware, mine.matches(theirs) { return true }
        guard let disk, let held = hold.wholeDisk else { return true }
        return disk == held
    }

    /// A read holds this disk (a flash or local copy asks by the device it would write to).
    func isVentoyReadHolding(wholeDisk: String?, hardwareID: HardwareID? = nil) -> Bool {
        ventoyReadHolds.values.contains { holdCovers($0, wholeDisk, hardwareID) }
    }

    /// A read holds the physical disk this registration is on, or is for this
    /// registration. When the device list cannot say which disk that is, any
    /// read counts: a refusal that clears in seconds is better than a write next
    /// to an open descriptor.
    func isVentoyReadHolding(_ drive: ManagedDrive) -> Bool {
        guard !ventoyReadHolds.isEmpty else { return false }
        let disk = wholeDiskName(for: drive)
        let hardware = hardwareID(for: drive)
        return ventoyReadHolds.values.contains { $0.driveID == drive.id || holdCovers($0, disk, hardware) }
    }

    /// Why a flash or local copy to this device may not start now, or nil.
    func ventoyReadRefusal(wholeDisk: String?, hardwareID: HardwareID?) -> String? {
        isVentoyReadHolding(wholeDisk: wholeDisk, hardwareID: hardwareID) ? Self.ventoyReadHoldReason : nil
    }

    /// Why an interrupted download cannot be resumed now, or nil.
    func resumeBlocker(_ download: InterruptedDownload) -> String? {
        guard let id = download.driveID, let drive = drive(id: id), isVentoyReadHolding(drive) else { return nil }
        return Self.ventoyReadHoldReason
    }

    // MARK: Admission (from the start check until the engine marks it in flight)

    /// Whether an update, copy or flash that passed its check is still on its
    /// way, on this drive or disk.
    func isAdmissionPending(driveID: UUID?, wholeDisk: String?) -> Bool {
        admittedOperations.values.contains { admission in
            admission.driveID == driveID || mayBeSameDisk(admission.wholeDisk, wholeDisk)
        }
    }

    /// The start check and the admission in one synchronous main-actor step:
    /// nothing else runs between them. Returns nil and records the operation as
    /// admitted, or the reason it must not start. Every caller releases the
    /// marker (`releaseAdmissions`) when the engine has taken over or the
    /// hand-over ends, whatever happens: `launchAdmitted` does it in a `defer`.
    /// Check and admission exclude each other: a read cannot start while a marker
    /// exists, and an operation cannot be admitted while a hold exists, so the
    /// engine's own `begin…` never has to re-check.
    func admitStart(operationID: UUID, driveID: UUID, wholeDisk: String?, hardwareID: HardwareID? = nil) -> String? {
        let registered = drive(id: driveID)
        let disk = wholeDisk ?? registered.flatMap { wholeDiskName(for: $0) }
        if let registered, isVentoyReadHolding(registered) { return Self.ventoyReadHoldReason }
        if wholeDisk != nil || hardwareID != nil,
           isVentoyReadHolding(wholeDisk: wholeDisk, hardwareID: hardwareID) { return Self.ventoyReadHoldReason }
        admittedOperations[operationID] = OperationAdmission(driveID: driveID, wholeDisk: disk)
        return nil
    }

    func releaseAdmissions(_ ids: [UUID]) {
        for id in ids { admittedOperations[id] = nil }
    }

    /// Admits an update request; on refusal records it in Activity. True when
    /// it may be enqueued (and must be released afterwards).
    func admitUpdate(_ request: UpdateRequest, recordRefusal: Bool = true) -> Bool {
        guard let refusal = admitStart(operationID: request.id, driveID: request.driveID, wholeDisk: nil) else {
            return true
        }
        if recordRefusal { recordRefusedStart(request.driveID, request.driveName, request.entryID, request.channelID,
                                              request.title, refusal) }
        return false
    }

    /// Admits a flash: the device it would write to is known, so it is checked directly.
    func admitFlash(_ request: FlashRequest, hardwareID: HardwareID? = nil) -> Bool {
        guard let refusal = admitStart(operationID: request.id, driveID: request.driveID,
                                       wholeDisk: request.bsdName, hardwareID: hardwareID) else { return true }
        recordRefusedStart(request.driveID, request.driveName, request.entryID, request.channelID,
                           request.title, refusal)
        return false
    }

    /// Hands admitted work to the engine and releases the markers when the hand-over
    /// ends, however it ends (a `defer`). Nothing to hand to (no engine) releases at once.
    func launchAdmitted(_ ids: [UUID], work: (@Sendable () async -> Void)?) {
        let handOff = operationHandOff
        guard work != nil || handOff != nil else { releaseAdmissions(ids); return }
        Task { [weak self] in
            defer { self?.releaseAdmissions(ids) }
            if let handOff { await handOff(ids) } else if let work { await work() }
        }
    }

    /// Records, in Activity, that something was not started because of a read.
    /// The user retries once the read is over.
    func recordRefusedStart(_ driveID: UUID, _ driveName: String, _ entryID: String, _ channelID: String,
                            _ title: String, _ reason: String) {
        appendHistory(HistoryEvent(driveID: driveID, driveName: driveName, entryID: entryID,
                                   channelID: channelID, fileName: title, outcome: .failed,
                                   message: "Not started: \(reason)."))
    }

    // MARK: When the button is available

    /// Why "Check Ventoy version" is unavailable for `drive` right now, or nil
    /// when it may run. The view disables the button and shows this as help.
    ///
    /// An update, copy or flash marks a drive busy for as long as it runs, and
    /// is covered below, as is one that is about to start. Delete, and a Ventoy
    /// drive's eject, are synchronous on the main actor, so neither can be
    /// running at the moment a check starts. A flashed registration's eject
    /// hands `diskutil eject` to a detached task that may still be finishing;
    /// ejecting under an open read-only descriptor only makes the read fail, and
    /// writes nothing.
    func ventoyCheckBlocker(for drive: ManagedDrive) -> String? {
        guard !drive.isFlashed else { return "Only a Ventoy drive has a Ventoy version" }
        guard volumeInfo(for: drive) != nil else { return "Connect the drive to check its Ventoy version" }
        if isCheckingVentoyVersion(drive) { return "Isotope is already checking this drive" }
        if isBusyWithOperations(drive) { return "Wait for the drive's updates to finish" }
        if isVentoyReadHolding(drive) { return Self.ventoyReadHoldReason }
        if let flash = flashBlocker(forVentoyDrive: drive) { return flash }
        if isAdmissionPending(driveID: drive.id, wholeDisk: wholeDiskName(for: drive)) {
            return Self.admissionPendingReason
        }
        return nil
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

    /// Starts a check. The disk is reserved here, on the main actor, before the
    /// reader or `authopen` runs, and released when the reader returns (the
    /// descriptor closed), or at once if the drive is unplugged or unregistered.
    /// The returned task finishes when the result has been recorded (tests
    /// await it); nil when the check is not allowed.
    @discardableResult
    func checkVentoyVersion(driveID: UUID) -> Task<Void, Never>? {
        guard let drive = drive(id: driveID), ventoyCheckBlocker(for: drive) == nil,
              let info = volumeInfo(for: drive) else { return nil }
        let token = UUID()
        ventoyChecks[driveID] = token
        ventoyVersions[driveID] = nil
        ventoyReadHolds[token] = VentoyReadHold(driveID: driveID, wholeDisk: wholeDiskName(for: drive),
                                                hardwareID: hardwareID(for: drive))
        let reader = ventoyVersionReader
        let expected = VentoyExpectedIdentity(volumeUUID: drive.volumeUUID)
        let gate = VentoyReadGate(begin: { [weak self] disk in
            // Not `?? "…"` on the optional chain: nil from the call means "go ahead".
            Self.onMainActor { () -> String? in
                guard let store = self else { return "Isotope is quitting." }
                return store.beginVentoyRead(token: token, wholeDisk: disk)
            }
        })
        let url = info.url
        return Task { [weak self] in
            let reading = await withCheckedContinuation { (continuation: CheckedContinuation<VentoyVersionReading, Never>) in
                Self.ventoyVersionQueue.async {
                    continuation.resume(returning: reader.readVersion(volumeURL: url, expected: expected, gate: gate))
                }
            }
            // The reader has returned: its descriptor is closed. Release on every
            // path, then record what it found.
            self?.ventoyReadHolds[token] = nil
            self?.finishVentoyCheck(driveID: driveID, token: token, url: url, reading: reading)
        }
    }

    /// Runs `work` on the main actor and waits for it. Called from the reader's
    /// own queue, which nothing on the main actor ever waits for.
    nonisolated static func onMainActor<T: Sendable>(_ work: @MainActor @Sendable () -> T) -> T {
        if Thread.isMainThread { return MainActor.assumeIsolated(work) }
        return DispatchQueue.main.sync { MainActor.assumeIsolated(work) }
    }

    /// The reader found the disk and accepted the partition; nothing is open yet.
    /// Records the disk on the hold and refuses if anything has started on it
    /// since the button was pressed, or if another read holds it.
    func beginVentoyRead(token: UUID, wholeDisk: String) -> String? {
        guard let hold = ventoyReadHolds[token], ventoyChecks[hold.driveID] == token,
              let drive = drive(id: hold.driveID), volumeInfo(for: drive) != nil else {
            return "The drive was unplugged during the check."
        }
        if isBusyWithOperations(drive) { return "The drive became busy during the check. Check again when it is idle." }
        if let flash = flashBlocker(forVentoyDrive: drive) { return flash }
        if isAdmissionPending(driveID: drive.id, wholeDisk: wholeDisk) {
            return Self.admissionPendingReason + ". Check again when it is idle."
        }
        let hardware = attachedDevices.first { $0.bsdName == wholeDisk }?.hardwareID
        let others = ventoyReadHolds.filter { $0.key != token }
        if others.values.contains(where: { holdCovers($0, wholeDisk, hardware) }) {
            return Self.ventoyReadHoldReason
        }
        ventoyReadHolds[token]?.wholeDisk = wholeDisk
        ventoyReadHolds[token]?.hardwareID = hardware
        return nil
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
    /// connected. A **hold** is not dropped: the reader may still be at the
    /// prompt or reading, and a remount or replug must not let a write start next
    /// to its descriptor. The hold ends when that reader returns, which is when
    /// the prompt is answered or cancelled.
    func pruneVentoyVersions() {
        func isLive(_ id: UUID) -> Bool {
            guard let drive = drive(id: id), !drive.isFlashed else { return false }
            return connectedVolumes[drive.volumeUUID] != nil
        }
        for id in ventoyVersions.keys where !isLive(id) { ventoyVersions[id] = nil }
        for id in ventoyChecks.keys where !isLive(id) { ventoyChecks[id] = nil }
    }
}
