import Foundation
import IsotopeCore

// MARK: - Contract

/// What an update operation needs: "give me this ISO on local disk".
/// A protocol so `UpdateEngine` can be tested without a network (DESIGN §7).
protocol ISOProviding: Sendable {
    func ensureLocalISO(_ request: ISORequest,
                        progress: @escaping @Sendable (DownloadStage, TransferProgress) -> Void)
        async throws -> LocalISO
    /// Balances the cache hold `ensureLocalISO` took, so eviction can resume.
    /// `discard` (PRD F47) additionally deletes the file now that it has been
    /// placed, provided nothing else is still using it; the return is the bytes
    /// that freed.
    @discardableResult
    func endUse(cacheKey: String, discard: Bool) async -> Int64
    func pause(cacheKey: String) async
    func resume(cacheKey: String) async
    func cancel(cacheKey: String) async
}

struct ISORequest: Sendable, Hashable {
    var sourceURL: URL
    /// Name as published — may be an archive (`…​.iso.zip`).
    var fileName: String
    var sha256: String?
    var expectedSizeBytes: Int64?
    /// Only used to describe the download if it has to be resumed after a quit.
    var context: DownloadContext?
    /// PRD F73: the same file on other servers, from the catalog's mirror
    /// rules. Never part of `cacheKey`: which server delivered the bytes does
    /// not change what they are, and the checksum is what proves that.
    var alternateURLs: [URL]

    init(sourceURL: URL, fileName: String, sha256: String? = nil,
         expectedSizeBytes: Int64? = nil, context: DownloadContext? = nil,
         alternateURLs: [URL] = []) {
        self.sourceURL = sourceURL
        self.fileName = fileName
        self.sha256 = sha256
        self.expectedSizeBytes = expectedSizeBytes
        self.context = context
        self.alternateURLs = alternateURLs
    }

    var cacheKey: String {
        DownloadArtifact.cacheKey(sha256: sha256, sourceURL: sourceURL, fileName: fileName)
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
    case cached, downloading, verifying, extracting
}

enum DownloadError: LocalizedError, Equatable {
    case checksumMismatch(fileName: String)
    case cancelled
    case transport(String)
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
    private let session: URLSession
    private let sessionDelegate: DownloadSessionDelegate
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
    /// PRD F83: what a running download needs to leave a slow server.
    private var switching: [String: SwitchState] = [:]
    private let switchPolicy: MirrorSwitchPolicy
    /// Seconds on a monotonic clock that stops while the Mac sleeps.
    private let clock: @Sendable () -> TimeInterval
    /// The transfer each key's caller is waiting on; a switch changes the task, not this.
    private var transfers: [String: Transfer] = [:]

    /// PRD F19: max 2 concurrent downloads, configurable.
    private var maxConcurrent: Int
    private var runningCount = 0
    /// Resumed with `true` when handed a slot, `false` when cancelled first.
    private var slotWaiters: [(key: String, continuation: CheckedContinuation<Bool, Never>)] = []
    /// Set while a download's checksum is being computed, so cancel can stop it.
    private var verifyFlags: [String: CancellationFlag] = [:]

    private var inFlight: [String: Task<LocalISO, Error>] = [:]
    private var observers: [String: [UUID: @Sendable (DownloadStage, TransferProgress) -> Void]] = [:]
    private var activeTasks: [String: URLSessionDownloadTask] = [:]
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
    private var pauseWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var interrupted: [String: InterruptedDownload] = [:]

    init(cache: ISOCache,
         locations: CacheLocations,
         hashing: Hashing,
         extractor: ArchiveExtracting = DittoArchiveExtractor(),
         maxConcurrent: Int = 2,
         sessionConfiguration: URLSessionConfiguration = .default,
         prober: MirrorProbing = URLSessionMirrorProber(),
         probesMirrors: Bool = true,
         switchPolicy: MirrorSwitchPolicy = .standard,
         clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.cache = cache
        self.locations = locations
        self.hashing = hashing
        self.extractor = extractor
        self.maxConcurrent = max(1, maxConcurrent)
        self.prober = prober
        self.probesMirrors = probesMirrors
        self.switchPolicy = switchPolicy
        self.clock = clock
        try? locations.ensureDirectoriesExist()
        let delegate = DownloadSessionDelegate(staging: locations.resume)
        self.sessionDelegate = delegate
        // No timeoutIntervalForResource: a 6 GB ISO on a slow line is normal.
        sessionConfiguration.timeoutIntervalForRequest = 60
        self.session = URLSession(configuration: sessionConfiguration,
                                  delegate: delegate, delegateQueue: nil)
        let stored = (try? JSONStore.load([InterruptedDownload].self, from: locations.resumeManifest)) ?? nil
        self.interrupted = Dictionary(uniqueKeysWithValues: (stored ?? []).map { ($0.id, $0) })
    }

