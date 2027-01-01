import Foundation
import IsotopeCore

/// PRD F4 and friends: something about a registered drive needs the user's attention.
enum DriveIssue: Equatable, Sendable {
    /// A volume mounted where this drive's bookmark points, but its UUID differs —
    /// the stick was reformatted or replaced (PRD F4).
    case changed(volumeName: String, foundUUID: String?)
    /// The drive is mounted but its ISO folder could not be read.
    case unreadable(String)
    /// PRD F40: a registered *flashed* stick whose volume label no longer looks
    /// like the image it is recorded as holding — it was re-flashed elsewhere.
    case contentsChanged(label: String, expected: String)
    /// PRD F74: the device carries a Ventoy layout (by name or by partition
    /// structure). `label` says what was seen. Not persisted: `driveIssues` lives
    /// in memory and is rebuilt on every attach sweep.
    case ventoyLayout(label: String, expected: String)

    /// PRD F74: the warning is about a Ventoy layout rather than a label that
    /// stopped fitting a record.
    var isVentoyLayout: Bool {
        if case .ventoyLayout = self { return true }
        return false
    }

    var message: String {
        switch self {
        case .changed(let name, let found):
            let identity = found.map { "now identifies as \($0)" } ?? "no longer reports a volume UUID"
            return "The volume “\(name)” \(identity), which does not match this registration. It was probably reformatted or replaced. Unregister this drive and register it again. No files were touched."
        case .unreadable(let detail):
            return detail
        case .ventoyLayout(let label, let expected):
            return "This device is now set up as a Ventoy drive (\(label)), not \(expected). Isotope will not offer to flash it, because that would erase Ventoy and everything on it. Unregister it and register it as a Ventoy drive instead. Nothing on it has been touched."
        case .contentsChanged(let label, let expected):
            return "This device now reports the volume “\(label)”, which does not look like \(expected). It was probably written with something else, so Isotope offers no update for it. Choose the image it should hold with Change Image (the same one is fine) or unregister it. Nothing on it has been touched."
        }
    }
}

/// The dot next to a drive in the sidebar and list (DESIGN §5, PRD F2/F42).
///
/// PRD F42 fixes what the dot means: **grey is strictly "not connected"**. A
/// connected drive is orange when something is stale and green otherwise —
/// including the states that used to fall through to grey: no assignments yet,
/// nothing checked yet, an installed filename with no comparable version.
enum DriveStatus: Equatable {
    case disconnected
    case needsAttention
    case upToDate
    case pending(PendingWork)
    /// Connected, nothing stale, but at least one assignment could not be
    /// compared (never checked, or an unrecognised installed version) or there
    /// is nothing assigned at all. Green, with its own wording (PRD F42).
    case unknown

    var summary: String {
        switch self {
        case .disconnected: return "Not connected"
        case .needsAttention: return "Needs attention"
        case .upToDate: return "Up to date"
        case .pending(let work): return work.summary
        case .unknown: return "Nothing to update"
        }
    }
}

enum DriveRegistrationError: LocalizedError, Equatable {
    case alreadyRegistered(String)
    /// PRD F88: the entry to carry over is gone, connected, busy or another stick's.
    case cannotCarryOver
    case noVolumeUUID(String)
    case unreadable(String)

    var errorDescription: String? {
        switch self {
        case .alreadyRegistered(let name):
            return "“\(name)” is already registered. Select it in the sidebar to change its assignments."
        case .cannotCarryOver:
            return "The earlier entry can't be carried over any more. Choose the volume again."
        case .noVolumeUUID(let name):
            return DriveAccessError.noVolumeUUID(name).errorDescription
        case .unreadable(let detail):
            return "The volume could not be read: \(detail)"
        }
    }
}

// MARK: - Drive registration, connection state, scanning

extension AppStore {
    // MARK: Derived

    func drive(id: UUID) -> ManagedDrive? { drives.first { $0.id == id } }

    func volumeInfo(for drive: ManagedDrive) -> VolumeInfo? { connectedVolumes[drive.volumeUUID] }

