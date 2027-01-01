import Foundation
import IsotopeCore

/// A Ventoy read's claim on a physical disk (PRD F76, DESIGN §23).
struct VentoyReadHold: Equatable, Sendable {
    var driveID: UUID
    /// "disk4", when the device list could say at the start, or once the reader
    /// has described the disk. Nil means "some disk of this drive": treated as
    /// any disk that cannot be told apart from it.
    var wholeDisk: String?
    /// The stick's USB identity, so a replugged stick (a new BSD name) is still
    /// the held one. Filled in when the reader describes the disk.
    var hardwareID: HardwareID?
    /// The stick's capacity, with the identity: together they are what lets a
    /// replugged stick be recognised without matching an identical one.
    var sizeBytes: Int64?
    /// The held disk has dropped out of the device list at some point. Sticky: a
    /// different stick that later takes the same BSD name does not bring it back.
    var detached = false
}

/// An update, copy or flash that passed its start check and is on its way to
/// the engine, which has not yet marked it in flight.
struct OperationAdmission: Equatable, Sendable {
    var driveID: UUID
    var wholeDisk: String?
    /// Nil for a flash.
    var assignmentID: UUID?
}

/// PRD F76: the Ventoy release on a registered Ventoy drive, read only when
/// the user asks (DESIGN §23).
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

    /// The attached device a registration is on, when the device list can say. A
    /// Ventoy drive is found by its volume UUID, a flashed drive by
    /// `attachedDevice(for:)`, the same resolver every flash and eject uses.
    private func resolvedDevice(for drive: ManagedDrive) -> FlashDevice? {
        if drive.isFlashed { return attachedDevice(for: drive) }
        return attachedDevices.first { device in
            device.volumeUUIDs.contains { $0.caseInsensitiveCompare(drive.volumeUUID) == .orderedSame }
        }
    }

    /// The whole disk this registration is on right now, when the device list can say.
    func wholeDiskName(for drive: ManagedDrive) -> String? { resolvedDevice(for: drive)?.bsdName }

    /// Whether `a` and `b` may be the same disk: equal, or either unknown.
    private func mayBeSameDisk(_ a: String?, _ b: String?) -> Bool {
        guard let a, let b else { return true }
        return a == b
    }

    // MARK: The hold (from the button until the reader returns)

    /// The stick a registration is on, as far as the device list can say.
    private func stick(for drive: ManagedDrive) -> (hardware: HardwareID?, size: Int64?) {
        if let device = resolvedDevice(for: drive) { return (device.hardwareID ?? drive.hardwareID, device.sizeBytes) }
        return drive.isFlashed ? (drive.hardwareID, drive.capacityBytes) : (nil, nil)
    }

    /// The same stick, beyond doubt: a serial on both sides, equal, the same
    /// vendor and product, and the same capacity. `HardwareID.matches` alone is
    /// not enough: it accepts any same-model stick when a serial is missing, and
    /// cheap sticks share serials.
    private func isStrongMatch(_ hold: VentoyReadHold, _ hardware: HardwareID?, _ size: Int64?) -> Bool {
        guard let mine = hold.hardwareID, let theirs = hardware,
              let mySerial = mine.serialNumber, let theirSerial = theirs.serialNumber, !mySerial.isEmpty,
              mySerial.caseInsensitiveCompare(theirSerial) == .orderedSame,
              mine.vendorID == theirs.vendorID, mine.productID == theirs.productID,
              let mySize = hold.sizeBytes, let theirSize = size, mySize == theirSize else { return false }
        return true
    }

    /// Whether the stick that is held can be identified beyond its BSD name.
    private func hasStrongIdentity(_ hold: VentoyReadHold) -> Bool {
        hold.hardwareID?.serialNumber?.isEmpty == false && hold.sizeBytes != nil
    }

    /// The held stick is still where it was: its BSD name is in the device list,
    /// it has never dropped out, and, if it can be told apart from other sticks,
    /// the device at that name is it. A name reused by another stick does not count.
    private func heldStillAttached(_ hold: VentoyReadHold) -> Bool {
        guard let held = hold.wholeDisk, !hold.detached,
              let device = attachedDevices.first(where: { $0.bsdName == held }) else { return false }
        return hasStrongIdentity(hold) ? isStrongMatch(hold, device.hardwareID, device.sizeBytes) : true
    }

    /// Remembers that a held disk dropped out of the device list.
    func noteDeviceListChangeForVentoyHolds() {
        for (token, hold) in ventoyReadHolds where !hold.detached {
            guard let held = hold.wholeDisk else { continue }
            if !attachedDevices.contains(where: { $0.bsdName == held }) { ventoyReadHolds[token]?.detached = true }
        }
    }

    /// Whether `hold` is, or may be, on the disk described by `disk`, `hardware`
    /// and `size`.
    ///
    /// - Both disks named, and the held stick still where it was: decided by BSD
    ///   name alone. A prompt on `disk4` says nothing about an identical stick on `disk9`.
    /// - The held stick gone (dropped out of the list, or its name taken by another
    ///   stick): it may come back under a new name, so only a strong identity counts.
    /// - The target cannot be named (not attached): it counts only on a strong
    ///   match, or, when the reader could not establish the held stick's identity,
    ///   because it cannot be told apart (fail closed).
    /// - The held disk is not known yet (the moment between the button and the
    ///   reader's first call): anything may be it.
    private func holdCovers(_ hold: VentoyReadHold, _ disk: String?, _ hardware: HardwareID?, _ size: Int64?) -> Bool {
        guard let held = hold.wholeDisk else { return true }
        let attached = heldStillAttached(hold)
        if let disk {
            if disk == held { return true }
            if attached { return false }
            return isStrongMatch(hold, hardware, size)
        }
        if isStrongMatch(hold, hardware, size) { return true }
        return hold.hardwareID == nil && !attached
    }

    /// A read holds this disk (a flash or local copy asks by the device it would write to).
    func isVentoyReadHolding(wholeDisk: String?, hardwareID: HardwareID? = nil, sizeBytes: Int64? = nil) -> Bool {
        ventoyReadHolds.values.contains { holdCovers($0, wholeDisk, hardwareID, sizeBytes) }
    }

    /// A read holds the physical disk this registration is on, or is for this
    /// registration.
    func isVentoyReadHolding(_ drive: ManagedDrive) -> Bool {
        guard !ventoyReadHolds.isEmpty else { return false }
        let disk = wholeDiskName(for: drive)
        let found = stick(for: drive)
        return ventoyReadHolds.values.contains {
            $0.driveID == drive.id || holdCovers($0, disk, found.hardware, found.size)
        }
    }

    /// Why a flash or local copy to this device may not start now, or nil.
    func ventoyReadRefusal(wholeDisk: String?, hardwareID: HardwareID?, sizeBytes: Int64? = nil) -> String? {
        isVentoyReadHolding(wholeDisk: wholeDisk, hardwareID: hardwareID, sizeBytes: sizeBytes)
            ? Self.ventoyReadHoldReason : nil
    }

    func resumeBlocker(_ download: InterruptedDownload) -> String? {
        resumeBlocker(driveID: download.driveID, assignmentID: download.assignmentID)
    }

    /// Why a download that stopped early cannot be resumed now, or nil.
    func resumeBlocker(driveID: UUID?, assignmentID: UUID?) -> String? {
        guard let driveID, let drive = drive(id: driveID) else { return nil }
        if isVentoyReadHolding(drive) { return Self.ventoyReadHoldReason }
        return assignmentID.map(isUpdating) == true ? "This ISO is already being updated" : nil
    }

    /// Whether an update of this assignment runs, waits or is about to start.
    func isUpdating(_ assignmentID: UUID) -> Bool {
        operations.contains { $0.isActive && $0.assignmentID == assignmentID }
            || admittedOperations.values.contains { $0.assignmentID == assignmentID }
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
    func admitStart(operationID: UUID, driveID: UUID, wholeDisk: String?, hardwareID: HardwareID? = nil,
                    sizeBytes: Int64? = nil, assignmentID: UUID? = nil) -> String? {
        let registered = drive(id: driveID)
        let disk = wholeDisk ?? registered.flatMap { wholeDiskName(for: $0) }
        if let registered, isVentoyReadHolding(registered) { return Self.ventoyReadHoldReason }
        if wholeDisk != nil || hardwareID != nil,
           isVentoyReadHolding(wholeDisk: wholeDisk, hardwareID: hardwareID, sizeBytes: sizeBytes) {
            return Self.ventoyReadHoldReason
        }
        admittedOperations[operationID] = OperationAdmission(driveID: driveID, wholeDisk: disk,
                                                             assignmentID: assignmentID)
        return nil
    }

    func releaseAdmissions(_ ids: [UUID]) {
        for id in ids { admittedOperations[id] = nil }
    }

    /// Something for this registration was admitted and is not in flight yet.
    func isStarting(_ drive: ManagedDrive) -> Bool {
        admittedOperations.values.contains { $0.driveID == drive.id }
    }

    /// Admits an update request; on refusal records it in Activity. True when
    /// it may be enqueued (and must be released afterwards).
    func admitUpdate(_ request: UpdateRequest, recordRefusal: Bool = true) -> Bool {
        guard let refusal = admitStart(operationID: request.id, driveID: request.driveID, wholeDisk: nil,
                                       assignmentID: request.assignmentID) else {
            return true
        }
        if recordRefusal { recordRefusedStart(request.driveID, request.driveName, request.entryID, request.channelID,
                                              request.title, refusal) }
        return false
    }

    /// Admits a flash: the device it would write to is known, so it is checked directly.
    /// The refusal reason when a read has the disk, or nil when admitted.
    func admitFlash(_ request: FlashRequest, hardwareID: HardwareID? = nil, sizeBytes: Int64? = nil) -> String? {
        guard let refusal = admitStart(operationID: request.id, driveID: request.driveID,
                                       wholeDisk: request.bsdName, hardwareID: hardwareID,
                                       sizeBytes: sizeBytes) else { return nil }
        recordRefusedStart(request.driveID, request.driveName, request.entryID, request.channelID,
                           request.title, refusal)
        return refusal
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
        if let copy = copyBlocker(forVentoyDrive: drive) { return copy }
        if isAdmissionPending(driveID: drive.id, wholeDisk: wholeDiskName(for: drive)) {
            return Self.admissionPendingReason
        }
        return nil
    }

    /// A flash is in flight on this stick. Judged by the disks the in-flight
    /// flashes are actually writing to (`flashTargetDisks`), not only by where a
    /// registration thinks its device is, so a read can never start on a disk with
    /// a flash in flight. `beginFlashOperation` records the target
    /// together with the busy mark. A Ventoy drive whose own disk cannot be named
    /// is blocked by any flash.
    ///
    /// `foundDisk` is the disk the reader found. The device list can lag behind
    /// it, so a flash on either that disk or the listed one blocks.
    private func flashBlocker(forVentoyDrive drive: ManagedDrive, foundDisk: String? = nil) -> String? {
        let targets = Set(flashTargetDisks.values)
        let flashing = drives.filter { $0.isFlashed && isBusyWithOperations($0) }
        guard !targets.isEmpty || !flashing.isEmpty else { return nil }
        let disks = Set([wholeDiskName(for: drive), foundDisk].compactMap { $0 })
        let flashedDisks = targets.union(flashing.compactMap { wholeDiskName(for: $0) })
        return disks.isEmpty || !disks.isDisjoint(with: flashedDisks) ? "Wait for the flash to finish" : nil
    }

    /// Another registration on this stick, such as its third partition, is being
    /// written to. Only disks that are known count: a copy to another drive is no
    /// reason to wait.
    private func copyBlocker(forVentoyDrive drive: ManagedDrive, foundDisk: String? = nil) -> String? {
        let disks = [wholeDiskName(for: drive), foundDisk].compactMap { $0 }
        let isBusy = drives.contains { other in
            other.id != drive.id && !other.isFlashed && isBusyWithOperations(other)
                && wholeDiskName(for: other).map(disks.contains) == true
        }
        return isBusy ? "Wait for the updates on this stick to finish" : nil
    }

    // MARK: Running a check

    /// Starts a check. The disk is reserved here, on the main actor, before the
    /// reader or `authopen` runs, and released when the reader returns (the
    /// descriptor closed), also when the drive is unplugged meanwhile.
    /// The returned task finishes when the result has been recorded (tests
    /// await it); nil when the check is not allowed.
    @discardableResult
    func checkVentoyVersion(driveID: UUID) -> Task<Void, Never>? {
        guard let drive = drive(id: driveID), ventoyCheckBlocker(for: drive) == nil,
              let info = volumeInfo(for: drive) else { return nil }
        let token = UUID()
        ventoyChecks[driveID] = token
        ventoyVersions[driveID] = nil
        let known = stick(for: drive)
        ventoyReadHolds[token] = VentoyReadHold(driveID: driveID, wholeDisk: wholeDiskName(for: drive),
                                                hardwareID: known.hardware, sizeBytes: known.size)
        let reader = ventoyVersionReader
        let expected = VentoyExpectedIdentity(volumeUUID: drive.volumeUUID)
        let gate = VentoyReadGate(begin: { [weak self] held in
            // Not `?? "…"` on the optional chain: nil from the call means "go ahead".
            Self.onMainActor { () -> String? in
                guard let store = self else { return "Isotope is quitting." }
                return store.beginVentoyRead(token: token, disk: held)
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
    /// Records the disk and its identity on the hold and refuses if anything has
    /// started on it since the button was pressed, or if another read holds it.
    /// The reader's own description of the disk is what is recorded: the cached
    /// device list may not have the stick, and a known identity is never replaced
    /// by an unknown one.
    func beginVentoyRead(token: UUID, disk: VentoyHeldDisk) -> String? {
        guard let current = ventoyReadHolds[token], ventoyChecks[current.driveID] == token,
              let drive = drive(id: current.driveID), volumeInfo(for: drive) != nil else {
            return "The drive was unplugged during the check."
        }
        let wholeDisk = disk.bsdName
        if isBusyWithOperations(drive) { return "The drive became busy during the check. Check again when it is idle." }
        if let flash = flashBlocker(forVentoyDrive: drive, foundDisk: wholeDisk) { return flash }
        if let copy = copyBlocker(forVentoyDrive: drive, foundDisk: wholeDisk) { return copy }
        if isAdmissionPending(driveID: drive.id, wholeDisk: wholeDisk) {
            return Self.admissionPendingReason + ". Check again when it is idle."
        }
        // The reader's own description first; then the device list's entry for the
        // name the reader found; the identity taken when the button was pressed only
        // if that was for this same disk. Never an entry under another name.
        let cached = attachedDevices.first { $0.bsdName == wholeDisk }
        let sameDisk = current.wholeDisk == wholeDisk
        let hardware = disk.hardwareID ?? cached?.hardwareID ?? (sameDisk ? current.hardwareID : nil)
        let size = disk.sizeBytes ?? cached?.sizeBytes ?? (sameDisk ? current.sizeBytes : nil)
        let others = ventoyReadHolds.filter { $0.key != token }
        if others.values.contains(where: { holdCovers($0, wholeDisk, hardware, size) }) {
            return Self.ventoyReadHoldReason
        }
        ventoyReadHolds[token]?.wholeDisk = wholeDisk
        ventoyReadHolds[token]?.hardwareID = hardware
        ventoyReadHolds[token]?.sizeBytes = size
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