    func setMaxConcurrent(_ value: Int) {
        maxConcurrent = max(1, value)
        // A raised limit should let queued work start immediately.
        while runningCount < maxConcurrent, !slotWaiters.isEmpty {
            slotWaiters.removeFirst().continuation.resume(returning: true)
            runningCount += 1
        }
    }

    /// PRD F73: off means every download comes from the catalog's own URL.
    func setProbesMirrors(_ value: Bool) {
        probesMirrors = value
    }

    // MARK: - Resume offers (PRD F19)

    /// Interrupted downloads with resume data still on disk, newest first.
    func resumableDownloads() -> [InterruptedDownload] {
        interrupted.values
            .filter { FileManager.default.fileExists(atPath: resumeFileURL(key: $0.id).path) }
            .sorted { $0.interruptedAt > $1.interruptedAt }
    }

    func discardResumable(key: String) {
        interrupted[key] = nil
        try? FileManager.default.removeItem(at: resumeFileURL(key: key))
        persistInterrupted()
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
        let keys = activeTasks.keys.sorted()
        guard !keys.isEmpty else { return [] }
        var collected: [(key: String, data: Data?)] = []
        for key in keys {
            dropSwitchAttempt(key: key)
            guard let task = activeTasks[key] else { continue }
            pausedKeys.insert(key)
            pauseRequested.insert(key)
            let data: Data? = await withCheckedContinuation { continuation in
                task.cancel(byProducingResumeData: { continuation.resume(returning: $0) })
            }
            collected.append((key, data))
        }
        for (key, data) in collected {
            if let data { storeResumeDataSync(data, key: key) }
            guard let request = activeRequests[key] else { continue }
            interrupted[key] = interruptedRecord(request: request,
                                                 bytes: lastKnownBytes[key] ?? 0,
                                                 paused: true)
        }
        persistInterrupted()
        return collected.map(\.key)
    }

    // MARK: - Main entry point

