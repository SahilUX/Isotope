import IsotopeCore
import XCTest
@testable import Isotope

/// PRD F85: a download that loses its connection tries again by itself.
///
/// `ScriptedTransport` replaces URLSession here, because a `URLProtocol` stub
/// cannot make URLSession hand out resume data. What URLSession itself does
/// with a partial file is therefore not covered by these tests.
final class DownloadReconnectTests: XCTestCase {
    private static let mb: Int64 = 1 << 20
    private var mb: Int64 { Self.mb }
    private var root: URL!
    private var locations: CacheLocations!
    private var transport: ScriptedTransport!
    private var clock: FakeReconnectClock!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("IsotopeReconnectTests-\(UUID().uuidString)")
        locations = CacheLocations(root: root)
        try locations.ensureDirectoriesExist()
        transport = ScriptedTransport(folder: root)
        clock = FakeReconnectClock()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeManager(maxConcurrent: Int = 2, hashing: Hashing = CryptoKitHashing()) -> DownloadManager {
        let clock = self.clock!
        return DownloadManager(cache: ISOCache(locations: locations), locations: locations,
                               hashing: hashing, maxConcurrent: maxConcurrent,
                               transport: transport, reconnectWait: { await clock.wait($0) },
                               prober: InOrderProber())
    }

    private func request(_ name: String, alternates: [String] = []) -> ISORequest {
        ISORequest(sourceURL: URL(string: "https://origin.test/\(name)")!, fileName: name,
                   alternateURLs: alternates.map { URL(string: "https://\($0)/\(name)")! })
    }

    /// The error the download ended with.
    private func failure(_ manager: DownloadManager, _ request: ISORequest,
                         file: StaticString = #filePath, line: UInt = #line) async -> DownloadError? {
        do {
            _ = try await manager.ensureLocalISO(request) { _, _ in }
            XCTFail("the download should have failed", file: file, line: line)
            return nil
        } catch {
            return error as? DownloadError
        }
    }

    // MARK: - Trying again

    func testAStallCarriesOnFromWhereItStopped() async throws {
        transport.script("a.iso", [.lose(at: 40 * mb), .deliver])
        let manager = makeManager()
        let log = ProgressLog()

        let local = try await manager.ensureLocalISO(request("a.iso")) { log.record($0, $1) }

        XCTAssertEqual(transport.starts("a.iso"), ["origin.test", "resume \(40 * mb)"])
        XCTAssertEqual(clock.waits, [5])
        XCTAssertEqual(log.bytes(at: .reconnecting), [40 * mb])
        let offers = await manager.resumableDownloads()
        XCTAssertTrue(offers.isEmpty)
        await manager.endUse(cacheKey: local.cacheKey)
    }

    func testAConnectionThatStaysLostFailsAndKeepsTheOffer() async throws {
        transport.script("a.iso", [.lose(at: 40 * mb), .drop, .drop, .drop, .drop])
        let manager = makeManager()

        let error = await failure(manager, request("a.iso"))

        guard case .transport = error else { return XCTFail("got \(String(describing: error))") }
        XCTAssertEqual(clock.waits, [5, 15, 45, 120])
        XCTAssertEqual(transport.starts("a.iso").count, 5)
        let offers = await manager.resumableDownloads()
        XCTAssertEqual(offers.map(\.bytesDownloaded), [40 * mb],
                       "an attempt that got nothing must not forget what is there")
        let running = await manager.runningCount
        XCTAssertEqual(running, 0)
    }

    func testRealProgressEarnsTheRetriesAgain() async throws {
        transport.script("a.iso", [.lose(at: mb), .lose(at: 2 * mb), .lose(at: 18 * mb), .deliver])
        let manager = makeManager()
        let local = try await manager.ensureLocalISO(request("a.iso")) { _, _ in }
        XCTAssertEqual(clock.waits, [5, 15, 5])
        await manager.endUse(cacheKey: local.cacheKey)
    }

    func testADownloadThatNeverStartedIsAskedForAgain() async throws {
        transport.script("a.iso", [.drop, .deliver])
        let manager = makeManager()
        let local = try await manager.ensureLocalISO(request("a.iso")) { _, _ in }
        XCTAssertEqual(transport.starts("a.iso"), ["origin.test", "origin.test"])
        XCTAssertEqual(clock.waits, [5])
        await manager.endUse(cacheKey: local.cacheKey)
    }