    /// PRD F27: a flashed drive is "connected" when its *device* is attached —
    /// there may be no mounted volume at all (a freshly flashed Linux image
    /// often exposes nothing macOS mounts).
    func isConnected(_ drive: ManagedDrive) -> Bool {
        switch drive.kind {
        case .ventoy: return connectedVolumes[drive.volumeUUID] != nil
        case .flashed: return attachedDevice(for: drive) != nil
        }
    }

    /// The issue worth showing for a drive right now. A "contents changed"
    /// warning (PRD F40) is moot while Isotope is downloading or flashing the
    /// image that will replace those contents, so it is held back until the
    /// flash ends and the stick is re-checked.
    func visibleIssue(for drive: ManagedDrive) -> DriveIssue? {
        guard let issue = driveIssues[drive.id] else { return nil }
        if case .contentsChanged = issue, isBusyWithOperations(drive) { return nil }
        return issue
    }

    func status(of drive: ManagedDrive) -> DriveStatus {
        if visibleIssue(for: drive) != nil { return .needsAttention }
        // DESIGN §9: a half-written stick is an attention case, not an update.
        if drive.flashFailure != nil { return .needsAttention }
        guard isConnected(drive) else { return .disconnected }
        let work = pendingWork(on: drive)
        if !work.isEmpty { return .pending(work) }
        // PRD F42: from here on the drive is connected with nothing stale, so
        // the dot is green either way. `.upToDate` is claimed only when every
        // assignment was actually compared; the rest — no assignments yet, a
        // channel that has not been checked, an installed file whose version
        // could not be parsed — report `.unknown`, which is *also* green.
        // Neither may ever be grey: grey means unplugged.
        guard !drive.assignments.isEmpty else { return .unknown }
        let comparable = drive.assignments.allSatisfy { staleness(of: $0, on: drive) != .unknown }
        return comparable ? .upToDate : .unknown
    }

    /// PRD F23 / F5: destructive-ish actions wait for the pipeline to settle.
    ///
    /// Also true while a Ventoy version read holds this drive's disk open
    /// (PRD F76), so eject, delete, copy and flash refuse to start on it, through
    /// whichever registration of the physical disk they come from.
    func hasOperationsInFlight(_ drive: ManagedDrive) -> Bool {
        isBusyWithOperations(drive) || isVentoyReadHolding(drive)
    }

    /// An update, copy or flash is running on this drive; nothing else counts.
    func isBusyWithOperations(_ drive: ManagedDrive) -> Bool {
        drivesWithOperationsInFlight.contains(drive.id)
    }

    /// Why a drive cannot be touched right now, for help text.
    func busyReason(for drive: ManagedDrive) -> String {
        isVentoyReadHolding(drive) && !isBusyWithOperations(drive)
            ? Self.ventoyReadHoldReason : "Wait for the drive's updates to finish"
    }

    /// Entry + channel pairs a drive is assigned, for targeted catalog checks.
    func channelJobs(for drive: ManagedDrive) -> [(key: ReleaseKey, config: ProviderConfig)] {
        drive.assignments.compactMap { assignment in
            guard let entry = entry(id: assignment.entryID),
                  let channel = entry.channel(id: assignment.channelID) else { return nil }
            return (assignment.releaseKey, channel.provider)
        }
    }

    /// True when any of this drive's channels has no cached release, or one
    /// older than `maxAge` (DESIGN §4.3: check on mount only if the cache is stale).
    func releaseCacheIsStale(for drive: ManagedDrive, maxAge: TimeInterval = AppStore.releaseCacheMaxAge,
                             now: Date = Date()) -> Bool {
        drive.assignments.contains { assignment in
            guard let cached = release(for: assignment) else { return true }
            return now.timeIntervalSince(cached.checkedAt) > maxAge
        }
    }

    // MARK: Registration (PRD F1)

