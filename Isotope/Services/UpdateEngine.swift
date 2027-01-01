import Foundation
import IsotopeCore

// MARK: - Errors (PRD F25: every failure is actionable)

enum UpdateError: LocalizedError, Equatable {
    case driveNotConnected(String)
    case driveReadOnly(String)
    case bookmarkUnresolvable(String)
    case noDownloadURL(entryName: String)
    case windowsManual(entryName: String)
    /// `keptFileName`: the ISO on the drive that this update may not delete.
    /// `sharedISO`: that ISO, when only other assignments keep it there.
    case insufficientSpace(shortfallBytes: Int64, driveName: String, keptFileName: String?,
                           sharedISO: SharedISO? = nil)
    /// The new name belongs to a file this update may not replace.
    case wouldReplace(fileName: String, driveName: String)
    case nowKeptAsIs(title: String)
    case noLongerTracked(title: String, driveName: String)
    case checksumMismatch(fileName: String)
    case downloadFailed(String)
    case extractionFailed(String)
    case copyFailed(String)
    /// The copy is complete, but it kept the name of a partial file.
    case notNamed(partName: String, fileName: String, driveName: String, reason: String)
    /// More than one file can have on a volume of this format.
    case tooLarge(fileName: String, driveName: String, isFAT32: Bool)
    case driveVanished(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .driveNotConnected(let name):
            return "“\(name)” is not connected. Plug the drive in and try again."
        case .driveReadOnly(let name):
            return "“\(name)” is mounted read-only, so Isotope cannot write to it. Check the drive's write-protect switch, or remount it."
        case .bookmarkUnresolvable(let name):
            return "Isotope lost its permission to write to “\(name)”. Unregister the drive and register it again. Nothing on it is changed."
        case .noDownloadURL(let entryName):
            return "The latest release of \(entryName) does not publish a direct ISO link, so Isotope cannot download it automatically."
        case .windowsManual(let entryName):
            return "\(entryName) has to be downloaded from Microsoft by hand: its links are session-generated and expire. Use “Get Windows ISO…” to start."
        case .insufficientSpace(let shortfall, let driveName, let keptFileName, let sharedISO):
            let needed = ByteCountFormatter.string(fromByteCount: shortfall, countStyle: .file)
            if let sharedISO {
                return "“\(driveName)” does not have room for this ISO beside the old one. \(sharedISO.message) It is \(needed) short, and nothing was deleted. Free up space and try again."
            }
            if let keptFileName {
                return "“\(driveName)” does not have room for this ISO while “\(keptFileName)” is kept. It is \(needed) short, and nothing was deleted. Free up space and try again."
            }
            return "“\(driveName)” does not have room for this ISO. It is \(needed) short, even after removing the version being replaced. Free up space and try again."
        case .wouldReplace(let fileName, let driveName):
            return "“\(fileName)” is already on “\(driveName)”, and nothing was replaced. Move that file to another folder on the drive, then start the update from the drive's page."
        case .nowKeptAsIs(let title):
            return "\(title) was set to be kept as it is after this update started, so nothing was replaced."
        case .noLongerTracked(let title, let driveName):
            return "\(title) was removed from “\(driveName)” in Isotope after this update started, so nothing on the drive was changed."
        case .checksumMismatch(let fileName):
            return "Checksum mismatch on “\(fileName)”. The download was corrupted or the source's checksum file is stale. The file was discarded; try again."
        case .downloadFailed(let message):
            return message
        case .extractionFailed(let message):
            return message
        case .copyFailed(let message):
            return "The copy to the drive failed: \(message)"
        case .notNamed(let partName, let fileName, let driveName, let reason):
            return "The new ISO is complete on “\(driveName)”, but it could not be given its name (\(reason)). To use it, rename the hidden file “\(partName)” to “\(fileName)”. Isotope deletes it when the drive is rescanned or connected again, or when Isotope is reopened."
        case .tooLarge(let fileName, let driveName, let isFAT32):
            return "“\(fileName)” is larger than a file can be on “\(driveName)”, because of how the drive is formatted\(isFAT32 ? " (FAT32)" : ""). Nothing on it was changed. To use this ISO, format the drive's data partition as exFAT, which erases everything on that partition."
        case .driveVanished(let name):
            return "“\(name)” was disconnected during the copy. Nothing usable was left behind. The partial file is cleaned up when the drive is reconnected."
        case .cancelled:
            return "The update was cancelled."
        }
    }
}

// MARK: - Requests & snapshots

/// One confirmed assignment to bring up to date (DESIGN §4.5).
struct UpdateRequest: Sendable, Identifiable {
    var id: UUID = UUID()          // also the operation id
    var driveID: UUID
    var driveName: String
    var assignmentID: UUID
    var entryID: String
    var channelID: String
    /// "Ubuntu Desktop — LTS", for the UI and history.
    var title: String
    var release: Release
    /// The installed ISO the confirmation was about, whatever happens to it.
    /// Only a file of this name may be overwritten by one with the same name.
    var installedFileName: String?
    /// The ISO the confirmation said would be replaced. Nothing else on the
    /// drive is ever deleted; nil deletes nothing.
    var replacesFileName: String?
    /// The other assignments' ISO that the confirmation said this one replaces,
    /// because it has the new name (PRD F86). Each record of it is an element.
    var replacesHeld: [HeldISO] = []
    /// The drive's settings at the confirmation. `keepsOldVersions` is nil when
    /// there is nothing to resume, as for a file the user picked.
    var keepsOldVersions: Bool?
    var isoFolder: String?
    /// PRD F35: the confirmation offered to keep the ISO being replaced, and the
    /// user took it — the old file is not deleted, and the store turns it into a
    /// pinned assignment afterwards.
    var keepReplacedAsPinned = false
    /// A one-off copy preserves the source and refuses destination collisions.
    var isLocalFile = false

    var confirmed: ConfirmedUpdate? {
        guard let keepsOldVersions, let isoFolder, let key = UpdateEngine.cacheKey(for: release) else { return nil }
        return ConfirmedUpdate(cacheKey: key, hasChecksum: release.isVerifiable, version: release.version.raw,
                               installedFileName: installedFileName, keepsOldVersions: keepsOldVersions,
                               keepsReplacedAsPinned: keepReplacedAsPinned, isoFolder: isoFolder)
    }
}

/// An ISO that an assignment holds on a drive.
struct HeldISO: Sendable, Hashable {
    var assignmentID: UUID
    var installed: InstalledISO

    /// The Windows build is read in the background after a scan, so a record
    /// that only gained one is still the ISO that was confirmed.
    func isStill(_ confirmed: HeldISO) -> Bool {
        var now = self
        if confirmed.installed.build == nil { now.installed.build = nil }
        return now == confirmed
    }
}

/// The old ISO of an update that other assignments hold too. Only the last of
/// them to be updated deletes it.
struct SharedISO: Sendable, Hashable {
    var fileName: String
    /// The other systems that hold it, or only those set to "Keep as is".
    var titles: [String]
    var isKeptAsIs: Bool

    init?(fileName: String, others: [DriveUpdateSnapshot.Other]) {
        guard !others.isEmpty else { return nil }
        let kept = others.filter(\.isPinned)
        self.fileName = fileName
        isKeptAsIs = !kept.isEmpty
        titles = (kept.isEmpty ? others : kept).map(\.title)
    }

    var message: String {
        let names = titles.joined(separator: " and ")
        let isOne = titles.count == 1
        return isKeptAsIs
            ? "“\(fileName)” stays, because \(names) \(isOne ? "uses" : "use") it too and \(isOne ? "is" : "are") set to “Keep as is”."
            : "“\(fileName)” stays until \(names) \(isOne ? "is" : "are") updated too."
    }
}

