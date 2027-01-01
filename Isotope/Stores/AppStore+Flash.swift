import AppKit
import Foundation
import IsotopeCore

// MARK: - Registration errors (PRD F28)

enum FlashRegistrationError: LocalizedError, Equatable {
    case alreadyRegistered(String)
    case noHardwareIdentity(String)
    case ineligible(FlashGateFailure)

    var errorDescription: String? {
        switch self {
        case .alreadyRegistered(let name):
            return "“\(name)” is already registered. Select it in the sidebar to change what it holds."
        case .noHardwareIdentity(let name):
            return "“\(name)” does not report a USB identity, so Isotope could not recognise it again after a flash. Try a different port, or use it as a Ventoy drive instead."
        case .ineligible(let failure):
            return failure.reason
        }
    }
}

// MARK: - Contents re-check (PRD F40)

/// What an attach-time label comparison concluded. Returned rather than only
/// applied so the behaviour is assertable without a USB stick.
enum FlashedContentsOutcome: Equatable {
    /// No labels, or an entry with nothing to recognise it by on a stick that is
    /// not laid out for files: nothing can be concluded.
    case noEvidence
    /// Still the recorded image, at the recorded version.
    case unchanged
    /// Still the recorded image, but a different version is on the stick now.
    case versionUpdated(VersionToken)
    /// The labels no longer look like the recorded image at all.
    case contentsChanged
}

// MARK: - Withheld flash offer (PRD F74)

/// Why a registered flashed drive is not offered a flash even though a newer
/// release exists: what is on the device no longer fits what it is recorded as
/// holding, so "Flash Update" would erase something Isotope has not seen.
enum FlashOfferHold: Equatable, Sendable {
    /// The device carries a Ventoy layout. Never cleared by the user; the stick
    /// has to stop being a Ventoy drive first.
    case ventoyLayout(deviceName: String)
    /// A label that fits neither the recorded entry nor Ventoy. Cleared by the
    /// user choosing what the device should hold (`setFlashedAssignment`), or
    /// by the label fitting again.
    case contentsChanged(label: String, expected: String)

    var reason: String {
        switch self {
        case .ventoyLayout(let name):
            return "“\(name)” is set up as a Ventoy drive now. Isotope will not offer to flash it, because that would erase Ventoy and everything on it."
        case .contentsChanged(let label, let expected):
            return "This device reports “\(label)”, which does not look like \(expected) any more, so Isotope offers no update until you confirm what it should hold."
        }
    }

    var isVentoyLayout: Bool {
        if case .ventoyLayout = self { return true }
        return false
    }

    /// What the user can do about it.
    var guidance: String {
        switch self {
        case .ventoyLayout:
            return "Register it as a Ventoy drive instead (unregister this entry first), or erase it in Disk Utility if you want to reuse it for a flashed image."
        case .contentsChanged:
            return "Choose an image with Change Image (choosing the same one again is fine) to confirm what this device should hold, or unregister it. Nothing on it has been touched."
        }
    }
}

// MARK: - Confirmation plan (PRD F29/F30)

/// What the flash confirmation dialog spells out before a single byte is
/// written. Built on the main actor from current device state, and re-checked by
/// the engine at flash time — this is a display object, never a permission.
struct FlashPlan: Identifiable, Sendable {
    var id = UUID()
    var driveID: UUID
    var driveName: String
    var assignmentID: UUID
    var entryID: String
    var channelID: String
    var title: String
    var release: Release
    var device: FlashDevice
    var fromVersion: String?
    var toVersion: String
    var fileName: String
    var isoSizeBytes: Int64?
    /// PRD F21: no published checksum → the dialog says "unverified".
    var isVerifiable: Bool
    /// Non-nil when a gate already refuses this device; the dialog shows the
    /// reason and offers no Flash button.
    var gateFailure: FlashGateFailure?
    var localFile: URL? = nil
    /// PRD F74: set when the device's contents no longer fit its registration.
    /// Like `gateFailure`, it leaves the dialog with no Flash button.
    var hold: FlashOfferHold? = nil

    var deviceSizeBytes: Int64 { device.sizeBytes }
    var canFlash: Bool { gateFailure == nil && hold == nil }
}

// MARK: - Store surface

extension AppStore {
    // MARK: Attached devices (PRD F27)