    /// Registers a mounted volume. `url` must come from the open panel so the
    /// sandbox grants a security-scoped bookmark (PRD N2).
    @discardableResult
    func registerDrive(at url: URL, carryingOver earlierID: UUID? = nil) throws -> ManagedDrive {
        let (info, volumeUUID) = try registrableVolume(at: url)
        let bookmark: Data
        do {
            bookmark = try driveProbe.bookmark(url)
        } catch {
            throw DriveRegistrationError.unreadable(error.localizedDescription)
        }
        let stick = stickIdentity(forVolumeUUID: volumeUUID)
        if let earlierID {
            return try carryOver(earlierID, to: info, volumeUUID: volumeUUID, bookmark: bookmark, stick: stick)
        }
        let drive = ManagedDrive(volumeUUID: volumeUUID,
                                 displayName: info.name,
                                 bookmark: bookmark,
                                 lastSeenAt: Date(),
                                 capacityBytes: info.capacityBytes,
                                 stick: stick)
        addDrive(drive)
        connectedVolumes[volumeUUID] = info
        return drive
    }

    /// PRD F81: whether the volume about to be registered sits on a Ventoy
    /// device, from the device list alone (nothing is opened or read). Throws
    /// what `registerDrive` would, so no one is warned about a volume that
    /// cannot be registered anyway.
    func ventoyCheck(forVolumeAt url: URL) throws -> VentoyRegistrationCheck {
        let (info, volumeUUID) = try registrableVolume(at: url)
        let evidence = attachedDevices.filter { device in
            device.volumeUUIDs.contains { $0.caseInsensitiveCompare(volumeUUID) == .orderedSame }
        }.map { device in
            VentoyEvidence(volumeLabels: device.allVolumeLabels, partitions: device.partitions,
                           deviceSizeBytes: device.sizeBytes,
                           partitionsComplete: device.partitionsScanned && device.partitionsReadable)
        }
        return VentoyRegistrationCheck(volumeName: info.name, volumeUUID: volumeUUID,
                                       presence: VentoyLayout.presence(across: evidence))
    }

    private func registrableVolume(at url: URL) throws -> (info: VolumeInfo, volumeUUID: String) {
        let info: VolumeInfo
        do {
            info = try driveProbe.info(url)
        } catch {
            throw DriveRegistrationError.unreadable(error.localizedDescription)
        }
        guard let volumeUUID = info.volumeUUID, !volumeUUID.isEmpty else {
            throw DriveRegistrationError.noVolumeUUID(info.name)
        }
        if let existing = drives.first(where: { $0.volumeUUID == volumeUUID }) {
            throw DriveRegistrationError.alreadyRegistered(existing.displayName)
        }
        return (info, volumeUUID)
    }

    /// PRD F5 / F23: why `drive` cannot be unregistered right now, or nil
    /// when it can. The settings sheet and the sidebar menu both show this
    /// next to the disabled Unregister, so it is never greyed out silently.
    func unregisterBlocker(for drive: ManagedDrive) -> String? {
        guard isBusyWithOperations(drive) else {
            if isVentoyReadHolding(drive) { return Self.ventoyReadHoldReason + "." }
            return isStarting(drive) ? Self.admissionPendingReason + "." : nil
        }
        let active = operations.filter { $0.driveID == drive.id && $0.isActive }
        if active.contains(where: \.isPaused) {
            return "A paused download for this drive is still queued. Resume or cancel it in Activity, then unregister."
        }
        if drive.isFlashed {
            return "Wait for this drive's download and flash to finish, or cancel them in Activity."
        }
        return "Wait for this drive's downloads and updates to finish, or cancel them in Activity."
    }

    /// PRD F5: stops tracking. Files on the drive are never touched. Refused
    /// (returns false) while an operation for the drive is in flight or about to
    /// start (PRD F23), or a Ventoy read holds its disk (PRD F76): the same rule
    /// the buttons follow, so a confirmation that was left open while a new
    /// update started cannot pull the drive out from under it.
    @discardableResult
    func unregisterDrive(id: UUID) -> Bool {
        if let drive = drive(id: id), unregisterBlocker(for: drive) != nil { return false }
        forgetDrive(id: id)
        return true
    }

