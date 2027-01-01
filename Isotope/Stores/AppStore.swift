import Foundation
import IsotopeCore
import Observation

/// Single observable source of truth for the UI (DESIGN §2). Phase 1 holds state
/// and persistence only; CatalogService / DriveMonitor / UpdateEngine plug in later.
@Observable
@MainActor
final class AppStore {
    // Persisted state
    private(set) var drives: [ManagedDrive] = []
    private(set) var builtInEntries: [CatalogEntry] = []
    private(set) var customEntries: [CatalogEntry] = []
    /// Resolved releases keyed by `ReleaseKey.description` ("<entryID>#<channelID>").
    private(set) var releases: [String: Release] = [:]
    private(set) var history: [HistoryEvent] = []

    // Transient state. `operations` is written by the update pipeline in
    // AppStore+Updates.swift (Swift's `private(set)` cannot span files).
    var operations: [UpdateOperationState] = []
    /// PRD F19: downloads interrupted by a quit or a failure, offered on relaunch.
    var interruptedDownloads: [InterruptedDownload] = []
    /// Announcements handed to the notification service and not yet recorded in
    /// `drives.json`, so two checks finishing together post once (PRD F80).
    var announcementsInFlight: [UUID: Set<String>] = [:]
    /// Set by `DriveMonitor`: a connected drive is announced only once it has
    /// been looked at, which the monitor knows and the store does not.
    var announceConnectedDrive: ((UUID) -> Void)?
    private(set) var isCheckingCatalog = false
    /// The app is about to quit, perhaps only once a copy is done. Until then no
    /// old ISO may be deleted to make room, because the new one might not follow.
    var isQuitting = false
    /// What went wrong with the app's own files, one sentence per file.
    var lastLoadError: String? {
        let problems = (Array(readProblems) + Array(saveProblems)).sorted { $0.key < $1.key }
        return problems.isEmpty ? nil : problems.map(\.value).joined(separator: "\n")
    }
    /// By file name. Kept until the next launch: it says where the old file went.
    private var readProblems: [String: String] = [:]
    /// By file name, until a save works.
    private var saveProblems: [String: String] = [:]
    /// PRD F90: state files that could not be read. The first save copies the
    /// file aside; until that has worked, nothing is written over it.
    private var unreadableFiles: Set<URL> = []
    /// Per-channel check status keyed by `ReleaseKey.description` (PRD F14).
    private(set) var checkStatus: [String: CheckStatus] = [:]
    private(set) var lastCheckStartedAt: Date?

    // Transient drive state. Written by DriveMonitor and the drive-scan code in
    // AppStore+Drives.swift (Swift's `private(set)` cannot span files); the views
    // only ever read it.
    /// Mounted volumes Isotope knows about, keyed by volume UUID.
    var connectedVolumes: [String: VolumeInfo] = [:] {
        // PRD F76: a Ventoy reading belongs to the stick that was plugged in
        // when it was made; an unplug (or replug) drops it, and a check that
        // was waiting on the administrator prompt is forgotten.
        didSet { pruneVentoyVersions() }
    }
    /// PRD F4: a registered drive whose volume no longer matches its registration.
    var driveIssues: [UUID: DriveIssue] = [:]
    /// PRD F7: `.iso` files on the drive that no assignment claims — informational only.
    var unknownISOFiles: [UUID: [String]] = [:]
    var lastScanAt: [UUID: Date] = [:]
    /// PRD F62: which unclaimed ISOs the catalog recognises, per drive.
    /// Derived from `unknownISOFiles` and the catalog — but *computed once per
    /// scan* rather than per read: matching a handful of files against 106
    /// channels is real work, and the drive view used to redo it twice on every
    /// redraw, which a copy's progress ticks made continuous.
    var detectedISOsByDrive: [UUID: [DetectedISO]] = [:]
    /// Size on disk of every ISO in each drive's folder, by filename (PRD F60).
    /// Transient like `unknownISOFiles`: it is the scan's own output, so it can
    /// never drift out of step with what is actually on the drive.
    var isoSizes: [UUID: [String: Int64]] = [:]
    var isScanning: Set<UUID> = []
    /// (assignment, filename) pairs whose Windows media has already been
    /// inspected for its build (PRD F43 addendum), successfully or not. Mounting
    /// an ISO is slow, so a file is asked exactly once; a new file on the same
    /// assignment is a new key and is asked afresh.
    var windowsBuildAttempts: Set<String> = []

