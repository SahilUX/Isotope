import IsotopeCore
import XCTest
@testable import Isotope

/// PRD F83: a download that turns slow starts again on a faster server.
///
/// The slow server is a stub that trickles until told otherwise, the probe is a
/// fake, and the thresholds are shrunk to fractions of a second.
final class MirrorSwitchingTests: XCTestCase {
    private var root: URL!
    private var locations: CacheLocations!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("IsotopeSwitchTests-\(UUID().uuidString)")
        locations = CacheLocations(root: root)
        try locations.ensureDirectoriesExist()
        SwitchStubProtocol.reset()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeManager(_ prober: SwitchProber, probesMirrors: Bool = true,
                             maximumSwitches: Int = 2) -> DownloadManager {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SwitchStubProtocol.self]
        // "Two minutes left" becomes any time left the stub can produce.
        let policy = MirrorSwitchPolicy(window: 0.2, minimumRemaining: 0.5, reprobeInterval: 0.2,
                                        maximumSwitches: maximumSwitches)
        return DownloadManager(cache: ISOCache(locations: locations), locations: locations,
                               hashing: CryptoKitHashing(), sessionConfiguration: configuration,
                               prober: prober, probesMirrors: probesMirrors, switchPolicy: policy)
    }

    private func request(_ alternate: String = "quick.test") -> ISORequest {
        let name = "image-\(UUID().uuidString).iso"
        return ISORequest(sourceURL: URL(string: "https://slow.test/\(name)")!, fileName: name,
                          alternateURLs: [URL(string: "https://\(alternate)/\(name)")!])
    }

    /// Runs `request` to the end, recording which hosts the progress named.
    private func run(_ request: ISORequest, on manager: DownloadManager,
                     hosts: HostLog) -> Task<LocalISO, Error> {
        Task {
            try await manager.ensureLocalISO(request) { _, progress in
                if let host = progress.serverHost { hosts.record(host, bytes: progress.completedBytes) }
            }
        }
    }

    private func wait(for condition: @escaping @Sendable () -> Bool,
                      _ message: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("timed out: \(message)", file: file, line: line)
        throw CancellationError()
    }

    private func leftovers() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: locations.resume.path)) ?? [])
            .filter { $0.hasSuffix(".resume") || $0.hasPrefix("download-") }
    }

    // MARK: - Switching

    func testASlowDownloadStartsAgainOnTheFasterServer() async throws {
        let request = request()
        let manager = makeManager(SwitchProber())
        let hosts = HostLog()

        let local = try await run(request, on: manager, hosts: hosts).value

        XCTAssertEqual(local.mirrorHost, "quick.test")
        // The whole file from the new server, nothing carried over.
        let data = try Data(contentsOf: local.url)
        XCTAssertEqual(data.count, SwitchStubProtocol.totalBytes)
        XCTAssertTrue(data.allSatisfy { $0 == SwitchStubProtocol.quickByte })
        XCTAssertEqual(hosts.hosts, ["slow.test", "quick.test"])
        try await wait(for: { SwitchStubProtocol.stopped("slow.test") }, "the old transfer was let go")
        XCTAssertEqual(leftovers(), [])
        await manager.endUse(cacheKey: local.cacheKey)
    }

    func testANewServerThatRefusesLeavesTheOldOneRunning() async throws {
        let request = request("refusing.test")
        let prober = SwitchProber()
        let manager = makeManager(prober)
        let hosts = HostLog()
        let running = run(request, on: manager, hosts: hosts)

        try await wait(for: { SwitchStubProtocol.visits("refusing.test") > 0 }, "the switch was tried")
        SwitchStubProtocol.releaseSlowServer()
        let local = try await running.value

        XCTAssertNil(local.mirrorHost)
        XCTAssertEqual(hosts.hosts, ["slow.test"])
        XCTAssertEqual(SwitchStubProtocol.visits("slow.test"), 1)
        await manager.endUse(cacheKey: local.cacheKey)
    }

    func testNothingIsProbedAgainWhenTheSettingIsOff() async throws {
        let request = request()
        let prober = SwitchProber()
        let manager = makeManager(prober, probesMirrors: false)
        let running = run(request, on: manager, hosts: HostLog())
        try await Task.sleep(nanoseconds: 800_000_000)
        SwitchStubProtocol.releaseSlowServer()
        let local = try await running.value
        XCTAssertEqual(prober.calls, 0)
        XCTAssertEqual(SwitchStubProtocol.visits("quick.test"), 0)
        await manager.endUse(cacheKey: local.cacheKey)
    }

    // MARK: - Pause, cancel and quit around a switch

    func testPauseAndResumeBeforeASwitchStillSwitches() async throws {
        let request = request()
        let manager = makeManager(SwitchProber())
        let hosts = HostLog()
        let running = run(request, on: manager, hosts: hosts)
        try await wait(for: { !hosts.hosts.isEmpty }, "downloading")

        await manager.pause(cacheKey: request.cacheKey)
        await manager.resume(cacheKey: request.cacheKey)
        let local = try await running.value

        XCTAssertEqual(local.mirrorHost, "quick.test")
        XCTAssertEqual(leftovers(), [])
        await manager.endUse(cacheKey: local.cacheKey)
    }

    func testPauseWhileTheNewServerHasNotAnsweredDropsIt() async throws {
        let request = request("silent.test")
        let manager = makeManager(SwitchProber(), maximumSwitches: 1)
        let running = run(request, on: manager, hosts: HostLog())
        try await wait(for: { SwitchStubProtocol.visits("silent.test") > 0 }, "the switch was tried")

        await manager.pause(cacheKey: request.cacheKey)
        try await wait(for: { SwitchStubProtocol.stopped("silent.test") }, "the attempt was dropped")
        SwitchStubProtocol.releaseSlowServer()
        await manager.resume(cacheKey: request.cacheKey)
        let local = try await running.value

        XCTAssertNil(local.mirrorHost)
        await manager.endUse(cacheKey: local.cacheKey)
    }

    func testPauseAndResumeAfterASwitchStaysOnTheNewServer() async throws {
        let request = request("steady.test")
        let manager = makeManager(SwitchProber())
        let hosts = HostLog()
        let running = run(request, on: manager, hosts: hosts)
        try await wait(for: { hosts.hosts.last == "steady.test" }, "switched")

        await manager.pause(cacheKey: request.cacheKey)
        SwitchStubProtocol.releaseSlowServer()
        await manager.resume(cacheKey: request.cacheKey)
        let local = try await running.value

        XCTAssertEqual(local.mirrorHost, "steady.test")
        XCTAssertEqual(SwitchStubProtocol.visits("slow.test"), 1)
        await manager.endUse(cacheKey: local.cacheKey)
    }

    func testCancelDuringAndAfterASwitchLeavesNothing() async throws {
        for alternate in ["silent.test", "steady.test"] {
            SwitchStubProtocol.reset()
            let request = request(alternate)
            let manager = makeManager(SwitchProber())
            let running = run(request, on: manager, hosts: HostLog())
            try await wait(for: { SwitchStubProtocol.visits(alternate) > 0 }, "switching")

            await manager.cancel(cacheKey: request.cacheKey)
            do {
                _ = try await running.value
                XCTFail("cancelled")
            } catch let error as DownloadError {
                XCTAssertEqual(error, .cancelled)
            }
            try await wait(for: { SwitchStubProtocol.stopped(alternate) }, "\(alternate) let go")
            XCTAssertEqual(leftovers(), [])
            let resumable = await manager.resumableDownloads()
            XCTAssertEqual(resumable, [])
        }
    }

    func testQuitBeforeDuringAndAfterASwitchRecordsTheServerInUse() async throws {
        // (server to wait for, alternate, host the record must name)
        let moments = [("slow.test", "silent.test", "slow.test"),
                       ("silent.test", "silent.test", "slow.test"),
                       ("steady.test", "steady.test", "steady.test")]
        for (waitFor, alternate, recorded) in moments {
            SwitchStubProtocol.reset()
            let request = request(alternate)
            let manager = makeManager(SwitchProber())
            let hosts = HostLog()
            let running = run(request, on: manager, hosts: hosts)
            try await wait(for: { SwitchStubProtocol.visits(waitFor) > 0 && !hosts.hosts.isEmpty
                && (waitFor != "steady.test" || hosts.hosts.last == waitFor) }, waitFor)

            let parked = await manager.suspendForQuit()

            XCTAssertEqual(parked, [request.cacheKey])
            let manifest = JSONStore.load([InterruptedDownload].self, from: locations.resumeManifest,
                                          default: [])
            XCTAssertEqual(manifest.first { $0.id == request.cacheKey }?.startedFromURL?.host, recorded)
            await manager.cancel(cacheKey: request.cacheKey)
            _ = await running.result
        }
    }

    func testThePartialFileIsFoundOnlyWhereResumeDataWillNameIt() throws {
        let archive: [String: Any] = ["$objects": ["$null", "https://slow.test/a.iso",
                                                   "CFNetworkDownload_AbC123.tmp"]]
        let data = try PropertyListSerialization.data(fromPropertyList: archive,
                                                      format: .binary, options: 0)
        XCTAssertEqual(PartialDownload.fileName(inResumeData: data), "CFNetworkDownload_AbC123.tmp")
        XCTAssertNil(PartialDownload.fileName(inResumeData: Data("junk".utf8)))

        func response(_ headers: [String: String]) -> HTTPURLResponse? {
            HTTPURLResponse(url: URL(string: "https://slow.test/a.iso")!, statusCode: 200,
                            httpVersion: "HTTP/1.1", headerFields: headers)
        }
        XCTAssertTrue(PartialDownload.canBeFound(response(["Accept-Ranges": "bytes", "ETag": "x"])))
        XCTAssertFalse(PartialDownload.canBeFound(response(["ETag": "x"])))
        XCTAssertFalse(PartialDownload.canBeFound(response(["Accept-Ranges": "bytes"])))
    }

    func testARelaunchedDownloadWithoutAProbedSpeedIsLeftAlone() async throws {
        let request = request()
        try Data("not really resume data".utf8)
            .write(to: locations.resume.appendingPathComponent("\(request.cacheKey).resume"))
        let prober = SwitchProber()
        _ = try? await makeManager(prober).ensureLocalISO(request) { _, _ in }
        XCTAssertEqual(prober.calls, 0)
    }
}

