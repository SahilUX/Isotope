import Foundation
import IsotopeCore

// MARK: - Errors (PRD F31: always the specific reason, always actionable)

enum FlashError: LocalizedError, Equatable {
    /// A safety gate refused the device (PRD F29).
    case gate(FlashGateFailure)
    case deviceNotFound(driveName: String)
    /// The confirmation the engine was handed is not from this session any more
    /// (PRD F31: never flash without a fresh confirmation).
    case confirmationExpired
    /// PRD F74: the device behind the BSD name is not the one the user
    /// confirmed (it was swapped, or the name was reassigned).
    case deviceChanged(deviceName: String)
    /// PRD F74: the device dropped out after the confirmation, so what is at its
    /// address now may be another stick that looks the same.
    case deviceReconnected(deviceName: String)
    /// PRD F74: the flash offer was withdrawn after the confirmation (the
    /// device's contents changed, or it is a Ventoy drive).
    case offerWithdrawn(String)
    case notFlashable(entryName: String)
    case noDownloadURL(entryName: String)
    case downloadFailed(String)
    case checksumMismatch(fileName: String)
    case unmountFailed(String)
    /// It failed before the first byte went out: the device is as it was.
    case nothingWritten(String)
    case authorization(AuthopenError)
    case deviceVanished(deviceName: String)
    case writeFailed(String)
    case verificationMismatch
    case verificationFailed(String)
    /// Cancelled before the first byte: the device is as it was.
    case cancelledBeforeWriting
    /// Cancelled once writing had begun, or while it was being read back.
    case cancelled

    var errorDescription: String? {
        switch self {
        case .gate(let failure):
            return failure.reason
        case .deviceNotFound(let name):
            return "“\(name)” is not attached. Plug the device in and try again."
        case .confirmationExpired:
            return "The confirmation for this flash has expired. Confirm it again. Nothing was written."
        case .deviceChanged(let name):
            return "The device at this address is no longer “\(name)”, the one you confirmed. It was probably swapped, so nothing was written. Confirm again with the device you mean."
        case .deviceReconnected(let name):
            return "“\(name)” was disconnected after the confirmation opened, so Isotope can't be sure the same stick is back. Nothing was written. Confirm the flash again."
        case .offerWithdrawn(let reason):
            return "\(reason) Nothing was written."
        case .notFlashable(let entryName):
            return "\(entryName) cannot be written to a flashed drive: a plain image copy of it does not produce a bootable device."
        case .noDownloadURL(let entryName):
            return "The latest release of \(entryName) does not publish a direct ISO link, so Isotope cannot download it automatically."
        case .downloadFailed(let message):
            return message
        case .checksumMismatch(let fileName):
            return "Checksum mismatch on “\(fileName)”. The download was corrupted or the source's checksum file is stale. The file was discarded and nothing was written to the device; try again."
        case .unmountFailed(let message):
            return "The device could not be unmounted, so nothing was written: \(message)"
        case .nothingWritten(let message):
            return "The flash could not start: \(message)\(message.hasSuffix(".") ? "" : ".") Nothing was written to the device."
        case .authorization(let error):
            return error.errorDescription
        case .deviceVanished(let name):
            return "“\(name)” was disconnected during the flash. The device is now in an undefined state and will not boot. Reconnect it and flash it again."
        case .writeFailed(let message):
            return "Writing to the device failed: \(message). The device is in an undefined state. Flash it again."
        case .verificationMismatch:
            return "The data read back from the device does not match the ISO. The device is in an undefined state. Flash it again, and replace the stick if it keeps failing."
        case .verificationFailed(let message):
            return "The device could not be read back for verification: \(message). Flash it again to be sure of its contents."
        case .cancelledBeforeWriting:
            return "The flash was cancelled. Nothing was written to the device."
        case .cancelled:
            return "The flash was cancelled. The device is in an undefined state. Flash it again before using it."
        }
    }

    var isCancellation: Bool { self == .cancelled || self == .cancelledBeforeWriting }