    /// Drops the registration and everything kept in memory about it, without
    /// asking whether it may. For `unregisterDrive`, and for a local flash that
    /// was refused in the same step that registered its device.
    func forgetDrive(id: UUID) {
        forgetWindowsBuildAttempts(on: id)
        removeDrive(id: id)
        driveIssues[id] = nil
        unknownISOFiles[id] = nil
        detectedISOsByDrive[id] = nil
        isoSizes[id] = nil
        lastScanAt[id] = nil
        isScanning.remove(id)
        pruneVentoyVersions()
        flashEjectOffers.remove(id)
        flashEjectFailures[id] = nil
        if selection == .drive(id) { selection = .drives }
    }

    // MARK: Connection state (PRD F2/F3)

    func markConnected(_ drive: ManagedDrive, info: VolumeInfo, at date: Date = Date()) {
        connectedVolumes[drive.volumeUUID] = info
        driveIssues[drive.id] = nil
        // A reconnect is the natural moment to retry anything that could not be
        // read last time — an inspection interrupted by an unplug (PRD F43
        // addendum) should not leave that file unreadable forever.
        forgetWindowsBuildAttempts(on: drive.id)
        var updated = drive
        updated.lastSeenAt = date
        updated.capacityBytes = info.capacityBytes ?? drive.capacityBytes
        // A renamed stick keeps its identity (the UUID) but shows its new name.
        if !info.name.isEmpty { updated.volumeName = info.name }
        if let stick = stickIdentity(forVolumeUUID: drive.volumeUUID), mayReplace(drive.stick, with: stick) {
            updated.stick = stick
        }
        updateDrive(updated)
    }

    func markDisconnected(volumeUUID: String) {
        connectedVolumes[volumeUUID] = nil
        for drive in drives where drive.volumeUUID == volumeUUID {
            isScanning.remove(drive.id)
        }
    }

    func setIssue(_ issue: DriveIssue?, for driveID: UUID) {
        driveIssues[driveID] = issue
    }

    // MARK: Scan & reconcile (PRD F7)

    /// Flattens a drive's assignments into the pure reconciler's input.
    func reconcileInputs(for drive: ManagedDrive) -> [ReconcileInput] {
        drive.assignments.map { assignment in
            let channel = entry(id: assignment.entryID)?.channel(id: assignment.channelID)
            let cached = release(for: assignment)
            return ReconcileInput(assignmentID: assignment.id,
                                  fileNamePattern: channel?.provider.fileNamePattern,
                                  releaseFileName: cached?.fileName,
                                  releaseVersion: cached?.version,
                                  installed: assignment.installed,
                                  isPinned: assignment.isPinned)
        }
    }

    /// Reads the drive's ISO folder and reconciles it against the assignments.
    /// Returns nil when the drive is not mounted or its folder cannot be read
    /// (the issue is recorded on the drive instead).
    @discardableResult
    func scanAndReconcile(driveID: UUID, now: Date = Date()) -> ReconcileResult? {
        // A flashed drive has no ISO folder to scan: the device *is* the image,
        // and what is installed on it is only ever what Isotope wrote (PRD F26).
        guard let drive = drive(id: driveID), !drive.isFlashed, isConnected(drive) else { return nil }
        isScanning.insert(driveID)
        defer { isScanning.remove(driveID) }
        refreshVolumeInfo(driveID: driveID)
        let fileNames: [String]
        do {
            fileNames = try driveProbe.listISOs(drive.bookmark, drive.isoFolder)
        } catch {
            setIssue(.unreadable(FolderReadFailure.message(for: error)), for: driveID)
            return nil
        }
        if case .unreadable = driveIssues[driveID] { setIssue(nil, for: driveID) }
        let result = DriveReconciler.reconcile(fileNames: fileNames,
                                               assignments: reconcileInputs(for: drive),
                                               now: now)
        apply(result, to: driveID)
        // Phase 4: a tracked ISO that disappeared is worth a history line (F24).
        recordReconcileHistory(result, driveID: driveID)
        // PRD F43 addendum: Windows media names its feature release and not its
        // build, so anything newly found here still has to be opened to say
        // which 25H2 it is. Runs on its own, after the scan has settled.
        refreshWindowsBuilds(driveID: driveID)
        return result
    }