    /// The physical device a registered flashed drive is currently attached at,
    /// matched by hardware identity rather than BSD name.
    func attachedDevice(for drive: ManagedDrive) -> FlashDevice? {
        guard drive.isFlashed else { return nil }
        return DeviceEnumerator.device(matching: drive, in: attachedDevices)
    }

    func isAttached(driveID: UUID) -> Bool { drive(id: driveID).flatMap(attachedDevice(for:)) != nil }

    /// Devices that are eligible and not already registered — the registration
    /// picker's list (PRD F28).
    func registrableDevices() -> [FlashDevice] {
        attachedDevices.filter { device in
            device.isEligibleForRegistration && !drives.contains { drive in
                DeviceEnumerator.device(matching: drive, in: [device]) != nil
            }
        }
    }

    // MARK: Contents auto-detect (PRD F40)

    /// What a stick's volume labels say it holds. Nil when nothing matches or
    /// two different entries do — a wrong preselection in a flash confirmation
    /// is worse than none, so ambiguity is reported as "unknown".
    func detectedContents(for device: FlashDevice) -> VolumeLabelMatch? {
        VolumeLabelMatcher.bestMatch(labels: device.volumeNames, in: allEntries)
    }

    /// "Ubuntu Desktop (LTS) 24.04.4" for the registration list; nil when the
    /// stick's labels say nothing recognisable.
    func detectedContentsSummary(for device: FlashDevice) -> String? {
        guard let match = detectedContents(for: device), let entry = entry(id: match.entryID)
        else { return nil }
        var parts = [entry.name]
        if let channelID = match.channelID, let channel = entry.channel(id: channelID),
           entry.channels.count > 1 {
            parts.append("(\(channel.name))")
        }
        if let version = match.version { parts.append(version.raw) }
        return parts.joined(separator: " ")
    }

