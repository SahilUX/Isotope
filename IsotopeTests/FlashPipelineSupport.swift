import Foundation
import IsotopeCore
@testable import Isotope

/// Fake raw-device layer for the flash pipeline. Nothing here touches a real
/// device, spawns `authopen` or needs an administrator — the whole point of
/// `FlashDeviceIO` being a protocol (DESIGN §9 "testing").
final class FakeFlashDeviceIO: FlashDeviceIO, @unchecked Sendable {
    enum OpenBehaviour {
        case succeed
        /// The user dismissed the macOS authorisation prompt.
        case authorizationCancelled
    }

    private let lock = NSLock()
    private var _description: FlashDeviceDescription?
    /// What `describe` answers on its nth call (1-based), for a stick that is
    /// swapped at a chosen moment. Overrides the plain description when set.
    private var _descriptionByCall: (@Sendable (Int) -> FlashDeviceDescription?)?
    private var _openBehaviour: OpenBehaviour = .succeed
    private var _readOpenError: Error?
    private var _writeOpenError: Error?
    private var _beforeOpen: (@Sendable () async -> Void)?
    private var _afterFirstWrite: (@Sendable () -> Void)?
    private var _duringReadBack: (@Sendable () -> Void)?
    /// Fails the write once this many bytes have landed (device pulled out).
    private var _vanishAfterBytes: Int64?
    /// Flips one byte of what is read back, so verification must fail.
    private var _corruptReadBack = false
    private var _remounted = RemountedVolume(volumeUUID: "NEW-VOLUME-UUID", volumeName: "UBUNTU")

    /// What is really on the device, whatever `describe` can show of it.
    private var _partitions: [PartitionInfo] = []
    private var _tableError: Error?
    private var _isOpenForWriting = false

    private(set) var written = Data()
    private(set) var unmountCount = 0
    private(set) var writeOpenCount = 0
    private(set) var readOpenCount = 0
    private(set) var ejectCount = 0
    private(set) var remountCount = 0
    private(set) var describeCount = 0
    private(set) var finished = false
    private(set) var aborted = false

    init(description: FlashDeviceDescription?) {
        _description = description
    }

    // MARK: Knobs

    func set(description: FlashDeviceDescription?) { lock.withLock { _description = description } }
    func set(descriptionByCall: @escaping @Sendable (Int) -> FlashDeviceDescription?) {
        lock.withLock { _descriptionByCall = descriptionByCall }
    }
    func set(openBehaviour: OpenBehaviour) { lock.withLock { _openBehaviour = openBehaviour } }
    func set(readOpenError: Error) { lock.withLock { _readOpenError = readOpenError } }
    /// The partition table can't be read through the write handle.
    func set(tableError: Error) { lock.withLock { _tableError = tableError } }
    func set(writeOpenError: Error) { lock.withLock { _writeOpenError = writeOpenError } }
    /// Runs while the authorisation prompt would be up.
    func set(beforeOpen: @escaping @Sendable () async -> Void) { lock.withLock { _beforeOpen = beforeOpen } }
    func set(afterFirstWrite: @escaping @Sendable () -> Void) { lock.withLock { _afterFirstWrite = afterFirstWrite } }
    /// Runs before each read of the device and when it is closed.
    func set(duringReadBack: @escaping @Sendable () -> Void) { lock.withLock { _duringReadBack = duringReadBack } }
    func vanish(afterBytes: Int64) { lock.withLock { _vanishAfterBytes = afterBytes } }
    func corruptReadBack() { lock.withLock { _corruptReadBack = true } }
    func set(remounted: RemountedVolume) { lock.withLock { _remounted = remounted } }

    // MARK: FlashDeviceIO

    func describe(bsdName: String) async -> FlashDeviceDescription? {
        lock.withLock {
            describeCount += 1
            var description = _descriptionByCall.map { $0(describeCount) } ?? _description
            _partitions = description?.partitions ?? []
            // macOS lists no partition of a device that is open for writing.
            if _isOpenForWriting {
                description?.partitions = []
                description?.volumeLabels = []
            }
            return description
        }
    }

    func unmountDisk(bsdName: String) async throws {
        lock.withLock { unmountCount += 1 }
    }

    func openForWriting(bsdName: String) async throws -> FlashDeviceWriting {
        await lock.withLock { _beforeOpen }?()
        let behaviour: OpenBehaviour = lock.withLock {
            writeOpenCount += 1
            return _openBehaviour
        }
        if case .authorizationCancelled = behaviour { throw AuthopenError.authorizationCancelled }
        if let error = lock.withLock({ _writeOpenError }) { throw error }
        lock.withLock { _isOpenForWriting = true }
        return Writer(io: self)
    }

    func openForReading(bsdName: String) async throws -> FlashDeviceReading {
        let behaviour: OpenBehaviour = lock.withLock {
            readOpenCount += 1
            return _openBehaviour
        }
        if case .authorizationCancelled = behaviour { throw AuthopenError.authorizationCancelled }
        if let error = lock.withLock({ _readOpenError }) { throw error }
        return Reader(bytes: readBackBytes(), onUse: lock.withLock { _duringReadBack })
    }

    func remount(bsdName: String) async -> RemountedVolume {
        lock.withLock {
            remountCount += 1
            return _remounted
        }
    }

    func eject(bsdName: String) async throws { lock.withLock { ejectCount += 1 } }

    // MARK: Internals

    private func readBackBytes() -> Data {
        lock.withLock {
            guard _corruptReadBack, !written.isEmpty else { return written }
            var copy = written
            copy[0] = copy[0] &+ 1
            return copy
        }
    }

    /// Manual lock/unlock rather than `withLock`: the helper in
    /// `UpdatePipelineSupport` is non-throwing, and adding a throwing overload
    /// would make every existing call site ambiguous.
    fileprivate func append(_ chunk: Data) throws {
        lock.lock()
        defer { lock.unlock() }
        if let limit = _vanishAfterBytes, Int64(written.count) + Int64(chunk.count) > limit {
            throw FlashIOError.deviceVanished
        }
        written.append(chunk)
    }

    fileprivate func table() throws -> [PartitionInfo] {
        lock.lock()
        defer { lock.unlock() }
        if let error = _tableError { throw error }
        return _partitions
    }

    fileprivate func markFinished() { lock.withLock { finished = true; _isOpenForWriting = false } }
    fileprivate func markAborted() { lock.withLock { aborted = true; _isOpenForWriting = false } }

    private final class Writer: FlashDeviceWriting, @unchecked Sendable {
        private let io: FakeFlashDeviceIO
        init(io: FakeFlashDeviceIO) { self.io = io }
        func partitions(deviceSizeBytes: Int64) throws -> [PartitionInfo] { try io.table() }
        func write(_ chunk: Data) throws {
            try io.append(chunk)
            io.lock.withLock { defer { io._afterFirstWrite = nil }; return io._afterFirstWrite }?()
        }
        func finish() throws { io.markFinished() }
        func abort() { io.markAborted() }
    }

    private final class Reader: FlashDeviceReading, @unchecked Sendable {
        private let lock = NSLock()
        private let bytes: Data
        private var offset = 0
        private let onUse: (@Sendable () -> Void)?
        init(bytes: Data, onUse: (@Sendable () -> Void)?) {
            self.bytes = bytes
            self.onUse = onUse
        }

        func read(upTo count: Int) throws -> Data {
            onUse?()
            return lock.withLock {
                let end = min(bytes.count, offset + count)
                guard end > offset else { return Data() }
                let slice = bytes[offset..<end]
                offset = end
                return Data(slice)
            }
        }

        func close() { onUse?() }
    }
}