    /// PRD F76: the Ventoy release read from each connected Ventoy drive when
    /// the user asked, in memory only (never persisted). Written by
    /// AppStore+VentoyVersion.swift.
    var ventoyVersions: [UUID: VentoyVersionReading] = [:]
    /// Checks under way, by drive, each with the token of the check it belongs
    /// to; a result whose token is no longer here is dropped.
    var ventoyChecks: [UUID: UUID] = [:]
    /// Ventoy reads that hold a physical disk, by check token: from the moment
    /// "Check Ventoy version" is pressed until the reader returns, which is after
    /// the administrator prompt is answered or cancelled, the descriptor is closed
    /// and the disk is described again. Nothing else may start on such a disk
    /// (PRD F76). An unplug, unmount or unregister forgets the check but not the
    /// hold: the reader may still be at the prompt or reading.
    var ventoyReadHolds: [UUID: VentoyReadHold] = [:]
    /// Updates, copies and flashes that passed their start check but are not yet
    /// marked in flight by the engine, by operation id. Cleared when the engine
    /// begins the operation or the hand-over ends, however it ends. There is no
    /// timeout: a marker that leaked could only ever keep a read from starting,
    /// never let a write start next to one.
    var admittedOperations: [UUID: OperationAdmission] = [:]
    /// Tests only: runs instead of the engine's enqueue, so a hand-over can be
    /// held half way.
    var operationHandOff: (@Sendable ([UUID]) async -> Void)?
    /// Reads partition 2 through a read-only `authopen`; never a real one under
    /// XCTest, where tests inject a fake.
    var ventoyVersionReader: VentoyVersionProbing =
        LaunchEnvironment.isRunningUnderTest ? DisabledVentoyVersionReader() : VentoyVersionReader()

    /// Drives with a download/copy in flight. Phase 4's UpdateEngine owns this
    /// set; Phase 3 only reads it, to keep Eject and Unregister safe (PRD F23).
    var drivesWithOperationsInFlight: Set<UUID> = []

    // Flashed drives (PRD §8). Written by `DriveMonitor`'s device watcher and
    // the flash pipeline in AppStore+Flash.swift.
    /// External USB whole disks currently attached — the identity source for
    /// flashed drives, which have no mounted volume to key on (PRD F27).
    var attachedDevices: [FlashDevice] = [] {
        // PRD F76: a held stick that drops out of the device list is remembered as
        // having gone, even if another stick later takes its BSD name.
        didSet {
            noteDeviceListChangeForVentoyHolds()
            noteDeviceListChangeForFlashes()
            for id in flashEjectFailures.keys where !isAttached(driveID: id) { flashEjectFailures[id] = nil }
        }
    }
    /// The whole disk each flash in flight is writing to, by operation id: the
    /// real target the user picked, not a registration's guess at its device.
    var flashTargetDisks: [UUID: String] = [:]
    /// Flashes whose disk has dropped out of the device list since they were
    /// confirmed, even if one is back under the same BSD name (PRD F74).
    var flashTargetsDetached: Set<UUID> = []
    /// Drives whose flash just finished, so the detail view can offer the eject
    /// (PRD F23). Cleared when the offer is taken or dismissed.
    var flashEjectOffers: Set<UUID> = []
    /// Why the last eject of a flashed drive did not work, for its page.
    var flashEjectFailures: [UUID: String] = [:]
    /// Flashed drives being ejected right now.
    var ejectingDrives: Set<UUID> = []
    @ObservationIgnored var ejectDevice: @Sendable (_ bsdName: String) throws -> Void = {
        try DiskUtil.run(["eject", "/dev/\($0)"])
    }

    /// Volume metadata + bookmark creation, injectable so tests can register
    /// drives without a real USB stick.
    var driveProbe: DriveProbe = .live