    /// PRD F40 + F44, attach path: compare what a registered flashed drive
    /// *currently* looks like — its volume labels, and any version a content
    /// probe read off the mounted volume — against what it is recorded as
    /// holding.
    ///
    /// Precedence for "what version is on this stick":
    ///  1. what Isotope recorded when it flashed the stick itself — the baseline
    ///     that stands unless newer evidence appears;
    ///  2. `probedVersion`, a marker file read from the volume (F44). It wins
    ///     over the label because it is the image talking rather than a name
    ///     that may carry no version at all — Proxmox VE's label is "PVE";
    ///  3. the volume label (F40);
    ///  4. nothing, and the recorded version stands untouched.
    ///
    /// Three honest outcomes, and one non-answer: a stick whose image macOS does
    /// not mount reports no labels and no readable files at all, and silence is
    /// not evidence that the contents changed.
    @discardableResult
    func reconcileFlashedContents(driveID: UUID, labels: [String],
                                  partitionLabels: [String] = [],
                                  partitions: [PartitionInfo] = [],
                                  deviceSizeBytes: Int64 = 0,
                                  scanComplete: Bool = true,
                                  scanned: Bool = false,
                                  probedVersion: VersionToken? = nil,
                                  now: Date = Date()) -> FlashedContentsOutcome {
        guard let drive = self.drive(id: driveID), drive.isFlashed,
              let assignment = drive.singleAssignment,
              let entry = entry(id: assignment.entryID)
        else { return .noEvidence }

        // While Isotope itself is writing, verifying or finishing a flash, the
        // device is mid-change: the mount its own `remount` provokes would look
        // like a stick re-imaged elsewhere and write a history line that says
        // Isotope did not write it, moments before the real one. The download
        // phase is not skipped: the engine's second gate check relies on it.
        if flashContentsAreBeingWritten(driveID: driveID) { return .noEvidence }

        // PRD F74: a Ventoy layout is positive evidence on its own, whatever
        // the entry's label pattern says (or whether it has one), and nothing a
        // probe could read off such a stick would make a flash safe.
        //
        // `partitionLabels` are the names DiskArbitration gives every partition
        // whether or not macOS mounted it: a Ventoy stick's EFI partition
        // ("VTOYEFI") is normally never mounted, so mounted `labels` alone
        // would miss it.
        //
        // DiskArbitration names no EFI-type partition, so "VTOYEFI" is not seen
        // on a real stick; `partitions` carries the layout (a 32 MiB EFI
        // partition at the end of the device, behind a larger partition 1) for
        // that case, judged against `deviceSizeBytes`.
        let everyLabel = labels + partitionLabels.filter { !labels.contains($0) }
        let namedVentoy = VentoyLayout.looksLikeVentoy(volumeLabels: everyLabel)
        if namedVentoy || VentoyLayout.looksLikeVentoy(partitions: partitions,
                                                       deviceSizeBytes: deviceSizeBytes) {
            let shown = namedVentoy ? everyLabel : everyLabel + [VentoyLayout.structuralDescription]
            setIssue(.ventoyLayout(label: shown.joined(separator: ", "), expected: entry.name),
                     for: driveID)
            return .contentsChanged
        }
        // A Ventoy warning is retained until *positive* evidence rules Ventoy out:
        // a scan that read every partition (`scanComplete`) and found something
        // else, named or not, or a scan that read the whole device and found it
        // blank (`scanned` with no partitions). A sweep that sees nothing, only
        // part of the device, or a device that was never scanned leaves it standing.
        if driveIssues[driveID]?.isVentoyLayout == true {
            if scanComplete, !everyLabel.isEmpty || !partitions.isEmpty || scanned {
                setIssue(nil, for: driveID)
            } else {
                // Still standing: this sweep cannot say, and nothing else it saw
                // (a label that fits no record, a probe) may replace or lift it.
                return .contentsChanged
            }
        }

        // PRD F74: an entry with no pattern and no probe (a custom source) has
        // only the layout to say that the stick was reused for files.
        if entry.volumeLabelPattern(forChannel: assignment.channelID) == nil,
           entry.contentProbes(forChannel: assignment.channelID).isEmpty {
            // An incomplete scan may still show the layout from before a flash,
            // and the safety gate refuses to flash on one anyway.
            if scanComplete, assignment.installed != nil,
               let data = DataStickLayout.dataPartition(in: partitions, deviceSizeBytes: deviceSizeBytes) {
                setIssue(.contentsChanged(label: data.volumeName ?? labels.first ?? "Untitled",
                                          expected: entry.name), for: driveID)
                return .contentsChanged
            }
            // A mounted volume on a stick with no partitions may still be files,
            // so it does not take the warning back.
            if scanComplete, !partitions.isEmpty || (scanned && labels.isEmpty) || assignment.installed == nil,
               case .contentsChanged = driveIssues[driveID] {
                setIssue(nil, for: driveID)
            }
            return .noEvidence
        }

        let hasLabelEvidence = entry.volumeLabelPattern(forChannel: assignment.channelID) != nil
            && !labels.isEmpty
        guard hasLabelEvidence || probedVersion != nil else { return .noEvidence }

        var match: VolumeLabelMatch?
        if hasLabelEvidence {
            guard let found = VolumeLabelMatcher.match(labels: labels, entry: entry,
                                                       channelID: assignment.channelID) else {
                // Nothing is recorded as installed, so there is nothing for the
                // label to contradict: no warning, and none left over from an
                // earlier record the user has since dropped.
                guard assignment.installed != nil else {
                    if driveIssues[driveID] != nil, driveIssues[driveID]?.isVentoyLayout == false {
                        setIssue(nil, for: driveID)
                    }
                    return .noEvidence
                }
                setIssue(.contentsChanged(label: labels.joined(separator: ", "),
                                          expected: entry.name), for: driveID)
                return .contentsChanged
            }
            match = found
            // The stick is what it says it is again: retract any earlier warning.
            if case .contentsChanged = driveIssues[driveID] { setIssue(nil, for: driveID) }
        }

        guard let version = probedVersion ?? match?.version,
              version != assignment.installed?.version else { return .unchanged }
        var updated = drive
        guard let index = updated.assignments.firstIndex(where: { $0.id == assignment.id })
        else { return .unchanged }
        let previous = assignment.installed?.version?.raw ?? "nothing recorded"
        // The label is the more descriptive name when there is one; the probe
        // path records the file it read from instead, so history says where the
        // version came from.
        let source = match?.label ?? labels.first ?? "\(entry.name) volume contents"
        updated.assignments[index].installed = InstalledISO(fileName: source, version: version,
                                                            placedByApp: false, updatedAt: now)
        updateDrive(updated)
        appendHistory(HistoryEvent(date: now, driveID: driveID, driveName: drive.displayName,
                                   entryID: assignment.entryID, channelID: assignment.channelID,
                                   fileName: source, version: version, outcome: .succeeded,
                                   message: "“\(drive.displayName)” now reports \(entry.name) \(version.raw) (was \(previous)); Isotope did not write it."))
        return .versionUpdated(version)
    }