    /// Re-reads a connected volume's metadata, so the free space shown follows
    /// what is on the drive. Kept as it was when the volume can't be read or a
    /// different one now sits at that path; so is free space that the new
    /// reading lacks.
    func refreshVolumeInfo(driveID: UUID) {
        guard let drive = drive(id: driveID), !drive.isFlashed,
              let known = connectedVolumes[drive.volumeUUID] else { return }
        var url = known.url
        // A URL keeps the resource values it has already read.
        url.removeAllCachedResourceValues()
        guard var info = try? driveProbe.info(url), info.volumeUUID == drive.volumeUUID else { return }
        info.availableBytes = info.availableBytes ?? known.availableBytes
        connectedVolumes[drive.volumeUUID] = info
    }

    /// Writes a reconcile result back onto the drive's assignments.
    func apply(_ result: ReconcileResult, to driveID: UUID) {
        guard var drive = drive(id: driveID) else { return }
        for outcome in result.outcomes {
            guard let index = drive.assignments.firstIndex(where: { $0.id == outcome.assignmentID })
            else { continue }
            drive.assignments[index].installed = outcome.installed
        }
        drive.lastSeenAt = result.scannedAt
        updateDrive(drive)
        unknownISOFiles[driveID] = result.unknownFiles
        refreshDetectedISOs(driveID: driveID)
        lastScanAt[driveID] = result.scannedAt
        // PRD F60: sizes come from the same scan, so what the rows show is
        // always what the last listing actually saw.
        isoSizes[driveID] = driveProbe.isoSizes(drive.bookmark, drive.isoFolder)
    }

    // MARK: Content auto-detect (PRD F41)

    /// Unclaimed `.iso` files on a Ventoy drive that the catalog recognises.
    ///
    /// Still derived from the scan's own output — `unknownISOFiles` — so the
    /// offers cannot drift out of step with what is on the drive. What changed
    /// (PRD F62) is *when*: once per scan, rather than on every read. Views read
    /// this many times a second while a copy reports progress, and the matching
    /// behind it is not free.
    func detectedISOs(on drive: ManagedDrive) -> [DetectedISO] {
        guard !drive.isFlashed else { return [] }
        return detectedISOsByDrive[drive.id] ?? []
    }

    /// The rest of the unknown files — listed informationally, exactly as before
    /// (PRD F7/F22): Isotope never touches them.
    func unrecognizedISOFiles(on drive: ManagedDrive) -> [String] {
        let recognized = Set(detectedISOs(on: drive).map(\.fileName))
        return (unknownISOFiles[drive.id] ?? []).filter { !recognized.contains($0) }
    }

    /// Recomputes the detection for one drive, or for every drive when the
    /// catalog itself changed. The only place the matcher runs.
    func refreshDetectedISOs(driveID: UUID? = nil) {
        let targets = driveID.map { [$0] } ?? drives.map(\.id)
        for id in targets {
            guard let drive = drive(id: id), !drive.isFlashed else {
                detectedISOsByDrive[id] = nil
                continue
            }
            let unclaimed = unknownISOFiles[id] ?? []
            detectedISOsByDrive[id] = unclaimed.isEmpty
                ? []
                : ISOContentMatcher.detect(unclaimedFiles: unclaimed, in: allEntries)
        }
    }