// MARK: - Fakes

/// Says every server is very fast, the alternate fastest of all after the start.
private final class SwitchProber: MirrorProbing, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls = 0
    var calls: Int { lock.withLock { _calls } }

    func probe(_ urls: [URL]) async -> [MirrorProbeResult] {
        let call = lock.withLock { _calls += 1; return _calls }
        let size = Int64(SwitchStubProtocol.totalBytes)
        return urls.map { url in
            // The first ranking must pick the slow server.
            let seconds = url.host == "slow.test" ? 0.001 : (call == 1 ? 0.01 : 0.0001)
            return MirrorProbeResult(url: url, statusCode: 206, contentRangeTotal: size,
                                     bytesReceived: size, elapsed: seconds)
        }
    }
}

private final class HostLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _hosts: [String] = []
    /// Each change of host, in order.
    var hosts: [String] { lock.withLock { _hosts } }
    func record(_ host: String, bytes: Int64) {
        lock.withLock { if _hosts.last != host, bytes > 0 { _hosts.append(host) } }
    }
}

/// `slow.test` trickles until released; `quick.test` sends everything at once;
/// `steady.test` sends the first piece and the rest once released;
/// `silent.test` never answers; `refusing.test` answers 404.
private final class SwitchStubProtocol: URLProtocol, @unchecked Sendable {
    static let totalBytes = 1 << 20
    static let quickByte: UInt8 = 0x51
    private static let lock = NSLock()
    private static var visited: [String: Int] = [:]
    private static var stoppedHosts: Set<String> = []
    private static var released = false