    /// PRD F44: the version a flashed drive's own marker files report, or nil
    /// when the entry declares no probes, nothing is mounted, or nothing parses.
    func probedVersion(for drive: ManagedDrive, device: FlashDevice) -> VersionToken? {
        guard drive.isFlashed, let assignment = drive.singleAssignment,
              let entry = entry(id: assignment.entryID) else { return nil }
        let probes = entry.contentProbes(forChannel: assignment.channelID)
        return VolumeContentProbe.version(probes: probes, volumes: device.volumeMountPoints)
    }

    /// PRD F74: whether Isotope itself is in the middle of replacing the
    /// device's contents (writing, reading back, or finishing), as opposed to
    /// downloading the image or waiting for the confirmation to be used.
    func flashContentsAreBeingWritten(driveID: UUID) -> Bool {
        operations.contains { operation in
            guard operation.driveID == driveID else { return false }
            switch operation.phase {
            case .flashing, .verifyingDevice, .finishing: return true
            default: return false
            }
        }
    }

    /// Re-runs the attach-time check against the device as it is attached right
    /// now, for when the record changed rather than the stick.
    func recheckFlashedContents(driveID: UUID) {
        guard let drive = drive(id: driveID), let device = attachedDevice(for: drive) else { return }
        reconcileFlashedContents(driveID: driveID, labels: device.volumeNames,
                                 partitionLabels: device.partitionLabels,
                                 partitions: device.partitions,
                                 deviceSizeBytes: device.sizeBytes,
                                 scanComplete: device.partitionsReadable,
                                 scanned: device.partitionsScanned,
                                 probedVersion: probedVersion(for: drive, device: device))
    }

    /// PRD F74: whether a registered flashed drive may be offered a flash right
    /// now. Nil means "yes, as before". Derived from the attached device's
    /// labels and the F40 issue, never stored, so nothing is persisted and a
    /// stale answer cannot outlive the stick.
    ///
    /// The "contents changed" hold applies only when something is recorded as
    /// installed — that is what a flash *update* would overwrite. A registration
    /// that has never been flashed has no record to contradict, so its first
    /// flash is still offered (the confirmation names the device either way).
    ///
    /// `ignoringFlashInFlight` is for the engine's own re-check: a contents
    /// warning is hidden while Isotope's flash is running because that flash
    /// replaces the contents, but a warning that appears *after* the user
    /// confirmed is exactly what that re-check is for.
    func flashOfferHold(for drive: ManagedDrive, ignoringFlashInFlight: Bool = false) -> FlashOfferHold? {
        guard drive.isFlashed, let device = attachedDevice(for: drive) else { return nil }
        // A Ventoy warning that was raised stays a Ventoy hold until positive
        // non-Ventoy evidence clears it (`reconcileFlashedContents`), so one
        // sweep that sees no labels cannot demote it to a hold the user can
        // answer with Change Image, or drop it altogether.
        if device.looksLikeVentoy || driveIssues[drive.id]?.isVentoyLayout == true {
            return .ventoyLayout(deviceName: device.displayName)
        }
        // `visibleIssue`, not `driveIssues`: while Isotope's own flash is
        // replacing those contents the warning is moot, and so is the hold.
        let issue = ignoringFlashInFlight ? driveIssues[drive.id] : visibleIssue(for: drive)
        guard case .contentsChanged(let label, let expected)? = issue,
              drive.singleAssignment?.installed != nil else { return nil }
        return .contentsChanged(label: label, expected: expected)
    }

    // MARK: Registration (PRD F28)