    /// The channels a detection may be assigned to: the one that matched, or —
    /// when several channels of the entry share a filename pattern (Ubuntu's LTS
    /// and Latest) — all of the matching ones, for the user to pick from.
    func channels(for detected: DetectedISO) -> [Channel] {
        guard let entry = entry(id: detected.entryID) else { return [] }
        if let channelID = detected.channelID {
            return entry.channel(id: channelID).map { [$0] } ?? []
        }
        let ids = ISOContentMatcher.matchingChannelIDs(fileName: detected.fileName, entry: entry)
        return ids.compactMap { entry.channel(id: $0) }
    }

    /// PRD F34, as the offer buttons ask it: "Track latest" is only offered when
    /// nothing already tracks that entry+channel; "Pin as is" always is.
    func canAdopt(_ detected: DetectedISO, channelID: String, policy: UpdatePolicy,
                  on drive: ManagedDrive) -> Bool {
        canAssign(entryID: detected.entryID, channelID: channelID, policy: policy, to: drive)
    }

    /// PRD F41: create the assignment the user chose for a detected file, with
    /// that file recorded as installed. Nothing is ever created silently, and
    /// nothing on the drive is written — the file is simply claimed, so the next
    /// scan stops offering it.
    @discardableResult
    func adoptDetectedISO(_ detected: DetectedISO, channelID: String, policy: UpdatePolicy,
                          on driveID: UUID, now: Date = Date()) -> Assignment? {
        guard var target = drive(id: driveID), !target.isFlashed,
              (unknownISOFiles[driveID] ?? []).contains(detected.fileName),
              canAdopt(detected, channelID: channelID, policy: policy, on: target)
        else { return nil }
        let installed = InstalledISO(fileName: detected.fileName, version: detected.version,
                                     placedByApp: false, updatedAt: now)
        let assignment = Assignment(entryID: detected.entryID, channelID: channelID,
                                    installed: installed, updatePolicy: policy)
        target.assignments.append(assignment)
        updateDrive(target)
        // Reconcile immediately so the file is claimed and drops out of the
        // offers. If the drive went away between the scan and the click, claim
        // it locally instead — the next real scan settles it either way.
        if scanAndReconcile(driveID: driveID, now: now) == nil {
            unknownISOFiles[driveID]?.removeAll { $0 == detected.fileName }
            refreshDetectedISOs(driveID: driveID)
        }
        return drive(id: driveID)?.assignments.first { $0.id == assignment.id }
    }

    // MARK: Assignments

    /// PRD F34: a drive may hold several assignments of one entry+channel as
    /// long as at most one of them tracks the latest release. The rule itself is
    /// a pure function in IsotopeCore (`AssignmentRules`).
    func canAssign(entryID: String, channelID: String, policy: UpdatePolicy = .trackLatest,
                   to drive: ManagedDrive) -> Bool {
        // PRD F26: a flashed drive holds exactly one image; the detail view
        // offers "Change image" rather than a second assignment.
        guard drive.canAddAssignment else { return false }
        return AssignmentRules.canAdd(entryID: entryID, channelID: channelID, policy: policy,
                                      to: drive.assignments)
    }

    @discardableResult
    func addAssignment(entryID: String, channelID: String, to driveID: UUID,
                       policy: UpdatePolicy = .trackLatest) -> Assignment? {
        guard var drive = drive(id: driveID),
              canAssign(entryID: entryID, channelID: channelID, policy: policy, to: drive)
        else { return nil }
        let assignment = Assignment(entryID: entryID, channelID: channelID, updatePolicy: policy)
        drive.assignments.append(assignment)
        updateDrive(drive)
        // A brand-new assignment may already have a file sitting on the drive.
        scanAndReconcile(driveID: driveID)
        return assignment
    }

    /// PRD F33/F36: pin an assignment or hand it back to the update pipeline.
    /// Staleness is derived, never stored, so un-pinning re-evaluates on the
    /// next read with no extra bookkeeping.
    @discardableResult
    func setUpdatePolicy(_ policy: UpdatePolicy, forAssignment assignmentID: UUID,
                         on driveID: UUID) -> Bool {
        guard var drive = drive(id: driveID),
              let index = drive.assignments.firstIndex(where: { $0.id == assignmentID }),
              drive.assignments[index].updatePolicy != policy,
              AssignmentRules.canSetPolicy(policy, forAssignmentID: assignmentID,
                                           in: drive.assignments)
        else { return false }
        drive.assignments[index].updatePolicy = policy
        updateDrive(drive)
        return true
    }