    func ensureLocalISO(_ request: ISORequest,
                        progress: @escaping @Sendable (DownloadStage, TransferProgress) -> Void)
        async throws -> LocalISO {
        let key = request.cacheKey

        // Fast path: already cached and verified (PRD F20).
        if let ready = await cachedISO(for: request) {
            progress(.cached, TransferProgress(completedBytes: ready.sizeBytes,
                                               totalBytes: ready.sizeBytes))
            await cache.retain(key: ready.cacheKey)
            return ready
        }

        let observerID = UUID()
        observers[key, default: [:]][observerID] = progress
        defer { observers[key]?[observerID] = nil }

        // Coalesce: a second drive needing the same ISO joins the existing run.
        let task: Task<LocalISO, Error>
        if let existing = inFlight[key] {
            task = existing
        } else {
            cancelledKeys.remove(key)
            task = Task { [weak self] in
                guard let self else { throw DownloadError.cancelled }
                return try await self.run(request)
            }
            inFlight[key] = task
        }
        do {
            let result = try await task.value
            await cache.retain(key: result.cacheKey)
            return result
        } catch {
            throw error
        }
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

    func pause(cacheKey: String) {
        // Still timing mirrors: nothing has been downloaded, so there is no
        // resume data to keep — stop probing and park before the transfer.
        if let probe = probeTasks[cacheKey] {
            pausedKeys.insert(cacheKey)
            probe.cancel()
            return
        }
        guard let task = activeTasks[cacheKey] else { return }
        dropSwitchAttempt(key: cacheKey)
        pausedKeys.insert(cacheKey)
        pauseRequested.insert(cacheKey)
        task.cancel(byProducingResumeData: { [weak self] data in
            guard let self else { return }
            Task { await self.storeResumeData(data, key: cacheKey) }
        })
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
        dropSwitchAttempt(key: cacheKey)
        activeTasks[cacheKey]?.cancel()
        probeTasks[cacheKey]?.cancel()
        verifyFlags[cacheKey]?.set()
        for waiter in pauseWaiters.removeValue(forKey: cacheKey) ?? [] { waiter.resume() }
        // Still queued for a download slot: leave the queue without taking one.
        let queued = slotWaiters.filter { $0.key == cacheKey }
        slotWaiters.removeAll { $0.key == cacheKey }
        for waiter in queued { waiter.continuation.resume(returning: false) }
        inFlight[cacheKey]?.cancel()
    }

    // MARK: - Pipeline

    private func cachedISO(for request: ISORequest) async -> LocalISO? {
        guard let artifact = await cache.hit(sourceURL: request.sourceURL, sha256: request.sha256)
        else { return nil }
        // An archive's cache entry is the zip; the usable ISO is its child.
        if DownloadArtifact.isZipArchive(artifact.fileName) || DownloadArtifact.isZipArchive(request.fileName) {
            guard let child = await cache.extracted(fromKey: artifact.key) else { return nil }
            return LocalISO(url: await cache.fileURL(child), fileName: request.isoFileName,
                            sizeBytes: child.sizeBytes, cacheKey: child.key)
        }
        return LocalISO(url: await cache.fileURL(artifact), fileName: request.isoFileName,
                        sizeBytes: artifact.sizeBytes, cacheKey: artifact.key)
    }

    private func run(_ request: ISORequest) async throws -> LocalISO {
        let key = request.cacheKey
        defer {
            inFlight[key] = nil
            observers[key] = nil
            activeTasks[key] = nil
            sourcesInUse[key] = nil
            switching[key] = nil
        }
        // The concurrency slot is held by `download` around each transfer only:
        // a paused download must not keep a slot (PRD F19 — two paused
        // downloads would otherwise wedge the queue at max-2).
        let (downloaded, source) = try await download(request)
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
        discardResumable(key: key)

        // Cached under the catalog's URL whichever server sent it, so a later
        // cache lookup — which only knows that URL — still finds it.
        let artifact = try await cache.adopt(fileAt: downloaded, key: key, fileName: request.fileName,
                                             sha256: request.sha256, sourceURL: request.sourceURL)
        let mirrorHost = source.flatMap { $0 == request.sourceURL ? nil : $0.host }
        guard DownloadArtifact.isZipArchive(request.fileName) else {
            return LocalISO(url: await cache.fileURL(artifact), fileName: request.isoFileName,
                            sizeBytes: artifact.sizeBytes, cacheKey: artifact.key,
                            mirrorHost: mirrorHost)
        }
        var unpacked = try await unpack(artifact, request: request)
        unpacked.mirrorHost = mirrorHost
        return unpacked
    }

    /// Memtest86+ is only published as a zip; unpack once and cache the ISO so a
    /// second drive copies it straight out of the cache.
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
                                          derivedFromKey: archive.key)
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
    private func download(_ request: ISORequest) async throws -> (file: URL, source: URL?) {
        let key = request.cacheKey
        var resumeData = loadResumeData(key: key)
        // After a relaunch the in-memory source is gone; the manifest kept it.
        // The URL may no longer be among the entry's candidates — it is only
        // used to name the host, never to fetch, so that does not matter.
        if resumeData != nil, sourcesInUse[key] == nil {
            sourcesInUse[key] = interrupted[key]?.startedFromURL
        }
        var sources: [URL]?
        while true {
            if cancelledKeys.contains(key) { throw DownloadError.cancelled }
            try await acquireSlot(key: key)
            // Cancelled while it waited for the slot it has just been given.
            if cancelledKeys.contains(key) {
                releaseSlot()
                throw DownloadError.cancelled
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
                resumeData = error.resumeData ?? loadResumeData(key: key)
                await parkUntilResumed(key: key)
                if cancelledKeys.contains(key) { throw DownloadError.cancelled }
            } catch {
                releaseSlot()
                throw error
            }
        }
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
        var state = switching[key] ?? SwitchState(window: switchPolicy.window)
        state.candidates = candidates
        state.speeds = Dictionary(results.compactMap { result in
            result.bytesPerSecond.map { (result.url, $0) }
        }, uniquingKeysWith: max)
        switching[key] = state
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
        var sources = sources.isEmpty ? [request.sourceURL] : sources
        // Starting over after a switch (a pause that kept no resume data) must
        // not go back to the server it left.
        if let switched = switching[key]?.switchedTo, !distrustedMirrors.contains(switched) {
            sources = [switched] + sources.filter { $0 != switched }
        }
        for (index, url) in sources.enumerated() {
            sourcesInUse[key] = url
            do {
                let file = try await transfer(request, resumeData: nil, from: url,
                                              canFailOver: index < sources.count - 1)
                // Not `url`: a switch (F83) may have finished it elsewhere.
                return (file, sourcesInUse[key])
            } catch is FailOver {
                if cancelledKeys.contains(key) { throw DownloadError.cancelled }
            }
        }
        throw DownloadError.transport("No download source was available.")
    }

