import AppKit
import Foundation
import IsotopeCore

/// Watches volumes mount and unmount and keeps `AppStore`'s drive state honest
/// (DESIGN §4.3, PRD F3/F4/F7).
///
/// `NSWorkspace`'s notification centre delivers mount/unmount on the main queue,
/// which is also where `AppStore` lives, so no hopping is needed for the state
/// updates; only the catalog check on mount is asynchronous.
@Observable
@MainActor
final class DriveMonitor {
    private unowned let store: AppStore
    private var observers: [NSObjectProtocol] = []
    private var mountTasks: [UUID: Task<Void, Never>] = [:]
    /// PRD F27: flashed drives are watched as *devices*, not volumes.
    private let devices = DeviceEnumerator()
    /// Flashed drives seen attached on the previous device sweep, so an attach
    /// fires the F16 notification exactly once per plug-in.
    private var attachedDriveIDs: Set<UUID> = []
    /// Newly attached flashed drives whose device has not reported a label yet
    /// (PRD F74), and the timers that stop waiting for one.
    private var awaitingLabels: Set<UUID> = []
    /// Attached drives whose notice was skipped because the wait ran out while
    /// the scan was still incomplete. A later complete sweep (a mount, a Rescan)
    /// resolves them; detaching forgets them.
    private var unannounced: Set<UUID> = []
    private var labelGraceTasks: [UUID: Task<Void, Never>] = [:]

    /// How long a newly attached flashed drive may stay unannounced while its
    /// device reports no label at all (a freshly flashed Linux image often
    /// mounts nothing).
    var labelGracePeriod: TimeInterval = 5
    /// How many more grace periods a drive whose scan is still incomplete at
    /// expiry is given, so a device that never completes it cannot keep a
    /// timer alive for ever.
    var labelGraceExtensions = 3

    /// DESIGN §4.3: on mount, only re-check a drive's entries if the cached
    /// releases are older than this.
    var releaseCacheMaxAge: TimeInterval = AppStore.releaseCacheMaxAge

    /// Called once the mount sequence has fully settled — after the scan *and*
    /// after the targeted catalog check, so observers see post-check staleness.
    var onDriveMounted: ((ManagedDrive, ReconcileResult?) -> Void)?

    /// Deletes the `.part` leftovers on a drive. Tests replace it, because
    /// their drives have no security-scoped bookmark.
    var removePartFiles: (ManagedDrive) -> Void = { drive in
        guard let resolved = try? DriveAccess.resolveBookmark(drive.bookmark) else { return }
        _ = try? DriveAccess.withAccess(to: resolved.url) { volume in
            PartFileCleanup.run(volume: volume, isoFolder: drive.isoFolder)
        }
    }

    init(store: AppStore) {
        self.store = store
        store.announceConnectedDrive = { [weak self] driveID in
            self?.announceAfterCatalogCheck(driveID: driveID)
        }
    }

    /// PRD F80: a catalog check finished while `driveID` is plugged in. A drive
    /// still being looked at is left to the attach or mount sequence, which
    /// announces when it is done; a Ventoy drive is scanned again first.
    func announceAfterCatalogCheck(driveID: UUID) {
        guard let drive = store.drive(id: driveID), store.isConnected(drive),
              mountTasks[driveID] == nil else { return }
        if drive.isFlashed {
            guard attachedDriveIDs.contains(driveID), !awaitingLabels.contains(driveID),
                  !unannounced.contains(driveID), scanIsComplete(driveID) else { return }
        } else if !store.hasOperationsInFlight(drive) {
            // While a copy is running the folder is not rescanned; the other
            // ISOs are judged from the scan already recorded.
            guard store.scanAndReconcile(driveID: driveID) != nil else { return }
        }
        store.announceUpdates(for: driveID)
    }

    // No `deinit` teardown: the observers are main-actor state and the monitor
    // lives for the whole app session. `stop()` is the explicit exit.

    // MARK: - Lifecycle