/// Everything the engine needs off the main actor in one read, so drive state
/// cannot change shape underneath a long copy.
struct DriveUpdateSnapshot: Sendable {
    var driveID: UUID
    var driveName: String
    var bookmark: Data
    var volumeUUID: String
    var isoFolder: String
    var keepOldVersions: Bool
    /// False for a file copied without one, and once the user removed it.
    var hasAssignment: Bool
    var installed: InstalledISO?
    /// This one is set to "Keep as is".
    var assignmentIsPinned: Bool
    /// What the drive's other assignments hold.
    var others: [Other] = []
    var isConnected: Bool

    var installedFileName: String? { installed?.fileName }

    struct Other: Sendable {
        var held: HeldISO
        var title: String
        /// Set to "Keep as is", so no update may touch it (PRD F33).
        var isPinned: Bool
        /// An update under way keeps it and pins it at the end (PRD F35). Apart
        /// from `isPinned`, because there is no pin yet that could hold it.
        var isBeingKept = false
        /// The download it came from, when Isotope placed it and it is still
        /// its channel's release.
        var cacheKey: String?
    }

    func others(holding name: String) -> [Other] {
        others.filter { Self.sameFile($0.held.installed.fileName, name) }
    }

    /// exFAT ignores case, so names that differ only in case are one file.
    static func sameFile(_ one: String?, _ other: String?) -> Bool {
        guard let one, let other else { return false }
        return one.caseInsensitiveCompare(other) == .orderedSame
    }
}

/// The result of a successful operation, written back to the assignment.
struct PlacedISO: Sendable {
    var fileName: String
    var version: VersionToken
    var removedFileName: String?
    /// Why the old ISO is still on the drive although it was to be deleted.
    var removalFailure: String? = nil
    var sizeBytes: Int64
    /// PRD F35: the old ISO that was kept instead of deleted, for the store to
    /// turn into a pinned assignment. The assignment's own record can already
    /// name the new ISO, if the drive was rescanned meanwhile.
    var retained: InstalledISO?
    /// PRD F47: cache bytes freed by deleting the download once it was placed.
    /// Zero when the setting is off, or when something else still needs the file.
    var reclaimedCacheBytes: Int64 = 0
    /// PRD F64: the hand-downloaded file moved to the Trash after placing it.
    var trashedSourceName: String?
    /// PRD F73: the mirror the ISO was downloaded from, when it was not the
    /// catalog's own server.
    var mirrorHost: String?
    /// The ISO folder it was placed in. The drive's folder can be another one by
    /// the time the store records this.
    var isoFolder: String?
}

// MARK: - Engine