    private func transfer(_ request: ISORequest, resumeData: Data?, from url: URL,
                          canFailOver: Bool) async throws -> URL {
        let key = request.cacheKey
        return try await withCheckedThrowingContinuation { continuation in
            transfers[key] = Transfer(request: request, canFailOver: canFailOver,
                                      continuation: continuation)
            let task = makeTask(request, resumeData: resumeData, from: url)
            switching[key]?.recent = RecentSpeed(window: switchPolicy.window)
            activeTasks[key] = task
            activeRequests[key] = request
            task.resume()
        }
    }

    private func makeTask(_ request: ISORequest, resumeData: Data?,
                          from url: URL) -> URLSessionDownloadTask {
        let key = request.cacheKey
        let expected = request.expectedSizeBytes
        let progressBox = ProgressBox()
        let throttle = ProgressThrottle()
        let task: URLSessionDownloadTask = resumeData.map { session.downloadTask(withResumeData: $0) }
            ?? session.downloadTask(with: url)
        let id = task.taskIdentifier
        sessionDelegate.register(task, handlers: DownloadSessionDelegate.Handlers(
            progress: { [weak self, weak task] written, total in
                let snapshot = progressBox.record(written: written, total: total > 0 ? total : expected)
                // URLSession reports every few kilobytes — hundreds of times
                // a second on a fast line. Forwarding each one queued work on
                // this actor ahead of Cancel and Pause, and rebuilt the
                // Activity row so often its buttons dropped clicks (PRD F62
                // already throttles the copy for the same reason).
                guard throttle.shouldEmit(force: snapshot.total.map { written >= $0 } ?? false)
                else { return }
                let status = (task?.response as? HTTPURLResponse)?.statusCode
                let update = TaskProgress(
                    written: snapshot.written, total: snapshot.total,
                    host: task?.currentRequest?.url?.host,
                    isFileData: status.map { (200..<300).contains($0) } ?? false)
                Task { await self?.reportProgress(key: key, taskID: id, update: update) }
            },
            finish: { [weak self] result in
                Task { await self?.taskFinished(key: key, taskID: id, result: result,
                                                bytes: progressBox.written) }
            }))
        return task
    }

    private func reportProgress(key: String, taskID: Int, update: TaskProgress) {
        if switching[key]?.challenger?.task.taskIdentifier == taskID {
            // An error page is not the new transfer starting.
            guard update.isFileData, update.written > 0 else { return }
            if let total = update.total, total != switching[key]?.totalBytes {
                dropSwitchAttempt(key: key)
                return
            }
            guard commitSwitch(key: key) else { return }
        }
        // A replaced task can still have reports queued.
        guard activeTasks[key]?.taskIdentifier == taskID else { return }
        lastKnownBytes[key] = update.written
        var estimator = rateEstimators[key] ?? TransferRateEstimator()
        estimator.record(totalBytes: update.written, at: Date())
        rateEstimators[key] = estimator
        let remaining = (update.total ?? 0) - update.written
        emit(key, .downloading, TransferProgress(completedBytes: update.written,
                                                 totalBytes: update.total,
                                                 bytesPerSecond: estimator.bytesPerSecond,
                                                 eta: estimator.eta(remainingBytes: remaining),
                                                 serverHost: update.host))
        judgeSpeed(key: key, written: update.written, total: update.total)
    }