    /// Whether the row's "Track latest" option is offered (PRD F34): only one
    /// assignment of an entry+channel may track.
    func canTrackLatest(assignmentID: UUID, on drive: ManagedDrive) -> Bool {
        AssignmentRules.canSetPolicy(.trackLatest, forAssignmentID: assignmentID,
                                     in: drive.assignments)
    }

    /// Removes tracking for one assignment. By default the ISO stays on the
    /// drive (PRD F22) and shows up under "Found on this drive" on the next
    /// scan; `confirmed` is the ISO to delete first (PRD F71), nil to keep the
    /// file. If that delete fails the assignment is kept, so the row the user
    /// acted on is still there.
    func removeAssignment(id assignmentID: UUID, from driveID: UUID, deleting confirmed: ConfirmedISODeletion?) throws {
        guard var drive = drive(id: driveID),
              let assignment = drive.assignments.first(where: { $0.id == assignmentID }) else { return }
        if let confirmed {
            guard drive.isoFolder == confirmed.isoFolder, let installed = assignment.installed,
                  HeldISO(assignmentID: assignmentID, installed: installed)
                      .isStill(HeldISO(assignmentID: assignmentID, installed: confirmed.installed))
            else { throw ISODeletionError.changedSinceConfirmed(fileName: confirmed.installed.fileName) }
            try deleteISO(fileName: installed.fileName, confirmedFolder: confirmed.isoFolder, on: driveID,
                          removingAssignment: assignment, rescan: false)
            drive = self.drive(id: driveID) ?? drive
        }
        drive.assignments.removeAll { $0.id == assignmentID }
        updateDrive(drive)
        scanAndReconcile(driveID: driveID)
    }

    // MARK: Deleting ISOs (PRD F71)

    /// Why `fileName` cannot be deleted from `drive` right now, or nil when it
    /// can. The view disables the action and shows this as its help.
    /// `assignmentID` is the row being removed along with the file: it is the
    /// one holder of the file that does not count against deleting it.
    func deleteBlocker(fileName: String?, on drive: ManagedDrive, assignmentID: UUID? = nil) -> String? {
        guard let fileName else { return "Nothing is installed for this assignment" }
        guard let info = volumeInfo(for: drive) else { return "Connect the drive to delete its files" }
        if info.isReadOnly { return "The drive is mounted read-only" }
        if hasOperationsInFlight(drive) { return busyReason(for: drive) }
        // A pinned copy and a tracker can hold one file between them (an
        // adopted ISO that was then assigned again); removing one row must not
        // pull the file out from under the other.
        let holders = drive.assignments.filter { $0.installed?.fileName == fileName && $0.id != assignmentID }
        if !holders.isEmpty { return "An assignment on this drive still uses this file" }
        return nil
    }

    /// Deletes one ISO from a connected drive, records it in Activity, and
    /// rescans. A file an assignment still holds is refused unless that
    /// assignment is the one being removed with it. `confirmedFolder` is the
    /// drive's ISO folder when the user was asked.
    func deleteISO(fileName: String, confirmedFolder: String?, on driveID: UUID,
                   removingAssignment assignment: Assignment? = nil, rescan: Bool = true) throws {
        guard let drive = drive(id: driveID) else { return }
        guard drive.isoFolder == confirmedFolder else {
            throw ISODeletionError.changedSinceConfirmed(fileName: fileName)
        }
        if let reason = deleteBlocker(fileName: fileName, on: drive, assignmentID: assignment?.id) {
            throw ISODeletionError.blocked(reason)
        }
        let size = isoSize(fileName: fileName, on: driveID)
        try driveProbe.deleteISO(drive.bookmark, drive.volumeUUID, drive.isoFolder, fileName)
        let freed = size.map { " · freed \(ByteCountFormatter.string(fromByteCount: $0, countStyle: .file))" } ?? ""
        appendHistory(HistoryEvent(driveID: driveID, driveName: drive.displayName,
                                   entryID: assignment?.entryID ?? "", channelID: assignment?.channelID ?? "",
                                   fileName: fileName, version: assignment?.installed?.version,
                                   outcome: .succeeded,
                                   message: "Deleted \(fileName)\(freed)"))
        if rescan { scanAndReconcile(driveID: driveID) }
    }