    /// PRD F49: the opt-in "ask Microsoft for a link" attempt. Injectable so
    /// tests can exercise both answers without touching the network.
    var windowsResolver: WindowsDownloadResolving = WindowsDownloadResolver()

    var localFiles: [LocalFile] = []

    var selection: SidebarSelection? = .drives
    /// The About sheet, opened from Settings or the app menu. UI state only, never saved.
    var presentingAbout = false

    /// PRD F12: default 6 h while the app runs; configurable in Settings.
    var refreshInterval: TimeInterval = 6 * 60 * 60

    let hashing: Hashing = CryptoKitHashing()
    let catalogService: CatalogService
    let settings: AppSettings
    /// PRD F16 / DESIGN §4.6. Defaults to the real notification centre in the
    /// app and to a recorder wherever `UNUserNotificationCenter` is unusable
    /// (test bundles have no bundle identifier and would trap) or the process
    /// is a test host, whose bundle identifier is the real app's.
    var notifications: NotificationPosting =
        UserNotificationService.isAvailable && !LaunchEnvironment.isRunningUnderTest
        ? UserNotificationService() : RecordingNotificationService()
    /// Wired at launch by `IsotopeApp`; nil in tests that never update anything.
    var updateEngine: UpdateEngine?
    /// PRD §8; nil until `startPipeline` runs, and injected directly by tests.
    var flashEngine: FlashEngine?
    var downloadManager: DownloadManager?
    var isoCache: ISOCache?
    private let locations: StoreLocations
    private let catalogResourceURL: URL?
    private var periodicRefresh: Task<Void, Never>?

    /// `catalogResourceURL` defaults to the bundled `catalog.json`; tests inject
    /// a temporary root, a fixture catalog and a stubbed `CatalogService`
    /// instead of touching the user's real state or the network.
    init(locations: StoreLocations = .applicationSupport(),
         catalogResourceURL: URL? = Bundle.main.url(forResource: "catalog", withExtension: "json"),
         catalogService: CatalogService = CatalogService(),
         settings: AppSettings = AppSettings()) {
        self.locations = locations
        self.catalogResourceURL = catalogResourceURL
        self.catalogService = catalogService
        self.settings = settings
        self.refreshInterval = settings.refreshInterval
    }

    /// Builds the download/update pipeline (DESIGN §4.4/§4.5). Separate from
    /// `init` so tests can either skip it or inject their own fakes.
    func startPipeline(cacheLocations: CacheLocations = .userCaches()) {
        guard updateEngine == nil else { return }
        let cache = ISOCache(locations: cacheLocations, capacityBytes: settings.cacheCapacityBytes)
        let downloads = DownloadManager(cache: cache, locations: cacheLocations, hashing: hashing,
                                        maxConcurrent: settings.maxConcurrentDownloads,
                                        probesMirrors: settings.probeMirrors)
        reportReclaimed(downloads.reclaimedAtLaunch)
        isoCache = cache
        downloadManager = downloads
        updateEngine = UpdateEngine(store: self, downloads: downloads,
                                    headroom: .live(cache: cache, folder: cacheLocations.root))
        // PRD §8: the same cache and download manager feed the flash pipeline,
        // so a Ventoy copy and a flash of the same ISO share one download (F20).
        flashEngine = FlashEngine(store: self, downloads: downloads,
                                  io: LiveFlashDeviceIO(enumerator: DeviceEnumerator()),
                                  hashing: hashing)
        Task { [weak self] in
            let resumable = await downloads.resumableDownloads()
            await MainActor.run {
                guard let self else { return }
                self.interruptedDownloads = resumable
                // PRD F19: resume automatically, or leave them offered in
                // Activity, per the Settings toggle.
                guard self.settings.autoResumeDownloads else { return }
                for download in resumable { self.resumeInterruptedDownload(download) }
            }
        }
    }

    /// PRD F89. Not into a history that could not be read: nobody asked for this
    /// line, and it would replace the file.
    private func reportReclaimed(_ bytes: Int64) {
        guard bytes > 0, !unreadableFiles.contains(locations.history) else { return }
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        appendHistory(HistoryEvent(driveName: "This Mac", entryID: "", channelID: "", fileName: "",
                                   outcome: .succeeded,
                                   message: "Deleted what an interrupted download had left on this Mac · freed \(size)"))
    }

