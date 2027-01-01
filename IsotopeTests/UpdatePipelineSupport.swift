import Foundation
import XCTest
import IsotopeCore
@testable import Isotope

// MARK: - Fake drive

/// Maps a fake bookmark (the volume path, UTF-8) onto a real temporary
/// directory, so the copy under test runs against a real filesystem while the
/// bookmark/volume metadata stays under the test's control.
final class FakeDriveWriter: DriveWriting, @unchecked Sendable {
    private let lock = NSLock()
    private var _availableBytes: Int64
    private var _volumeCapacity: Int64?
    private var _isReadOnly: Bool
    private var _refreshedBookmark: Data?
    private var _resolveError: Error?
    private(set) var accessBalance = 0
    /// Runs whenever the free space is read, the last step before a copy.
    var onVolumeInfo: (@Sendable () -> Void)?
    /// Answers whether the drive's own volume is still there.
    var onIsVolume: (@Sendable (String) -> Bool)?
    /// Runs before a finished copy gets its name.
    var onMove: (@Sendable () throws -> Void)?
    var maximumFileBytes: Int64?
    var isFAT32 = false

    init(availableBytes: Int64 = 64 << 30, isReadOnly: Bool = false) {
        self._availableBytes = availableBytes
        self._isReadOnly = isReadOnly
    }

    var availableBytes: Int64 {
        get { lock.withLock { _availableBytes } }
        set { lock.withLock { _availableBytes = newValue } }
    }

    /// When set, the free space is this less the files at the volume's root,
    /// so it changes as files come and go. `availableBytes` is then ignored.
    var volumeCapacity: Int64? {
        get { lock.withLock { _volumeCapacity } }
        set { lock.withLock { _volumeCapacity = newValue } }
    }

    private func freeBytes(at url: URL) -> Int64 {
        guard let capacity = volumeCapacity else { return availableBytes }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
        return names.reduce(capacity) { $0 - max(0, TestFiles.size(url.appendingPathComponent($1))) }
    }

    var isReadOnly: Bool {
        get { lock.withLock { _isReadOnly } }
        set { lock.withLock { _isReadOnly = newValue } }
    }

    var refreshedBookmark: Data? {
        get { lock.withLock { _refreshedBookmark } }
        set { lock.withLock { _refreshedBookmark = newValue } }
    }

    var resolveError: Error? {
        get { lock.withLock { _resolveError } }
        set { lock.withLock { _resolveError = newValue } }
    }

    func resolveVolume(bookmark: Data) throws -> ResolvedVolume {
        if let error = resolveError { throw error }
        let path = String(decoding: bookmark, as: UTF8.self)
        return ResolvedVolume(url: URL(fileURLWithPath: path, isDirectory: true),
                              refreshedBookmark: refreshedBookmark)
    }

    func volumeInfo(at url: URL) throws -> VolumeInfo {
        onVolumeInfo?()
        return VolumeInfo(url: url, volumeUUID: "FAKE-UUID", name: url.lastPathComponent,
                          capacityBytes: 64 << 30, availableBytes: freeBytes(at: url),
                          isReadOnly: isReadOnly, isRemovable: true,
                          maximumFileBytes: maximumFileBytes, isFAT32: isFAT32)
    }

    func move(_ part: URL, to destination: URL, replacing: Bool) throws {
        try onMove?()
        try LiveDriveWriter().move(part, to: destination, replacing: replacing)
    }

    func isVolume(_ uuid: String, at url: URL) -> Bool { onIsVolume?(uuid) ?? true }

    func beginAccess(_ url: URL) -> Bool {
        lock.withLock { accessBalance += 1 }
        return true
    }

    func endAccess(_ url: URL) {
        lock.withLock { accessBalance -= 1 }
    }
}

// MARK: - Fake download provider

/// Stands in for `DownloadManager`: hands back a file that already exists on
/// local disk, or throws whatever the test wants the download to fail with.
final class FakeISOProvider: ISOProviding, @unchecked Sendable {
    enum Behaviour {
        case file(URL)
        case failure(Error)
    }

    private let lock = NSLock()
    private var behaviour: Behaviour
    private var _requests: [ISORequest] = []
    private var _endedKeys: [String] = []
    /// PRD F47: keys the engine asked to have deleted from the cache outright.
    private var _discardedKeys: [String] = []
    private var _pausedKeys: [String] = []
    private var _cancelledKeys: [String] = []
    /// Runs just before the file is handed back — the seam a test uses to make
    /// the world change mid-operation.
    var beforeReturn: (@Sendable () -> Void)?

    init(behaviour: Behaviour) { self.behaviour = behaviour }

    func set(_ behaviour: Behaviour) { lock.withLock { self.behaviour = behaviour } }

    var requests: [ISORequest] { lock.withLock { _requests } }
    var endedKeys: [String] { lock.withLock { _endedKeys } }
    var discardedKeys: [String] { lock.withLock { _discardedKeys } }
    var pausedKeys: [String] { lock.withLock { _pausedKeys } }
    var cancelledKeys: [String] { lock.withLock { _cancelledKeys } }