    func testAnotherMirrorComesBeforeAWait() async throws {
        transport.script("a.iso", [.drop, .deliver])
        let manager = makeManager()
        let local = try await manager.ensureLocalISO(request("a.iso", alternates: ["mirror.test"])) { _, _ in }
        XCTAssertEqual(Set(transport.starts("a.iso")), ["origin.test", "mirror.test"])
        XCTAssertEqual(clock.waits, [])
        await manager.endUse(cacheKey: local.cacheKey)
    }

    // MARK: - Not trying again

    func testAFileThatCouldNotBeKeptIsNotFetchedAgainSilently() async throws {
        transport.script("a.iso", [.lose(at: 40 * mb, keepsData: false)])
        let manager = makeManager()
        let error = await failure(manager, request("a.iso"))
        guard case .nothingKept = error else { return XCTFail("got \(String(describing: error))") }
        XCTAssertEqual(clock.waits, [])
        let offers = await manager.resumableDownloads()
        XCTAssertTrue(offers.isEmpty)
    }

    /// The older resume data describes a partial file that has since grown.
    func testResumeDataFromBeforeTheLastAttemptIsNotReused() async throws {
        transport.script("a.iso", [.lose(at: 40 * mb), .lose(at: 50 * mb, keepsData: false)])
        let manager = makeManager()
        let error = await failure(manager, request("a.iso"))
        guard case .nothingKept = error else { return XCTFail("got \(String(describing: error))") }
        let offers = await manager.resumableDownloads()
        XCTAssertTrue(offers.isEmpty)
    }

    func testOtherFailuresAreNotRetried() async throws {
        transport.script("refused.iso", [.refuse(503)])
        transport.script("disk.iso", [.lose(at: 40 * mb, code: NSURLErrorCannotWriteToFile)])
        let manager = makeManager()

        let refused = await failure(manager, request("refused.iso"))
        XCTAssertEqual(refused, .httpStatus(503, host: "origin.test"))
        let disk = await failure(manager, request("disk.iso"))
        guard case .transport = disk else { return XCTFail("got \(String(describing: disk))") }

        XCTAssertEqual(clock.waits, [])
        let offers = await manager.resumableDownloads()
        XCTAssertEqual(offers.map(\.fileName), ["disk.iso"])
    }

    // MARK: - A refused partial file

    func testAServerThatRefusesThePartialFileGetsOneFreshStart() async throws {
        transport.script("a.iso", [.lose(at: 40 * mb), .refuse(416), .deliver])
        let manager = makeManager()
        let local = try await manager.ensureLocalISO(request("a.iso")) { _, _ in }
        XCTAssertEqual(transport.starts("a.iso"), ["origin.test", "resume \(40 * mb)", "origin.test"])
        XCTAssertEqual(clock.waits, [5], "a refusal is answered at once, not after a wait")
        await manager.endUse(cacheKey: local.cacheKey)
    }

    func testASecondRefusalOfAPartialFileEndsTheDownload() async throws {
        transport.script("a.iso", [.lose(at: 40 * mb), .refuse(416), .lose(at: 30 * mb), .refuse(416)])
        let manager = makeManager()
        let error = await failure(manager, request("a.iso"))
        XCTAssertEqual(error, .httpStatus(416, host: "origin.test"))
        XCTAssertEqual(transport.starts("a.iso").count, 4)
    }

    /// The server answers a resumed request with the whole file (HTTP 200).
    func testTheCountFollowsAServerThatSendsTheWholeFileAgain() async throws {
        transport.script("a.iso", [.lose(at: 40 * mb), .hold(at: 3 * mb, carriesOnFrom: 0)])
        let manager = makeManager()
        let iso = request("a.iso")
        let log = ProgressLog()
        let run = Task { try await manager.ensureLocalISO(iso) { log.record($0, $1) } }
        await waitUntil { log.bytes(at: .downloading).contains(3 * self.mb) }

        await manager.suspendForQuit()

        let offers = await makeManager().resumableDownloads()
        XCTAssertEqual(offers.map(\.bytesDownloaded), [3 * mb])
        await manager.cancel(cacheKey: iso.cacheKey)
        _ = await run.result
    }

