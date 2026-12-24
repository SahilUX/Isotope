import Foundation
import IsotopeCore
@testable import Isotope

/// Blocks callers until the test opens it; open for good after that.
final class TestGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen: Bool
    private var waiters: [@Sendable () -> Void] = []

    init(open: Bool = false) { isOpen = open }

    /// How many callers are held right now.
    var waiting: Int { lock.withLock { waiters.count } }

    /// Runs `body` once the gate is open, at once if it already is.
    func whenOpen(_ body: @escaping @Sendable () -> Void) {
        let runNow: Bool = lock.withLock {
            if !isOpen { waiters.append(body) }
            return isOpen
        }
        if runNow { body() }
    }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            whenOpen { continuation.resume() }
        }
    }

    func open() {
        let held: [@Sendable () -> Void] = lock.withLock {
            isOpen = true
            defer { waiters = [] }
            return waiters
        }
        for body in held { body() }
    }
}

/// Stands in for `DownloadManager` without its slot limit. Each ISO's download
/// and each `endUse` stops at a gate of its own, and every step is logged. An
/// operation held in `endUse` has written its file and still has the drive.
final class StagedISOProvider: ISOProviding, @unchecked Sendable {
    private let lock = NSLock()
    private let folder: URL
    private let fileSize: Int
    private var downloads: [String: TestGate] = [:]
    private var releases: [String: TestGate] = [:]
    private var names: [String: String] = [:]
    private var cancelled: Set<String> = []
    private var _events: [String] = []
    private var _holds: [String: Int] = [:]
    private var _discarded: [String] = []
    private var _paused: [String] = []

    init(folder: URL, fileSize: Int) {
        self.folder = folder
        self.fileSize = fileSize
    }

    /// "start a.iso" when a download begins, "end a.iso" when its hold is given back.
    var events: [String] { lock.withLock { _events } }
    /// File names discarded from the cache, in order.
    var discarded: [String] { lock.withLock { _discarded } }
    var pausedKeys: [String] { lock.withLock { _paused } }
    /// Cache holds still owed; anything but zero, negative included, is a leak.
    var unbalancedHolds: [String: Int] { lock.withLock { _holds.filter { $0.value != 0 } } }

    func hasStarted(_ name: String) -> Bool { events.contains("start \(name)") }

    /// The gate a download of `name` waits at. Closed until the test opens it.
    func download(_ name: String) -> TestGate { gate(name, in: \.downloads, open: false) }

    /// Makes `endUse` for `name` wait, which keeps its operation on the drive.
    func holdDrive(after name: String) -> TestGate {
        lock.withLock {
            let gate = TestGate()
            releases[name] = gate
            return gate
        }
    }

    private func gate(_ name: String, in path: ReferenceWritableKeyPath<StagedISOProvider, [String: TestGate]>,
                      open: Bool) -> TestGate {
        lock.withLock {
            if let existing = self[keyPath: path][name] { return existing }
            let gate = TestGate(open: open)
            self[keyPath: path][name] = gate
            return gate
        }
    }

    func ensureLocalISO(_ request: ISORequest,
                        progress: @escaping @Sendable (DownloadStage, TransferProgress) -> Void)
        async throws -> LocalISO {
        let name = request.isoFileName
        let key = request.cacheKey
        // As in `DownloadManager`, an unpacked ISO has a key of its own.
        let isoKey = DownloadArtifact.isZipArchive(request.fileName)
            ? DownloadArtifact.extractedCacheKey(parentKey: key) : key
        // Two drives can share one file, so only the first call writes it.
        let file = folder.appendingPathComponent(name)
        lock.withLock {
            _events.append("start \(name)")
            names[key] = name
            names[isoKey] = name
            if !FileManager.default.fileExists(atPath: file.path) {
                _ = try? TestFiles.write(file, size: fileSize)
            }
        }
        progress(.downloading, TransferProgress(completedBytes: 1, totalBytes: Int64(fileSize)))
        await download(name).wait()
        if lock.withLock({ cancelled.contains(key) }) { throw DownloadError.cancelled }
        lock.withLock { _holds[isoKey, default: 0] += 1 }
        return LocalISO(url: file, fileName: name, sizeBytes: Int64(fileSize), cacheKey: isoKey)
    }

    @discardableResult
    func endUse(cacheKey: String, discard: Bool) async -> Int64 {
        let name = lock.withLock { names[cacheKey] ?? cacheKey }
        await gate(name, in: \.releases, open: true).wait()
        lock.withLock {
            _events.append("end \(name)")
            _holds[cacheKey, default: 0] -= 1
            if discard { _discarded.append(name) }
        }
        return 0
    }