    /// True when the failure happened after the first byte was written, so the
    /// stick is half-old, half-new and must be reflashed (DESIGN §9).
    var leavesDeviceUndefined: Bool {
        switch self {
        case .deviceVanished, .writeFailed, .verificationMismatch, .verificationFailed, .cancelled:
            return true
        case .gate, .deviceNotFound, .confirmationExpired, .deviceChanged, .deviceReconnected, .offerWithdrawn,
             .notFlashable, .noDownloadURL,
             .downloadFailed, .checksumMismatch, .unmountFailed, .nothingWritten, .authorization,
             .cancelledBeforeWriting:
            return false
        }
    }
}

// MARK: - Request & result

/// One confirmed flash (PRD F29/F30 — the UI has already shown the dialog).
struct FlashRequest: Sendable, Identifiable {
    var id: UUID = UUID()              // also the operation id
    var driveID: UUID
    var driveName: String
    var assignmentID: UUID
    var entryID: String
    var channelID: String
    /// "Arch Linux", for the UI and history.
    var title: String
    var release: Release
    /// The device the user picked in the confirmation dialog.
    var bsdName: String
    var deviceName: String
    /// `AppSettings.flashVerification` at confirmation time.
    var verifyAfterWrite: Bool
    /// PRD F31: the engine refuses a confirmation that is not from this session.
    var confirmedAt: Date = Date()
    var localFile: URL? = nil
    /// PRD F74: the identity of the device the user confirmed. The engine
    /// refuses to write unless the device behind `bsdName` still has it, at the
    /// gates, again at the second gate check, and again after the authorisation
    /// prompt returns. If the confirmed identity had a serial, the device must
    /// report the same one (`HardwareID.confirmsSameDevice`).
    var expectedHardwareID: HardwareID
    var expectedSizeBytes: Int64
    /// The attachment the user confirmed. Checked with the identity above, which
    /// two identical sticks can share.
    var expectedRegistryID: UInt64?
    /// The device as the confirmation showed it, to compare its partitions with.
    /// Nil when they had not all been read by then.
    var confirmedDevice: FlashDeviceDescription? = nil
}

/// What a finished flash writes back to the drive record.
struct FlashedImage: Sendable, Equatable {
    var fileName: String
    var version: VersionToken
    var sizeBytes: Int64
    /// The volume UUID the freshly written image exposes, when it exposes one
    /// (PRD F27 — informational).
    var volumeUUID: String?
    var volumeName: String?
    var verified: Bool
    /// PRD F73: the mirror the image was downloaded from, when it was not the
    /// catalog's own server.
    var mirrorHost: String? = nil
}

enum FlashOutcome: Sendable {
    case success(FlashedImage)
    case failure(FlashError)
}

// MARK: - Engine