    func testAnUnfinishedDownloadIsNotOfferedForResume() async throws {
        clock.holds = true
        transport.script("a.iso", [.lose(at: 40 * mb)])
        let manager = makeManager()
        let iso = request("a.iso")
        let run = Task { try await manager.ensureLocalISO(iso) { _, _ in } }
        await waitUntil { self.clock.waiting == 1 }
        let offers = await manager.resumableDownloads()
        XCTAssertTrue(offers.isEmpty)
        await manager.cancel(cacheKey: iso.cacheKey)
        _ = await run.result
    }

    // MARK: - After the last byte

    private func assertNothingIsLeft(_ manager: DownloadManager, of iso: ISORequest,
                                     file: StaticString = #filePath, line: UInt = #line) async {
        for manager in [manager, makeManager()] {
            let offers = await manager.resumableDownloads()
            XCTAssertTrue(offers.isEmpty, file: file, line: line)
        }
        let partial = locations.resume.appendingPathComponent("\(iso.cacheKey).resume")
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path), file: file, line: line)
    }

    func testAWrongChecksumAfterARetryLeavesNothingToResume() async throws {
        transport.script("a.iso", [.lose(at: 40 * mb), .deliver, .deliver])
        let manager = makeManager()
        var iso = request("a.iso")
        iso.sha256 = "abc"

        let error = await failure(manager, iso)
        guard case .checksumMismatch = error else { return XCTFail("got \(String(describing: error))") }
        await assertNothingIsLeft(manager, of: iso)

        _ = await failure(manager, iso)
        XCTAssertEqual(transport.starts("a.iso"), ["origin.test", "resume \(40 * mb)", "origin.test"])
    }

    func testCancelWhileVerifyingAfterARetryLeavesNothingToResume() async throws {
        transport.script("a.iso", [.lose(at: 40 * mb), .deliver, .deliver])
        let hashing = HeldHashing()
        let manager = makeManager(hashing: hashing)
        var iso = request("a.iso")
        iso.sha256 = "abc"
        let held = iso
        let run = Task { try await manager.ensureLocalISO(held) { _, _ in } }
        await waitUntil { hashing.hasStarted }

        await manager.cancel(cacheKey: iso.cacheKey)
        hashing.release()

        do {
            _ = try await run.value
            XCTFail("a cancelled download must not produce an ISO")
        } catch { XCTAssertEqual(error as? DownloadError, .cancelled) }
        await assertNothingIsLeft(manager, of: iso)

        _ = await failure(makeManager(), iso)
        XCTAssertEqual(transport.starts("a.iso").last, "origin.test")
    }

    // MARK: - Another release at the same address

    private func request(_ name: String, version: String?, sha256: String? = nil) -> ISORequest {
        var iso = request(name)
        iso.sha256 = sha256
        iso.context = DownloadContext(driveID: UUID(), driveName: "VENTOY", entryID: "a", channelID: "main",
                                      assignmentID: UUID(), version: version)
        return iso
    }

    func testBytesOfAnotherReleaseAreNotCarriedOver() async throws {
        let stopped = ScriptedTransport.Step.lose(at: 40 * mb, code: NSURLErrorCannotWriteToFile)
        transport.script("newer.iso", [stopped, .deliver])
        transport.script("same.iso", [stopped, .deliver])
        transport.script("proven.iso", [stopped, .deliver])
        let sha = "e0e4548df88a35d5854d052281c5deedad16f286f82cb2c23f2f9dea494834ac"
        let manager = makeManager()
        for iso in [request("newer.iso", version: "1"), request("same.iso", version: "1"),
                    request("proven.iso", version: "1", sha256: sha)] {
            _ = await failure(manager, iso)
        }

        for iso in [request("newer.iso", version: "2"), request("same.iso", version: "1"),
                    request("proven.iso", version: "2", sha256: sha)] {
            let local = try await manager.ensureLocalISO(iso) { _, _ in }
            await manager.endUse(cacheKey: local.cacheKey)
        }

        XCTAssertEqual(transport.starts("newer.iso").last, "origin.test")
        XCTAssertEqual(transport.starts("same.iso").last, "resume \(40 * mb)")
        XCTAssertEqual(transport.starts("proven.iso").last, "resume \(40 * mb)", "the checksum is the file")
    }

    /// Earlier builds did not record the version.
    func testBytesOfAnUnknownReleaseAreNotCarriedOver() async throws {
        let stopped = ScriptedTransport.Step.lose(at: 40 * mb, code: NSURLErrorCannotWriteToFile)
        let sha = "e0e4548df88a35d5854d052281c5deedad16f286f82cb2c23f2f9dea494834ac"
        transport.script("a.iso", [stopped, .deliver])
        transport.script("proven.iso", [stopped, .deliver])
        let manager = makeManager()
        _ = await failure(manager, request("a.iso", version: nil))
        _ = await failure(manager, request("proven.iso", version: nil, sha256: sha))

        for iso in [request("a.iso", version: "1"), request("proven.iso", version: "1", sha256: sha)] {
            let local = try await manager.ensureLocalISO(iso) { _, _ in }
            await manager.endUse(cacheKey: local.cacheKey)
        }

        XCTAssertEqual(transport.starts("a.iso"), ["origin.test", "origin.test"])
        XCTAssertEqual(transport.starts("proven.iso").last, "resume \(40 * mb)")
    }

    // MARK: - During the wait

    func testAnotherDownloadRunsDuringTheWait() async throws {
        clock.holds = true
        transport.script("a.iso", [.lose(at: 40 * mb), .deliver])
        transport.script("b.iso", [.deliver])
        let manager = makeManager(maxConcurrent: 1)
        let first = request("a.iso")
        let run = Task { try await manager.ensureLocalISO(first) { _, _ in } }
        await waitUntil { self.clock.waiting == 1 }

        let other = try await manager.ensureLocalISO(request("b.iso")) { _, _ in }
        XCTAssertEqual(transport.starts("a.iso").count, 1)

        clock.release()
        let local = try await run.value
        XCTAssertEqual(transport.starts("a.iso").count, 2)
        await manager.endUse(cacheKey: other.cacheKey)
        await manager.endUse(cacheKey: local.cacheKey)
    }

    func testCancelDuringTheWaitEndsTheDownloadAndKeepsNothing() async throws {
        clock.holds = true
        transport.script("a.iso", [.lose(at: 40 * mb)])
        let manager = makeManager()
        let iso = request("a.iso")
        let run = Task { try await manager.ensureLocalISO(iso) { _, _ in } }
        await waitUntil { self.clock.waiting == 1 }

        await manager.cancel(cacheKey: iso.cacheKey)

        do {
            _ = try await run.value
            XCTFail("a cancelled download must not produce an ISO")
        } catch { XCTAssertEqual(error as? DownloadError, .cancelled) }
        XCTAssertEqual(transport.starts("a.iso").count, 1)
        let offers = await manager.resumableDownloads()
        XCTAssertTrue(offers.isEmpty)
    }

    func testPauseDuringTheWaitParksAndResumeTriesAtOnce() async throws {
        clock.holds = true
        transport.script("a.iso", [.lose(at: 40 * mb), .deliver])
        transport.script("b.iso", [.deliver])
        let manager = makeManager(maxConcurrent: 1)
        let iso = request("a.iso")
        let run = Task { try await manager.ensureLocalISO(iso) { _, _ in } }
        await waitUntil { self.clock.waiting == 1 }

        let paused = await manager.pause(cacheKey: iso.cacheKey)
        XCTAssertTrue(paused)
        await waitUntil { self.clock.waiting == 0 }
        // A whole other download later, the paused one has still not moved.
        let other = try await manager.ensureLocalISO(request("b.iso")) { _, _ in }
        XCTAssertEqual(transport.starts("a.iso").count, 1)

        await manager.resume(cacheKey: iso.cacheKey)
        let local = try await run.value
        XCTAssertEqual(transport.starts("a.iso"), ["origin.test", "resume \(40 * mb)"])
        XCTAssertEqual(clock.waits, [5])
        await manager.endUse(cacheKey: other.cacheKey)
        await manager.endUse(cacheKey: local.cacheKey)
    }

    /// The wait is over but another download has the only slot.
    func testPauseWorksWhileARetryQueuesForASlot() async throws {
        clock.holds = true
        transport.script("a.iso", [.lose(at: 40 * mb), .deliver])
        transport.script("b.iso", [.hold(at: mb)])
        let manager = makeManager(maxConcurrent: 1)
        let iso = request("a.iso"), other = request("b.iso")
        let run = Task { try await manager.ensureLocalISO(iso) { _, _ in } }
        await waitUntil { self.clock.waiting == 1 }
        let otherRun = Task { try await manager.ensureLocalISO(other) { _, _ in } }
        await waitUntil { self.transport.starts("b.iso").count == 1 }
        clock.release()
        await waitForQueue(manager, count: 1)

        let paused = await manager.pause(cacheKey: iso.cacheKey)
        XCTAssertTrue(paused)
        await waitForQueue(manager, count: 0)
        await manager.cancel(cacheKey: other.cacheKey)
        _ = await otherRun.result
        XCTAssertEqual(transport.starts("a.iso").count, 1, "a free slot does not wake a paused download")

        await manager.resume(cacheKey: iso.cacheKey)
        let local = try await run.value
        XCTAssertEqual(transport.starts("a.iso").count, 2)
        await manager.endUse(cacheKey: local.cacheKey)
    }

    func testAQuitDuringTheWaitKeepsTheOfferAndStartsNothing() async throws {
        clock.holds = true
        transport.script("a.iso", [.lose(at: 40 * mb)])
        let manager = makeManager()
        let iso = request("a.iso")
        let run = Task { try await manager.ensureLocalISO(iso) { _, _ in } }
        await waitUntil { self.clock.waiting == 1 }

        await manager.suspendForQuit()
        await waitUntil { self.clock.waiting == 0 }

        let offers = await makeManager().resumableDownloads()
        XCTAssertEqual(offers.map(\.bytesDownloaded), [40 * mb])
        await manager.cancel(cacheKey: iso.cacheKey)
        _ = await run.result
        XCTAssertEqual(transport.starts("a.iso").count, 1)
    }

    // MARK: - What Activity shows

    @MainActor
    func testReconnectingIsShownAndCanBePaused() {
        let store = AppStore(locations: StoreLocations(root: root.appendingPathComponent("state")),
                             catalogResourceURL: nil)
        var operation = UpdateOperationState(id: UUID(), driveID: UUID(), driveName: "Stick",
                                             assignmentID: UUID(), entryID: "a", channelID: "b",
                                             title: "A", fileName: "a.iso", version: "1")
        operation.phase = .downloading
        operation.cacheKey = "key"
        operation.totalBytes = 100
        operation.serverHost = "origin.test"
        store.operations = [operation]

        store.updateOperationProgress(id: operation.id, stage: .reconnecting,
                                      progress: TransferProgress(completedBytes: 40))

        XCTAssertEqual(store.operations[0].phase, .reconnecting)
        XCTAssertEqual(store.operations[0].phase.label, "Reconnecting")
        XCTAssertEqual(store.operations[0].fractionCompleted, 0.4)
        XCTAssertNil(store.operations[0].downloadServer)
        XCTAssertTrue(store.operations[0].canPause)
        store.markOperationPaused(id: operation.id, paused: true)
        XCTAssertTrue(store.operations[0].isPaused)

        store.updateOperationProgress(id: operation.id, stage: .downloading,
                                      progress: TransferProgress(completedBytes: 41))
        XCTAssertEqual(store.operations[0].phase, .downloading)
    }

    private func waitForQueue(_ manager: DownloadManager, count: Int,
                              file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(5)
        while await manager.queuedCount != count {
            guard Date() < deadline else {
                return XCTFail("the slot queue never held \(count)", file: file, line: line)
            }
            await Task.yield()
        }
    }
}