    func start() {
        guard observers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        observers = [
            center.addObserver(forName: NSWorkspace.didMountNotification,
                               object: nil, queue: .main) { [weak self] note in
                guard let url = Self.volumeURL(from: note) else { return }
                MainActor.assumeIsolated { self?.volumeDidMount(at: url) }
            },
            center.addObserver(forName: NSWorkspace.didUnmountNotification,
                               object: nil, queue: .main) { [weak self] note in
                guard let url = Self.volumeURL(from: note) else { return }
                MainActor.assumeIsolated { self?.volumeDidUnmount(at: url) }
            },
        ]
        enumerateMountedVolumes()
        // DiskArbitration attach/detach: a flashed drive has no mounted volume
        // to key on, so `NSWorkspace`'s mount notifications never see it.
        devices.start { [weak self] in
            MainActor.assumeIsolated { self?.refreshDevices() }
        }
        refreshDevices()
    }

    func stop() {
        let center = NSWorkspace.shared.notificationCenter
        for observer in observers { center.removeObserver(observer) }
        observers = []
        for task in mountTasks.values { task.cancel() }
        mountTasks = [:]
        for task in labelGraceTasks.values { task.cancel() }
        labelGraceTasks = [:]
        awaitingLabels = []
        unannounced = []
        devices.stop()
    }

    nonisolated private static func volumeURL(from note: Notification) -> URL? {
        note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
    }

    // MARK: - Enumeration & events

    /// Replaces the mounted volumes of this Mac, for tests.
    var mountedVolumes: () -> [VolumeInfo] = DriveAccess.mountedVolumes

    /// Initial pass at launch: whatever is already mounted counts as a mount.
    func enumerateMountedVolumes() {
        let mounted = mountedVolumes()
        let byUUID = Dictionary(mounted.compactMap { info in
            info.volumeUUID.map { ($0, info) }
        }, uniquingKeysWith: { first, _ in first })

        // Flashed drives are handled by `refreshDevices()`: their volume UUID is
        // a display detail, and they are often not mounted at all (PRD F27).
        for drive in store.drives where !drive.isFlashed {
            if let info = byUUID[drive.volumeUUID] {
                connect(drive: drive, info: info)
            } else {
                store.markDisconnected(volumeUUID: drive.volumeUUID)
                checkForReplacedVolume(drive: drive, mounted: mounted)
            }
        }
    }

    private func volumeDidMount(at url: URL) {
        // PRD F74: DiskArbitration announces a device before macOS has mounted
        // its volumes, so the attach sweep can read no labels at all and see
        // nothing to contradict. The mount arriving is the moment the labels
        // exist; sweep again so a re-purposed stick is caught.
        refreshFlashedDevicesIfAny()
        guard let info = try? DriveAccess.volumeInfo(at: url) else { return }
        volumeDidMount(info)
    }

    func volumeDidMount(_ info: VolumeInfo) {
        if let uuid = info.volumeUUID,
           let drive = store.drives.first(where: { !$0.isFlashed && $0.volumeUUID == uuid }) {
            // A copy of the stick has the same UUID. The drive stays with the
            // volume it is connected at while that one is mounted.
            if let connected = connectedVolume(of: drive, in: mountedVolumes()),
               !Self.isSamePlace(connected, info) { return }
            connect(drive: drive, info: info)
            return
        }
        // Not a known UUID: it may still be the volume a registration points at,
        // i.e. a reformatted stick (PRD F4).
        for drive in store.drives where !drive.isFlashed && !store.isConnected(drive) {
            checkForReplacedVolume(drive: drive, mounted: [info])
        }
    }

    /// The mounted volume that `drive` is connected at, if it is still there.
    private func connectedVolume(of drive: ManagedDrive, in mounted: [VolumeInfo]) -> VolumeInfo? {
        guard let connected = store.volumeInfo(for: drive) else { return nil }
        return mounted.first { $0.volumeUUID == drive.volumeUUID && Self.isSamePlace($0, connected) }
    }

    private static func isSamePlace(_ one: VolumeInfo, _ other: VolumeInfo) -> Bool {
        one.url.standardizedFileURL == other.url.standardizedFileURL
    }