/// DESIGN §9 pipeline. One flash at a time per drive; the device I/O is behind
/// `FlashDeviceIO` so the whole pipeline is exercised in tests against a fake.
actor FlashEngine {
    private let store: AppStore
    private let downloads: ISOProviding
    private let io: FlashDeviceIO
    private let hashing: Hashing

    /// A confirmation older than this is stale — the device may have been
    /// swapped since the dialog was dismissed (PRD F31).
    static let confirmationLifetime: TimeInterval = 5 * 60

    private var chains: [UUID: Task<Void, Never>] = [:]
    private var cancellations: [UUID: CancellationFlag] = [:]
    /// Set only while `DownloadManager` is working for the flash: Pause and
    /// Cancel have nothing to act on there afterwards.
    private var cacheKeys: [UUID: String] = [:]
    /// Flashes the user paused. The device is not touched while one is in here,
    /// whatever became of its download.
    private var paused: Set<UUID> = []
    private var pauseWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    /// Queued behind another flash of the same drive and not started yet, so a
    /// cancel can end it on the spot.
    private var waiting: [UUID: FlashRequest] = [:]

    /// 4 MiB, as DESIGN §9 step 5 specifies; overridable so tests can force many
    /// iterations over a small image.
    private(set) var chunkSize = 4 * 1024 * 1024

    init(store: AppStore, downloads: ISOProviding, io: FlashDeviceIO, hashing: Hashing) {
        self.store = store
        self.downloads = downloads
        self.io = io
        self.hashing = hashing
    }

    func setChunkSize(_ size: Int) { chunkSize = max(4096, size) }

    // MARK: Queueing

    func enqueue(_ request: FlashRequest) async {
        cancellations[request.id] = CancellationFlag()
        waiting[request.id] = request
        await store.beginFlashOperation(for: request)
        let previous = chains[request.driveID]
        chains[request.driveID] = Task { [weak self] in
            _ = await previous?.result
            await self?.perform(request)
        }
    }

    func drain() async {
        for chain in chains.values { _ = await chain.result }
    }

    func cancel(operationID: UUID) async {
        guard let flag = cancellations[operationID] else { return }
        flag.set()
        if let request = waiting.removeValue(forKey: operationID) {
            await store.finishFlashOperation(request: request, result: .failure(.cancelledBeforeWriting))
            return
        }
        pauseWaiters.removeValue(forKey: operationID)?.resume()
        if let key = cacheKeys[operationID] { await downloads.cancel(cacheKey: key, operationID: operationID) }
    }

    /// Only the download can be paused: once it is over there is no key, and a
    /// write that has begun is never held half done.
    func pause(operationID: UUID) async {
        guard let key = cacheKeys[operationID], await downloads.pause(cacheKey: key, operationID: operationID),
              cacheKeys[operationID] != nil else { return }
        paused.insert(operationID)
        // Without a paused row there would be no Resume button.
        if await !store.markOperationPaused(id: operationID, paused: true) { await resume(operationID: operationID) }
    }

    func resume(operationID: UUID) async {
        let key = cacheKeys[operationID]
        guard paused.remove(operationID) != nil || key != nil else { return }
        if let key { await downloads.resume(cacheKey: key, operationID: operationID) }
        await store.markOperationPaused(id: operationID, paused: false)
        pauseWaiters.removeValue(forKey: operationID)?.resume()
    }

    /// Returns once the flash is resumed or cancelled.
    private func waitWhilePaused(_ operationID: UUID, flag: CancellationFlag) async {
        guard paused.contains(operationID) else { return }
        await store.holdPausedFlash(id: operationID)
        while paused.contains(operationID), !flag.isSet {
            await withCheckedContinuation { pauseWaiters[operationID] = $0 }
        }
        await store.markOperationPaused(id: operationID, paused: false)
    }

    // MARK: One flash

    private func perform(_ request: FlashRequest) async {
        defer {
            cancellations[request.id] = nil
            cacheKeys[request.id] = nil
            paused.remove(request.id)
        }
        // Already finished by `cancel` while it was queued.
        guard waiting.removeValue(forKey: request.id) != nil else { return }
        do {
            let flashed = try await execute(request)
            await store.finishFlashOperation(request: request, result: .success(flashed))
        } catch let error as FlashError {
            await store.finishFlashOperation(request: request, result: .failure(error))
        } catch let error as DownloadError {
            await store.finishFlashOperation(request: request, result: .failure(Self.map(error)))
        } catch is CancellationError {
            // Only the download throws it.
            await store.finishFlashOperation(request: request, result: .failure(.cancelledBeforeWriting))
        } catch {
            // Writing and reading back only throw `FlashError`s.
            await store.finishFlashOperation(request: request,
                                             result: .failure(.nothingWritten(error.localizedDescription)))
        }
    }

    private static func map(_ error: DownloadError) -> FlashError {
        switch error {
        case .checksumMismatch(let fileName): return .checksumMismatch(fileName: fileName)
        case .cancelled: return .cancelledBeforeWriting
        case .transport, .nothingKept, .sizeMismatch, .httpStatus: return .downloadFailed(error.localizedDescription)
        }
    }

    private func execute(_ request: FlashRequest) async throws -> FlashedImage {
        let flag = cancellations[request.id] ?? CancellationFlag()

        // 0 — the confirmation has to be this session's (PRD F31).
        guard Date().timeIntervalSince(request.confirmedAt) <= Self.confirmationLifetime else {
            throw FlashError.confirmationExpired
        }

        // 1 — gates before anything is downloaded, so an ineligible device is
        //     refused in a second rather than after a 4 GB download.
        let confirmed = try await checkGates(request, isoSizeBytes: request.release.sizeBytes)
        if let shown = request.confirmedDevice { try requireSameLayout(confirmed, as: shown) }

        // 2 — the image itself: download, checksum-verify and cache it exactly
        //     the way a Ventoy update does (PRD F29 "identical to F18").
        let finalName: String
        let local: LocalISO
        let scoped = request.localFile?.startAccessingSecurityScopedResource() ?? false
        defer { if scoped { request.localFile?.stopAccessingSecurityScopedResource() } }
        if let source = request.localFile {
            do {
                let file = try LocalFile(url: source)
                guard file.canFlash else {
                    throw FlashError.downloadFailed("Choose an ISO or raw IMG image to flash.")
                }
                guard await store.localFlashSourceIsSafe(source, bsdName: request.bsdName) else {
                    throw FlashError.downloadFailed("The image is on the USB device being erased, or Isotope can’t tell which disk it is on. Move it to your Mac first.")
                }
                finalName = file.name
                local = LocalISO(url: source, fileName: file.name, sizeBytes: file.sizeBytes, cacheKey: "")
            } catch let error as FlashError { throw error }
            catch { throw FlashError.downloadFailed(error.localizedDescription) }
        } else {
            guard let sourceURL = request.release.isoURL,
                  let name = DownloadArtifact.placedFileName(for: request.release)
            else { throw FlashError.noDownloadURL(entryName: request.title) }
            finalName = name
            let publishedName = request.release.fileName.isEmpty
                ? sourceURL.lastPathComponent : request.release.fileName
            let isoRequest = ISORequest(
                sourceURL: sourceURL, fileName: publishedName, sha256: request.release.sha256,
                expectedSizeBytes: request.release.sizeBytes,
                context: DownloadContext(driveID: request.driveID, driveName: request.driveName,
                                         entryID: request.entryID, channelID: request.channelID,
                                         assignmentID: request.assignmentID,
                                         version: request.release.version.raw),
                alternateURLs: await store.mirrorAlternates(entryID: request.entryID,
                                                            channelID: request.channelID,
                                                            for: sourceURL),
                operationID: request.id)
            cacheKeys[request.id] = isoRequest.cacheKey
            await store.setOperationCacheKey(id: request.id, key: isoRequest.cacheKey)
            if flag.isSet { throw FlashError.cancelledBeforeWriting }
            let operationID = request.id
            let store = self.store
            local = try await downloads.ensureLocalISO(isoRequest) { stage, progress in
                Task { @MainActor in
                    store.updateOperationProgress(id: operationID, stage: stage, progress: progress)
                }
            }
            cacheKeys[request.id] = nil
        }
        var flashed = false
        defer {
            if request.localFile == nil {
                Task { [downloads, store, flashed] in
                    let wanted = await store.discardsCacheAfterPlacement
                    await downloads.endUse(cacheKey: local.cacheKey, discard: flashed && wanted)
                }
            }
        }
        await waitWhilePaused(request.id, flag: flag)
        if flag.isSet { throw FlashError.cancelledBeforeWriting }

        // 3 — gates again, now that the real image size is known and the
        //     download has given the user time to unplug things, swap sticks or
        //     let the drive's contents change (PRD F74).
        if await store.flashTargetsDetached.contains(request.id) {
            throw FlashError.deviceReconnected(deviceName: request.deviceName)
        }
        let downloaded = try await checkGates(request, isoSizeBytes: local.sizeBytes, recheckOffer: true)
        try requireSameLayout(downloaded, as: confirmed)

        // 4 — unmount, then write. The image is opened first: one that can't be
        //     read is no reason to touch the device.
        let input: FileHandle
        do {
            input = try FileHandle(forReadingFrom: local.url)
        } catch {
            throw FlashError.nothingWritten(error.localizedDescription)
        }
        defer { try? input.close() }
        do {
            try await io.unmountDisk(bsdName: request.bsdName)
        } catch {
            throw FlashError.unmountFailed(error.localizedDescription)
        }

        await store.updateOperationPhase(id: request.id, phase: .flashing, totalBytes: local.sizeBytes)
        let handle: FlashDeviceWriting
        do {
            handle = try await io.openForWriting(bsdName: request.bsdName)
        } catch {
            // The device was unmounted for the write and nothing was written (the
            // prompt was cancelled, or the open failed): put it back as it was
            // found, best effort, but only if it is still the stick that was
            // confirmed; a swapped or vanished one is not ours to touch.
            if await isStillTheConfirmedStick(request) {
                _ = await io.remount(bsdName: request.bsdName)
            }
            if let authorization = error as? AuthopenError { throw FlashError.authorization(authorization) }
            throw error
        }
        // The authorisation prompt can sit open for as long as the user likes, and
        // the descriptor it hands back is for whatever is at that node *now*: look
        // at the device once more before the first byte goes anywhere (PRD F74).
        do {
            let current = try await checkDevice(request, isoSizeBytes: local.sizeBytes, openForWriting: handle)
            try requireSameLayout(current, as: confirmed)
            if flag.isSet { throw FlashError.cancelledBeforeWriting }
        } catch {
            handle.abort()
            // The device was unmounted for the write. If it is still the stick the
            // user confirmed (a transient refusal, such as an unreadable partition
            // table), leave it as it was found; a different stick is not ours to touch.
            switch error as? FlashError {
            case .deviceChanged?, .deviceNotFound?, .deviceReconnected?: break
            default: _ = await io.remount(bsdName: request.bsdName)
            }
            throw error
        }
        let digest: String
        do {
            digest = try await writeImage(input, byteCount: local.sizeBytes, handle: handle,
                                          operationID: request.id, deviceName: request.deviceName,
                                          flag: flag)
        } catch let error as FlashError where !error.leavesDeviceUndefined {
            if await isStillTheConfirmedStick(request) { _ = await io.remount(bsdName: request.bsdName) }
            throw error
        }

        // 5 — read-back verification (PRD F29, Settings-controlled).
        var verified = false
        if request.verifyAfterWrite {
            await store.updateOperationPhase(id: request.id, phase: .verifyingDevice,
                                             totalBytes: local.sizeBytes)
            try await verifyDevice(request: request, byteCount: local.sizeBytes,
                                   expectedDigest: digest, operationID: request.id, flag: flag)
            verified = true
        }

        // 6 — remount to pick up the new volume UUID (PRD F27, informational).
        await store.updateOperationPhase(id: request.id, phase: .finishing, totalBytes: local.sizeBytes)
        let remounted = await io.remount(bsdName: request.bsdName)
        flashed = true
        return FlashedImage(fileName: finalName, version: request.release.version,
                            sizeBytes: local.sizeBytes, volumeUUID: remounted.volumeUUID,
                            volumeName: remounted.volumeName, verified: verified,
                            mirrorHost: local.mirrorHost)
    }

    /// PRD F29/F31: the gates run against the device's *current* state, every
    /// time, never against what registration recorded.
    @discardableResult
    private func checkGates(_ request: FlashRequest, isoSizeBytes: Int64?,
                            recheckOffer: Bool = false) async throws -> FlashDeviceDescription {
        if let source = request.localFile {
            guard await store.localFlashTargetIsCurrent(driveID: request.driveID, bsdName: request.bsdName) else {
                throw FlashError.confirmationExpired
            }
            guard await store.localFlashSourceIsSafe(source, bsdName: request.bsdName) else {
                throw FlashError.downloadFailed("The image is on the USB device being erased, or Isotope can’t tell which disk it is on. Move it to your Mac first.")
            }
        } else if recheckOffer, let reason = await store.flashOfferWithdrawnReason(driveID: request.driveID) {
            throw FlashError.offerWithdrawn(reason)
        }
        return try await checkDevice(request, isoSizeBytes: isoSizeBytes)
    }

    /// PRD §52: the partitions are still those found when the flash was confirmed.
    private func requireSameLayout(_ current: FlashDeviceDescription, as confirmed: FlashDeviceDescription) throws {
        guard current.hasSameLayout(as: confirmed) else {
            throw FlashError.offerWithdrawn("The contents of “\(confirmed.displayName)” changed after you confirmed, so check what is on it and confirm the flash again. If this happens again, erase the stick in Disk Utility first.")
        }
    }

    private func isStillTheConfirmedStick(_ request: FlashRequest) async -> Bool {
        guard let description = await io.describe(bsdName: request.bsdName),
              let actual = description.hardwareID else { return false }
        return request.expectedHardwareID.confirmsSameDevice(actual, sizeBytes: request.expectedSizeBytes,
                                                             candidateSizeBytes: description.sizeBytes)
            && FlashDeviceDescription.isSameAttachment(confirmed: request.expectedRegistryID, now: description.registryID)
    }

    /// A fresh look at the device behind the BSD name: it must still be the one
    /// the user confirmed (PRD F27 identity), and still pass every gate. While
    /// it is open for writing, macOS lists no partitions, so they are read
    /// through the handle.
    private func checkDevice(_ request: FlashRequest, isoSizeBytes: Int64?,
                             openForWriting handle: FlashDeviceWriting? = nil) async throws -> FlashDeviceDescription {
        guard var description = await io.describe(bsdName: request.bsdName) else {
            throw FlashError.deviceNotFound(driveName: request.deviceName)
        }
        guard let actual = description.hardwareID,
              request.expectedHardwareID.confirmsSameDevice(actual, sizeBytes: request.expectedSizeBytes,
                                                            candidateSizeBytes: description.sizeBytes) else {
            throw FlashError.deviceChanged(deviceName: request.deviceName)
        }
        guard FlashDeviceDescription.isSameAttachment(confirmed: request.expectedRegistryID,
                                                      now: description.registryID) else {
            throw FlashError.deviceReconnected(deviceName: request.deviceName)
        }
        if let handle {
            let read = try? handle.partitions(deviceSizeBytes: description.sizeBytes)
            description.partitions = read ?? []
            description.partitionsReadable = read != nil
        }
        if let failure = FlashSafetyGate.evaluate(device: description, isoSizeBytes: isoSizeBytes) {
            throw FlashError.gate(failure)
        }
        return description
    }

    // MARK: Streaming

    /// Streams the cached ISO to the device in `chunkSize` slices, hashing as it
    /// goes so verification costs one pass rather than two, and reporting
    /// bytes/speed/ETA per chunk (DESIGN §9 step 5).
    private func writeImage(_ input: FileHandle, byteCount total: Int64, handle: FlashDeviceWriting,
                            operationID: UUID,
                            deviceName: String, flag: CancellationFlag) async throws -> String {
        let store = self.store
        let hashing = self.hashing
        let chunkSize = self.chunkSize
        do {
            return try await Task.detached(priority: .userInitiated) { () throws -> String in
                let hasher = hashing.makeHasher()
                let rate = FlashRateBox()
                let throttle = ProgressThrottle()
                var written: Int64 = 0
                while true {
                    if flag.isSet { throw written == 0 ? FlashError.cancelledBeforeWriting : .cancelled }
                    // Per-chunk pool: see `withChunkScope`.
                    let count = try withChunkScope { () throws -> Int in
                        let chunk: Data
                        do {
                            chunk = try input.read(upToCount: chunkSize) ?? Data()
                        } catch where written == 0 {
                            throw FlashError.nothingWritten(error.localizedDescription)
                        }
                        if chunk.isEmpty { return 0 }
                        try handle.write(chunk)
                        hasher.update(chunk)
                        return chunk.count
                    }
                    if count == 0 { break }
                    written += Int64(count)
                    guard written <= total else {
                        throw FlashError.writeFailed("The image changed size during the flash")
                    }
                    let progress = rate.record(written: written, total: total)
                    guard throttle.shouldEmit(force: written >= total) else { continue }
                    Task { @MainActor in
                        store.updateOperationProgress(id: operationID, stage: nil, progress: progress)
                    }
                }
                guard written > 0 else { throw FlashError.nothingWritten("The image is empty.") }
                guard written == total else {
                    throw FlashError.writeFailed("The image changed size during the flash")
                }
                try handle.finish()
                return hasher.finalizeHex()
            }.value
        } catch {
            handle.abort()
            throw Self.writeError(error, deviceName: deviceName)
        }
    }

    private static func writeError(_ error: Error, deviceName: String) -> FlashError {
        switch error {
        case let flash as FlashError:
            return flash
        case let io as FlashIOError:
            switch io {
            case .deviceVanished: return .deviceVanished(deviceName: deviceName)
            case .io(let message): return .writeFailed(message)
            }
        default:
            return .writeFailed(error.localizedDescription)
        }
    }

    /// Re-opens the device read-only (a second authorisation, by design: reusing
    /// the write descriptor would not prove the bytes reached the medium), reads
    /// back exactly the image's length and compares digests.
    private func verifyDevice(request: FlashRequest, byteCount: Int64, expectedDigest: String,
                              operationID: UUID, flag: CancellationFlag) async throws {
        let reader: FlashDeviceReading
        do {
            reader = try await io.openForReading(bsdName: request.bsdName)
        } catch {
            if flag.isSet { throw FlashError.cancelled }
            // `AuthopenError`'s own texts are about the write, which is done.
            switch error as? AuthopenError {
            case nil: throw FlashError.verificationFailed(error.localizedDescription)
            case .authorizationCancelled?:
                throw FlashError.verificationFailed("the administrator prompt for reading it was not approved")
            case _?: throw FlashError.verificationFailed("macOS did not let Isotope open it for reading")
            }
        }
        let store = self.store
        let hashing = self.hashing
        let chunkSize = self.chunkSize
        let digest: String
        do {
            digest = try await Task.detached(priority: .userInitiated) { () throws -> String in
                defer { reader.close() }
                let hasher = hashing.makeHasher()
                let rate = FlashRateBox()
                let throttle = ProgressThrottle()
                var read: Int64 = 0
                while read < byteCount {
                    if flag.isSet { throw FlashError.cancelled }
                    let want = Int(min(Int64(chunkSize), byteCount - read))
                    let count = try withChunkScope { () throws -> Int in
                        let chunk = try reader.read(upTo: want)
                        if chunk.isEmpty { throw FlashIOError.deviceVanished }
                        hasher.update(chunk)
                        return chunk.count
                    }
                    read += Int64(count)
                    let progress = rate.record(written: read, total: byteCount)
                    guard throttle.shouldEmit(force: read >= byteCount) else { continue }
                    Task { @MainActor in
                        store.updateOperationProgress(id: operationID, stage: nil, progress: progress)
                    }
                }
                return hasher.finalizeHex()
            }.value
        } catch let error as FlashError {
            throw error
        } catch FlashIOError.deviceVanished {
            throw FlashError.deviceVanished(deviceName: request.deviceName)
        } catch {
            throw FlashError.verificationFailed(error.localizedDescription)
        }
        guard checksumsMatch(digest, expectedDigest) else { throw FlashError.verificationMismatch }
    }
}

/// Same trick as `UpdateEngine`'s `RateBox`: carries the rate estimator across
/// the boundary between the detached write loop and the main-actor UI updates.
private final class FlashRateBox: @unchecked Sendable {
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