// MARK: - Fakes

/// Plays a list of steps per file name; each transfer takes the next one.
final class ScriptedTransport: DownloadTransport, @unchecked Sendable {
    enum Step {
        /// The connection goes away with `at` bytes of the file on disk.
        case lose(at: Int64, keepsData: Bool = true, code: Int = NSURLErrorTimedOut)
        /// It goes away before this transfer gets anything.
        case drop
        case refuse(Int)
        case deliver
        /// Reports `at` bytes and stays there until it is stopped.
        case hold(at: Int64, carriesOnFrom: Int64? = nil)
    }

    private let folder: URL
    private let lock = NSLock()
    private var steps: [String: [Step]] = [:]
    private var log: [String: [String]] = [:]
    private var partials: [String: [String]] = [:]
    private var pauseData: TestGate?
    private var _beforeHandingOver: (@Sendable () async -> Void)?

    init(folder: URL) { self.folder = folder }

    /// Runs after a transfer was stopped and before it hands over its resume data.
    func set(beforeHandingOver: @escaping @Sendable () async -> Void) {
        lock.withLock { _beforeHandingOver = beforeHandingOver }
    }

    /// A stopped transfer reports its end at once and hands over its resume data
    /// when the gate opens. URLSession promises no order for the two.
    func holdResumeData(until gate: TestGate) { lock.withLock { pauseData = gate } }