/// DESIGN §4.5. An operation has two stages:
///
/// 1. Get the ISO: download, verify, unpack. Several of one drive's operations
///    can be here at once (PRD F83). `DownloadAhead` decides when one may start
///    before those ahead of it are placed; `DownloadManager` alone limits how
///    many transfers run (PRD F19) and shares one between drives (PRD F20).
/// 2. The drive's turn: pre-flight, copy, rename, delete the old ISO. One
///    operation at a time per drive, in the order their ISOs became ready. One
///    that is short of room gives the turn back while an operation confirmed
///    before it is unfinished, because that one may free the room.
///
/// Every operation ends in `end(_:)`, the one place that gives back its claim,
/// its admission and its turn. That runs without suspending, so nothing can see
/// an operation half ended.
actor UpdateEngine {
    private let store: AppStore
    private let downloads: ISOProviding
    private let drives: DriveWriting
    private let headroom: DownloadHeadroom

    /// Every operation that has not ended.
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var cancellations: [UUID: CancellationFlag] = [:]
    /// Set only while `DownloadManager` is working for the operation, so Pause
    /// and Cancel cannot reach a download that is over.
    private var cacheKeys: [UUID: String] = [:]
    /// PRD F47: the cached ISO each unfinished operation still needs. A placed
    /// ISO is deleted straight away, but not while another operation is going to
    /// want the identical file, which is exactly what "Update All" across two
    /// sticks holding the same distro produces.
    private var claims: [UUID: String] = [:]

    /// Downloads not let through yet, in the order they were confirmed.
    private var admissionQueue: [Download] = []
    /// Downloads let through whose operation has not ended.
    private var admitted: [UUID: Download] = [:]
    /// Operations whose size has been asked for, so each asks once.
    private var sizeLookups: Set<UUID> = []

    /// The operation writing to each drive. While there is none, that drive's
    /// queue is empty, except when quitting.
    private var turnHolders: [UUID: UUID] = [:]
    private var turnQueues: [UUID: [Waiter]] = [:]
    /// Operations whose ISO did not fit, by drive. Each tries again when any
    /// other operation on that drive ends.
    private var shortOfRoom: [UUID: [Waiter]] = [:]
    /// The order the unfinished operations were confirmed in.
    private var confirmations: [UUID: (driveID: UUID, number: Int)] = [:]
    private var lastConfirmation = 0
    /// Set for good by `stopGrantingTurns`.
    private var isQuitting = false

    /// What Isotope wrote since launch, by path. Two channels of one system can
    /// resolve to the same ISO, and the second must recognise the first's file.
    private var writtenFiles: [String: WrittenFile] = [:]
    /// Old ISOs that were deleted to make room, until their operation ends.
    private var deletedForRoom: [UUID: String] = [:]
    private struct WrittenFile: Equatable {
        var cacheKey: String
        var sizeBytes: Int64?
        var modified: Date?
    }

    var copyChunkSize = ChunkedCopy.defaultChunkSize

    init(store: AppStore, downloads: ISOProviding, drives: DriveWriting = LiveDriveWriter(),
         headroom: DownloadHeadroom = .none) {
        self.store = store
        self.downloads = downloads
        self.drives = drives
        self.headroom = headroom
    }

    func setCopyChunkSize(_ size: Int) { copyChunkSize = max(4096, size) }

    // MARK: Queueing

    /// Where an operation's ISO comes from.
    private enum Source {
        case download(Waiter)
        case file(URL, name: String)
    }

    /// PRD F17: called only after the user confirmed. "Update All" passes the
    /// whole batch at once.
    func enqueue(_ requests: [UpdateRequest]) async {
        // PRD F47: every claim on a cached ISO is registered before any work
        // starts. Registering them as each operation is queued would let the
        // first one finish (`beginOperation` suspends) while the second is still
        // uncounted, and delete the file that second one was about to copy.
        for request in requests { claims[request.id] = Self.cacheKey(for: request) }
        for request in requests {
            let flag = CancellationFlag()
            cancellations[request.id] = flag
            await store.beginOperation(for: request)
            // In the same step as joining the admission queue. If the two orders
            // differed, one operation could wait for room behind another that is
            // itself held in the admission queue behind the first.
            confirm(request)
            let waiter = Waiter(operationID: request.id)
            if flag.isSet {
                waiter.settle(granted: false)
            } else {
                admissionQueue.append(Download(request: request, waiter: waiter,
                                               plan: Self.plan(for: request)))
            }
            start(request, from: .download(waiter))
            reviewAdmissions()
        }
    }

    /// PRD §5.4 Windows flow: place a file the user downloaded themselves.
    func enqueueManual(_ request: UpdateRequest, sourceFile: URL, fileName: String) async {
        cancellations[request.id] = CancellationFlag()
        await store.beginOperation(for: request)
        confirm(request)
        start(request, from: .file(sourceFile, name: fileName))
    }

    private func confirm(_ request: UpdateRequest) {
        lastConfirmation += 1
        confirmations[request.id] = (driveID: request.driveID, number: lastConfirmation)
    }

    private func start(_ request: UpdateRequest, from source: Source) {
        tasks[request.id] = Task { [weak self] in
            guard let self else { return }
            await self.perform(request, from: source)
        }
    }

    /// Waits for every queued operation to finish. Used by tests. After
    /// `stopGrantingTurns` it returns only if none is waiting for a drive.
    func drain() async {
        // `end` removes each task, so this also covers work queued meanwhile.
        while let task = tasks.values.first { await task.value }
    }

    func cancel(operationID: UUID) async {
        // Without its old ISO, the drive needs the copy to finish (PRD F18).
        guard let flag = cancellations[operationID], deletedForRoom[operationID] == nil else { return }
        flag.set()
        // Waiting in a queue: leave it, which ends the operation at once.
        if let index = admissionQueue.firstIndex(where: { $0.waiter.operationID == operationID }) {
            admissionQueue.remove(at: index).waiter.settle(granted: false)
            return
        }
        for (driveID, queue) in turnQueues {
            guard let index = queue.firstIndex(where: { $0.operationID == operationID }) else { continue }
            turnQueues[driveID]?.remove(at: index)
            queue[index].settle(granted: false)
            return
        }
        for (driveID, waiting) in shortOfRoom {
            guard let index = waiting.firstIndex(where: { $0.operationID == operationID }) else { continue }
            shortOfRoom[driveID]?.remove(at: index)
            waiting[index].settle(granted: false)
            return
        }
        if let key = cacheKeys[operationID] { await downloads.cancel(cacheKey: key, operationID: operationID) }
    }

    /// The app is quitting: no further copy may start. One already running is
    /// left alone, and a waiting one can still be cancelled.
    func stopGrantingTurns() { isQuitting = true }

    /// Whether an operation has its turn on a drive: it is copying, or about to.
    var isUsingADrive: Bool { !turnHolders.isEmpty }

    func pause(operationID: UUID) async {
        guard let key = cacheKeys[operationID], await downloads.pause(cacheKey: key, operationID: operationID),
              cacheKeys[operationID] != nil else { return }
        // Without a paused row there would be no Resume button.
        if await !store.markOperationPaused(id: operationID, paused: true) { await resume(operationID: operationID) }
    }

    func resume(operationID: UUID) async {
        guard let key = cacheKeys[operationID] else { return }
        await downloads.resume(cacheKey: key, operationID: operationID)
        await store.markOperationPaused(id: operationID, paused: false)
    }

    // MARK: One operation

    private func perform(_ request: UpdateRequest, from source: Source) async {
        let result = await outcome(of: request, from: source)
        // The turn is still held here: the next operation on this drive must
        // find what this one installed in its snapshot.
        await store.finishOperation(request: request, result: result, deletedForRoom: deletedForRoom[request.id])
        end(request)
    }

    private func outcome(of request: UpdateRequest, from source: Source) async -> UpdateOutcome {
        do {
            switch source {
            case .download(let admission):
                guard await isGranted(admission) else { throw UpdateError.cancelled }
                return .success(try await execute(request))
            case .file(let url, let name):
                return .success(try await executeManual(request, sourceFile: url, fileName: name))
            }
        } catch let error as UpdateError {
            return .failure(error)
        } catch let error as DownloadError {
            return .failure(Self.map(error))
        } catch is CancellationError {
            return .failure(.cancelled)
        } catch {
            return .failure(.copyFailed(error.localizedDescription))
        }
    }

    private func end(_ request: UpdateRequest) {
        cancellations[request.id] = nil
        deletedForRoom[request.id] = nil
        cacheKeys[request.id] = nil
        claims[request.id] = nil
        admitted[request.id] = nil
        sizeLookups.remove(request.id)
        tasks[request.id] = nil
        confirmations[request.id] = nil
        retryShortOfRoom(on: request.driveID)
        passOnTurn(of: request)
        reviewAdmissions()
    }

    private func throwIfCancelled(_ request: UpdateRequest) throws {
        if cancellations[request.id]?.isSet == true { throw UpdateError.cancelled }
    }

    // MARK: Waiting

    /// One operation's place in a queue. Whoever takes it out of the queue
    /// settles it, in the same actor step, so it is settled exactly once.
    /// `@unchecked`: only ever touched on the engine's actor.
    private final class Waiter: @unchecked Sendable {
        let operationID: UUID
        private(set) var granted: Bool?
        var continuation: CheckedContinuation<Void, Never>?

        init(operationID: UUID) { self.operationID = operationID }

        func settle(granted: Bool) {
            self.granted = granted
            continuation?.resume()
            continuation = nil
        }
    }

    /// Suspends until `waiter` is settled, which may already have happened.
    private func isGranted(_ waiter: Waiter) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if waiter.granted == nil {
                waiter.continuation = continuation
            } else {
                continuation.resume()
            }
        }
        return waiter.granted == true
    }

    // MARK: Admission (PRD F83)

    private struct Download {
        let request: UpdateRequest
        let waiter: Waiter
        var plan: DownloadAhead.Plan
    }

    private static func plan(for request: UpdateRequest) -> DownloadAhead.Plan {
        DownloadAhead.Plan(driveID: request.driveID, cacheKey: cacheKey(for: request),
                           footprintBytes: DownloadAhead.footprint(
                            fileName: publishedName(of: request.release),
                            publishedBytes: request.release.sizeBytes))
    }

    /// Lets through what may start now. Called after every change that could
    /// allow more: an operation queued, ready or ended, or a size learnt.
    private func reviewAdmissions() {
        // Without the room only a drive's first operation starts. That must not
        // wait for anything, so it happens in this step.
        admit(room: nil)
        guard !admissionQueue.isEmpty else { return }
        Task { [weak self] in await self?.admitAhead() }
        lookUpMissingSizes()
    }

    private func admitAhead() async {
        let capacity = await headroom.cacheCapacityBytes()
        guard let free = headroom.freeBytes() else { return }
        admit(room: DownloadAhead.Room(cacheCapacityBytes: capacity, freeBytes: free))
    }

    private func admit(room: DownloadAhead.Room?) {
        var held: [Download] = []
        var heldDrives: Set<UUID> = []
        for download in admissionQueue {
            // First come, first served on each drive.
            guard !heldDrives.contains(download.plan.driveID),
                  DownloadAhead.mayStart(download.plan, alongside: admitted.values.map(\.plan), room: room)
            else {
                heldDrives.insert(download.plan.driveID)
                held.append(download)
                continue
            }
            admitted[download.request.id] = download
            download.waiter.settle(granted: true)
        }
        admissionQueue = held
    }

    /// Most checksum files and download pages do not say how big an ISO is, and
    /// nothing goes ahead next to an unknown size. So once a download has to
    /// wait, the servers are asked for the sizes that are missing.
    private func lookUpMissingSizes() {
        for download in admissionQueue + Array(admitted.values) {
            let request = download.request
            guard download.plan.footprintBytes == nil, let url = request.release.isoURL,
                  sizeLookups.insert(request.id).inserted else { continue }
            Task { [weak self, headroom] in
                guard let bytes = await headroom.remoteSize(url) else { return }
                await self?.learnSize(bytes, of: request)
            }
        }
    }

    private func learnSize(_ bytes: Int64, of request: UpdateRequest) {
        let footprint = DownloadAhead.footprint(fileName: Self.publishedName(of: request.release),
                                                publishedBytes: bytes)
        if let index = admissionQueue.firstIndex(where: { $0.request.id == request.id }) {
            admissionQueue[index].plan.footprintBytes = footprint
        } else if admitted[request.id]?.plan.isOnDisk == false {
            admitted[request.id]?.plan.footprintBytes = footprint
        } else {
            return
        }
        reviewAdmissions()
    }

    /// The ISO is in the cache: its real size is known and its bytes are gone
    /// from the Mac's free space, which may make room for the next one.
    private func markReady(_ request: UpdateRequest, local: LocalISO) {
        // An unpacked ISO still has its archive beside it.
        let archive = DownloadArtifact.isZipArchive(Self.publishedName(of: request.release))
            ? request.release.sizeBytes ?? local.sizeBytes : 0
        admitted[request.id]?.plan.footprintBytes = local.sizeBytes + archive
        admitted[request.id]?.plan.isOnDisk = true
        reviewAdmissions()
    }

    // MARK: The drive's turn (PRD F83)

    /// Returns once `request` is the only operation writing to its drive. The
    /// turn is given back by `end`, whatever happens in between.
    private func takeTurn(_ request: UpdateRequest, totalBytes: Int64?) async throws {
        try throwIfCancelled(request)
        guard isQuitting || turnHolders[request.driveID] != nil else {
            turnHolders[request.driveID] = request.id
            return
        }
        // In line before the first suspension, so the order is that of arrival.
        let waiter = Waiter(operationID: request.id)
        turnQueues[request.driveID, default: []].append(waiter)
        await store.updateOperationPhase(id: request.id, phase: .waitingForDrive, totalBytes: totalBytes)
        guard await isGranted(waiter) else { throw UpdateError.cancelled }
    }

    private func passOnTurn(of request: UpdateRequest) {
        if turnHolders[request.driveID] == request.id { turnHolders[request.driveID] = nil }
        grantNextTurn(on: request.driveID)
    }

    private func grantNextTurn(on driveID: UUID) {
        guard !isQuitting, turnHolders[driveID] == nil else { return }
        guard var queue = turnQueues[driveID], !queue.isEmpty else {
            turnQueues[driveID] = nil
            return
        }
        let next = queue.removeFirst()
        turnQueues[driveID] = queue
        turnHolders[driveID] = next.operationID
        next.settle(granted: true)
    }

    /// The pre-flight found too little room. Nothing on the drive was changed.
    private struct ShortOfRoom: Error {
        let reason: UpdateError
    }

    /// What the pre-flight decided no longer holds. Nothing on the drive was
    /// changed, and the pre-flight starts again.
    private struct DriveRecordChanged: Error {}

    /// Gives the turn back and returns with it once another operation on the
    /// drive has ended. Throws when none confirmed earlier is left to free room.
    ///
    /// The earliest unfinished operation on a drive never waits here, so one of
    /// them can always go on.
    private func waitForRoom(_ request: UpdateRequest, _ short: ShortOfRoom) async throws {
        guard let own = confirmations[request.id],
              confirmations.values.contains(where: { $0.driveID == own.driveID && $0.number < own.number })
        else { throw short.reason }
        try throwIfCancelled(request)
        let waiter = Waiter(operationID: request.id)
        shortOfRoom[request.driveID, default: []].append(waiter)
        passOnTurn(of: request)
        await store.updateOperationPhase(id: request.id, phase: .waitingForDrive, totalBytes: nil)
        guard await isGranted(waiter) else { throw UpdateError.cancelled }
    }

    /// Puts the ones short of room ahead of the drive's queue, so a later
    /// operation cannot take the space that has just been freed.
    private func retryShortOfRoom(on driveID: UUID) {
        guard let waiting = shortOfRoom.removeValue(forKey: driveID) else { return }
        let ordered = waiting.sorted {
            (confirmations[$0.operationID]?.number ?? 0) < (confirmations[$1.operationID]?.number ?? 0)
        }
        turnQueues[driveID] = ordered + (turnQueues[driveID] ?? [])
    }

    // MARK: Stages

    private static func map(_ error: DownloadError) -> UpdateError {
        switch error {
        case .checksumMismatch(let fileName): return .checksumMismatch(fileName: fileName)
        case .cancelled: return .cancelled
        case .transport, .nothingKept, .sizeMismatch, .httpStatus: return .downloadFailed(error.localizedDescription)
        }
    }

    /// Step 1 of DESIGN §4.5, shared by the automatic and the manual
    /// (Windows) paths: resolve the bookmark, take security scope, refuse a
    /// read-only mount.
    private func openDrive(_ request: UpdateRequest) async throws
        -> (snapshot: DriveUpdateSnapshot, volume: URL, scoped: Bool, info: VolumeInfo?) {
        guard let snapshot = await store.updateSnapshot(driveID: request.driveID,
                                                        assignmentID: request.assignmentID)
        else { throw UpdateError.driveNotConnected(request.driveName) }
        if request.isLocalFile, await store.drive(id: request.driveID)?.isFlashed != false {
            throw UpdateError.copyFailed("Choose a mounted USB drive for copying files.")
        }
        try refuseIfWithdrawn(request, snapshot)
        guard snapshot.isConnected else { throw UpdateError.driveNotConnected(snapshot.driveName) }

        let resolved: ResolvedVolume
        do {
            resolved = try drives.resolveVolume(bookmark: snapshot.bookmark)
        } catch {
            throw UpdateError.bookmarkUnresolvable(snapshot.driveName)
        }
        let scoped = drives.beginAccess(resolved.url)
        guard drives.isVolume(snapshot.volumeUUID, at: resolved.url) else {
            if scoped { drives.endAccess(resolved.url) }
            throw UpdateError.driveNotConnected(snapshot.driveName)
        }
        if let refreshed = resolved.refreshedBookmark {
            await store.refreshBookmark(refreshed, for: snapshot.driveID)
        }
        let info = try? drives.volumeInfo(at: resolved.url)
        if info?.isReadOnly == true {
            if scoped { drives.endAccess(resolved.url) }
            throw UpdateError.driveReadOnly(snapshot.driveName)
        }
        return (snapshot, resolved.url, scoped, info)
    }

    /// Every try would fail at the format's limit, after an old ISO was deleted
    /// to make room.
    private func refuseIfTooLarge(_ fileName: String, sizeBytes: Int64, for info: VolumeInfo?,
                                  driveName: String) throws {
        guard let info, let maximum = info.maximumFileBytes, maximum > 0, sizeBytes > maximum else { return }
        throw UpdateError.tooLarge(fileName: fileName, driveName: driveName, isFAT32: info.isFAT32)
    }

    /// The user removed the assignment, or set it to "Keep as is", since they
    /// confirmed its update.
    private func refuseIfWithdrawn(_ request: UpdateRequest, _ snapshot: DriveUpdateSnapshot?) throws {
        guard !request.isLocalFile else { return }
        guard let snapshot, snapshot.hasAssignment else {
            throw UpdateError.noLongerTracked(title: request.title,
                                              driveName: snapshot?.driveName ?? request.driveName)
        }
        guard !snapshot.assignmentIsPinned else { throw UpdateError.nowKeptAsIs(title: request.title) }
    }

    private func execute(_ request: UpdateRequest) async throws -> PlacedISO {
        // 1 — an unplugged or read-only drive fails here, not after a 4 GB
        //     download. Only a check: the drive is opened again for the copy.
        let checked = try await openDrive(request)
        let placedName = DownloadArtifact.placedFileName(for: request.release)
        let nameIsFree = placedName.map { name in
            let folder = DriveAccess.isoFolderURL(volume: checked.volume, isoFolder: checked.snapshot.isoFolder)
            let replacement = Replacement(request: request, snapshot: checked.snapshot, finalName: name)
            return mayTake(folder.appendingPathComponent(name), for: nil, under: replacement.overwriting)
        } ?? true
        if checked.scoped { drives.endAccess(checked.volume) }

        // 2 — what we are placing.
        guard request.release.isoURL != nil, let finalName = placedName
        else { throw UpdateError.noDownloadURL(entryName: request.title) }
        guard nameIsFree else {
            throw UpdateError.wouldReplace(fileName: finalName, driveName: checked.snapshot.driveName)
        }
        // An archive's size says nothing certain about the ISO in it.
        if let size = request.release.sizeBytes, !DownloadArtifact.isZipArchive(Self.publishedName(of: request.release)) {
            try refuseIfTooLarge(finalName, sizeBytes: size, for: checked.info, driveName: checked.snapshot.driveName)
        }
        let sourceURL = request.release.isoURL!

        // 3 — ensure the ISO is in the local cache (download + verify + unzip).
        let isoRequest = ISORequest(
            sourceURL: sourceURL, fileName: Self.publishedName(of: request.release),
            sha256: request.release.sha256,
            expectedSizeBytes: request.release.sizeBytes,
            context: DownloadContext(driveID: request.driveID, driveName: checked.snapshot.driveName,
                                     entryID: request.entryID, channelID: request.channelID,
                                     assignmentID: request.assignmentID,
                                     version: request.release.version.raw,
                                     confirmed: request.confirmed),
            alternateURLs: await store.mirrorAlternates(entryID: request.entryID,
                                                        channelID: request.channelID,
                                                        for: sourceURL),
            operationID: request.id)
        cacheKeys[request.id] = isoRequest.cacheKey
        await store.setOperationCacheKey(id: request.id, key: isoRequest.cacheKey)
        // A cancel that landed before the cache key was known had no download
        // to stop, so it is honoured here rather than after the download.
        try throwIfCancelled(request)

        let operationID = request.id
        let store = self.store
        let local: LocalISO
        do {
            local = try await downloads.ensureLocalISO(isoRequest) { stage, progress in
                Task { @MainActor in
                    store.updateOperationProgress(id: operationID, stage: stage, progress: progress)
                }
            }
        } catch let error as ArchiveExtractionError {
            throw UpdateError.extractionFailed(error.localizedDescription)
        }
        // Nothing left for Pause or Cancel to stop in the download manager.
        cacheKeys[request.id] = nil
        markReady(request, local: local)
        do {
            // 4 — the drive's turn.
            try await takeTurn(request, totalBytes: local.sizeBytes)
            var placed = try await place(local, request: request, finalName: finalName)
            // PRD F47: it is on the drive now. Unless the user turned it off, or
            // something else still needs this exact file, the cached copy goes.
            let discard = await shouldDiscard(request)
            placed.reclaimedCacheBytes = await downloads.endUse(cacheKey: local.cacheKey, discard: discard)
            placed.mirrorHost = local.mirrorHost
            return placed
        } catch {
            // A failed or cancelled copy leaves the download cached: retrying
            // should not mean downloading four gigabytes a second time. Nothing
            // after `endUse` above throws, so the hold is given back once.
            await downloads.endUse(cacheKey: local.cacheKey, discard: false)
            throw error
        }
    }

    /// True when the placed ISO should be deleted from the cache now: the
    /// setting is on, and no other unfinished operation needs the same file.
    ///
    /// This request gives up its own claim *first*, then asks whether anything
    /// is left. Deciding before releasing would let two drives copying the same
    /// ISO concurrently each see the other's claim and neither delete — the
    /// order is what makes the outcome independent of how they interleave.
    private func shouldDiscard(_ request: UpdateRequest) async -> Bool {
        // The setting is read *first*, before the claim is given up: awaiting the
        // main actor in between would suspend this operation mid-decision, and
        // two drives finishing the same ISO could both release, both resume, and
        // both conclude they were last. Release and check must happen in one
        // uninterrupted run of the actor.
        let wanted = await store.discardsCacheAfterPlacement
        guard let key = claims.removeValue(forKey: request.id), wanted else { return false }
        return !claims.values.contains(key)
    }

    /// The cache key an update will use, known before it starts running.
    private static func cacheKey(for request: UpdateRequest) -> String? {
        cacheKey(for: request.release)
    }

    static func cacheKey(for release: Release) -> String? {
        guard let sourceURL = release.isoURL else { return nil }
        return DownloadArtifact.cacheKey(sha256: release.sha256, sourceURL: sourceURL,
                                         fileName: publishedName(of: release),
                                         version: release.version.raw)
    }

    /// The name the download has at its source, which may be an archive's.
    private static func publishedName(of release: Release) -> String {
        release.fileName.isEmpty ? release.isoURL?.lastPathComponent ?? "" : release.fileName
    }

    /// PRD §5.4: the user fetched the ISO themselves (Windows), so there is
    /// nothing to download — everything from the pre-flight onwards is identical.
    private func executeManual(_ request: UpdateRequest, sourceFile: URL,
                               fileName: String) async throws -> PlacedISO {
        try await takeTurn(request, totalBytes: request.release.sizeBytes)
        while true {
            do {
                return try await placeManual(request, sourceFile: sourceFile, fileName: fileName)
            } catch let short as ShortOfRoom {
                try await waitForRoom(request, short)
            } catch is DriveRecordChanged {
                continue
            }
        }
    }

    private func placeManual(_ request: UpdateRequest, sourceFile: URL,
                             fileName: String) async throws -> PlacedISO {
        let (snapshot, volume, scoped, _) = try await openDrive(request)
        defer { if scoped { drives.endAccess(volume) } }
        let access = sourceFile.startAccessingSecurityScopedResource()
        defer { if access { sourceFile.stopAccessingSecurityScopedResource() } }
        guard let size = Self.fileSize(sourceFile), size >= 0,
              (try? sourceFile.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else {
            throw UpdateError.copyFailed("“\(fileName)” could not be read from the selected location.")
        }
        let local = LocalISO(url: sourceFile, fileName: fileName, sizeBytes: size, cacheKey: "")
        var placed = try await write(local, request: request, snapshot: snapshot,
                                     volume: volume, finalName: fileName)
        // PRD F64: it is on the drive now, so the download has done its job.
        if !request.isLocalFile, await store.trashesManualSourceAfterPlacement,
           Self.trashSource(sourceFile, volume: volume) {
            placed.trashedSourceName = sourceFile.lastPathComponent
        }
        return placed
    }

    /// Moves a hand-downloaded ISO to the Trash once it has been placed.
    ///
    /// Two refusals, both deliberate:
    ///
    /// * anything *on the drive itself* is left alone. "Choose File…" can point
    ///   at an ISO already on the stick, and trashing that would delete the very
    ///   file just placed — or another image the user keeps there;
    /// * a failure is silent. Some volumes have no Trash, and a file that could
    ///   not be moved is not a failed update.
    static func trashSource(_ source: URL, volume: URL) -> Bool {
        let sourcePath = source.resolvingSymlinksInPath().standardizedFileURL.path
        let volumePath = volume.resolvingSymlinksInPath().standardizedFileURL.path
        guard !sourcePath.hasPrefix(volumePath.hasSuffix("/") ? volumePath : volumePath + "/"),
              sourcePath != volumePath else { return false }
        return (try? FileManager.default.trashItem(at: source, resultingItemURL: nil)) != nil
    }

    /// Opens the drive as it is now and writes the ISO to it. The connection, the
    /// bookmark, the ISO folder and the installed file can all have changed
    /// since the download began, so nothing from before the turn is used.
    private func place(_ local: LocalISO, request: UpdateRequest,
                       finalName: String) async throws -> PlacedISO {
        while true {
            do {
                let (snapshot, volume, scoped, _) = try await openDrive(request)
                defer { if scoped { drives.endAccess(volume) } }
                return try await write(local, request: request, snapshot: snapshot,
                                       volume: volume, finalName: finalName)
            } catch let short as ShortOfRoom {
                try await waitForRoom(request, short)
            } catch is DriveRecordChanged {
                continue
            }
        }
    }

    /// What an update may do to the files on the drive, judged from the drive as
    /// it is now and what the user confirmed. A rescan can record another file as
    /// installed at any time, and the user can pin one.
    private struct Replacement {
        /// `allowed` has the recorded names of the files the user agreed to replace.
        enum Overwriting { case never, onlyOwnCopy, allowed([String]) }

        /// The ISO that may be deleted.
        var deletableName: String?
        /// Set when it could be deleted if no other assignment held it.
        var sharedISO: SharedISO?
        /// What may happen to a file that already has the new name.
        var overwriting = Overwriting.onlyOwnCopy

        init(request: UpdateRequest, snapshot: DriveUpdateSnapshot?, finalName: String) {
            guard let snapshot else { return }
            let installed = snapshot.installedFileName
            // In another folder, a file of the confirmed name is another file.
            let isSameFolder = request.isoFolder.map { $0 == snapshot.isoFolder } ?? true
            let isConfirmed = !request.keepReplacedAsPinned && !snapshot.assignmentIsPinned && isSameFolder
            if let installed, isConfirmed, !snapshot.keepOldVersions,
               DriveUpdateSnapshot.sameFile(request.replacesFileName, installed) {
                sharedISO = SharedISO(fileName: installed, others: snapshot.others(holding: installed))
                if sharedISO == nil { deletableName = installed }
            }
            let holders = snapshot.others(holding: finalName)
            let heldNames = holders.map(\.held.installed.fileName)
            let key = UpdateEngine.cacheKey(for: request.release)
            // Two channels can lead to the same ISO.
            let mayTakeFromHolders = isSameFolder && holders.allSatisfy { holder in
                request.replacesHeld.contains { holder.held.isStill($0) } || key != nil && holder.cacheKey == key
            }
            if holders.contains(where: { $0.isPinned || $0.isBeingKept }) {
                overwriting = .never
            } else if let installed, DriveUpdateSnapshot.sameFile(installed, finalName) {
                // The drive keeps old versions, or did when the confirmation said so.
                let isKept = snapshot.keepOldVersions || request.replacesFileName == nil
                if isConfirmed, DriveUpdateSnapshot.sameFile(request.installedFileName, installed) {
                    if isKept { overwriting = .never } else if mayTakeFromHolders { overwriting = .allowed([installed] + heldNames) }
                }
            } else if !holders.isEmpty, mayTakeFromHolders {
                overwriting = .allowed(heldNames)
            }
        }
    }

    /// Whether the new ISO may take this place on the drive. `local` is nil
    /// before the download, when an own copy can't be told from another file.
    private func mayTake(_ url: URL, for local: LocalISO?, under rule: Replacement.Overwriting) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return true }
        switch rule {
        case .never: return false
        case .allowed(let names):
            // Names that differ only in case are two files on a case-sensitive volume.
            let folder = url.deletingLastPathComponent()
            return names.contains { Self.isSameFile(folder.appendingPathComponent($0), url) }
        case .onlyOwnCopy: return local.map { isOwnCopy(url, of: $0) } ?? true
        }
    }

    private func isOwnCopy(_ url: URL, of local: LocalISO) -> Bool {
        guard !local.cacheKey.isEmpty, let written = writtenFiles[url.path] else { return false }
        return written == Self.writtenFile(url, cacheKey: local.cacheKey)
    }

    private static func writtenFile(_ url: URL, cacheKey: String) -> WrittenFile {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return WrittenFile(cacheKey: cacheKey, sizeBytes: (attributes?[.size] as? NSNumber)?.int64Value,
                           modified: attributes?[.modificationDate] as? Date)
    }

    /// Steps 5 and 6 of DESIGN §4.5: pre-flight, copy, rename, delete the old ISO.
    private func write(_ local: LocalISO, request: UpdateRequest, snapshot: DriveUpdateSnapshot,
                       volume: URL, finalName: String) async throws -> PlacedISO {
        // The pre-flight below may delete the old ISO to make room, before the
        // copy looks at the flag for the first time.
        try throwIfCancelled(request)
        guard !["", ".", ".."].contains(finalName), !finalName.contains("/") else {
            throw UpdateError.copyFailed("“\(finalName)” can’t be used as a file name. Nothing on “\(snapshot.driveName)” was changed.")
        }
        // FAT, exFAT and NTFS count a name in UTF-16 units.
        guard DownloadArtifact.partFileName(for: finalName).utf16.count <= 255 else {
            throw UpdateError.copyFailed("“\(finalName)” is too long a file name. Nothing on “\(snapshot.driveName)” was changed.")
        }
        let manager = FileManager.default
        let folder = DriveAccess.isoFolderURL(volume: volume, isoFolder: snapshot.isoFolder)
        do {
            // PRD F22: the ISO folder is the only place Isotope ever writes.
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            throw UpdateError.copyFailed(error.localizedDescription)
        }
        guard Self.hasRoomInPath(for: finalName, in: folder) else {
            throw UpdateError.copyFailed("“\(finalName)” can’t be copied, because its path is too long. Nothing on “\(snapshot.driveName)” was changed. Choose an ISO folder with a shorter path.")
        }

        if request.isLocalFile {
            guard finalName == URL(fileURLWithPath: finalName).lastPathComponent,
                  !DownloadArtifact.isPartFileName(finalName) else {
                throw UpdateError.copyFailed("Choose a file with a different name; this name is reserved for transfers.")
            }
            let destination = folder.appendingPathComponent(finalName)
            let partial = folder.appendingPathComponent(DownloadArtifact.partFileName(for: finalName))
            guard !manager.fileExists(atPath: destination.path),
                  !manager.fileExists(atPath: partial.path) else {
                throw UpdateError.copyFailed("A file named “\(finalName)” already exists on the drive. Rename it or choose another file.")
            }
        }

        // The old ISO this update replaces: the only file we are ever allowed to
        // delete (PRD F22), and only when the user confirmed that very file, no
        // other assignment holds it and the drive replaces rather than keeps. A
        // kept file's bytes (PRD F6, F35) are not reclaimable either.
        let replacement = Replacement(request: request, snapshot: snapshot, finalName: finalName)
        // PRD F61. The file being replaced plays two different parts:
        //
        //  * its bytes are *reclaimable*, whatever it is called: deleting it
        //    before the copy frees exactly that much;
        //  * only a *differently* named one is deleted afterwards, because the
        //    rename at the end already overwrote a file sharing the new name.
        let replacedURL = replacement.deletableName.map { folder.appendingPathComponent($0) }
        let reclaimable = replacedURL.flatMap(Self.fileSize) ?? 0
        // What is on the drive now, whatever becomes of it. PRD F35 needs the
        // name to pin the outgoing file.
        let oldName = snapshot.installedFileName.flatMap {
            DriveUpdateSnapshot.sameFile($0, finalName) ? nil : $0
        }

        let finalURL = folder.appendingPathComponent(finalName)
        // "Choose File…" can point at an ISO on this drive.
        guard ![finalURL, replacedURL].contains(where: { $0.map { Self.isSameFile($0, local.url) } == true }) else {
            throw UpdateError.copyFailed("“\(local.fileName)” is the ISO that is already on “\(snapshot.driveName)”. Nothing was changed. Choose another file.")
        }
        let wouldReplace = UpdateError.wouldReplace(fileName: finalName, driveName: snapshot.driveName)
        guard mayTake(finalURL, for: local, under: replacement.overwriting) else { throw wouldReplace }

        // Free space is re-read here, not before the download: a long download
        // gives the user plenty of time to fill the stick from elsewhere.
        let info = try? drives.volumeInfo(at: volume)
        try refuseIfTooLarge(finalName, sizeBytes: local.sizeBytes, for: info, driveName: snapshot.driveName)
        let available = info?.availableBytes ?? 0
        let keptName = replacement.deletableName == nil ? snapshot.installedFileName : nil
        let plan = SpacePlan(requiredBytes: local.sizeBytes, availableBytes: available,
                             reclaimableBytes: reclaimable)
        guard plan.fits else {
            throw ShortOfRoom(reason: .insufficientSpace(shortfallBytes: plan.shortfallBytes,
                                                         driveName: snapshot.driveName,
                                                         keptFileName: keptName, sharedISO: replacement.sharedISO))
        }

        // PRD F18: when it only fits once the old file is gone, the old file
        // goes first — including when it shares the new name, which is the case
        // that used to be refused outright. The source is never this file:
        // that was refused above.
        var removedEarly = false
        if plan.requiresReclaimFirst, let replacedURL {
            // After this the drive has neither ISO until the copy is done.
            guard Self.isIntact(local) else {
                throw UpdateError.copyFailed("“\(local.fileName)” could not be read any more. Nothing on “\(snapshot.driveName)” was changed. Start the update again.")
            }
            guard await store.beginMakingRoom(id: request.id) else { throw UpdateError.cancelled }
            do {
                // Reading a slow drive takes long enough for the user to change their mind.
                guard let latest = await store.updateSnapshot(driveID: request.driveID,
                                                              assignmentID: request.assignmentID),
                      latest.isoFolder == snapshot.isoFolder else { throw DriveRecordChanged() }
                let still = Replacement(request: request, snapshot: latest, finalName: finalName)
                guard still.deletableName == replacement.deletableName,
                      mayTake(finalURL, for: local, under: still.overwriting) else { throw DriveRecordChanged() }
                // Nothing may be awaited from here to the deletion.
                try throwIfCancelled(request)
                guard drives.isVolume(snapshot.volumeUUID, at: volume) else {
                    throw UpdateError.driveNotConnected(snapshot.driveName)
                }
                do {
                    try manager.removeItem(at: replacedURL)
                } catch {
                    throw UpdateError.copyFailed("“\(replacedURL.lastPathComponent)” could not be deleted to make room: \(error.localizedDescription) Nothing on “\(snapshot.driveName)” was changed.")
                }
                removedEarly = true
                deletedForRoom[request.id] = replacement.deletableName
            } catch {
                await store.stopMakingRoom(id: request.id)
                throw error
            }
        }

        await store.updateOperationPhase(id: request.id, phase: .copying,
                                         totalBytes: local.sizeBytes)
        let partURL = folder.appendingPathComponent(DownloadArtifact.partFileName(for: finalName))
        let flag = cancellations[request.id] ?? CancellationFlag()
        let operationID = request.id
        let store = self.store
        let chunkSize = copyChunkSize
        let source = local.url
        let drives = self.drives
        let total = local.sizeBytes
        let folderPath = folder.path

        do {
            let estimator = RateBox()
            let throttle = ProgressThrottle()
            try await Task.detached(priority: .userInitiated) {
                try ChunkedCopy.run(from: source, to: partURL, chunkSize: chunkSize, control: {
                    if flag.isSet { return .cancel }
                    // A pulled-out stick keeps the open descriptor alive, so the
                    // folder itself is what we poll (DESIGN §6).
                    return FileManager.default.fileExists(atPath: folderPath) ? .proceed : .driveGone
                }, mayRemove: {
                    drives.isVolume(snapshot.volumeUUID, at: volume)
                }, progress: { written in
                    let snapshot = estimator.record(written: written, total: total)
                    // PRD F62: the rate estimator sees every chunk; the UI does
                    // not need to.
                    guard throttle.shouldEmit(force: written >= total) else { return }
                    Task { @MainActor in
                        store.updateOperationProgress(id: operationID, stage: nil, progress: snapshot)
                    }
                }, willSynchronize: {
                    // PRD F65: the last flush is part of the copy, and says so.
                    Task { @MainActor in
                        store.updateOperationPhase(id: operationID, phase: .finishing,
                                                   totalBytes: total)
                    }
                })
            }.value
        } catch let failure as ChunkedCopy.Failure {
            switch failure {
            case .cancelled: throw UpdateError.cancelled
            case .driveGone: throw UpdateError.driveVanished(snapshot.driveName)
            case .driveFull(let bytesWritten):
                // PRD F68: what it actually was, with the real figure — the
                // pre-flight's estimate was evidently optimistic, so quote the
                // shortfall the copy discovered rather than the one it predicted.
                throw UpdateError.insufficientSpace(shortfallBytes: max(0, local.sizeBytes - bytesWritten),
                                                    driveName: snapshot.driveName,
                                                    keptFileName: keptName, sharedISO: replacement.sharedISO)
            case .io(let message): throw UpdateError.copyFailed(message)
            }
        }

        // A short copy is deleted below, but only from the drive it was written to.
        guard drives.isVolume(snapshot.volumeUUID, at: volume) else {
            throw UpdateError.driveVanished(snapshot.driveName)
        }
        // PRD F18: verify the copied size before it is given the real name.
        let copiedBytes = Self.fileSize(partURL) ?? 0
        guard copiedBytes == local.sizeBytes else {
            try? manager.removeItem(at: partURL)
            // PRD F68: "not the same size as the source" described the symptom
            // and left the user nowhere to go. Short almost always means the
            // volume filled up — say so, with both figures.
            throw UpdateError.copyFailed(Self.shortCopyMessage(copied: copiedBytes,
                                                               expected: local.sizeBytes,
                                                               driveName: snapshot.driveName))
        }

        await store.updateOperationPhase(id: request.id, phase: .finishing, totalBytes: local.sizeBytes)
        let mayPlace = await store.beginPlacing(id: request.id)
        // The copy took minutes, in which the user can have changed anything.
        let current = await store.updateSnapshot(driveID: request.driveID, assignmentID: request.assignmentID)
        // Covers every file call below, so nothing may be awaited after it. The
        // partial file is not deleted: it is on the drive that was pulled out.
        guard drives.isVolume(snapshot.volumeUUID, at: volume) else {
            throw UpdateError.driveVanished(snapshot.driveName)
        }
        let allowed = Replacement(request: request, snapshot: current, finalName: finalName)
        // Once the old ISO is gone, the new one is placed whatever was changed.
        if !removedEarly {
            do {
                guard mayPlace else { throw UpdateError.cancelled }
                try throwIfCancelled(request)
                try refuseIfWithdrawn(request, current)
            } catch {
                try? manager.removeItem(at: partURL)
                throw error
            }
        }
        // The one that was there is gone, so one with that name is somebody else's.
        var rule = allowed.overwriting
        if removedEarly, oldName == nil, case .allowed = rule { rule = .onlyOwnCopy }
        // The ISO goes where the drive's folder is now, if there can be one.
        var placedURL = finalURL
        var placedFolder = snapshot.isoFolder
        let folderChanged = current.map { $0.isoFolder != snapshot.isoFolder } ?? false
        if folderChanged, let current {
            let newFolder = DriveAccess.isoFolderURL(volume: volume, isoFolder: current.isoFolder)
            let newURL = newFolder.appendingPathComponent(finalName)
            if (try? manager.createDirectory(at: newFolder, withIntermediateDirectories: true)) != nil,
               Self.hasRoomInPath(for: finalName, in: newFolder) {
                placedURL = newURL
                placedFolder = current.isoFolder
            }
        }
        // The old ISO is gone, so the new one is not thrown away because its
        // name was taken during the copy.
        if removedEarly, !mayTake(placedURL, for: local, under: rule) {
            placedURL = Self.freeURL(besides: placedURL)
        }
        var isReplacing = false
        do {
            isReplacing = manager.fileExists(atPath: placedURL.path)
            if isReplacing {
                guard !request.isLocalFile else {
                    throw UpdateError.copyFailed("A file with that name appeared on the drive during the copy. Nothing was replaced.")
                }
                guard mayTake(placedURL, for: local, under: rule) else { throw wouldReplace }
            }
            try drives.move(partURL, to: placedURL, replacing: isReplacing)
            writtenFiles[placedURL.path] = Self.writtenFile(placedURL, cacheKey: local.cacheKey)
        } catch let error as UpdateError {
            try? manager.removeItem(at: partURL)
            throw error
        } catch {
            guard manager.fileExists(atPath: partURL.path) else { throw UpdateError.driveVanished(snapshot.driveName) }
            // FAT drops the old file's entry first, so a failed rename can have
            // taken that file.
            var status = stat()
            let lookup = isReplacing && lstat(placedURL.path, &status) != 0 ? errno : 0
            guard lookup == 0 || lookup == ENOENT else { throw UpdateError.driveVanished(snapshot.driveName) }
            // The old ISO is gone, so this copy is all there is.
            if removedEarly || lookup == ENOENT {
                throw UpdateError.notNamed(partName: partURL.lastPathComponent, fileName: placedURL.lastPathComponent,
                                           driveName: snapshot.driveName, reason: error.localizedDescription)
            }
            try? manager.removeItem(at: partURL)
            throw UpdateError.copyFailed("“\(finalName)” could not be given its name (\(error.localizedDescription)). Nothing on “\(snapshot.driveName)” was replaced.")
        }

        var removedName: String?
        var removalFailure: String?
        if let oldName, oldName == replacement.deletableName {
            let oldURL = folder.appendingPathComponent(oldName)
            if removedEarly {
                removedName = oldName
            } else if allowed.deletableName == oldName, manager.fileExists(atPath: oldURL.path) {
                do {
                    try manager.removeItem(at: oldURL)
                    removedName = oldName
                } catch {
                    removalFailure = "“\(oldName)” is still on the drive, because it could not be deleted: \(error.localizedDescription)"
                }
            }
        }
        // Only what the user asked to pin: a drive-level "keep old versions"
        // leaves the file untracked. Another pin that holds the file already
        // keeps it; an assignment that tracks a channel would delete it with its
        // own update.
        let isRetained = request.keepReplacedAsPinned && !folderChanged && oldName.map { name in
            !(current ?? snapshot).others(holding: name).contains(where: \.isPinned)
                && manager.fileExists(atPath: folder.appendingPathComponent(name).path)
        } == true
        return PlacedISO(fileName: placedURL.lastPathComponent, version: request.release.version,
                         removedFileName: removedName, removalFailure: removalFailure,
                         sizeBytes: local.sizeBytes,
                         retained: isRetained ? snapshot.installed : nil,
                         isoFolder: placedFolder)
    }

    /// PRD F68: what to say when the file on the drive is not the size it
    /// should be. "Not the same size as the source" described the symptom and
    /// left the user nowhere to go; short almost always means the volume filled
    /// up, and the two figures make that obvious.
    static func shortCopyMessage(copied: Int64, expected: Int64, driveName: String) -> String {
        let landed = ByteCountFormatter.string(fromByteCount: copied, countStyle: .file)
        let wanted = ByteCountFormatter.string(fromByteCount: expected, countStyle: .file)
        guard copied < expected else {
            return "The copy came out at \(landed) instead of \(wanted). It was discarded; try again."
        }
        return "Only \(landed) of the \(wanted) ISO reached “\(driveName)”. The drive filled up. The partial file was discarded; free up space and try again."
    }

    /// Whether the source is still there, whole and readable. By path, because a
    /// URL remembers the size it was asked for before.
    private static func isIntact(_ local: LocalISO) -> Bool {
        guard fileSize(URL(fileURLWithPath: local.url.path)) == local.sizeBytes,
              let handle = try? FileHandle(forReadingFrom: local.url) else { return false }
        try? handle.close()
        return true
    }

    /// Whether the partial file of `name`, whose path is longer than its own, can
    /// be in `folder`. Asks macOS, which counts a symbolic link's target too.
    private static func hasRoomInPath(for name: String, in folder: URL) -> Bool {
        var status = stat()
        let partial = folder.appendingPathComponent(DownloadArtifact.partFileName(for: name))
        return lstat(partial.path, &status) == 0 || errno != ENAMETOOLONG
    }

    private static func isSameFile(_ a: URL, _ b: URL) -> Bool {
        let paths = [a, b].map { $0.resolvingSymlinksInPath().standardizedFileURL.path }
        if paths[0] == paths[1] { return true }
        let files = paths.compactMap { path -> [Int]? in
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
                  let volume = (attributes[.systemNumber] as? NSNumber)?.intValue,
                  let file = (attributes[.systemFileNumber] as? NSNumber)?.intValue, file != 0 else { return nil }
            return [volume, file]
        }
        return files.count == 2 && files[0] == files[1]
    }

    /// "a (2).iso" beside a taken "a.iso", or the next number that is free.
    private static func freeURL(besides url: URL) -> URL {
        let stem = url.deletingPathExtension().lastPathComponent
        let folder = url.deletingLastPathComponent()
        var number = 2
        while true {
            let candidate = folder.appendingPathComponent("\(stem) (\(number)).\(url.pathExtension)")
            if !FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            number += 1
        }
    }

    private static func fileSize(_ url: URL) -> Int64? {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
    }
}