    func ensureLocalISO(_ request: ISORequest,
                        progress: @escaping @Sendable (DownloadStage, TransferProgress) -> Void)
        async throws -> LocalISO {
        let behaviour: Behaviour = lock.withLock {
            _requests.append(request)
            return self.behaviour
        }
        beforeReturn?()
        switch behaviour {
        case .failure(let error):
            throw error
        case .file(let url):
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
            progress(.downloading, TransferProgress(completedBytes: size, totalBytes: size))
            return LocalISO(url: url, fileName: request.isoFileName,
                            sizeBytes: size, cacheKey: request.cacheKey)
        }
    }

    @discardableResult
    func endUse(cacheKey: String, discard: Bool) async -> Int64 {
        lock.withLock {
            _endedKeys.append(cacheKey)
            if discard { _discardedKeys.append(cacheKey) }
        }
        return discard ? 1_234 : 0
    }
    func pause(cacheKey: String, operationID: UUID) async -> Bool {
        lock.withLock { _pausedKeys.append(cacheKey) }
        return true
    }
    func resume(cacheKey: String, operationID: UUID) async {}
    func cancel(cacheKey: String, operationID: UUID) async { lock.withLock { _cancelledKeys.append(cacheKey) } }
}

/// Holds every download open until the test releases it or it is cancelled:
/// the state the Activity view's Cancel button is pressed in.
final class GatedISOProvider: ISOProviding, @unchecked Sendable {
    private let lock = NSLock()
    private let file: URL
    private var waiters: [String: CheckedContinuation<Void, Error>] = [:]
    private var released = false
    private var _started: [String] = []
    private var _cancelledKeys: [String] = []
    private var _resumedKeys: [String] = []

    init(file: URL) { self.file = file }

    /// Cache keys whose download has begun, in order.
    var started: [String] { lock.withLock { _started } }
    var cancelledKeys: [String] { lock.withLock { _cancelledKeys } }
    var resumedKeys: [String] { lock.withLock { _resumedKeys } }

    func ensureLocalISO(_ request: ISORequest,
                        progress: @escaping @Sendable (DownloadStage, TransferProgress) -> Void)
        async throws -> LocalISO {
        progress(.downloading, TransferProgress(completedBytes: 0, totalBytes: nil))
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let proceed = lock.withLock {
                _started.append(request.cacheKey)
                if released { return true }
                waiters[request.cacheKey] = continuation
                return false
            }
            if proceed { continuation.resume() }
        }
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        return LocalISO(url: file, fileName: request.isoFileName, sizeBytes: size,
                        cacheKey: request.cacheKey)
    }

    /// Lets every held download, and every later one, finish.
    func release() {
        let held: [CheckedContinuation<Void, Error>] = lock.withLock {
            released = true
            defer { waiters = [:] }
            return Array(waiters.values)
        }
        for waiter in held { waiter.resume() }
    }

    @discardableResult
    func endUse(cacheKey: String, discard: Bool) async -> Int64 { 0 }
    func pause(cacheKey: String, operationID: UUID) async -> Bool { lock.withLock { waiters[cacheKey] != nil } }
    func resume(cacheKey: String, operationID: UUID) async { lock.withLock { _resumedKeys.append(cacheKey) } }
    func cancel(cacheKey: String, operationID: UUID) async {
        let waiter = lock.withLock {
            _cancelledKeys.append(cacheKey)
            return waiters.removeValue(forKey: cacheKey)
        }
        waiter?.resume(throwing: DownloadError.cancelled)
    }
}

/// Polls the main actor until `condition` holds, failing after `timeout`.
@MainActor
func waitUntil(timeout: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line,
               _ condition: () -> Bool) async {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        guard Date() < deadline else {
            XCTFail("condition not met within \(timeout)s", file: file, line: line)
            return
        }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
}

// MARK: - Helpers

extension NSLock {
    func withLock<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}

enum TestFiles {
    /// What a scan of a fake drive, whose bookmark is its path, finds in its folder.
    @Sendable static func isoNames(bookmark: Data, isoFolder: String) throws -> [String] {
        let folder = DriveAccess.isoFolderURL(volume: URL(fileURLWithPath: String(decoding: bookmark, as: UTF8.self)), isoFolder: isoFolder)
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        return DriveScan.isoFileNames(in: try FileManager.default.contentsOfDirectory(atPath: folder.path))
    }

    /// A file of `size` bytes of repeatable content — big enough that a chunked
    /// copy really loops, small enough to stay instant.
    @discardableResult
    static func write(_ url: URL, size: Int) throws -> URL {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        var data = Data(count: size)
        for index in stride(from: 0, to: size, by: 977) { data[index] = UInt8(index % 251) }
        try data.write(to: url)
        return url
    }

    static func size(_ url: URL) -> Int64 {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? -1
    }
}