    func script(_ name: String, _ steps: [Step]) { lock.withLock { self.steps[name] = steps } }

    /// "host" for a fresh request, "resume <bytes>" for a resumed one.
    func starts(_ name: String) -> [String] { lock.withLock { log[name] ?? [] } }

    /// The partial file each transfer of `name` writes to, in order; the last
    /// one repeats. Resume data then names it as URLSession's does.
    func setPartialFiles(_ files: [String], for name: String) { lock.withLock { partials[name] = files } }

    /// Resume data here is "name|bytes", or a property list with that in it.
    static func resumeData(_ name: String, _ bytes: Int64, partial: String?) -> Data {
        let text = "\(name)|\(bytes)"
        guard let partial, let data = try? PropertyListSerialization.data(
            fromPropertyList: ["NSURLSessionResumeInfoTempFileName": partial, "script": text],
            format: .binary, options: 0) else { return Data(text.utf8) }
        return data
    }

    private static func text(of data: Data) -> String {
        let plist = try? PropertyListSerialization.propertyList(from: data, format: nil)
        return (plist as? [String: Any])?["script"] as? String ?? String(decoding: data, as: UTF8.self)
    }

    func start(_ start: TransferStart, handlers: TransferHandlers) -> ActiveTransfer {
        let name: String, entry: String
        var kept: Int64 = 0
        switch start {
        case .fresh(let url):
            name = url.lastPathComponent
            entry = url.host ?? ""
        case .resuming(let data):
            let parts = Self.text(of: data).split(separator: "|")
            name = String(parts[0])
            kept = Int64(parts[1]) ?? 0
            entry = "resume \(kept)"
        }
        let step: Step? = lock.withLock {
            log[name, default: []].append(entry)
            guard var left = steps[name], !left.isEmpty else { return nil }
            defer { steps[name] = left }
            return left.removeFirst()
        }
        let partial: String? = lock.withLock {
            guard let files = partials[name], let last = files.last else { return nil }
            let index = (log[name]?.count ?? 1) - 1
            return index < files.count ? files[index] : last
        }
        var held: Int64 = kept
        switch step {
        case .lose(let bytes, let keepsData, let code):
            if kept > 0 { handlers.resumed(kept) }
            handlers.progress(bytes, 0, "origin.test")
            handlers.finish(.failure(Self.lost(code, keepsData ? Self.resumeData(name, bytes, partial: partial) : nil)))
        case .drop:
            handlers.finish(.failure(Self.lost(NSURLErrorNetworkConnectionLost, nil)))
        case .refuse(let status):
            handlers.finish(.failure(DownloadError.httpStatus(status, host: "origin.test")))
        case .deliver:
            let file = folder.appendingPathComponent("delivered-\(UUID().uuidString)")
            do {
                try Data("iso".utf8).write(to: file)
                handlers.finish(.success(file))
            } catch { handlers.finish(.failure(error)) }
        case .hold(let bytes, let offset):
            if let offset { handlers.resumed(offset) }
            handlers.progress(bytes, 0, "origin.test")
            held = bytes
        case nil:
            XCTFail("\(name) was asked for more often than the test expects")
            handlers.finish(.failure(DownloadError.httpStatus(500, host: "origin.test")))
        }
        return Transfer(resumeData: Self.resumeData(name, held, partial: partial), handlers: handlers,
                        beforeHandingOver: lock.withLock { _beforeHandingOver },
                        pauseData: lock.withLock { pauseData })
    }