    func pause(cacheKey: String, operationID: UUID) async -> Bool {
        lock.withLock { _paused.append(cacheKey) }
        return false
    }

    func resume(cacheKey: String, operationID: UUID) async {}

    func cancel(cacheKey: String, operationID: UUID) async {
        let name = lock.withLock {
            cancelled.insert(cacheKey)
            return names[cacheKey]
        }
        if let name { download(name).open() }
    }
}

/// The Mac's free space, the cache limit and the servers' sizes, as a test says.
final class FakeRoom: @unchecked Sendable {
    private let lock = NSLock()
    private var _freeBytes: Int64
    private var _capacityBytes: Int64
    private var _remoteSizes: [URL: Int64] = [:]

    init(freeBytes: Int64 = 1 << 40, capacityBytes: Int64 = 0) {
        _freeBytes = freeBytes
        _capacityBytes = capacityBytes
    }

    func setRemoteSize(_ bytes: Int64, for url: URL) { lock.withLock { _remoteSizes[url] = bytes } }

    var headroom: DownloadHeadroom {
        DownloadHeadroom(freeBytes: { self.lock.withLock { self._freeBytes } },
                         cacheCapacityBytes: { self.lock.withLock { self._capacityBytes } },
                         remoteSize: { url in self.lock.withLock { self._remoteSizes[url] } })
    }
}

/// An offline server for the real `DownloadManager`: every request gets its
/// headers and first bytes, then waits at one gate for the rest.
final class GatedServer: @unchecked Sendable {
    static let host = "gated.test"
    static let totalBytes = 64 * 1024
    private static let currentLock = NSLock()
    private static var _current = GatedServer()

    /// The server `GatedServerProtocol` talks to. Each test starts a new one.
    static var current: GatedServer {
        get { currentLock.withLock { _current } }
        set { currentLock.withLock { _current = newValue } }
    }

    let gate = TestGate()
    private let lock = NSLock()
    private var _started: [String] = []
    private var active = 0
    private var _mostActive = 0

    var started: [String] { lock.withLock { _started } }
    /// The largest number of transfers that ever ran at the same time.
    var mostActive: Int { lock.withLock { _mostActive } }

    func begin(_ name: String) {
        lock.withLock {
            _started.append(name)
            active += 1
            _mostActive = max(_mostActive, active)
        }
    }

    func end() { lock.withLock { active -= 1 } }

    static var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GatedServerProtocol.self]
        return configuration
    }
}

final class GatedServerProtocol: URLProtocol, @unchecked Sendable {
    private let server = GatedServer.current
    private let lock = NSLock()
    private var isOver = false

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == GatedServer.host }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Length": "\(GatedServer.totalBytes)"])
        else { return }
        server.begin(url.lastPathComponent)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let half = Data(repeating: 0x5A, count: GatedServer.totalBytes / 2)
        client?.urlProtocol(self, didLoad: half)
        server.gate.whenOpen { [weak self] in
            guard let self, self.finish() else { return }
            self.client?.urlProtocol(self, didLoad: half)
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() { _ = finish() }

    /// True for the first caller only, so the transfer is counted out once.
    private func finish() -> Bool {
        let first: Bool = lock.withLock {
            defer { isOver = true }
            return !isOver
        }
        if first { server.end() }
        return first
    }
}

/// Unpacks once the test lets it, for what happens to a download meanwhile.
final class GatedExtractor: ArchiveExtracting, @unchecked Sendable {
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private var started = false
    var hasStarted: Bool { lock.withLock { started } }

    func release() { gate.signal() }

    func extractISO(from archive: URL, into destination: URL) throws -> URL {
        lock.withLock { started = true }
        _ = gate.wait(timeout: .now() + 10)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let iso = destination.appendingPathComponent("unpacked.iso")
        try Data("iso".utf8).write(to: iso)
        return iso
    }
}

/// Every transfer stays open until it is stopped, or refused by the test.
final class RefusingTransport: DownloadTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _starts: [Transfer] = []
    var starts: [Transfer] { lock.withLock { _starts } }

    func start(_ start: TransferStart, handlers: TransferHandlers) -> ActiveTransfer {
        let transfer = Transfer(handlers: handlers)
        lock.withLock { _starts.append(transfer) }
        return transfer
    }

    func discard(_ resumeData: Data) {}

    func refuseFirst() {
        starts.first?.handlers.finish(.failure(DownloadError.httpStatus(416, host: "refusing.test")))
    }

    struct Transfer: ActiveTransfer {
        let handlers: TransferHandlers
        func stopKeepingData(_ completion: @escaping @Sendable (Data?) -> Void) {
            completion(nil)
            handlers.finish(.failure(URLError(.cancelled)))
        }
    }
}