    func volumeDidUnmount(at url: URL) {
        var disconnected = store.connectedVolumes.filter { $0.value.url == url }.map(\.key)
        for uuid in disconnected { store.markDisconnected(volumeUUID: uuid) }
        // The mount point may be gone before we can read the UUID back, so also
        // drop any drive whose bookmark resolves to this path.
        for drive in store.drives where !drive.isFlashed && store.isConnected(drive) {
            guard let resolved = try? DriveAccess.resolveBookmark(drive.bookmark),
                  resolved.url.standardizedFileURL == url.standardizedFileURL else { continue }
            store.markDisconnected(volumeUUID: drive.volumeUUID)
            disconnected.append(drive.volumeUUID)
        }
        guard !disconnected.isEmpty else { return }
        // A copy of the stick, or the same stick plugged in again, whose mount
        // was ignored while this volume was still there.
        let mounted = mountedVolumes()
        for drive in store.drives where !drive.isFlashed && disconnected.contains(drive.volumeUUID) {
            if let other = mounted.first(where: { $0.volumeUUID == drive.volumeUUID }) {
                connect(drive: drive, info: other)
            }
        }
    }

    // MARK: - Mount handling

    func connect(drive: ManagedDrive, info: VolumeInfo) {
        store.markConnected(drive, info: info)
        // PRD F88: the device is usually listed before its volume mounts, so the
        // list may not know yet which stick this volume is on.
        if store.stickIdentity(forVolumeUUID: drive.volumeUUID) == nil { refreshDevices() }
        // DESIGN §6: `.part` leftovers from a copy that was cut short are
        // cleaned up the next time the drive shows up. Not under a running copy,
        // and not while a Ventoy read has the disk (PRD F76).
        if !store.isWritingToDrive(id: drive.id), !store.isVentoyReadHolding(drive) { removePartFiles(drive) }
        let result = store.scanAndReconcile(driveID: drive.id)

        // DESIGN §4.3: a targeted catalog check for this drive's entries, and
        // only when the cached releases have gone stale. Re-scan afterwards so
        // a newly-resolved filename can claim a file the first pass could not.
        let refreshed = store.drive(id: drive.id)
        let jobs = refreshed.map { store.channelJobs(for: $0) } ?? []
        let needsCheck = refreshed.map { store.releaseCacheIsStale(for: $0, maxAge: releaseCacheMaxAge) } ?? false
        guard needsCheck, !jobs.isEmpty else {
            finishMount(driveID: drive.id, fallback: drive, result: result)
            return
        }
        mountTasks[drive.id]?.cancel()
        mountTasks[drive.id] = Task { [weak self] in
            guard let self else { return }
            await store.checkChannels(jobs)
            guard !Task.isCancelled else { return }
            var latest = result
            if let current = store.drive(id: drive.id), store.isConnected(current) {
                latest = store.scanAndReconcile(driveID: drive.id) ?? result
            }
            mountTasks[drive.id] = nil
            // PRD F16: the notification has to reflect *post-check* staleness,
            // so the mount hook fires here rather than before the check —
            // otherwise a drive that just went stale announces nothing.
            finishMount(driveID: drive.id, fallback: drive, result: latest)
        }
    }

    /// End of the mount sequence: scan done, catalog check done. Anything that
    /// needs to know "is this drive up to date?" runs from here.
    private func finishMount(driveID: UUID, fallback: ManagedDrive, result: ReconcileResult?) {
        let drive = store.drive(id: driveID) ?? fallback
        guard store.isConnected(drive) else { return }
        onDriveMounted?(drive, result)
        store.announceUpdates(for: driveID)
    }

    /// PRD F4: the bookmark still resolves, but the volume sitting there has a
    /// different UUID — reformatted or replaced. Warn, never silently rebind.
    private func checkForReplacedVolume(drive: ManagedDrive, mounted: [VolumeInfo]) {
        guard let resolved = try? DriveAccess.resolveBookmark(drive.bookmark) else { return }
        let path = resolved.url.standardizedFileURL
        guard let occupant = mounted.first(where: { $0.url.standardizedFileURL == path }) else {
            // Nothing is mounted there: the drive is simply unplugged.
            if case .changed = store.driveIssues[drive.id] { store.setIssue(nil, for: drive.id) }
            return
        }
        guard occupant.volumeUUID != drive.volumeUUID else { return }
        store.setIssue(.changed(volumeName: occupant.name, foundUUID: occupant.volumeUUID),
                       for: drive.id)
    }

