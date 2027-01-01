import Foundation
import IsotopeCore

// MARK: - Contract

/// What an update operation needs: "give me this ISO on local disk".
/// A protocol so `UpdateEngine` can be tested without a network (DESIGN §7).
protocol ISOProviding: Sendable {
    /// The returned file is held against eviction until `endUse`; a call that
    /// throws leaves no hold behind.
    func ensureLocalISO(_ request: ISORequest,
                        progress: @escaping @Sendable (DownloadStage, TransferProgress) -> Void)
        async throws -> LocalISO
    /// Balances the cache hold `ensureLocalISO` took, so eviction can resume.
    /// `discard` (PRD F47) additionally deletes the file now that it has been
    /// placed, provided nothing else is still using it; the return is the bytes
    /// that freed.
    @discardableResult
    func endUse(cacheKey: String, discard: Bool) async -> Int64
    /// Operations that want the same file share one download, and these act for
    /// one of them. The transfer itself stops only when none of the others needs
    /// it. A paused operation gets its file when it is resumed, not before.
    ///
    /// False when there was no transfer to pause: still queued for a slot, or
    /// already finished.
    @discardableResult
    func pause(cacheKey: String, operationID: UUID) async -> Bool
    func resume(cacheKey: String, operationID: UUID) async
    func cancel(cacheKey: String, operationID: UUID) async
}

struct ISORequest: Sendable, Hashable {
    var sourceURL: URL
    /// Name as published — may be an archive (`…​.iso.zip`).
    var fileName: String
    var sha256: String?
    var expectedSizeBytes: Int64?
    /// Describes the download if it has to be resumed after a quit. Its version
    /// is part of `cacheKey` when there is no checksum.
    var context: DownloadContext?
    /// PRD F73: the same file on other servers, from the catalog's mirror
    /// rules. Never part of `cacheKey`: which server delivered the bytes does
    /// not change what they are, and the checksum is what proves that.
    var alternateURLs: [URL]
    /// Who is asking, for `pause`, `resume` and `cancel`.
    var operationID: UUID?

    init(sourceURL: URL, fileName: String, sha256: String? = nil,
         expectedSizeBytes: Int64? = nil, context: DownloadContext? = nil,
         alternateURLs: [URL] = [], operationID: UUID? = nil) {
        self.sourceURL = sourceURL
        self.fileName = fileName
        self.sha256 = sha256
        self.expectedSizeBytes = expectedSizeBytes
        self.context = context
        self.alternateURLs = alternateURLs
        self.operationID = operationID
    }

    var version: String? { context?.version }

    var cacheKey: String {
        DownloadArtifact.cacheKey(sha256: sha256, sourceURL: sourceURL, fileName: fileName, version: version)
    }

    /// The name the ISO takes once any archive is unwrapped.
    var isoFileName: String { DownloadArtifact.isoName(fromArchive: fileName) }
}

struct DownloadContext: Sendable, Hashable {
    var driveID: UUID
    var driveName: String
    var entryID: String
    var channelID: String
    var assignmentID: UUID
    /// The release being downloaded.
    var version: String? = nil
    /// What the user confirmed, so a resume can tell whether it is still the
    /// same update (PRD F86). Nil for a flash, which is always confirmed again.
    var confirmed: ConfirmedUpdate? = nil
}

/// A ready-to-copy ISO in the local cache. The caller holds a cache retain
/// until it calls `endUse`.
struct LocalISO: Sendable, Hashable {
    var url: URL
    var fileName: String
    var sizeBytes: Int64
    var cacheKey: String
    /// PRD F73: the server it was downloaded from, when that was a mirror
    /// rather than the catalog's own URL. Nil for cache hits and the original.
    var mirrorHost: String? = nil
}

enum DownloadStage: String, Sendable, Hashable {
    /// PRD F73: timing mirrors before a fresh download starts.
    case probing
    /// PRD F85: the connection was lost and the next attempt is due shortly.
    case reconnecting
    case cached, downloading, verifying, extracting
}

enum DownloadError: LocalizedError, Equatable {
    case checksumMismatch(fileName: String)
    case cancelled
    case transport(String)
    /// PRD F85: the connection was lost and none of the bytes could be kept.
    case nothingKept(String)
    case sizeMismatch(expected: Int64, actual: Int64)
    case httpStatus(Int, host: String)

    var errorDescription: String? {
        switch self {
        case .checksumMismatch(let fileName):
            // PRD F25's worked example, verbatim in spirit.
            return "Checksum mismatch on “\(fileName)”. The download was corrupted or the source's checksum file is stale. The file was discarded; try again."
        case .cancelled:
            return "The download was cancelled."
        case .transport(let message):
            return "The download failed: \(message)"
        case .nothingKept(let message):
            return "The download failed: \(message) The part that had arrived could not be kept, so trying again starts from the beginning."
        case .sizeMismatch(let expected, let actual):
            let e = ByteCountFormatter.string(fromByteCount: expected, countStyle: .file)
            let a = ByteCountFormatter.string(fromByteCount: actual, countStyle: .file)
            return "The download finished at \(a) but the source advertised \(e). The file was discarded; try again."
        case .httpStatus(let code, let host):
            let reason = HTTPURLResponse.localizedString(forStatusCode: code)
            return "\(host) refused the download (HTTP \(code), \(reason)). The source may have moved; check the catalog entry."
        }
    }
}

// MARK: - Manager