    @discardableResult
    func registerFlashedDrive(device: FlashDevice, entryID: String, channelID: String,
                              detected: VolumeLabelMatch? = nil) throws
        -> ManagedDrive {
        if let failure = FlashSafetyGate.evaluate(device: device.gateDescription(), isoSizeBytes: nil) {
            throw FlashRegistrationError.ineligible(failure)
        }
        guard let hardwareID = device.hardwareID else {
            throw FlashRegistrationError.noHardwareIdentity(device.displayName)
        }
        if let existing = drives.first(where: {
            DeviceEnumerator.device(matching: $0, in: [device]) != nil
        }) {
            throw FlashRegistrationError.alreadyRegistered(existing.displayName)
        }
        let drive = flashedDriveRecord(device: device, hardwareID: hardwareID, entryID: entryID,
                                       channelID: channelID, detected: detected)
        addDrive(drive)
        return drive
    }

    /// The record registration would store for `device`, without storing it, so
    /// a caller can ask the identity questions before anything is registered.
    func flashedDriveRecord(device: FlashDevice, hardwareID: HardwareID, entryID: String,
                            channelID: String, detected: VolumeLabelMatch? = nil) -> ManagedDrive {
        // PRD F40: when the stick's label already identifies this image, record
        // it as installed rather than starting the drive at "never flashed".
        // `placedByApp: false` — Isotope did not write it, it only recognised it.
        let installed = detected.flatMap { match -> InstalledISO? in
            guard match.entryID == entryID else { return nil }
            return InstalledISO(fileName: match.label, version: match.version, placedByApp: false)
        }
        return ManagedDrive(volumeUUID: device.volumeUUIDs.first ?? "",
                            displayName: device.displayName,
                            bookmark: Data(),           // PRD F28: no folder, no bookmark
                            assignments: [Assignment(entryID: entryID, channelID: channelID,
                                                     installed: installed)],
                            lastSeenAt: Date(),
                            capacityBytes: device.sizeBytes,
                            kind: .flashed,
                            hardwareID: hardwareID,
                            lastBSDName: device.bsdName)
    }

    /// PRD F26: a flashed drive holds one image, so changing it replaces the
    /// assignment rather than adding a second one.
    ///
    /// PRD F74: this is also how the user answers a "contents changed" warning.
    /// Choosing the image the drive is already recorded as holding, while its
    /// flash offer is held back for changed contents, drops the stale record
    /// ("Never flashed") instead of being a no-op; choosing a different image
    /// replaces the record as always, and the device is re-checked against it.
    /// A Ventoy layout is not something the user can answer away.
    func setFlashedAssignment(entryID: String, channelID: String, on driveID: UUID) {
        guard var drive = drive(id: driveID), drive.isFlashed else { return }
        let same = drive.assignments.first?.entryID == entryID
            && drive.assignments.first?.channelID == channelID
        if same {
            guard case .contentsChanged? = flashOfferHold(for: drive),
                  !drive.assignments.isEmpty else { return }
            drive.assignments[0].installed = nil
            updateDrive(drive)
            // The warning was about the record just dropped; it must not come
            // back on the next sweep (it cannot: nothing is recorded now).
            setIssue(nil, for: driveID)
            return
        }
        drive.assignments = [Assignment(entryID: entryID, channelID: channelID)]
        drive.enforceAssignmentInvariant()
        updateDrive(drive)
        if driveIssues[driveID]?.isVentoyLayout == false { setIssue(nil, for: driveID) }
        recheckFlashedContents(driveID: driveID)
    }

    /// Entries a flashed drive may be assigned (PRD F32).
    var flashableEntries: [CatalogEntry] { FlashEligibility.flashableEntries(allEntries) }

    // MARK: Plans

    /// Builds the confirmation plan for a flashed drive's single assignment.
    /// Nil when the drive is not flashed, has no assignment, no resolved release
    /// or is not currently attached.
    func flashPlan(driveID: UUID) -> FlashPlan? {
        guard let drive = drive(id: driveID), drive.isFlashed,
              let assignment = drive.singleAssignment,
              let release = release(for: assignment),
              let device = attachedDevice(for: drive) else { return nil }
        let entry = entry(id: assignment.entryID)
        let channel = entry?.channel(id: assignment.channelID)
        guard channel?.provider.isFlashable != false else { return nil }
        let sizeBytes = release.sizeBytes
        return FlashPlan(driveID: drive.id,
                         driveName: drive.displayName,
                         assignmentID: assignment.id,
                         entryID: assignment.entryID,
                         channelID: assignment.channelID,
                         title: title(for: assignment),
                         release: release,
                         device: device,
                         fromVersion: assignment.installed?.displayVersion,
                         toVersion: release.displayVersion,
                         fileName: DownloadArtifact.placedFileName(for: release) ?? release.fileName,
                         isoSizeBytes: sizeBytes,
                         isVerifiable: release.isVerifiable,
                         gateFailure: FlashSafetyGate.evaluate(device: device.gateDescription(),
                                                               isoSizeBytes: sizeBytes),
                         hold: flashOfferHold(for: drive))
    }