    private static func lost(_ code: Int, _ data: Data?) -> NSError {
        var info: [String: Any] = [NSLocalizedDescriptionKey: "The connection was lost."]
        if let data { info[NSURLSessionDownloadTaskResumeData] = data }
        return NSError(domain: NSURLErrorDomain, code: code, userInfo: info)
    }

    /// Like a URLSession task, it ends once: a second stop gets no data.
    private final class Transfer: ActiveTransfer, @unchecked Sendable {
        private let lock = NSLock()
        private var resumeData: Data?
        private let handlers: TransferHandlers

        private let beforeHandingOver: (@Sendable () async -> Void)?
        private let pauseData: TestGate?

        init(resumeData: Data, handlers: TransferHandlers, beforeHandingOver: (@Sendable () async -> Void)?,
             pauseData: TestGate?) {
            self.beforeHandingOver = beforeHandingOver
            self.pauseData = pauseData
            self.resumeData = resumeData
            self.handlers = handlers
        }

        func stopKeepingData(_ completion: @escaping @Sendable (Data?) -> Void) {
            let data: Data? = lock.withLock {
                defer { resumeData = nil }
                return resumeData
            }
            guard let data else { return completion(nil) }
            if let pauseData {
                handlers.finish(.failure(URLError(.cancelled)))
                return pauseData.whenOpen { completion(data) }
            }
            let handOver: @Sendable () -> Void = { [handlers] in
                completion(data)
                handlers.finish(.failure(URLError(.cancelled)))
            }
            guard let beforeHandingOver else { return handOver() }
            Task {
                await beforeHandingOver()
                handOver()
            }
        }
    }
}