    /// Clean quit (PRD F19): start no further copy, and park in-flight downloads with resume data so a
    /// relaunch can carry on. Called from `applicationShouldTerminate`.
    func prepareForQuit() async {
        stopPeriodicRefresh()
        await updateEngine?.stopGrantingTurns()
        guard let downloads = downloadManager else { return }
        await downloads.suspendForQuit()
    }

    func stopPeriodicRefresh() {
        periodicRefresh?.cancel()
        periodicRefresh = nil
    }

    // MARK: - Derived state

    /// Built-in entries first, then user-created ones (DESIGN §5 CatalogView sections).
    var allEntries: [CatalogEntry] { builtInEntries + customEntries }

    func entry(id: String) -> CatalogEntry? { allEntries.first { $0.id == id } }

    func release(for assignment: Assignment) -> Release? {
        releases[assignment.releaseKey.description]
    }

    /// Assignments whose installed version is missing or older than the resolved
    /// release. The comparison itself lives in IsotopeCore (`Staleness`).
    ///
    /// PRD F36: pinned (`keepAsIs`) assignments evaluate to `.pinned`, so they
    /// drop out here — and with them out of "Update All", the drive status dot
    /// and the drive-connect notification, which all read this one function.
    func staleAssignments(on drive: ManagedDrive) -> [Assignment] {
        drive.assignments.filter { staleness(of: $0, on: drive).needsUpdate }
    }

    /// PRD F78: the same assignments, counted by what would happen to them.
    func pendingWork(on drive: ManagedDrive) -> PendingWork {
        var work = PendingWork()
        for assignment in staleAssignments(on: drive) {
            if assignment.installed != nil {
                work.updates += 1
            } else if drive.isFlashed {
                work.flashes += 1
            } else {
                work.additions += 1
            }
        }
        return work
    }

    func staleness(of assignment: Assignment) -> Staleness {
        Staleness.evaluate(assignment: assignment, latest: release(for: assignment))
    }

    /// Drive-aware staleness: a flashed stick whose last flash failed is in an
    /// undefined state, so it is never displayed as up to date (DESIGN §9).
    func staleness(of assignment: Assignment, on drive: ManagedDrive) -> Staleness {
        drive.displayedStaleness(staleness(of: assignment))
    }

    var hasAnyDrives: Bool { !drives.isEmpty }

    /// PRD F60: what one ISO on a drive takes up, or nil when the last scan
    /// could not read it — the row then simply shows no size.
    func isoSize(fileName: String?, on driveID: UUID) -> Int64? {
        guard let fileName else { return nil }
        return isoSizes[driveID]?[fileName]
    }

    /// PRD F47: whether a placed ISO is deleted from the cache immediately.
    /// Read by `UpdateEngine`/`FlashEngine`, which are actors and cannot touch
    /// `settings` directly.
    var discardsCacheAfterPlacement: Bool { settings.discardAfterPlacement }

    /// PRD F64: whether a hand-downloaded ISO goes to the Trash once it is on
    /// the drive.
    var trashesManualSourceAfterPlacement: Bool { settings.trashManualSourceAfterPlacement }

    func status(for key: ReleaseKey) -> CheckStatus { checkStatus[key.description] ?? .never }

    /// Why channels could not be checked, one message each. None while a check is
    /// running: until it ends, they mix its answers with those of the one before.
    var catalogCheckFailures: [String] {
        let statuses = allEntries.flatMap { entry in
            entry.channels.map { status(for: ReleaseKey(entryID: entry.id, channelID: $0.id)) }
        }
        guard !isCheckingCatalog, !statuses.contains(where: \.isChecking) else { return [] }
        return statuses.compactMap(\.errorMessage)
    }

    /// Every channel that could not be checked failed because the Mac has no
    /// connection. One failure of another kind makes it a source problem.
    var catalogCheckWasOffline: Bool {
        let failures = catalogCheckFailures
        return !failures.isEmpty && failures.allSatisfy { $0 == CatalogService.offlineMessage }
    }