    /// PRD F30: this is only ever called from the confirmation dialog's own
    /// button. There is no code path that flashes without it.
    ///
    /// Returns why nothing was started when the plan, or the state it was built
    /// from, no longer allows it, or a Ventoy read has the disk, so the sheet can
    /// say so. Nil means the flash was handed on (or there is no engine to hand it to).
    @discardableResult
    func startFlash(_ plan: FlashPlan, verify: Bool) -> String? {
        if let reason = flashStartRefusal(plan) { return reason }
        // Without a USB identity there is nothing to hold the stick to.
        guard let hardwareID = plan.device.hardwareID else {
            return "“\(plan.device.displayName)” does not report a USB identity, so Isotope cannot tell it from another device at the same address. Nothing was written."
        }
        let request = FlashRequest(driveID: plan.driveID, driveName: plan.driveName,
                                   assignmentID: plan.assignmentID, entryID: plan.entryID,
                                   channelID: plan.channelID, title: plan.title,
                                   release: plan.release, bsdName: plan.device.bsdName,
                                   deviceName: plan.device.displayName,
                                   verifyAfterWrite: verify, localFile: plan.localFile,
                                   expectedHardwareID: hardwareID,
                                   expectedSizeBytes: plan.device.sizeBytes,
                                   expectedRegistryID: plan.device.registryID,
                                   confirmedDevice: plan.device.partitionsScanned && plan.device.partitionsReadable
                                       ? plan.device.gateDescription() : nil)
        // PRD F76: the check and the admission are one synchronous step.
        if let refusal = admitFlash(request, hardwareID: hardwareID,
                                    sizeBytes: plan.device.sizeBytes) { return refusal }
        let engine = flashEngine
        launchAdmitted([request.id], work: engine.map { engine in { await engine.enqueue(request) } })
        return nil
    }

    /// Why a confirmed plan may no longer start, from the plan and the store's
    /// current state; nil when it may. Has no side effects.
    func flashStartRefusal(_ plan: FlashPlan) -> String? {
        if let failure = plan.gateFailure { return failure.reason }
        if let hold = plan.hold { return hold.reason }
        // PRD F74: the plan is a display object that may be minutes old, and the
        // stick may have been swapped or re-labelled since it was built. A
        // local-file flash is the user naming both the file and the device, so
        // only the engine's own gates (which include the Ventoy layout) apply.
        if plan.localFile == nil, let drive = drive(id: plan.driveID),
           let hold = flashOfferHold(for: drive) { return hold.reason }
        // The same stick that was confirmed must still be the one behind that
        // BSD name: a BSD name is reassigned freely, and a swap during the
        // confirmation would otherwise erase the other stick (the engine checks
        // again with a fresh enumeration, and a third time after the prompt).
        if let drive = drive(id: plan.driveID) {
            return flashIdentityRefusal(plan, for: drive)
        }
        return nil
    }

    /// Whether `drive`, as the store sees it attached right now, is the device
    /// at the plan's BSD name with the plan's identity.
    func flashIdentityRefusal(_ plan: FlashPlan, for drive: ManagedDrive) -> String? {
        guard let current = attachedDevice(for: drive), current.bsdName == plan.device.bsdName,
              current.hardwareID == plan.device.hardwareID else {
            return "“\(plan.device.displayName)” is not the device you confirmed any more. Nothing was written. Check the device and confirm again."
        }
        guard FlashDeviceDescription.isSameAttachment(confirmed: plan.device.registryID, now: current.registryID) else {
            return FlashError.deviceReconnected(deviceName: plan.device.displayName).errorDescription
        }
        return nil
    }

    /// PRD F74: why a flash that was confirmed some time ago should no longer
    /// go ahead, from the store's current state; nil when nothing has changed.
    /// The engine asks at its second gate check, after the download.
    func flashOfferWithdrawnReason(driveID: UUID) -> String? {
        guard let drive = drive(id: driveID) else { return nil }
        return flashOfferHold(for: drive, ignoringFlashInFlight: true)?.reason
    }