/// DESIGN §4.4. Owns the `URLSession`, the concurrency limit, resume data,
/// verification and the hand-off into `ISOCache`.
///
/// Requests are keyed by cache key, so two drives that need the same ISO share
/// one download and two copies (PRD F20, DESIGN §6).
actor DownloadManager: ISOProviding {
    private let cache: ISOCache
    private let hashing: Hashing
    private let extractor: ArchiveExtracting
    private let locations: CacheLocations
    private let transport: DownloadTransport
    private let partialFiles: PartialFiles
    /// Bytes of finished downloads that were never checked, because the app
    /// quit first. Deleted when this was created.
    nonisolated let reclaimedAtLaunch: Int64
    private let prober: MirrorProbing
    /// PRD F73: the Settings toggle. Read when a download starts.
    private var probesMirrors: Bool
    /// Running mirror probes, so cancel and pause can stop one mid-flight.
    private var probeTasks: [String: Task<[MirrorProbeResult], Never>] = [:]
    /// Alternates that delivered a file which then failed its checksum. Not
    /// offered again this session: re-probing would pick the same fast,
    /// wrong server every time the user pressed retry.
    private var distrustedMirrors: Set<URL> = []
    /// The URL each transfer started from, so a pause-and-resume in the same
    /// run still knows where its bytes came from (resume data does not say).
    private var sourcesInUse: [String: URL] = [:]

    /// PRD F19: max 2 concurrent downloads, configurable.
    private var maxConcurrent: Int
    private(set) var runningCount = 0
    /// Resumed with `true` when handed a slot, `false` when cancelled first.
    private var slotWaiters: [(key: String, continuation: CheckedContinuation<Bool, Never>)] = []
    var queuedCount: Int { slotWaiters.count }
    /// Set for good by `suspendForQuit`. Parking a transfer frees its slot, and
    /// a queued download must not take it while the app is quitting.
    private var isQuitting = false
    /// Set while a download's checksum is being computed, so cancel can stop it.
    private var verifyFlags: [String: CancellationFlag] = [:]

    private var inFlight: [String: Task<LocalISO, Error>] = [:]
    /// How many `ensureLocalISO` calls share each run; every one is owed a hold.
    private(set) var callers: [String: Int] = [:]
    /// How many calls wait for a cancelled run to end before they start their own.
    private(set) var callsWaitingForAnEnd = 0
    /// The `ensureLocalISO` calls that have not returned yet, by operation.
    private var waiters: [UUID: Waiter] = [:]
    /// Operations cancelled before their call got as far as waiting.
    private var cancelledEarly: Set<UUID> = []
    /// Operations cancelled between the end of their run and its delivery.
    private var leftAfterTheEnd: Set<UUID> = []

    private struct Waiter {
        let request: ISORequest
        let run: Task<LocalISO, Error>
        let number: Int
        let progress: @Sendable (DownloadStage, TransferProgress) -> Void
        var isPaused = false
        /// The finished download, while its operation is paused.
        var ready: LocalISO?
        var continuation: CheckedContinuation<LocalISO, Error>?
    }
    private var lastWaiterNumber = 0
    private var activeTasks: [String: ActiveTransfer] = [:]
    /// Tells a report from the running transfer from a late one of the attempt before.
    private var attempts: [String: UUID] = [:]
    /// What each in-flight transfer is for, so a quit can record it as
    /// interrupted without waiting for the delegate callback (PRD F19).
    private var activeRequests: [String: ISORequest] = [:]
    private var lastKnownBytes: [String: Int64] = [:]
    /// Parked: cleared by `resume`, checked before a transfer parks.
    private var pausedKeys: Set<String> = []
    /// Pause asked for but not yet reported by the session delegate. Cleared
    /// when the transfer reports, so a resume that beats the callback cannot
    /// make the pause look like a cancellation.
    private var pauseRequested: Set<String> = []
    private var cancelledKeys: Set<String> = []
    /// PRD F85: between losing the connection and having a slot to try again.
    private var reconnecting: Set<String> = []
    /// The timed part of that, so pause, cancel and quit can end it.
    private var reconnectWaits: [String: Task<Void, Never>] = [:]
    /// Returns after the given seconds, or at once when its task is cancelled.
    private let reconnectWait: @Sendable (TimeInterval) async -> Void
    /// For tests: runs between the refusal of one source and the turn to the next.
    private let beforeNextSource: (@Sendable () async -> Void)?
    private var pauseWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var interrupted: [String: InterruptedDownload] = [:]
    /// The list on disk could not be read or moved aside, so it is copied before
    /// it is replaced.
    private var isManifestUnreadable = false

    init(cache: ISOCache,
         locations: CacheLocations,
         hashing: Hashing,
         extractor: ArchiveExtracting = DittoArchiveExtractor(),
         maxConcurrent: Int = 2,
         sessionConfiguration: URLSessionConfiguration = .default,
         transport: DownloadTransport? = nil,
         partialFiles: PartialFiles = PartialFiles(),
         reconnectWait: @escaping @Sendable (TimeInterval) async -> Void = { seconds in
             try? await Task.sleep(for: .seconds(seconds))
         },
         beforeNextSource: (@Sendable () async -> Void)? = nil,
         prober: MirrorProbing = URLSessionMirrorProber(),
         probesMirrors: Bool = true) {
        self.cache = cache
        self.locations = locations
        self.hashing = hashing
        self.extractor = extractor
        self.maxConcurrent = max(1, maxConcurrent)
        self.prober = prober
        self.probesMirrors = probesMirrors
        self.partialFiles = partialFiles
        try? locations.ensureDirectoriesExist()
        // Before the first transfer, so none of them can be in use.
        self.reclaimedAtLaunch = Self.removeStagedFiles(in: locations.resume)
        self.reconnectWait = reconnectWait
        self.beforeNextSource = beforeNextSource
        self.transport = transport ?? URLSessionTransport(configuration: sessionConfiguration,
                                                          staging: locations.resume)
        var stored: [InterruptedDownload] = []
        do {
            stored = try JSONStore.loadMovingUnreadable([InterruptedDownload].self, from: locations.resumeManifest) ?? []
        } catch {
            isManifestUnreadable = true
        }
        self.interrupted = Self.withCurrentKeys(stored, in: locations, partialFiles: partialFiles)
    }

    private static func removeStagedFiles(in folder: URL) -> Int64 {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter(DownloadArtifact.isStagedFileName)
            .compactMap { PartialFiles.removeRegularFile(folder.appendingPathComponent($0)) }
            .reduce(0, +)
    }

    /// Moves what earlier builds kept under other keys to today's, file first: a
    /// launch cut short in between finds the same record and finishes the move.
    private static func withCurrentKeys(_ stored: [InterruptedDownload],
                                        in locations: CacheLocations,
                                        partialFiles: PartialFiles) -> [String: InterruptedDownload] {
        var records = Dictionary(stored.filter { $0.id == $0.currentID }.map { ($0.id, $0) },
                                 uniquingKeysWith: { first, _ in first })
        let moved = stored.filter { $0.id != $0.currentID }
        for var record in moved {
            let key = record.currentID
            let old = resumeFileURL(key: record.id, in: locations)
            if records[key] == nil {
                try? FileManager.default.moveItem(at: old, to: resumeFileURL(key: key, in: locations))
                record.id = key
                records[key] = record
            } else {
                partialFiles.remove(namedIn: try? Data(contentsOf: old),
                                    replacedBy: try? Data(contentsOf: resumeFileURL(key: key, in: locations)))
                try? FileManager.default.removeItem(at: old)
            }
        }
        if !moved.isEmpty { try? JSONStore.save(Array(records.values), to: locations.resumeManifest) }
        return records
    }

    func setMaxConcurrent(_ value: Int) {
        maxConcurrent = max(1, value)
        // A raised limit should let queued work start immediately.
        while !isQuitting, runningCount < maxConcurrent, !slotWaiters.isEmpty {
            slotWaiters.removeFirst().continuation.resume(returning: true)
            runningCount += 1
        }
    }

    /// PRD F73: off means every download comes from the catalog's own URL.
    func setProbesMirrors(_ value: Bool) {
        probesMirrors = value
    }

    // MARK: - Resume offers (PRD F19)

    /// Interrupted downloads with resume data still on disk, newest first. A
    /// paused or reconnecting one has a record too, but is not over. One whose
    /// partial file is gone counts no bytes: URLSession then starts from zero.
    func resumableDownloads() -> [InterruptedDownload] {
        interrupted.values
            .filter { inFlight[$0.id] == nil && FileManager.default.fileExists(atPath: resumeFileURL(key: $0.id).path) }
            .sorted { $0.interruptedAt > $1.interruptedAt }
            .map { record in
                guard let data = loadResumeData(key: record.id), partialFiles.isMissing(namedIn: data) else { return record }
                var emptied = record
                emptied.bytesDownloaded = 0
                return emptied
            }
    }

    /// The user gave up on an offer. A download in flight is not one: its
    /// partial file is in use.
    func discardResumable(key: String) {
        guard inFlight[key] == nil else { return }
        dropResumable(key: key)
    }

    /// Only for a download without a running transfer. Its partial file goes too.
    /// URLSession can leave one even when the download has finished: it does if
    /// the server sent the whole file again into a new one.
    private func dropResumable(key: String) {
        let resumeData = loadResumeData(key: key)
        interrupted[key] = nil
        try? FileManager.default.removeItem(at: resumeFileURL(key: key))
        persistInterrupted()
        discardPartial(resumeData)
    }

    /// Deletes the partial file behind resume data that nothing will use. When
    /// Isotope can't tell which file that is, it stays until macOS clears the
    /// temporary folder: URLSession has no way to delete it.
    private func discardPartial(_ resumeData: Data?) {
        guard let resumeData else { return }
        partialFiles.remove(namedIn: resumeData)
    }

    /// Without a checksum, bytes of another release at this address, or of an
    /// unknown one, can't be carried on with once a newer release is asked for.
    private func discardSuperseded(by request: ISORequest) {
        guard request.sha256?.isEmpty != false, let version = request.version else { return }
        let superseded = interrupted.values.filter {
            inFlight[$0.id] == nil && $0.isSuperseded(bySourceURL: request.sourceURL,
                                                      fileName: request.fileName, version: version)
        }
        for record in superseded { dropResumable(key: record.id) }
    }

    // MARK: - Clean quit (PRD F19)

    /// Called from `applicationShouldTerminate`: stop every in-flight transfer
    /// the way a pause does — producing resume data — and write both the resume
    /// files and the manifest before the process goes away, so a relaunch can
    /// offer to carry on.
    ///
    /// Returns the keys it parked, which is what the tests assert on.
    @discardableResult
    func suspendForQuit() async -> [String] {
        isQuitting = true
        // Still timing mirrors: nothing to save, only a transfer to prevent.
        for (key, probe) in probeTasks {
            pausedKeys.insert(key)
            probe.cancel()
        }
        // Between attempts: the resume data and the manifest were written when
        // the connection was lost.
        for key in reconnecting {
            pausedKeys.insert(key)
            reconnectWaits[key]?.cancel()
        }
        // Cancelled, but its transfer has not ended yet and may not before the
        // app is gone: nothing of it may be offered again.
        for key in activeTasks.keys where cancelledKeys.contains(key) { dropResumable(key: key) }
        let keys = activeTasks.keys.filter { !cancelledKeys.contains($0) }.sorted()
        guard !keys.isEmpty else { return [] }
        var collected: [(key: String, data: Data?)] = []
        for key in keys {
            guard let task = activeTasks[key] else { continue }
            pausedKeys.insert(key)
            pauseRequested.insert(key)
            let data: Data? = await withCheckedContinuation { continuation in
                task.stopKeepingData { continuation.resume(returning: $0) }
            }
            collected.append((key, data))
        }
        for (key, data) in collected {
            // Cancelled while its resume data was on the way.
            if cancelledKeys.contains(key) {
                dropResumable(key: key)
                discardPartial(data)
                continue
            }
            if let data { storeResumeDataSync(data, key: key) }
            guard let request = activeRequests[key] else { continue }
            interrupted[key] = interruptedRecord(request: request,
                                                 bytes: lastKnownBytes[key] ?? 0,
                                                 paused: true)
        }
        persistInterrupted()
        return collected.map(\.key).filter { !cancelledKeys.contains($0) }
    }

    // MARK: - Main entry point

    func ensureLocalISO(_ request: ISORequest,
                        progress: @escaping @Sendable (DownloadStage, TransferProgress) -> Void)
        async throws -> LocalISO {
        let key = request.cacheKey

        let operationID = request.operationID ?? UUID()
        repeat {
            // A cancelled run is no use to a new caller. Wait until it is gone.
            while cancelledKeys.contains(key), let dying = inFlight[key] {
                callsWaitingForAnEnd += 1
                _ = await dying.result
                callsWaitingForAnEnd -= 1
            }
            // Fast path: already cached and verified (PRD F20).
            if inFlight[key] == nil, let ready = await cachedISO(for: request) {
                progress(.cached, TransferProgress(completedBytes: ready.sizeBytes,
                                                   totalBytes: ready.sizeBytes))
                return ready
            }
        } while cancelledKeys.contains(key) && inFlight[key] != nil

        if cancelledEarly.remove(operationID) != nil { throw DownloadError.cancelled }

        // Coalesce: a second drive needing the same ISO joins the existing run.
        let task: Task<LocalISO, Error>
        if let existing = inFlight[key] {
            task = existing
            // The others paused it. This one did not.
            if !isQuitting, pausedKeys.contains(key) { resume(cacheKey: key) }
            if reconnecting.contains(key) {
                progress(.reconnecting, TransferProgress(completedBytes: lastKnownBytes[key] ?? 0,
                                                         totalBytes: request.expectedSizeBytes))
            }
        } else {
            cancelledKeys.remove(key)
            task = Task { [weak self] in
                guard let self else { throw DownloadError.cancelled }
                return try await self.run(request)
            }
            inFlight[key] = task
        }
        // `run` takes this caller's hold before it returns.
        callers[key, default: 0] += 1
        lastWaiterNumber += 1
        waiters[operationID] = Waiter(request: request, run: task, number: lastWaiterNumber, progress: progress)
        Task { await self.deliver(await task.result, to: operationID, from: task) }
        return try await withCheckedThrowingContinuation { waiters[operationID]?.continuation = $0 }
    }

    /// Ends the wait of one operation. A paused one keeps waiting for its resume.
    private func deliver(_ result: Result<LocalISO, Error>, to operationID: UUID,
                         from run: Task<LocalISO, Error>) async {
        guard let waiter = waiters[operationID], waiter.run == run else {
            // It left after the run had counted it, so its hold is nobody's.
            if leftAfterTheEnd.remove(operationID) != nil, case .success(let local) = result {
                await cache.release(key: local.cacheKey)
            }
            return
        }
        if waiter.isPaused, case .success(let local) = result {
            waiters[operationID]?.ready = local
            return
        }
        waiters[operationID] = nil
        waiter.continuation?.resume(with: result)
    }

    /// The others that still need the run `waiter` waits for.
    private func others(sharing waiter: Waiter, besides operationID: UUID) -> [Waiter] {
        waiters.filter { $0.key != operationID && $0.value.run == waiter.run }.map(\.value)
    }

    /// PRD F47: releasing the hold is the moment the file becomes deletable, so
    /// it is also the moment to delete it — the cache exists to save a second
    /// download, not to accumulate ISOs the user already has on a stick.
    /// Returns the bytes reclaimed, for the history line.
    @discardableResult
    func endUse(cacheKey: String, discard: Bool = false) async -> Int64 {
        await cache.release(key: cacheKey)
        guard discard, !cacheKey.isEmpty else { return 0 }
        return await cache.discardIfUnused(key: cacheKey)
    }

    // MARK: - Pause / resume / cancel

    @discardableResult
    func pause(cacheKey: String, operationID: UUID) -> Bool {
        guard let waiter = waiters[operationID], waiter.ready == nil,
              inFlight[cacheKey] == waiter.run else { return false }
        if waiter.isPaused { return true }
        let isPaused = others(sharing: waiter, besides: operationID).contains { !$0.isPaused }
            ? isTransferring(cacheKey) : pause(cacheKey: cacheKey)
        if isPaused { waiters[operationID]?.isPaused = true }
        return isPaused
    }

    private func isTransferring(_ key: String) -> Bool {
        probeTasks[key] != nil || activeTasks[key] != nil || reconnecting.contains(key)
    }

    func resume(cacheKey: String, operationID: UUID) {
        guard let waiter = waiters[operationID] else { return }
        waiters[operationID]?.isPaused = false
        if let ready = waiter.ready {
            waiters[operationID] = nil
            waiter.continuation?.resume(returning: ready)
        } else if inFlight[cacheKey] == waiter.run {
            resume(cacheKey: cacheKey)
        }
    }

    func cancel(cacheKey: String, operationID: UUID) async {
        guard let waiter = waiters[operationID] else {
            cancelledEarly.insert(operationID)
            return
        }
        let others = others(sharing: waiter, besides: operationID)
        let isRunning = inFlight[cacheKey] == waiter.run
        if isRunning, others.isEmpty {
            // Unpacking can't be stopped, and its file must not wait for a resume.
            waiters[operationID]?.isPaused = false
            return cancel(cacheKey: cacheKey)
        }
        waiters[operationID] = nil
        waiter.continuation?.resume(throwing: DownloadError.cancelled)
        if let ready = waiter.ready {
            await cache.release(key: ready.cacheKey)
        } else if isRunning {
            callers[cacheKey, default: 1] -= 1
            passOnRecord(key: cacheKey, from: waiter.request)
            if others.allSatisfy(\.isPaused) { pause(cacheKey: cacheKey) }
        } else {
            leftAfterTheEnd.insert(operationID)
        }
    }

    /// The record of a paused or reconnecting download names one operation. That
    /// one has gone, so a relaunch would offer the download to the wrong drive.
    private func passOnRecord(key: String, from request: ISORequest) {
        guard let old = interrupted[key] else { return }
        var record = interruptedRecord(request: activeRequests[key] ?? request, bytes: old.bytesDownloaded,
                                       paused: old.wasPaused)
        record.startedFromURL = old.startedFromURL
        record.interruptedAt = old.interruptedAt
        interrupted[key] = record
        persistInterrupted()
    }

    /// True once everyone who still waits for the run has paused it.
    private func isWantedOnlyByPaused(_ key: String) -> Bool {
        guard let run = inFlight[key] else { return false }
        let waiting = waiters.values.filter { $0.run == run }
        return !waiting.isEmpty && waiting.allSatisfy(\.isPaused)
    }

    // The transfer itself, whoever waits for it.

    @discardableResult
    func pause(cacheKey: String) -> Bool {
        // Still timing mirrors: nothing has been downloaded, so there is no
        // resume data to keep — stop probing and park before the transfer.
        if let probe = probeTasks[cacheKey] {
            pausedKeys.insert(cacheKey)
            probe.cancel()
            return true
        }
        // Between attempts: end the wait, or leave the queue for a slot, and park.
        if reconnecting.contains(cacheKey) {
            pausedKeys.insert(cacheKey)
            reconnectWaits[cacheKey]?.cancel()
            leaveSlotQueue(key: cacheKey)
            return true
        }
        // Without a transfer the answer is whether it is already parked, which
        // is so when another drive's operation paused the download they share.
        guard let task = activeTasks[cacheKey] else { return pausedKeys.contains(cacheKey) }
        pausedKeys.insert(cacheKey)
        pauseRequested.insert(cacheKey)
        let run = inFlight[cacheKey]
        task.stopKeepingData { [weak self] data in
            guard let self else { return }
            Task { await self.storeResumeData(data, key: cacheKey, from: run) }
        }
        return true
    }

    func resume(cacheKey: String) {
        pausedKeys.remove(cacheKey)
        let waiters = pauseWaiters.removeValue(forKey: cacheKey) ?? []
        for waiter in waiters { waiter.resume() }
    }

    func cancel(cacheKey: String) {
        cancelledKeys.insert(cacheKey)
        pausedKeys.remove(cacheKey)
        pauseRequested.remove(cacheKey)
        // Asking for the resume data is the only way to learn which file to delete.
        activeTasks[cacheKey]?.stopKeepingData { [weak self] data in
            guard let self else { return }
            Task { await self.discardPartial(data) }
        }
        probeTasks[cacheKey]?.cancel()
        reconnectWaits[cacheKey]?.cancel()
        verifyFlags[cacheKey]?.set()
        for waiter in pauseWaiters.removeValue(forKey: cacheKey) ?? [] { waiter.resume() }
        leaveSlotQueue(key: cacheKey)
        inFlight[cacheKey]?.cancel()
    }

    // MARK: - Pipeline

    /// A cache hit, already held for the caller.
    private func cachedISO(for request: ISORequest) async -> LocalISO? {
        // An archive's cache entry is the zip; the usable ISO is its child.
        guard let artifact = await cache.holdHit(
            sourceURL: request.sourceURL, sha256: request.sha256, version: request.version,
            isArchive: DownloadArtifact.isZipArchive(request.fileName))
        else { return nil }
        return LocalISO(url: await cache.fileURL(artifact), fileName: request.isoFileName,
                        sizeBytes: artifact.sizeBytes, cacheKey: artifact.key)
    }

    private func run(_ request: ISORequest) async throws -> LocalISO {
        let key = request.cacheKey
        defer {
            inFlight[key] = nil
            callers[key] = nil
            activeTasks[key] = nil
            attempts[key] = nil
            sourcesInUse[key] = nil
            reconnecting.remove(key)
            pausedKeys.remove(key)
        }
        // The concurrency slot is held by `download` around each transfer only:
        // a paused download must not keep a slot (PRD F19 — two paused
        // downloads would otherwise wedge the queue at max-2).
        let (downloaded, source) = try await download(request)
        // The partial file is now the whole one, so its resume data is void
        // whether or not the file passes.
        dropResumable(key: key)
        do {
            try await verify(downloaded, request: request)
        } catch {
            // PRD F25: a corrupt download is discarded, never cached.
            try? FileManager.default.removeItem(at: downloaded)
            if case DownloadError.checksumMismatch = error, let source, source != request.sourceURL {
                distrustedMirrors.insert(source)
            }
            throw error
        }

        // Cached under the catalog's URL whichever server sent it, so a later
        // cache lookup — which only knows that URL — still finds it.
        let artifact = try await cache.adopt(fileAt: downloaded, key: key, fileName: request.fileName,
                                             sha256: request.sha256, sourceURL: request.sourceURL,
                                             version: request.version, holds: 1)
        var local: LocalISO
        if DownloadArtifact.isZipArchive(request.fileName) {
            // The archive's hold only has to last until the ISO is out of it.
            do {
                local = try await unpack(artifact, request: request)
            } catch {
                await cache.release(key: artifact.key)
                throw error
            }
            await cache.release(key: artifact.key)
        } else {
            local = LocalISO(url: await cache.fileURL(artifact), fileName: request.isoFileName,
                             sizeBytes: artifact.sizeBytes, cacheKey: artifact.key)
        }
        local.mirrorHost = source.flatMap { $0 == request.sourceURL ? nil : $0.host }

        // One hold exists; each caller is owed one. Callers can join and leave during the
        // `await`, so this repeats until none did. Nothing may suspend between
        // the last check and the return, which closes the run to new callers.
        var held = 1
        while let owed = callers[key], owed != held {
            if owed > held {
                await cache.retain(key: local.cacheKey, count: owed - held)
            } else {
                for _ in owed..<held { await cache.release(key: local.cacheKey) }
            }
            held = owed
        }
        return local
    }

    /// Memtest86+ is only published as a zip; unpack once and cache the ISO so a
    /// second drive copies it straight out of the cache. The ISO comes back with
    /// one hold on it.
    private func unpack(_ archive: CachedArtifact, request: ISORequest) async throws -> LocalISO {
        emit(request.cacheKey, .extracting, TransferProgress(completedBytes: 0))
        let archiveURL = await cache.fileURL(archive)
        let scratch = locations.root.appendingPathComponent("extract-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let extractor = self.extractor
        let extracted = try await Task.detached(priority: .userInitiated) {
            try extractor.extractISO(from: archiveURL, into: scratch)
        }.value
        let childKey = DownloadArtifact.extractedCacheKey(parentKey: archive.key)
        let child = try await cache.adopt(fileAt: extracted, key: childKey,
                                          fileName: request.isoFileName,
                                          sha256: nil, sourceURL: nil,
                                          derivedFromKey: archive.key, version: request.version, holds: 1)
        return LocalISO(url: await cache.fileURL(child), fileName: request.isoFileName,
                        sizeBytes: child.sizeBytes, cacheKey: child.key)
    }

    /// Runs the transfer, honouring pause (which parks until `resume`) and
    /// cancel, and persisting resume data whenever it stops early.
    ///
    /// The concurrency slot is taken around the transfer itself and given back
    /// while the download is parked, so paused downloads never starve queued
    /// ones (PRD F19).
    ///
    /// PRD F73: a fresh start first times the mirrors (inside the slot, so
    /// probing never competes with a running download for the line) and then
    /// works down the ranking. Returns the file and the URL it came from — nil
    /// when that is unknown. A transfer resumed after a relaunch takes it from
    /// the manifest (the resume data pins the server, so nothing is re-probed).
    ///
    /// PRD F85: a lost connection is tried again after a growing wait, from the
    /// resume data. The slot is given back for the wait. A server that refuses
    /// the partial file gets one fresh start, from the ranked sources.
    private func download(_ request: ISORequest) async throws -> (file: URL, source: URL?) {
        let key = request.cacheKey
        discardSuperseded(by: request)
        var resumeData = loadResumeData(key: key)
        // After a relaunch the in-memory source is gone; the manifest kept it.
        // The URL may no longer be among the entry's candidates — it is only
        // used to name the host, never to fetch, so that does not matter.
        if resumeData != nil, sourcesInUse[key] == nil {
            sourcesInUse[key] = interrupted[key]?.startedFromURL
        }
        var sources: [URL]?
        var retry = DownloadRetry()
        var startedOver = false
        while true {
            if cancelledKeys.contains(key) {
                // As for a running transfer: a cancelled download leaves nothing.
                dropResumable(key: key)
                throw DownloadError.cancelled
            }
            // The last one that had not paused it left between two transfers.
            if isWantedOnlyByPaused(key) {
                pausedKeys.insert(key)
                await parkUntilResumed(key: key)
                continue
            }
            guard await acquireSlot(key: key) else {
                // Out of the queue without a slot: a cancel, or a pause between attempts.
                await parkUntilResumed(key: key)
                continue
            }
            let isRetry = reconnecting.remove(key) != nil
            // Cancelled while it waited for the slot it has just been given.
            if cancelledKeys.contains(key) {
                releaseSlot()
                dropResumable(key: key)
                throw DownloadError.cancelled
            }
            // Paused with the slot already on its way to this retry, or left to
            // paused ones while it queued.
            if isRetry && pausedKeys.contains(key) || isWantedOnlyByPaused(key) {
                pausedKeys.insert(key)
                if isRetry { reconnecting.insert(key) }
                releaseSlot()
                await parkUntilResumed(key: key)
                continue
            }
            if resumeData == nil, sources == nil {
                let ranked = await rankedSources(for: request)
                if cancelledKeys.contains(key) {
                    releaseSlot()
                    throw DownloadError.cancelled
                }
                // Paused while probing: give the slot back and park. Probing
                // runs again on resume — the fastest mirror may have changed.
                if pausedKeys.contains(key) {
                    releaseSlot()
                    await parkUntilResumed(key: key)
                    if cancelledKeys.contains(key) { throw DownloadError.cancelled }
                    continue
                }
                sources = ranked
            }
            do {
                let result = try await transferFromBestSource(request, resumeData: resumeData,
                                                              sources: sources ?? [request.sourceURL])
                releaseSlot()
                return result
            } catch let error as DownloadPause {
                releaseSlot()
                await parkUntilResumed(key: key)
                if cancelledKeys.contains(key) {
                    dropResumable(key: key)
                    throw DownloadError.cancelled
                }
                // The data can come after the transfer's end.
                resumeData = error.resumeData ?? loadResumeData(key: key)
            } catch let refusal as PartialRefused {
                releaseSlot()
                guard !startedOver else { throw refusal.error }
                startedOver = true
                resumeData = nil
                sources = nil
                lastKnownBytes[key] = 0
                emit(key, .downloading, TransferProgress(completedBytes: 0,
                                                         totalBytes: request.expectedSizeBytes))
            } catch let lost as LostConnection {
                releaseSlot()
                if cancelledKeys.contains(key) { continue }
                if lost.resumeData == nil, lost.bytes > 0 {
                    throw DownloadError.nothingKept(lost.message)
                }
                resumeData = lost.resumeData
                sources = nil
                if let seconds = retry.nextWait(afterFailureAt: lost.bytes) {
                    await waitToReconnect(key: key, seconds: seconds, bytes: lost.bytes,
                                          total: request.expectedSizeBytes)
                } else if !pausedKeys.contains(key) {
                    throw DownloadError.transport(lost.message)
                }
                await parkUntilResumed(key: key)
            } catch {
                releaseSlot()
                throw error
            }
        }
    }

    /// Ends early for a pause, a cancel or a quit, which cancel the wait's task.
    private func waitToReconnect(key: String, seconds: TimeInterval, bytes: Int64,
                                 total: Int64?) async {
        guard !pausedKeys.contains(key), !cancelledKeys.contains(key) else { return }
        emit(key, .reconnecting, TransferProgress(completedBytes: bytes, totalBytes: total))
        let reconnectWait = self.reconnectWait
        let wait = Task { await reconnectWait(seconds) }
        reconnectWaits[key] = wait
        await wait.value
        reconnectWaits[key] = nil
    }

    // MARK: - Mirrors (PRD F73)

    /// The URLs to try, best first; always contains the catalog's own URL.
    /// Probing is skipped — and costs nothing — when there is nothing to
    /// choose between or the user switched it off.
    private func rankedSources(for request: ISORequest) async -> [URL] {
        let key = request.cacheKey
        var seen: Set<URL> = [request.sourceURL]
        let alternates = request.alternateURLs.filter {
            !distrustedMirrors.contains($0) && seen.insert($0).inserted
        }
        guard probesMirrors, !alternates.isEmpty else { return [request.sourceURL] }
        emit(key, .probing, TransferProgress(completedBytes: 0))
        let prober = self.prober
        let candidates = [request.sourceURL] + alternates
        let probe = Task { await prober.probe(candidates) }
        probeTasks[key] = probe
        let results = await probe.value
        probeTasks[key] = nil
        return MirrorRanking.rank(primary: request.sourceURL, results: results,
                                  expectedSize: request.expectedSizeBytes)
    }

    /// Downloads from the first source that delivers. Moving on is only for a
    /// server that refused (an HTTP error) or failed before sending a byte; once
    /// data has flowed the failure is the transfer's, and the usual resume
    /// handling applies. The last source never moves on, so its failure is the
    /// one reported — a dead mirror degrades to the original, never to an error.
    private func transferFromBestSource(_ request: ISORequest, resumeData: Data?,
                                        sources: [URL]) async throws -> (file: URL, source: URL?) {
        let key = request.cacheKey
        if let resumeData {
            // nil (an old manifest) only means the history line does not name
            // a server.
            return (try await transfer(request, resumeData: resumeData, from: request.sourceURL,
                                       canFailOver: false), sourcesInUse[key])
        }
        let sources = sources.isEmpty ? [request.sourceURL] : sources
        for (index, url) in sources.enumerated() {
            sourcesInUse[key] = url
            do {
                let file = try await transfer(request, resumeData: nil, from: url,
                                              canFailOver: index < sources.count - 1)
                return (file, url)
            } catch is FailOver {
                await beforeNextSource?()
                if cancelledKeys.contains(key) { throw DownloadError.cancelled }
                if isWantedOnlyByPaused(key) {
                    pausedKeys.insert(key)
                    throw DownloadPause(resumeData: nil)
                }
            }
        }
        throw DownloadError.transport("No download source was available.")
    }

    private func transfer(_ request: ISORequest, resumeData: Data?, from url: URL,
                          canFailOver: Bool) async throws -> URL {
        let key = request.cacheKey
        // The slot was granted before the quit began. `download` gives it back
        // and then waits for one that never comes.
        if isQuitting { throw DownloadPause(resumeData: resumeData) }
        let expected = request.expectedSizeBytes
        // Until the server says where it carries on, what is known to be on disk.
        let kept = resumeData == nil ? 0
            : lastKnownBytes[key] ?? interrupted[key]?.bytesDownloaded ?? 0
        lastKnownBytes[key] = kept
        let progressBox = ProgressBox(kept: kept)
        let throttle = ProgressThrottle()
        let attempt = UUID()
        attempts[key] = attempt

        return try await withCheckedThrowingContinuation { continuation in
            activeRequests[key] = request
            activeTasks[key] = transport.start(resumeData.map(TransferStart.resuming) ?? .fresh(url),
                                               handlers: TransferHandlers(
                resumed: { offset in progressBox.carriesOn(from: offset) },
                progress: { [weak self] written, total, host in
                    let snapshot = progressBox.record(written: written, total: total > 0 ? total : expected)
                    // URLSession reports every few kilobytes — hundreds of times
                    // a second on a fast line. Forwarding each one queued work on
                    // this actor ahead of Cancel and Pause, and rebuilt the
                    // Activity row so often its buttons dropped clicks (PRD F62
                    // already throttles the copy for the same reason).
                    guard throttle.shouldEmit(force: snapshot.total.map { written >= $0 } ?? false)
                    else { return }
                    Task { await self?.reportProgress(key: key, attempt: attempt,
                                                      snapshot: snapshot, host: host) }
                },
                finish: { [weak self] result in
                    Task { await self?.finishTransfer(key: key, result: result,
                                                      request: request,
                                                      bytes: progressBox.written,
                                                      changedPartial: progressBox.changedPartial,
                                                      isResumed: resumeData != nil,
                                                      canFailOver: canFailOver,
                                                      continuation: continuation) }
                }))
        }
    }

    private func reportProgress(key: String, attempt: UUID,
                                snapshot: (written: Int64, total: Int64?), host: String?) {
        guard attempts[key] == attempt else { return }
        lastKnownBytes[key] = snapshot.written
        var estimator = rateEstimators[key] ?? TransferRateEstimator()
        estimator.record(totalBytes: snapshot.written, at: Date())
        rateEstimators[key] = estimator
        let remaining = (snapshot.total ?? 0) - snapshot.written
        emit(key, .downloading, TransferProgress(completedBytes: snapshot.written,
                                                 totalBytes: snapshot.total,
                                                 bytesPerSecond: estimator.bytesPerSecond,
                                                 eta: estimator.eta(remainingBytes: remaining),
                                                 serverHost: host))
    }

    private var rateEstimators: [String: TransferRateEstimator] = [:]

    private func finishTransfer(key: String, result: Result<URL, Error>, request: ISORequest,
                                bytes: Int64, changedPartial: Bool, isResumed: Bool, canFailOver: Bool,
                                continuation: CheckedContinuation<URL, Error>) {
        activeTasks[key] = nil
        attempts[key] = nil
        lastKnownBytes[key] = bytes
        activeRequests[key] = nil
        rateEstimators[key] = nil
        switch result {
        case .success(let url):
            // Finished before a pause could stop it, so there is no pause.
            pauseRequested.remove(key)
            pausedKeys.remove(key)
            continuation.resume(returning: url)
        case .failure(let error):
            let nsError = error as NSError
            let data = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
            if pauseRequested.remove(key) != nil, !cancelledKeys.contains(key) {
                // Deliberate pause: park, keep the bytes. (`pausedKeys` may
                // already have been cleared by a resume that beat this callback,
                // which is why the request flag is what decides.)
                record(request: request, bytes: bytes, paused: true)
                continuation.resume(throwing: DownloadPause(resumeData: data))
                return
            }
            if cancelledKeys.contains(key) || nsError.code == NSURLErrorCancelled {
                dropResumable(key: key)
                discardPartial(data)
                continuation.resume(throwing: DownloadError.cancelled)
                return
            }
            // The server answered with an error page: nothing to resume.
            if let downloadError = error as? DownloadError {
                dropResumable(key: key)
                // PRD F85: a fresh request may well be answered. The partial
                // file is gone either way: URLSession has put the error page in
                // its place.
                if isResumed, case .httpStatus = downloadError {
                    continuation.resume(throwing: PartialRefused(error: downloadError))
                    return
                }
                // PRD F73: a refusing server is skipped while another is
                // waiting. Its error page is not part of the ISO, however
                // many bytes of it arrived.
                if canFailOver, case .httpStatus = downloadError {
                    continuation.resume(throwing: FailOver())
                    return
                }
                continuation.resume(throwing: downloadError)
                return
            }
            // PRD F73: nothing arrived, so there is nothing to resume and no
            // reason not to try the next source.
            if canFailOver, bytes == 0 {
                discardPartial(data)
                continuation.resume(throwing: FailOver())
                return
            }
            // A real failure keeps its resume data so relaunch can offer it (F19).
            if let data {
                storeResumeDataSync(data, key: key)
            } else if changedPartial {
                // Resume data from before this attempt describes a partial file
                // that the attempt has since changed.
                dropResumable(key: key)
            }
            record(request: request, bytes: bytes, paused: false)
            if nsError.domain == NSURLErrorDomain,
               DownloadRetry.isLostConnection(urlErrorCode: nsError.code) {
                // Set here, not in `download`, so a pause that comes before
                // `download` runs again still finds something to pause.
                reconnecting.insert(key)
                continuation.resume(throwing: LostConnection(message: error.localizedDescription,
                                                             bytes: bytes,
                                                             resumeData: data ?? loadResumeData(key: key)))
                return
            }
            continuation.resume(throwing: DownloadError.transport(error.localizedDescription))
        }
    }

    private func parkUntilResumed(key: String) async {
        guard pausedKeys.contains(key) else { return }
        await withCheckedContinuation { continuation in
            pauseWaiters[key, default: []].append(continuation)
        }
    }

    private func verify(_ file: URL, request: ISORequest) async throws {
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        // Only a hard mismatch is fatal; many mirrors round or omit the size.
        if let expected = request.expectedSizeBytes, expected > 0, request.sha256 == nil,
           size > 0, abs(expected - size) > max(expected / 100, 1_048_576) {
            throw DownloadError.sizeMismatch(expected: expected, actual: size)
        }
        guard let expectedHash = request.sha256, !expectedHash.isEmpty else { return }
        emit(request.cacheKey, .verifying, TransferProgress(completedBytes: 0, totalBytes: size))
        let hashing = self.hashing
        let key = request.cacheKey
        let flag = CancellationFlag()
        if cancelledKeys.contains(key) { flag.set() }
        verifyFlags[key] = flag
        defer { verifyFlags[key] = nil }
        // Hashing knows the file size up front, so verification reports real
        // progress (DESIGN §5). Reported every 16 MB — often enough to move a
        // bar, rare enough not to flood the actor.
        let digest: String
        do {
            digest = try await Task.detached(priority: .userInitiated) { [weak self] in
                var nextReport: Int64 = 16 << 20
                return try hashing.sha256Hex(ofFileAt: file, shouldContinue: { !flag.isSet },
                                             progress: { read in
                    guard read >= nextReport else { return }
                    nextReport = read + (16 << 20)
                    Task { await self?.emitVerifyProgress(key: key, read: read, total: size) }
                })
            }.value
        } catch HashingError.cancelled {
            throw DownloadError.cancelled
        }
        guard checksumsMatch(digest, expectedHash) else {
            throw DownloadError.checksumMismatch(fileName: request.fileName)
        }
        emit(request.cacheKey, .verifying, TransferProgress(completedBytes: size, totalBytes: size))
    }

    private func emitVerifyProgress(key: String, read: Int64, total: Int64) {
        emit(key, .verifying, TransferProgress(completedBytes: read, totalBytes: total))
    }

    // MARK: - Slots

    /// False when the download left the queue without getting a slot.
    private func acquireSlot(key: String) async -> Bool {
        if !isQuitting, runningCount < maxConcurrent {
            runningCount += 1
            return true
        }
        return await withCheckedContinuation { continuation in
            slotWaiters.append((key, continuation))
        }
    }

    private func leaveSlotQueue(key: String) {
        let queued = slotWaiters.filter { $0.key == key }
        slotWaiters.removeAll { $0.key == key }
        for waiter in queued { waiter.continuation.resume(returning: false) }
    }

    private func releaseSlot() {
        // Over the limit after it was lowered: this slot goes, it is not passed on.
        if isQuitting || slotWaiters.isEmpty || runningCount > maxConcurrent {
            runningCount = max(0, runningCount - 1)
        } else {
            // Hand the slot straight over rather than decrementing and racing.
            slotWaiters.removeFirst().continuation.resume(returning: true)
        }
    }

    // MARK: - Resume bookkeeping

    private static func resumeFileURL(key: String, in locations: CacheLocations) -> URL {
        locations.resume.appendingPathComponent("\(key).resume")
    }

    private func resumeFileURL(key: String) -> URL { Self.resumeFileURL(key: key, in: locations) }

    private func loadResumeData(key: String) -> Data? {
        try? Data(contentsOf: resumeFileURL(key: key))
    }

    /// The data of a pause can come after a cancel, and even after another run has
    /// started under the same key. It goes by the run and not by the attempt,
    /// because `finishTransfer` may end the paused attempt first.
    private func storeResumeData(_ data: Data?, key: String, from run: Task<LocalISO, Error>?) {
        guard let data else { return }
        if !cancelledKeys.contains(key), inFlight[key] == run { return storeResumeDataSync(data, key: key) }
        // An offer made since then can be about the same file.
        if let offer = loadResumeData(key: key) {
            partialFiles.remove(namedIn: data, replacedBy: offer)
        } else {
            discardPartial(data)
        }
    }

    private func storeResumeDataSync(_ data: Data, key: String) {
        partialFiles.remove(namedIn: loadResumeData(key: key), replacedBy: data)
        try? FileManager.default.createDirectory(at: locations.resume, withIntermediateDirectories: true)
        try? data.write(to: resumeFileURL(key: key), options: [.atomic])
    }

    private func record(request: ISORequest, bytes: Int64, paused: Bool) {
        interrupted[request.cacheKey] = interruptedRecord(request: request, bytes: bytes,
                                                          paused: paused)
        persistInterrupted()
    }

    private func interruptedRecord(request: ISORequest, bytes: Int64,
                                   paused: Bool) -> InterruptedDownload {
        // The operation that started it may have been cancelled since.
        let sharing = waiters.values.filter { $0.request.cacheKey == request.cacheKey && $0.ready == nil }
        let starter = sharing.first { $0.request == request } ?? sharing.min { $0.number < $1.number }
        let context = starter?.request.context ?? request.context
        return InterruptedDownload(
            id: request.cacheKey, sourceURL: request.sourceURL, fileName: request.fileName,
            sha256: request.sha256, expectedSizeBytes: request.expectedSizeBytes,
            bytesDownloaded: bytes, driveID: context?.driveID, driveName: context?.driveName,
            entryID: context?.entryID, channelID: context?.channelID,
            assignmentID: context?.assignmentID, interruptedAt: Date(), wasPaused: paused,
            startedFromURL: sourcesInUse[request.cacheKey],
            installedFileName: context?.confirmed?.installedFileName,
            replacesFileName: context?.confirmed?.replacesFileName,
            confirmedVersion: context?.version,
            keepsOldVersions: context?.confirmed?.keepsOldVersions,
            keepsReplacedAsPinned: context?.confirmed?.keepsReplacedAsPinned,
            isoFolder: context?.confirmed?.isoFolder)
    }

    private func persistInterrupted() {
        do {
            if isManifestUnreadable {
                try JSONStore.keepUnreadable(locations.resumeManifest)
                isManifestUnreadable = false
            }
            try JSONStore.save(Array(interrupted.values), to: locations.resumeManifest)
        } catch {
            // They are still offered until Isotope quits.
        }
    }

    private func emit(_ key: String, _ stage: DownloadStage, _ progress: TransferProgress) {
        for waiter in waiters.values where waiter.request.cacheKey == key && !waiter.isPaused {
            waiter.progress(stage, progress)
        }
    }
}

/// Thrown internally when a transfer stops because the user paused it.
private struct DownloadPause: Error {
    var resumeData: Data?
}

/// Thrown internally when a source failed before delivering anything and
/// another is waiting to be tried (PRD F73).
private struct FailOver: Error {}

/// Thrown internally when a server answered a resumed request with an HTTP
/// error (PRD F85).
private struct PartialRefused: Error {
    var error: DownloadError
}

/// Thrown internally when a transfer lost its connection (PRD F85).
private struct LostConnection: Error {
    var message: String
    /// How much of the file had arrived, over all attempts.
    var bytes: Int64
    /// Nil when there is nothing to carry on from.
    var resumeData: Data?
}

/// Progress counters shared with the `URLSession` delegate queue.
private final class ProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _written: Int64
    private var _total: Int64?
    private var _changedPartial = false

    /// `kept` is what a resumed transfer starts with.
    init(kept: Int64) { _written = kept }

    var written: Int64 { lock.withLock { _written } }
    /// Whether this transfer added to the partial file, or dropped it.
    var changedPartial: Bool { lock.withLock { _changedPartial } }

    /// An `offset` of 0 means the server sends the whole file again.
    func carriesOn(from offset: Int64) {
        lock.withLock {
            _written = offset
            if offset == 0 { _changedPartial = true }
        }
    }

    func record(written: Int64, total: Int64?) -> (written: Int64, total: Int64?) {
        lock.withLock {
            _written = written
            _changedPartial = true
            if let total, total > 0 { _total = total }
            return (_written, _total)
        }
    }
}