/// Stops at the first bytes until `release`.
final class HeldHashing: Hashing, @unchecked Sendable {
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private var _hasStarted = false

    var hasStarted: Bool { lock.withLock { _hasStarted } }

    func release() { gate.signal() }

    func makeHasher() -> StreamingHasher { Hasher(owner: self) }

    private func hold() {
        let isFirst: Bool = lock.withLock {
            defer { _hasStarted = true }
            return !_hasStarted
        }
        if isFirst { gate.wait() }
    }

    private final class Hasher: StreamingHasher {
        private let owner: HeldHashing

        init(owner: HeldHashing) { self.owner = owner }

        func update(_ data: Data) { owner.hold() }
        func finalizeHex() -> String { "" }
    }
}

/// Records the waits. They end at once unless `holds` is set, and then on
/// `release` or, like the real one, when the wait is cancelled.
final class FakeReconnectClock: @unchecked Sendable {
    private let lock = NSLock()
    private var _holds = false
    private var _waits: [TimeInterval] = []
    private var held: [TestGate] = []

    var holds: Bool {
        get { lock.withLock { _holds } }
        set { lock.withLock { _holds = newValue } }
    }
    var waits: [TimeInterval] { lock.withLock { _waits } }
    var waiting: Int { lock.withLock { held.reduce(0) { $0 + $1.waiting } } }

    func release() { for gate in lock.withLock({ held }) { gate.open() } }

    func wait(_ seconds: TimeInterval) async {
        let gate: TestGate = lock.withLock {
            _waits.append(seconds)
            let gate = TestGate(open: !_holds)
            held.append(gate)
            return gate
        }
        await withTaskCancellationHandler { await gate.wait() } onCancel: { gate.open() }
    }
}

/// Every mirror answers, all equally fast.
struct InOrderProber: MirrorProbing {
    func probe(_ urls: [URL]) async -> [MirrorProbeResult] {
        urls.map {
            MirrorProbeResult(url: $0, statusCode: 206, contentRangeTotal: 1 << 30,
                              bytesReceived: 1 << 20, elapsed: 1)
        }
    }
}

private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(stage: DownloadStage, bytes: Int64)] = []

    func record(_ stage: DownloadStage, _ progress: TransferProgress) {
        lock.withLock { entries.append((stage, progress.completedBytes)) }
    }

    func bytes(at stage: DownloadStage) -> [Int64] {
        lock.withLock { entries.filter { $0.stage == stage }.map { $0.bytes } }
    }
}