    // MARK: - Devices (PRD F27)

    /// Re-reads the attached USB devices and settles every flashed drive's
    /// connection state. Cheap enough to run on every attach/detach event.
    func refreshDevices() {
        // Hosted tests render fixture state without inspecting the user's
        // devices; a test that injects `deviceSource` drives the sweep itself.
        guard !LaunchEnvironment.isRunningUnderTest || deviceSource != nil else { return }
        applyDevices(deviceSource?() ?? devices.devices())
    }

    /// Replaces the DiskArbitration enumeration, for tests.
    var deviceSource: (() -> [FlashDevice])?

    /// The sweep itself, with the device list handed in so it can be driven
    /// from fake devices.
    func applyDevices(_ attached: [FlashDevice]) {
        store.attachedDevices = attached
        store.recordSticks()
        var attachedNow: Set<UUID> = []
        for drive in store.drives where drive.isFlashed {
            guard let device = store.attachedDevice(for: drive) else { continue }
            attachedNow.insert(drive.id)
            markFlashedDriveSeen(drive, device: device)
        }
        let newlyAttached = attachedNow.subtracting(attachedDriveIDs)
        attachedDriveIDs = attachedNow
        for driveID in awaitingLabels.subtracting(attachedNow) { stopAwaitingLabels(driveID) }
        unannounced.formIntersection(attachedNow)

        // PRD F16, unchanged semantics: check this drive's entries if the cache
        // has gone stale, then announce whatever is stale afterwards.
        //
        // PRD F74: but not before the device has said what it holds. The attach
        // callback can fire before macOS has mounted anything, and an "update
        // available" notice posted for a stick that turns out to be a Ventoy
        // drive cannot be taken back (and it would be remembered
        // as announced, swallowing the right answer). So a newly attached drive with no labels
        // yet waits for the first sweep that sees some, or `labelGracePeriod`
        // for a stick that never shows any.
        for driveID in newlyAttached {
            if hasLabels(driveID) {
                announceFlashedDrive(driveID: driveID)
            } else {
                awaitLabels(driveID)
            }
        }
        for driveID in awaitingLabels.subtracting(newlyAttached) where hasLabels(driveID) {
            stopAwaitingLabels(driveID)
            announceFlashedDrive(driveID: driveID)
        }
        // A drive whose wait ran out on an incomplete scan gets its answer as soon
        // as a sweep finds the scan complete (or not at all, if it turns out to be
        // a Ventoy drive: `announceUpdates` skips held drives). Complete is enough:
        // a device that never mounts anything has no label to wait for.
        for driveID in unannounced where scanIsComplete(driveID) {
            unannounced.remove(driveID)
            announceFlashedDrive(driveID: driveID)
        }
    }

    private func hasLabels(_ driveID: UUID) -> Bool {
        guard let drive = store.drive(id: driveID), let device = store.attachedDevice(for: drive)
        else { return false }
        // What the non-Ventoy contents check can use is a *mounted* volume's
        // name, and the partitions show up (with names) before the mount, so
        // their names do not count; a Ventoy layout is known as soon as it shows.
        //
        // And only once every partition was read: a partial scan (a partition the
        // system lists but cannot describe yet) is not settled evidence either
        // way, so the wait goes on and the grace timer re-reads the device.
        return device.partitionsReadable && (!device.volumeNames.isEmpty || device.looksLikeVentoy)
    }

    private func scanIsComplete(_ driveID: UUID) -> Bool {
        guard let drive = store.drive(id: driveID), let device = store.attachedDevice(for: drive)
        else { return false }
        return device.partitionsReadable
    }

    /// Whether `driveID` is still waiting for its device to say what it holds.
    func isAwaitingLabels(_ driveID: UUID) -> Bool { awaitingLabels.contains(driveID) }

    /// Whether `driveID`'s notice was skipped on an incomplete scan and is waiting
    /// for a later complete sweep.
    func isUnannounced(_ driveID: UUID) -> Bool { unannounced.contains(driveID) }