// MARK: - Transport

enum TransferStart: Sendable {
    case fresh(URL)
    case resuming(Data)
}

struct TransferHandlers: Sendable {
    /// Where a resumed transfer carries on.
    var resumed: @Sendable (Int64) -> Void
    /// Bytes of the file on disk, its size (0 or less when unknown), and the
    /// host sending it after any redirect (PRD F82).
    var progress: @Sendable (Int64, Int64, String?) -> Void
    /// Called once. A failure carries resume data as URLSession's errors do.
    var finish: @Sendable (Result<URL, Error>) -> Void
}

/// Starts HTTP transfers. A seam because a `URLProtocol` stub cannot make
/// URLSession produce or accept resume data.
protocol DownloadTransport: Sendable {
    func start(_ start: TransferStart, handlers: TransferHandlers) -> ActiveTransfer
}

protocol ActiveTransfer: Sendable {
    /// Stops the transfer. Nil when it can't be resumed.
    func stopKeepingData(_ completion: @escaping @Sendable (Data?) -> Void)
}

final class URLSessionTransport: DownloadTransport {
    private let session: URLSession
    private let delegate: DownloadSessionDelegate

    init(configuration: URLSessionConfiguration, staging: URL) {
        // No timeoutIntervalForResource: a 6 GB ISO on a slow line is normal.
        configuration.timeoutIntervalForRequest = 60
        delegate = DownloadSessionDelegate(staging: staging)
        session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    func start(_ start: TransferStart, handlers: TransferHandlers) -> ActiveTransfer {
        let task: URLSessionDownloadTask
        switch start {
        case .fresh(let url): task = session.downloadTask(with: url)
        case .resuming(let data): task = session.downloadTask(withResumeData: data)
        }
        delegate.register(task, handlers: handlers)
        task.resume()
        return URLSessionTransfer(task: task)
    }
}

private struct URLSessionTransfer: ActiveTransfer {
    let task: URLSessionDownloadTask