    private var rateEstimators: [String: TransferRateEstimator] = [:]

    private func taskFinished(key: String, taskID: Int, result: Result<URL, Error>, bytes: Int64) {
        if switching[key]?.challenger?.task.taskIdentifier == taskID {
            // A new server that failed before taking over changes nothing:
            // the old transfer is still running.
            guard case .success(let file) = result else {
                switching[key]?.challenger = nil
                return
            }
            guard commitSwitch(key: key) else {
                try? FileManager.default.removeItem(at: file)
                return
            }
        }
        guard activeTasks[key]?.taskIdentifier == taskID else {
            if case .success(let file) = result { try? FileManager.default.removeItem(at: file) }
            return
        }
        finishTransfer(key: key, result: result, bytes: bytes)
    }

    // MARK: - Leaving a slow server (PRD F83)

    private func judgeSpeed(key: String, written: Int64, total: Int64?) {
        guard probesMirrors, var state = switching[key], let current = sourcesInUse[key],
              let total, !pausedKeys.contains(key), !cancelledKeys.contains(key) else { return }
        let now = clock()
        state.recent.record(bytes: written, at: now)
        state.totalBytes = total
        state.writtenBytes = written
        if state.probe == nil, state.challenger == nil,
           switchPolicy.shouldProbeAgain(recentSpeed: state.recent.bytesPerSecond,
                                         probedSpeed: state.speeds[current],
                                         remainingBytes: total - written,
                                         sinceLastProbe: state.lastProbe.map { now - $0 },
                                         switches: state.switches) {
            let candidates = state.candidates.filter {
                !distrustedMirrors.contains($0) && !state.left.contains($0)
            }
            if candidates.contains(where: { $0 != current }) {
                state.lastProbe = now
                let prober = self.prober
                state.probe = Task { [weak self] in
                    let results = await prober.probe(candidates)
                    guard !Task.isCancelled else { return }
                    await self?.considerSwitch(key: key, from: current, results: results)
                }
            }
        }
        switching[key] = state
    }

    private func considerSwitch(key: String, from current: URL, results: [MirrorProbeResult]) {
        guard var state = switching[key] else { return }
        state.probe = nil
        defer { switching[key] = state }
        // The download may have been paused, finished or cancelled meanwhile.
        guard probesMirrors, !pausedKeys.contains(key), !cancelledKeys.contains(key),
              sourcesInUse[key] == current, let old = activeTasks[key], old.state == .running,
              // Otherwise its partial file could not be found to delete.
              PartialDownload.canBeFound(old.response),
              let request = activeRequests[key], let recent = state.recent.bytesPerSecond,
              let target = switchPolicy.target(
                // A server already left is not taken back: a short probe can
                // be quick on one that slows down afterwards.
                in: results.filter {
                    !distrustedMirrors.contains($0.url) && !state.left.contains($0.url)
                }, current: current,
                totalBytes: state.totalBytes,
                remainingBytes: state.totalBytes - state.writtenBytes, recentSpeed: recent)
        else { return }
        // From byte zero: resume data is never carried to another server.
        let task = makeTask(request, resumeData: nil, from: target.url)
        state.challenger = Challenger(task: task, url: target.url, speed: target.speed)
        task.resume()
    }

    /// The new server is sending the file: only now is the old partial let go.
    private func commitSwitch(key: String) -> Bool {
        guard var state = switching[key], let challenger = state.challenger else { return false }
        guard probesMirrors, !pauseRequested.contains(key), !cancelledKeys.contains(key),
              let old = activeTasks[key], old.state == .running else {
            dropSwitchAttempt(key: key)
            return false
        }
        if let previous = sourcesInUse[key] { state.left.insert(previous) }
        activeTasks[key] = challenger.task
        sourcesInUse[key] = challenger.url
        transfers[key]?.canFailOver = false
        state.challenger = nil
        state.switches += 1
        state.switchedTo = challenger.url
        state.speeds[challenger.url] = challenger.speed
        state.recent = RecentSpeed(window: switchPolicy.window)
        switching[key] = state
        rateEstimators[key] = nil
        lastKnownBytes[key] = 0
        PartialDownload.abandon(old)
        // Resume data left from an earlier pause names the old server.
        discardResumable(key: key)
        return true
    }