    /// The drive a failed operation was for, while it is still registered.
    /// Trying again happens on its page, where the write is confirmed again.
    func driveToRetry(for operation: UpdateOperationState) -> ManagedDrive? {
        guard case .failed = operation.phase else { return nil }
        return drive(id: operation.driveID)
    }

    func release(for key: ReleaseKey) -> Release? { releases[key.description] }

    /// Drives that reference `entryID`, so deleting a custom source can warn
    /// before it orphans assignments (PRD F11).
    func drivesUsing(entryID: String) -> [ManagedDrive] {
        drives.filter { drive in drive.assignments.contains { $0.entryID == entryID } }
    }

    // MARK: - Loading

    func loadAtLaunch() async {
        readProblems = [:]
        saveProblems = [:]
        unreadableFiles = []
        do {
            try locations.ensureDirectoryExists()
        } catch {
            readProblems[locations.root.lastPathComponent] = error.localizedDescription
        }
        builtInEntries = loadBundledCatalog()
        customEntries = loadState(from: locations.customSources) ?? []
        drives = loadState(from: locations.drives) ?? []
        releases = loadState(from: locations.releaseCache) ?? [:]
        history = loadState(from: locations.history) ?? []
    }

    /// Each file on its own, so a damaged one never empties the others (PRD F90).
    private func loadState<T: Decodable>(from url: URL) -> T? {
        do {
            return try JSONStore.load(T.self, from: url)
        } catch {
            unreadableFiles.insert(url)
            readProblems[url.lastPathComponent] = "\(url.lastPathComponent) could not be read, so Isotope started without it: \(error.localizedDescription)"
            return nil
        }
    }

    private func loadBundledCatalog() -> [CatalogEntry] {
        guard let catalogResourceURL else { return [] }
        do {
            let data = try Data(contentsOf: catalogResourceURL)
            return try JSONStore.loadJSON([CatalogEntry].self, from: data)
        } catch {
            readProblems[catalogResourceURL.lastPathComponent] = "Bundled catalog could not be read: \(error.localizedDescription)"
            return []
        }
    }

    // MARK: - Mutation + persistence

    func addDrive(_ drive: ManagedDrive) {
        drives.append(drive)
        persistDrives()
    }

    func removeDrive(id: UUID) {
        drives.removeAll { $0.id == id }
        persistDrives()
    }

    func updateDrive(_ drive: ManagedDrive) {
        guard let index = drives.firstIndex(where: { $0.id == drive.id }) else { return }
        drives[index] = drive
        persistDrives()
    }

    func addCustomEntry(_ entry: CatalogEntry) {
        customEntries.removeAll { $0.id == entry.id }
        customEntries.append(entry)
        persist(customEntries, to: locations.customSources)
        // A new source may recognise a file already sitting on a drive, and the
        // detection is only recomputed when something says so (PRD F62).
        refreshDetectedISOs()
    }

    func removeCustomEntry(id: String) {
        customEntries.removeAll { $0.id == id }
        persist(customEntries, to: locations.customSources)
        refreshDetectedISOs()
    }

    func setRelease(_ release: Release, for key: ReleaseKey) {
        releases[key.description] = release
        persist(releases, to: locations.releaseCache)
    }

    /// Newest first (DESIGN §5 ActivityView), bounded so `history.json` cannot
    /// grow without limit on a long-lived install.
    func appendHistory(_ event: HistoryEvent) {
        history.insert(event, at: 0)
        if history.count > AppStore.historyLimit { history.removeLast(history.count - AppStore.historyLimit) }
        persist(history, to: locations.history)
    }

    static let historyLimit = 500
    /// DESIGN §4.3: how old a cached release may be before a mount checks again.
    nonisolated static let releaseCacheMaxAge: TimeInterval = 6 * 60 * 60

    /// Settings' "Clear history" (PRD F24). Only the log is discarded; nothing
    /// on any drive is touched.
    func clearHistory() {
        history = []
        persist(history, to: locations.history)
    }