    func stopKeepingData(_ completion: @escaping @Sendable (Data?) -> Void) {
        task.cancel(byProducingResumeData: completion)
    }
}

// MARK: - URLSession delegate

/// Bridges `URLSession`'s delegate callbacks (arbitrary queue) into the actor.
/// `didFinishDownloadingTo` must move the file before it returns, so that step
/// happens here rather than being hopped onto the actor.
final class DownloadSessionDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var handlers: [Int: TransferHandlers] = [:]
    private var finished: Set<Int> = []
    private let staging: URL

    init(staging: URL) {
        self.staging = staging
        super.init()
    }

    func register(_ task: URLSessionTask, handlers: TransferHandlers) {
        lock.withLock {
            self.handlers[task.taskIdentifier] = handlers
            self.finished.remove(task.taskIdentifier)
        }
    }

    private func complete(_ identifier: Int, _ result: Result<URL, Error>) {
        let handler: TransferHandlers? = lock.withLock {
            guard !finished.contains(identifier) else { return nil }
            finished.insert(identifier)
            return handlers.removeValue(forKey: identifier)
        }
        handler?.finish(result)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        let handler = lock.withLock { handlers[downloadTask.taskIdentifier] }
        handler?.progress(totalBytesWritten, totalBytesExpectedToWrite,
                          downloadTask.currentRequest?.url?.host)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didResumeAtOffset fileOffset: Int64, expectedTotalBytes: Int64) {
        let handler = lock.withLock { handlers[downloadTask.taskIdentifier] }
        handler?.resumed(fileOffset)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        // URLSession finishes a 403 or 404 like any other download, leaving the
        // error page where the ISO should be. Hashing that page reported a
        // checksum mismatch that no retry could fix.
        if let http = downloadTask.response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            try? FileManager.default.removeItem(at: location)
            let host = http.url?.host ?? downloadTask.originalRequest?.url?.host ?? "The server"
            complete(downloadTask.taskIdentifier,
                     .failure(DownloadError.httpStatus(http.statusCode, host: host)))
            return
        }
        let destination = staging.appendingPathComponent(DownloadArtifact.stagedFileName())
        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: location, to: destination)
            complete(downloadTask.taskIdentifier, .success(destination))
        } catch {
            complete(downloadTask.taskIdentifier, .failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else {
            // Success was already reported by didFinishDownloadingTo.
            lock.withLock { _ = handlers.removeValue(forKey: task.taskIdentifier) }
            return
        }
        complete(task.taskIdentifier, .failure(error))
    }
}

private extension NSLock {
    func withLock<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}