    private func awaitLabels(_ driveID: UUID, extensionsLeft: Int? = nil) {
        awaitingLabels.insert(driveID)
        labelGraceTasks[driveID]?.cancel()
        let grace = labelGracePeriod
        let remaining = extensionsLeft ?? labelGraceExtensions
        labelGraceTasks[driveID] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(grace * 1_000_000_000))
            guard !Task.isCancelled, let self, awaitingLabels.contains(driveID) else { return }
            // The snapshot from attach is out of date by now: read the device
            // again and reconcile it (which announces by itself if labels have
            // appeared) before deciding that it really has nothing to say.
            refreshDevices()
            guard awaitingLabels.contains(driveID) else { return }
            // A scan that is still incomplete is not a reason to announce: the
            // partition that cannot be read yet may be the one that says "Ventoy".
            // Wait another period, a bounded number of times, and then stay quiet
            // (the drive page still shows the update; only the notice is skipped).
            if let drive = store.drive(id: driveID), let device = store.attachedDevice(for: drive),
               !device.partitionsReadable {
                if remaining > 0 {
                    awaitLabels(driveID, extensionsLeft: remaining - 1)
                } else {
                    stopAwaitingLabels(driveID)
                    unannounced.insert(driveID)
                }
                return
            }
            stopAwaitingLabels(driveID)
            announceFlashedDrive(driveID: driveID)
        }
    }

    private func stopAwaitingLabels(_ driveID: UUID) {
        awaitingLabels.remove(driveID)
        labelGraceTasks[driveID]?.cancel()
        labelGraceTasks[driveID] = nil
    }

    private func refreshFlashedDevicesIfAny() {
        guard store.drives.contains(where: \.isFlashed) else { return }
        refreshDevices()
    }

    private func markFlashedDriveSeen(_ drive: ManagedDrive, device: FlashDevice) {
        var updated = drive
        updated.lastSeenAt = Date()
        updated.lastBSDName = device.bsdName
        updated.capacityBytes = device.sizeBytes
        if !device.displayName.isEmpty { updated.volumeName = device.displayName }
        if let uuid = device.volumeUUIDs.first { updated.volumeUUID = uuid }
        if updated != drive { store.updateDrive(updated) }
        // PRD F40/F44: the stick may have been re-flashed somewhere else since
        // we last saw it. Two pieces of evidence are available without
        // administrator rights — its volume labels, and (F44) a marker file read
        // read-only from whatever it has mounted. Together they tell "same
        // image, newer version" from "this is something else now", and they
        // answer for images whose label carries no version at all.
        store.reconcileFlashedContents(driveID: drive.id, labels: device.volumeNames,
                                       partitionLabels: device.partitionLabels,
                                       partitions: device.partitions,
                                       deviceSizeBytes: device.sizeBytes,
                                       scanComplete: device.partitionsReadable,
                                       scanned: device.partitionsScanned,
                                       probedVersion: store.probedVersion(for: drive, device: device))
    }

    private func announceFlashedDrive(driveID: UUID) {
        guard let drive = store.drive(id: driveID) else { return }
        let jobs = store.channelJobs(for: drive)
        guard !jobs.isEmpty, store.releaseCacheIsStale(for: drive, maxAge: releaseCacheMaxAge) else {
            store.announceUpdates(for: driveID)
            return
        }
        mountTasks[driveID]?.cancel()
        mountTasks[driveID] = Task { [weak self] in
            guard let self else { return }
            await store.checkChannels(jobs)
            guard !Task.isCancelled else { return }
            mountTasks[driveID] = nil
            guard let current = store.drive(id: driveID), store.isConnected(current) else { return }
            onDriveMounted?(current, nil)
            store.announceUpdates(for: driveID)
        }
    }

    // MARK: - Manual rescan

    /// The Rescan button in DriveDetailView.
    func rescan(driveID: UUID) {
        guard let drive = store.drive(id: driveID) else { return }
        guard !drive.isFlashed else {
            refreshDevices()
            return
        }
        let mounted = mountedVolumes()
        if let info = connectedVolume(of: drive, in: mounted)
            ?? mounted.first(where: { $0.volumeUUID == drive.volumeUUID }) {
            connect(drive: drive, info: info)
        } else {
            store.markDisconnected(volumeUUID: drive.volumeUUID)
            checkForReplacedVolume(drive: drive, mounted: mounted)
        }
    }
}