    private var isStopped = false

    static func reset() {
        lock.withLock { visited = [:]; stoppedHosts = []; released = false }
    }
    static func releaseSlowServer() { lock.withLock { released = true } }
    static func visits(_ host: String) -> Int { lock.withLock { visited[host] ?? 0 } }
    static func stopped(_ host: String) -> Bool { lock.withLock { stoppedHosts.contains(host) } }

    override class func canInit(with request: URLRequest) -> Bool {
        ["slow.test", "quick.test", "steady.test", "silent.test", "refusing.test"]
            .contains(request.url?.host ?? "")
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else { return }
        Self.lock.withLock { Self.visited[host, default: 0] += 1 }
        if host == "silent.test" { return }
        let status = host == "refusing.test" ? 404 : 200
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Length": "\(Self.totalBytes)",
                                                      "Accept-Ranges": "bytes",
                                                      "ETag": "\"stub\""])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        switch host {
        case "refusing.test":
            client?.urlProtocol(self, didLoad: Data("<h1>404</h1>".utf8))
            client?.urlProtocolDidFinishLoading(self)
        case "quick.test":
            client?.urlProtocol(self, didLoad: Data(repeating: Self.quickByte, count: Self.totalBytes))
            client?.urlProtocolDidFinishLoading(self)
        default:
            trickle(host: host)
        }
    }

    private func trickle(host: String) {
        DispatchQueue.global().async { [weak self] in
            guard let self else { return }
            var sent = 0
            let piece = 4 * 1024
            while sent < Self.totalBytes {
                if Self.lock.withLock({ self.isStopped }) { return }
                let release = Self.lock.withLock { Self.released }
                let count = release ? Self.totalBytes - sent : min(piece, Self.totalBytes - sent)
                // `steady.test` holds after its first piece; `slow.test` keeps
                // dripping, one byte once most of its allowance is gone.
                if release || sent == 0 || host == "slow.test" {
                    let drip = !release && sent >= Self.totalBytes / 2 ? 1 : count
                    self.client?.urlProtocol(self, didLoad: Data(repeating: 0x5A, count: drip))
                    sent += drip
                }
                Thread.sleep(forTimeInterval: 0.05)
            }
            guard !Self.lock.withLock({ self.isStopped }) else { return }
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {
        let host = request.url?.host ?? ""
        Self.lock.withLock {
            isStopped = true
            Self.stoppedHosts.insert(host)
        }
    }
}