    /// PRD F12/F14 — checks every entry. Failures are recorded per channel and
    /// never abort the sweep; results land as they arrive.
    func refreshCatalog() async {
        guard !isCheckingCatalog else { return }
        let entries = allEntries
        guard !entries.isEmpty else { return }
        isCheckingCatalog = true
        lastCheckStartedAt = Date()
        for entry in entries {
            for channel in entry.channels {
                checkStatus[ReleaseKey(entryID: entry.id, channelID: channel.id).description] = .checking
            }
        }
        await catalogService.check(entries: entries) { [weak self] key, outcome in
            await self?.apply(outcome, for: key)
        }
        isCheckingCatalog = false
        announceAfterCatalogCheck()
    }

    /// Targeted check of a subset of channels — the drive-mount trigger only
    /// refreshes the entries that drive actually uses (DESIGN §4.2/§4.3).
    func checkChannels(_ jobs: [(key: ReleaseKey, config: ProviderConfig)]) async {
        guard !jobs.isEmpty else { return }
        for job in jobs { checkStatus[job.key.description] = .checking }
        await withTaskGroup(of: (ReleaseKey, CatalogService.Outcome).self) { group in
            for job in jobs {
                group.addTask { [catalogService] in
                    (job.key, await catalogService.checkOne(config: job.config))
                }
            }
            for await (key, outcome) in group { apply(outcome, for: key) }
        }
    }

    private func apply(_ outcome: CatalogService.Outcome, for key: ReleaseKey) {
        switch outcome {
        case .success(let release):
            // Change-detection sources have no version of their own; keep the
            // previously recorded change date when the signature is unchanged.
            let resolved = release.carryingOverChangeDate(from: releases[key.description])
            setRelease(resolved, for: key)
            checkStatus[key.description] = .ok(resolved.checkedAt)
        case .failure(let message):
            checkStatus[key.description] = .failed(message, Date())
        }
    }

    /// Launch + 6 h timer triggers (DESIGN §4.2). Manual refresh calls
    /// `refreshCatalog()` directly; a manual run in flight is skipped by its own guard.
    func startPeriodicRefresh() {
        periodicRefresh?.cancel()
        periodicRefresh = Task { [weak self] in
            while !Task.isCancelled {
                guard let interval = self?.refreshInterval else { return }
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                if Task.isCancelled { return }
                await self?.refreshCatalog()
            }
        }
    }

    /// Runs one provider live without persisting anything — the Test button in
    /// CustomSourceSheet (PRD F10).
    func testProvider(_ config: ProviderConfig) async -> CatalogService.Outcome {
        await catalogService.checkOne(config: config)
    }

    private func persistDrives() { persist(drives, to: locations.drives) }

    private func persist<T: Encodable>(_ value: T, to url: URL) {
        let name = url.lastPathComponent
        do {
            if unreadableFiles.contains(url) {
                readProblems[name] = try JSONStore.keepUnreadable(url).map {
                    "\(name) could not be read. Isotope started a new one and kept the old file as \($0.lastPathComponent)."
                }
                unreadableFiles.remove(url)
            }
            try JSONStore.save(value, to: url)
            saveProblems[name] = nil
        } catch {
            saveProblems[name] = "Could not save \(name): \(error.localizedDescription)"
        }
    }
}

extension StoreLocations {
    /// `~/Library/Application Support/Isotope/` (PRD N6).
    static func applicationSupport() -> StoreLocations {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return StoreLocations(root: base.appendingPathComponent("Isotope", isDirectory: true))
    }
}

/// PRD F14: OK (version + checked time) / failed (readable error) / checking.
enum CheckStatus: Equatable {
    case never
    case checking
    case ok(Date)
    case failed(String, Date)

    var isChecking: Bool { self == .checking }

    var errorMessage: String? {
        if case .failed(let message, _) = self { return message }
        return nil
    }

    var checkedAt: Date? {
        switch self {
        case .ok(let date), .failed(_, let date): return date
        case .never, .checking: return nil
        }
    }
}

enum SidebarSelection: Hashable {
    case drives
    case drive(UUID)
    case catalog
    case activity
    case settings
}