    /// Forgets a probe or a second transfer that has not taken over.
    private func dropSwitchAttempt(key: String) {
        switching[key]?.probe?.cancel()
        switching[key]?.probe = nil
        if let task = switching[key]?.challenger?.task { PartialDownload.abandon(task) }
        switching[key]?.challenger = nil
    }

    private func finishTransfer(key: String, result: Result<URL, Error>, bytes: Int64) {
        guard let transfer = transfers.removeValue(forKey: key) else { return }
        let (request, canFailOver, continuation) =
            (transfer.request, transfer.canFailOver, transfer.continuation)
        dropSwitchAttempt(key: key)
        activeTasks[key] = nil
        activeRequests[key] = nil
        rateEstimators[key] = nil
        switch result {
        case .success(let url):
            continuation.resume(returning: url)
        case .failure(let error):
            let nsError = error as NSError
            let data = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
            if pauseRequested.remove(key) != nil {
                // Deliberate pause: park, keep the bytes. (`pausedKeys` may
                // already have been cleared by a resume that beat this callback,
                // which is why the request flag is what decides.)
                record(request: request, bytes: bytes, paused: true)
                continuation.resume(throwing: DownloadPause(resumeData: data))
                return
            }
            if cancelledKeys.contains(key) || nsError.code == NSURLErrorCancelled {
                discardResumable(key: key)
                continuation.resume(throwing: DownloadError.cancelled)
                return
            }
            // The server answered with an error page: nothing to resume.
            if let downloadError = error as? DownloadError {
                discardResumable(key: key)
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
                continuation.resume(throwing: FailOver())
                return
            }
            // A real failure keeps its resume data so relaunch can offer it (F19).
            if let data { storeResumeDataSync(data, key: key) }
            record(request: request, bytes: bytes, paused: false)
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

    private func acquireSlot(key: String) async throws {
        if runningCount < maxConcurrent {
            runningCount += 1
            return
        }
        let granted = await withCheckedContinuation { continuation in
            slotWaiters.append((key, continuation))
        }
        guard granted else { throw DownloadError.cancelled }
    }

    private func releaseSlot() {
        if slotWaiters.isEmpty {
            runningCount = max(0, runningCount - 1)
        } else {
            // Hand the slot straight over rather than decrementing and racing.
            slotWaiters.removeFirst().continuation.resume(returning: true)
        }
    }

    // MARK: - Resume bookkeeping

    private func resumeFileURL(key: String) -> URL {
        locations.resume.appendingPathComponent("\(key).resume")
    }

    private func loadResumeData(key: String) -> Data? {
        try? Data(contentsOf: resumeFileURL(key: key))
    }

    private func storeResumeData(_ data: Data?, key: String) {
        guard let data else { return }
        storeResumeDataSync(data, key: key)
    }

    private func storeResumeDataSync(_ data: Data, key: String) {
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
        let context = request.context
        return InterruptedDownload(
            id: request.cacheKey, sourceURL: request.sourceURL, fileName: request.fileName,
            sha256: request.sha256, expectedSizeBytes: request.expectedSizeBytes,
            bytesDownloaded: bytes, driveID: context?.driveID, driveName: context?.driveName,
            entryID: context?.entryID, channelID: context?.channelID,
            assignmentID: context?.assignmentID, interruptedAt: Date(), wasPaused: paused,
            startedFromURL: sourcesInUse[request.cacheKey])
    }

    private func persistInterrupted() {
        try? JSONStore.save(Array(interrupted.values), to: locations.resumeManifest)
    }

    private func emit(_ key: String, _ stage: DownloadStage, _ progress: TransferProgress) {
        guard let registered = observers[key] else { return }
        for observer in registered.values { observer(stage, progress) }
    }
}

private struct Transfer {
    var request: ISORequest
    var canFailOver: Bool
    var continuation: CheckedContinuation<URL, Error>
}

private struct SwitchState {
    var candidates: [URL] = []
    /// What each server showed when last probed for this download.
    var speeds: [URL: Double] = [:]
    var recent: RecentSpeed
    var totalBytes: Int64 = 0
    var writtenBytes: Int64 = 0
    var lastProbe: TimeInterval?
    var switches = 0
    var switchedTo: URL?
    var left: Set<URL> = []
    var probe: Task<Void, Never>?
    var challenger: Challenger?

    init(window: TimeInterval) { recent = RecentSpeed(window: window) }
}

/// A second transfer that takes over once it is receiving the file.
private struct Challenger {
    var task: URLSessionDownloadTask
    var url: URL
    var speed: Double
}

private struct TaskProgress: Sendable {
    var written: Int64
    var total: Int64?
    var host: String?
    var isFileData: Bool
}

/// Thrown internally when a transfer stops because the user paused it.
private struct DownloadPause: Error {
    var resumeData: Data?
}

/// Thrown internally when a source failed before delivering anything and
/// another is waiting to be tried (PRD F73).
private struct FailOver: Error {}

/// Progress counters shared with the `URLSession` delegate queue.
private final class ProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _written: Int64 = 0
    private var _total: Int64?

    var written: Int64 { lock.withLock { _written } }

    func record(written: Int64, total: Int64?) -> (written: Int64, total: Int64?) {
        lock.withLock {
            _written = written
            if let total, total > 0 { _total = total }
            return (_written, _total)
        }
    }
}

// MARK: - Partial files

/// `URLSession` keeps a cancelled download's partial file in the temporary
/// folder, so abandoning one for another server has to delete it. Its name is
/// only available from resume data.
enum PartialDownload {
    private static let prefix = "CFNetworkDownload_"