/// Carries the copy's rate estimator across the concurrency boundary between
/// the detached copy loop and the main-actor progress updates.
private final class RateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var estimator = TransferRateEstimator()

    func record(written: Int64, total: Int64) -> TransferProgress {
        lock.lock()
        defer { lock.unlock() }
        estimator.record(totalBytes: written, at: Date())
        return TransferProgress(completedBytes: written, totalBytes: total,
                                bytesPerSecond: estimator.bytesPerSecond,
                                eta: estimator.eta(remainingBytes: total - written))
    }
}

// MARK: - Orphan cleanup (DESIGN §6)

enum PartFileCleanup {
    /// Deletes `.iso.part` leftovers from an interrupted copy. Called on drive
    /// connect; only ever touches files Isotope itself created, in the drive's
    /// configured ISO folder (PRD F22).
    @discardableResult
    static func run(volume: URL, isoFolder: String) -> [String] {
        let folder = DriveAccess.isoFolderURL(volume: volume, isoFolder: isoFolder)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return [] }
        var removed: [String] = []
        for name in names where DownloadArtifact.isPartFileName(name) {
            do {
                try FileManager.default.removeItem(at: folder.appendingPathComponent(name))
                removed.append(name)
            } catch {
                continue
            }
        }
        return removed
    }
}