    // MARK: Per-drive settings (PRD F6)

    func setISOFolder(_ folder: String, for driveID: UUID) {
        guard var drive = drive(id: driveID), drive.isoFolder != folder else { return }
        drive.isoFolder = folder
        updateDrive(drive)
        scanAndReconcile(driveID: driveID)
    }

    func setKeepOldVersions(_ keep: Bool, for driveID: UUID) {
        guard var drive = drive(id: driveID) else { return }
        drive.keepOldVersions = keep
        updateDrive(drive)
    }

    // MARK: Eject (PRD F23)

    /// Whether the sidebar's eject button is live: something is attached to
    /// eject, and nothing is being written to it (PRD F23).
    func canEject(_ drive: ManagedDrive) -> Bool {
        guard !hasOperationsInFlight(drive) else { return false }
        return drive.isFlashed ? attachedDevice(for: drive) != nil : volumeInfo(for: drive) != nil
    }

    /// One eject for either kind of drive, for callers that do not care which.
    func ejectAnyDrive(driveID: UUID) throws {
        guard let drive = drive(id: driveID) else { return }
        if drive.isFlashed { ejectFlashedDrive(driveID: driveID) } else { try eject(driveID: driveID) }
    }

    func eject(driveID: UUID) throws {
        guard let drive = drive(id: driveID) else { return }
        guard !hasOperationsInFlight(drive) else { return }
        guard let info = volumeInfo(for: drive) else { return }
        guard devices(reportingVolumeUUID: drive.volumeUUID).count <= 1 else {
            throw DriveAccessError.sameVolumeID(drive.displayName)
        }
        try DriveAccess.eject(volumeURL: info.url)
        markDisconnected(volumeUUID: drive.volumeUUID)
    }
}

/// The ISO that "Delete ISO" named, and the folder it was in. Taken when the
/// question is asked: an update or a rescan can point the assignment at another
/// file while it is open.
struct ConfirmedISODeletion: Equatable, Sendable {
    var installed: InstalledISO
    var isoFolder: String
}

enum ISODeletionError: LocalizedError, Equatable {
    case blocked(String)
    /// The assignment holds another ISO, or the drive another ISO folder, than
    /// when the user was asked.
    case changedSinceConfirmed(fileName: String)

    var errorDescription: String? {
        switch self {
        case .blocked(let reason):
            return "The ISO was not deleted: \(Self.midSentence(reason))."
        case .changedSinceConfirmed(let fileName):
            return "Nothing was deleted, because this drive changed after you were asked about “\(fileName)”. Check what is on it now, then try again."
        }
    }

    /// A blocker's reason as the end of a sentence, without its full stop: the
    /// first word in lower case ("wait for…") unless it is a name ("Isotope is…").
    static func midSentence(_ reason: String) -> String {
        let text = reason.hasSuffix(".") ? String(reason.dropLast()) : reason
        guard !text.hasPrefix("Isotope"), let first = text.first else { return text }
        return first.lowercased() + text.dropFirst()
    }
}

struct VentoyRegistrationCheck: Equatable {
    var volumeName: String
    var volumeUUID: String
    var presence: VentoyPresence

    /// `warnedAbout` is the volume whose warning the user chose to pass: it
    /// covers that volume only, not whatever is mounted at its path now.
    func mayRegister(warnedAbout: String?) -> Bool {
        presence == .found || volumeUUID == warnedAbout
    }
}