    /// Whether this response will yield resume data.
    static func canBeFound(_ response: URLResponse?) -> Bool {
        guard let http = response as? HTTPURLResponse,
              http.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased() == "bytes"
        else { return false }
        return http.value(forHTTPHeaderField: "ETag") != nil
            || http.value(forHTTPHeaderField: "Last-Modified") != nil
    }

    /// The partial file named in resume data (a keyed archive), if any.
    static func fileName(inResumeData data: Data) -> String? {
        let plist = try? PropertyListSerialization.propertyList(from: data, format: nil)
        let objects = (plist as? [String: Any])?["$objects"] as? [Any] ?? []
        return objects.lazy
            .compactMap { ($0 as? String).map { ($0 as NSString).lastPathComponent } }
            .first { $0.hasPrefix(prefix) && $0.hasSuffix(".tmp") }
    }

    static func abandon(_ task: URLSessionDownloadTask) {
        task.cancel(byProducingResumeData: { data in
            guard let name = data.flatMap(fileName(inResumeData:)) else { return }
            try? FileManager.default.removeItem(
                at: FileManager.default.temporaryDirectory.appendingPathComponent(name))
        })
    }
}

// MARK: - URLSession delegate

/// Bridges `URLSession`'s delegate callbacks (arbitrary queue) into the actor.
/// `didFinishDownloadingTo` must move the file before it returns, so that step
/// happens here rather than being hopped onto the actor.
final class DownloadSessionDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    struct Handlers {
        var progress: @Sendable (Int64, Int64) -> Void
        var finish: @Sendable (Result<URL, Error>) -> Void
    }

    private let lock = NSLock()
    private var handlers: [Int: Handlers] = [:]
    private var finished: Set<Int> = []
    private let staging: URL

    init(staging: URL) {
        self.staging = staging
        super.init()
    }

    func register(_ task: URLSessionTask, handlers: Handlers) {
        lock.withLock {
            self.handlers[task.taskIdentifier] = handlers
            self.finished.remove(task.taskIdentifier)
        }
    }

    private func complete(_ identifier: Int, _ result: Result<URL, Error>) {
        let handler: Handlers? = lock.withLock {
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
        handler?.progress(totalBytesWritten, totalBytesExpectedToWrite)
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
        let destination = staging.appendingPathComponent("download-\(UUID().uuidString)")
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