    func noteDeviceListChangeForFlashes() {
        for (id, disk) in flashTargetDisks where !attachedDevices.contains(where: { $0.bsdName == disk }) {
            flashTargetsDetached.insert(id)
        }
    }

    // MARK: Engine callbacks

    /// The image of a paused flash has arrived, because the pause came as the
    /// download ended. Its row stays "Paused", with Resume.
    func holdPausedFlash(id: UUID) {
        mutateFlashOperation(id: id) { operation in
            operation.isHeldAfterDownload = true
            operation.phase = .downloading
            operation.isPaused = true
            operation.completedBytes = operation.totalBytes ?? operation.completedBytes
            operation.bytesPerSecond = nil
            operation.eta = nil
            operation.serverHost = nil
        }
    }

    func beginFlashOperation(for request: FlashRequest) {
        let state = UpdateOperationState(
            id: request.id, driveID: request.driveID, driveName: request.driveName,
            assignmentID: request.assignmentID, entryID: request.entryID,
            channelID: request.channelID, title: request.title,
            fileName: DownloadArtifact.placedFileName(for: request.release) ?? request.release.fileName,
            version: request.release.version.raw,
            totalBytes: request.release.sizeBytes)
        operations.removeAll {
            $0.id == request.id || $0.failedDownload != nil && $0.assignmentID == request.assignmentID
        }
        operations.append(state)
        drivesWithOperationsInFlight.insert(request.driveID)
        admittedOperations[request.id] = nil     // PRD F76: in flight now
        flashTargetDisks[request.id] = request.bsdName
        flashEjectOffers.remove(request.driveID)
        flashEjectFailures[request.driveID] = nil
    }

    /// Terminal step of a flash: drive record, history, in-flight flag,
    /// notification, eject offer (DESIGN §9 steps 7–8).
    func finishFlashOperation(request: FlashRequest, result: FlashOutcome) {
        flashTargetDisks[request.id] = nil
        flashTargetsDetached.remove(request.id)
        // Read before `applyFlashResult` records the image.
        let placement: PlacementKind = drive(id: request.driveID)?.singleAssignment?.installed == nil
            ? .flashed : .updated
        var event: HistoryEvent
        switch result {
        case .success(let flashed):
            mutateFlashOperation(id: request.id) { operation in
                operation.phase = .completed
                operation.finishedAt = Date()
                operation.completedBytes = flashed.sizeBytes
                operation.totalBytes = flashed.sizeBytes
                operation.bytesPerSecond = nil
                operation.eta = nil
            }
            applyFlashResult(flashed, request: request)
            // The partial file its offer was for is gone.
            if request.localFile == nil, let key = UpdateEngine.cacheKey(for: request.release) {
                interruptedDownloads.removeAll { $0.id == key }
            }
            refreshInterruptedDownloads()
            let verified = flashed.verified ? " (verified)" : ""
            // PRD F73: name the mirror when one was used.
            let mirror = flashed.mirrorHost.map { " · downloaded from \($0)" } ?? ""
            event = HistoryEvent(driveID: request.driveID, driveName: request.driveName,
                                 entryID: request.entryID, channelID: request.channelID,
                                 fileName: flashed.fileName, version: flashed.version,
                                 outcome: .succeeded,
                                 message: "\(request.title) \(flashed.version.raw) \(placement.rawValue) “\(request.deviceName)”\(verified)\(mirror)")
            // PRD F23: offer the eject now that nothing is in flight.
            flashEjectOffers.insert(request.driveID)
        case .failure(let error):
            let cancelled = error.isCancellation
            var isDownloadFailure = false
            if request.localFile == nil, case .downloadFailed = error { isDownloadFailure = true }
            mutateFlashOperation(id: request.id) { operation in
                operation.phase = cancelled ? .cancelled
                    : .failed(error.errorDescription ?? "The flash failed.")
                operation.finishedAt = Date()
                if isDownloadFailure { operation.failedDownload = .init(confirmed: nil) }
            }
            refreshInterruptedDownloads()
            if error.leavesDeviceUndefined {
                markFlashFailure(driveID: request.driveID,
                                 reason: error.errorDescription ?? "the flash did not finish")
            }
            event = HistoryEvent(driveID: request.driveID, driveName: request.driveName,
                                 entryID: request.entryID, channelID: request.channelID,
                                 fileName: DownloadArtifact.placedFileName(for: request.release)
                                     ?? request.release.fileName,
                                 version: request.release.version,
                                 outcome: cancelled ? .cancelled : .failed,
                                 message: error.errorDescription)
        }
        appendHistory(event)
        releaseFlashInFlight(driveID: request.driveID)
        notifyFlashCompletion(request: request, result: result, placement: placement)
    }

    /// PRD F27/F29: the fresh volume UUID is recorded for display, the
    /// assignment is marked installed, and any previous failure state clears.
    private func applyFlashResult(_ flashed: FlashedImage, request: FlashRequest) {
        guard var drive = drive(id: request.driveID) else { return }
        if request.localFile != nil {
            drive.assignments = [Assignment(id: request.assignmentID, entryID: request.entryID,
                                            channelID: request.channelID, updatePolicy: .keepAsIs)]
        }
        guard let index = drive.assignments.firstIndex(where: { $0.id == request.assignmentID })
        else { return }
        drive.assignments[index].installed = InstalledISO(fileName: flashed.fileName,
                                                          version: flashed.version,
                                                          placedByApp: true,
                                                          updatedAt: Date())
        if let uuid = flashed.volumeUUID { drive.volumeUUID = uuid }
        drive.lastBSDName = request.bsdName
        drive.lastSeenAt = Date()
        drive.flashFailure = nil
        updateDrive(drive)
        // Isotope just wrote this image, so an earlier "contents changed"
        // warning no longer applies; the re-attach check raises it again if
        // the new label still does not match.
        if case .contentsChanged = driveIssues[request.driveID] { setIssue(nil, for: request.driveID) }
    }

    /// DESIGN §9: a half-written stick stays flagged until a flash succeeds.
    func markFlashFailure(driveID: UUID, reason: String) {
        guard var drive = drive(id: driveID), drive.isFlashed else { return }
        drive.flashFailure = FlashFailure(reason: reason)
        updateDrive(drive)
    }

    func clearFlashEjectOffer(driveID: UUID) { flashEjectOffers.remove(driveID) }

    /// PRD F23 for flashed drives: `diskutil eject`, since there may be no
    /// mounted volume to unmount at all.
    func ejectFlashedDrive(driveID: UUID) {
        guard let drive = drive(id: driveID), !hasOperationsInFlight(drive), !ejectingDrives.contains(driveID),
              let device = attachedDevice(for: drive) else { return }
        flashEjectOffers.remove(driveID)
        flashEjectFailures[driveID] = nil
        ejectingDrives.insert(driveID)
        let eject = ejectDevice
        Task {
            do {
                try await Task.detached { try eject(device.bsdName) }.value
            } catch {
                if isAttached(driveID: driveID) {
                    flashEjectFailures[driveID] = "\(error.localizedDescription) Don’t unplug it yet: close what is using it and try again."
                }
            }
            ejectingDrives.remove(driveID)
        }
    }

    private func releaseFlashInFlight(driveID: UUID) {
        let stillBusy = operations.contains { $0.driveID == driveID && $0.isActive }
        if !stillBusy { drivesWithOperationsInFlight.remove(driveID) }
    }

    private func notifyFlashCompletion(request: FlashRequest, result: FlashOutcome,
                                       placement: PlacementKind) {
        guard settings.notificationsEnabled, !NSApplication.shared.isActive else { return }
        let service = notifications
        switch result {
        case .success:
            Task { await service.postOperationFinished(title: request.title,
                                                       driveName: request.driveName,
                                                       succeeded: true, placement: placement,
                                                       message: nil) }
        case .failure(let error):
            guard !error.isCancellation else { return }
            Task { await service.postOperationFinished(title: request.title,
                                                       driveName: request.driveName,
                                                       succeeded: false, placement: placement,
                                                       message: error.errorDescription) }
        }
    }

    private func mutateFlashOperation(id: UUID, _ body: (inout UpdateOperationState) -> Void) {
        guard let index = operations.firstIndex(where: { $0.id == id }) else { return }
        body(&operations[index])
    }
}
