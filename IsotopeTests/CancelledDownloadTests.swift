import IsotopeCore
import XCTest
@testable import Isotope

/// PRD F89: a download that is given up leaves nothing in the temporary folder,
/// which other programs use too. URLSession itself is replaced here, so where
/// macOS puts the partial file is not covered (Scripts/check-cancelled-download.swift).
final class CancelledDownloadTests: XCTestCase {
    private let mb: Int64 = 1 << 20
    private let own = "CFNetworkDownload_Own001.tmp"
    private let foreign = "CFNetworkDownload_Other1.tmp"
    private var root: URL!
    private var temporary: URL!
    private var locations: CacheLocations!
    private var transport: ScriptedTransport!
    private var clock: FakeReconnectClock!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("IsotopeCancelTests-\(UUID().uuidString)")
        temporary = root.appendingPathComponent("tmp", isDirectory: true)
        locations = CacheLocations(root: root.appendingPathComponent("cache", isDirectory: true))
        try locations.ensureDirectoriesExist()
        transport = ScriptedTransport(folder: root)
        clock = FakeReconnectClock()
        for name in [own, foreign, "unrelated.tmp"] {
            try TestFiles.write(temporary.appendingPathComponent(name), size: 1024)
        }
        transport.setPartialFiles([own], for: "a.iso")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeManager(maxConcurrent: Int = 2) -> DownloadManager {
        let clock = self.clock!
        return DownloadManager(cache: ISOCache(locations: locations), locations: locations,
                               hashing: CryptoKitHashing(), maxConcurrent: maxConcurrent, transport: transport,
                               partialFiles: PartialFiles(folder: temporary),
                               reconnectWait: { await clock.wait($0) }, probesMirrors: false)
    }

    private func request(version: String = "1", name: String = "a.iso") -> ISORequest {
        ISORequest(sourceURL: URL(string: "https://origin.test/\(name)")!, fileName: name,
                   context: DownloadContext(driveID: UUID(), driveName: "VENTOY", entryID: "a",
                                            channelID: "main", assignmentID: UUID(), version: version))
    }

    private func files(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    private var withoutOwn: [String] { [foreign, "unrelated.tmp"].sorted() }
    private var withOwn: [String] { [foreign, own, "unrelated.tmp"].sorted() }

    private func start(_ manager: DownloadManager, _ iso: ISORequest, attempts: Int = 1) async -> Task<LocalISO, Error> {
        let run = Task { try await manager.ensureLocalISO(iso) { _, _ in } }
        await waitUntil { self.transport.starts("a.iso").count == attempts }
        return run
    }

    private var stopped: ScriptedTransport.Step { .lose(at: 40 * mb, code: NSURLErrorCannotWriteToFile) }

    // MARK: - Cancel

    func testCancellingARunningDownloadDeletesItsPartialFileOnly() async throws {
        transport.script("a.iso", [.hold(at: mb)])
        let manager = makeManager(), iso = request()
        let run = await start(manager, iso)

        await manager.cancel(cacheKey: iso.cacheKey)
        _ = await run.result

        await waitUntil { self.files(in: self.temporary) == self.withoutOwn }
        XCTAssertEqual(files(in: locations.resume), ["interrupted.json"])
    }

    func testCancellingAPausedDownloadDeletesItsPartialFile() async throws {
        transport.script("a.iso", [.hold(at: mb)])
        let manager = makeManager(), iso = request()
        let run = await start(manager, iso)
        await manager.pause(cacheKey: iso.cacheKey)
        await waitUntil { self.files(in: self.locations.resume).contains("\(iso.cacheKey).resume") }
        XCTAssertEqual(files(in: temporary), withOwn)

        await manager.cancel(cacheKey: iso.cacheKey)
        _ = await run.result

        await waitUntil { self.files(in: self.temporary) == self.withoutOwn }
        XCTAssertEqual(files(in: locations.resume), ["interrupted.json"])
    }

    /// Cancels `iso` while it waits for the only slot, which `b.iso` has.
    private func cancelInTheQueue(_ iso: ISORequest, in manager: DownloadManager,
                                  after ask: () async -> Task<LocalISO, Error>) async {
        transport.script("b.iso", [.hold(at: mb)])
        let other = request(name: "b.iso")
        let otherRun = Task { try await manager.ensureLocalISO(other) { _, _ in } }
        await waitUntil { self.transport.starts("b.iso").count == 1 }
        let run = await ask()
        let deadline = Date().addingTimeInterval(5)
        while await manager.queuedCount != 1, Date() < deadline { await Task.yield() }
        let queued = await manager.queuedCount
        XCTAssertEqual(queued, 1)
        XCTAssertEqual(files(in: temporary), withOwn)

        await manager.cancel(cacheKey: iso.cacheKey)
        _ = await run.result

        XCTAssertEqual(files(in: temporary), withoutOwn)
        XCTAssertEqual(files(in: locations.resume), ["interrupted.json"])
        let offers = await manager.resumableDownloads()
        XCTAssertEqual(offers.map(\.id), [])
        await manager.cancel(cacheKey: other.cacheKey)
        _ = await otherRun.result
    }

    /// Resumed, but another download has the only slot by then.
    func testCancellingAResumedDownloadThatWaitsForASlotLeavesNothing() async throws {
        transport.script("a.iso", [.hold(at: mb)])
        let manager = makeManager(maxConcurrent: 1), iso = request()
        let run = await start(manager, iso)
        await manager.pause(cacheKey: iso.cacheKey)
        await waitUntil { self.files(in: self.locations.resume).contains("\(iso.cacheKey).resume") }
        await cancelInTheQueue(iso, in: manager) {
            await manager.resume(cacheKey: iso.cacheKey)
            return run
        }
    }

    func testCancellingAnInterruptedDownloadThatWaitsForASlotLeavesNothing() async throws {
        transport.script("a.iso", [stopped])
        let manager = makeManager(maxConcurrent: 1), iso = request()
        _ = try? await manager.ensureLocalISO(iso) { _, _ in }
        let offers = await manager.resumableDownloads()
        XCTAssertEqual(offers.map(\.id), [iso.cacheKey])
        await cancelInTheQueue(iso, in: manager) { Task { try await manager.ensureLocalISO(iso) { _, _ in } } }
    }

    /// The quit comes before the cancelled transfer has reported its end.
    func testADownloadCancelledJustBeforeQuittingIsNotOfferedAgain() async throws {
        transport.script("a.iso", [.hold(at: mb), .hold(at: 2 * mb)])
        let manager = makeManager(), iso = request()
        let run = await start(manager, iso)
        await manager.pause(cacheKey: iso.cacheKey)
        await waitUntil { self.files(in: self.locations.resume).contains("\(iso.cacheKey).resume") }
        await manager.resume(cacheKey: iso.cacheKey)
        await waitUntil { self.transport.starts("a.iso").count == 2 }

        await manager.cancel(cacheKey: iso.cacheKey)
        let suspended = await manager.suspendForQuit()
        _ = await run.result

        XCTAssertEqual(suspended, [])
        await waitUntil { self.files(in: self.temporary) == self.withoutOwn }
        XCTAssertEqual(files(in: locations.resume), ["interrupted.json"])
        let offers = await manager.resumableDownloads()
        XCTAssertEqual(offers.map(\.id), [])
    }

    func testADownloadCancelledWhileQuittingIsNotOfferedAgain() async throws {
        transport.script("a.iso", [.hold(at: mb)])
        let manager = makeManager(), iso = request()
        transport.set(beforeHandingOver: { await manager.cancel(cacheKey: iso.cacheKey) })
        let run = await start(manager, iso)

        let suspended = await manager.suspendForQuit()
        _ = await run.result

        XCTAssertEqual(suspended, [])
        await waitUntil { self.files(in: self.temporary) == self.withoutOwn }
        XCTAssertEqual(files(in: locations.resume), ["interrupted.json"])
        let offers = await manager.resumableDownloads()
        XCTAssertEqual(offers.map(\.id), [])
    }

    /// The pause hands over its resume data after the cancel.
    func testCancellingRightAfterAPauseLeavesNothing() async throws {
        transport.script("a.iso", [.hold(at: mb)])
        let manager = makeManager(), iso = request()
        let run = await start(manager, iso)
        async let pause = manager.pause(cacheKey: iso.cacheKey)
        async let cancel: Void = manager.cancel(cacheKey: iso.cacheKey)
        _ = await (pause, cancel)
        await manager.cancel(cacheKey: iso.cacheKey)
        _ = await run.result
        await waitUntil { self.files(in: self.temporary) == self.withoutOwn }
        await waitUntil { !self.files(in: self.locations.resume).contains { $0.hasSuffix(".resume") } }
    }

    func testCancellingBetweenAttemptsDeletesThePartialFile() async throws {
        clock.holds = true
        transport.script("a.iso", [.lose(at: 40 * mb)])
        let manager = makeManager(), iso = request()
        let run = await start(manager, iso)
        await waitUntil { self.clock.waiting == 1 }
        XCTAssertEqual(files(in: temporary), withOwn)

        await manager.cancel(cacheKey: iso.cacheKey)
        _ = await run.result
        XCTAssertEqual(files(in: temporary), withoutOwn)
    }

    /// Resume data in an unknown form: no file is guessed, and the download is over.
    func testWithoutACertainNameNoFileIsDeleted() async throws {
        transport.setPartialFiles(["../tmp/\(own)"], for: "a.iso")
        transport.script("a.iso", [.hold(at: mb)])
        let manager = makeManager(), iso = request()
        let run = await start(manager, iso)
        await manager.cancel(cacheKey: iso.cacheKey)
        _ = await run.result
        // A deletion would come after the end of the run.
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(files(in: temporary), withOwn)
        let offers = await manager.resumableDownloads()
        XCTAssertEqual(offers.map(\.id), [])
    }

    /// The run ended with an offer before the data of an earlier pause arrived.
    func testLateResumeDataLeavesTheFileOfANewerOffer() async throws {
        let handOver = TestGate()
        transport.holdResumeData(until: handOver)
        transport.script("a.iso", [.hold(at: mb), stopped])
        let manager = makeManager(), iso = request()
        let run = await start(manager, iso)
        await manager.pause(cacheKey: iso.cacheKey)
        await manager.resume(cacheKey: iso.cacheKey)
        _ = await run.result
        let offers = await manager.resumableDownloads()
        XCTAssertEqual(offers.map(\.id), [iso.cacheKey])

        handOver.open()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(files(in: temporary), withOwn)
    }

    /// The resume data of a pause arrives after the cancel that followed it,
    /// when another drive has already started the download again.
    func testLateResumeDataOfACancelledRunIsNotKeptForTheNextRun() async throws {
        let second = "CFNetworkDownload_Own002.tmp"
        try TestFiles.write(temporary.appendingPathComponent(second), size: 1024)
        transport.setPartialFiles([own, second], for: "a.iso")
        let handOver = TestGate()
        transport.holdResumeData(until: handOver)
        transport.script("a.iso", [.hold(at: mb), .hold(at: 2 * mb)])
        let manager = makeManager(), iso = request()
        let first = await start(manager, iso)
        await manager.pause(cacheKey: iso.cacheKey)
        await manager.cancel(cacheKey: iso.cacheKey)
        let next = await start(manager, iso, attempts: 2)
        _ = await first.result

        handOver.open()
        await waitUntil { self.files(in: self.temporary) == [self.foreign, second, "unrelated.tmp"].sorted() }
        XCTAssertFalse(files(in: locations.resume).contains("\(iso.cacheKey).resume"))

        await manager.cancel(cacheKey: iso.cacheKey)
        _ = await next.result
        await waitUntil { self.files(in: self.temporary) == self.withoutOwn }
    }

    // MARK: - Pause, resume and quit

    func testPauseAndResumeKeepThePartialFile() async throws {
        transport.script("a.iso", [.hold(at: mb), .hold(at: 2 * mb, carriesOnFrom: mb)])
        let manager = makeManager(), iso = request()
        let run = await start(manager, iso)
        await manager.pause(cacheKey: iso.cacheKey)
        await waitUntil { self.files(in: self.locations.resume).contains("\(iso.cacheKey).resume") }
        await manager.resume(cacheKey: iso.cacheKey)
        await waitUntil { self.transport.starts("a.iso").count == 2 }
        // Its file is in use, whatever an outdated offer says.
        await manager.discardResumable(key: iso.cacheKey)
        XCTAssertEqual(files(in: temporary), withOwn)

        await manager.suspendForQuit()
        let relaunched = makeManager()
        XCTAssertEqual(files(in: temporary), withOwn)
        let offers = await relaunched.resumableDownloads()
        XCTAssertEqual(offers.map(\.id), [iso.cacheKey])
        await manager.cancel(cacheKey: iso.cacheKey)
        _ = await run.result
    }

    /// The transfer's end is reported first, so its attempt is over by then.
    func testLateResumeDataOfAPauseIsKept() async throws {
        let handOver = TestGate()
        transport.holdResumeData(until: handOver)
        transport.script("a.iso", [.hold(at: mb)])
        let manager = makeManager(), iso = request()
        let run = await start(manager, iso)
        await manager.pause(cacheKey: iso.cacheKey)
        let deadline = Date().addingTimeInterval(5)
        while await manager.runningCount != 0, Date() < deadline { await Task.yield() }

        handOver.open()
        await waitUntil { self.files(in: self.locations.resume).contains("\(iso.cacheKey).resume") }
        XCTAssertEqual(files(in: temporary), withOwn)
        await manager.cancel(cacheKey: iso.cacheKey)
        _ = await run.result
        XCTAssertEqual(files(in: temporary), withoutOwn)
    }

    /// The data arrives while the download is paused, after its transfer ended.
    func testAResumeCarriesOnFromDataThatCameAfterThePause() async throws {
        let handOver = TestGate()
        transport.holdResumeData(until: handOver)
        transport.script("a.iso", [.hold(at: mb), .deliver])
        let manager = makeManager(), iso = request()
        let run = await start(manager, iso)
        await manager.pause(cacheKey: iso.cacheKey)
        let deadline = Date().addingTimeInterval(5)
        while await manager.runningCount != 0, Date() < deadline { await Task.yield() }
        handOver.open()
        await waitUntil { self.files(in: self.locations.resume).contains("\(iso.cacheKey).resume") }
        await manager.resume(cacheKey: iso.cacheKey)
        _ = try await run.value
        XCTAssertEqual(transport.starts("a.iso").last, "resume \(mb)")
    }

    // MARK: - Offers that end

    func testDiscardingAnOfferDeletesItsPartialFile() async throws {
        transport.script("a.iso", [stopped])
        let manager = makeManager(), iso = request()
        _ = try? await manager.ensureLocalISO(iso) { _, _ in }
        XCTAssertEqual(files(in: temporary), withOwn)

        await manager.discardResumable(key: iso.cacheKey)
        XCTAssertEqual(files(in: temporary), withoutOwn)
        XCTAssertEqual(files(in: locations.resume), ["interrupted.json"])
    }

    /// macOS cleared the temporary folder. `URLSession` then starts from zero by
    /// itself (measured), so the resume is still asked for.
    func testAnOfferWhosePartialFileIsGoneStartsFromTheBeginning() async throws {
        for isGone in [true, false] {
            transport = ScriptedTransport(folder: root)
            transport.setPartialFiles([own], for: "a.iso")
            transport.script("a.iso", [stopped, .deliver])
            try TestFiles.write(temporary.appendingPathComponent(own), size: 1024)
            _ = try? await makeManager().ensureLocalISO(request()) { _, _ in }
            if isGone { try FileManager.default.removeItem(at: temporary.appendingPathComponent(own)) }
            let record = try Data(contentsOf: locations.resumeManifest)

            let manager = makeManager()
            let offers = await manager.resumableDownloads()
            XCTAssertEqual(offers.map(\.bytesDownloaded), [isGone ? 0 : 40 * mb])
            XCTAssertEqual(try Data(contentsOf: locations.resumeManifest), record)

            let local = try await manager.ensureLocalISO(request()) { _, _ in }
            XCTAssertEqual(transport.starts("a.iso"), ["origin.test", "resume \(40 * mb)"])
            let left = await manager.resumableDownloads()
            XCTAssertEqual(left.map(\.id), [])
            await manager.endUse(cacheKey: local.cacheKey, discard: true)
        }
    }

    /// Resume data without a certain name says nothing about a missing file.
    func testAnOfferWithoutACertainNameKeepsItsBytes() async throws {
        transport.setPartialFiles(["../tmp/\(own)"], for: "a.iso")
        transport.script("a.iso", [stopped])
        let manager = makeManager()
        _ = try? await manager.ensureLocalISO(request()) { _, _ in }
        let offers = await manager.resumableDownloads()
        XCTAssertEqual(offers.map(\.bytesDownloaded), [40 * mb])
    }

    func testStartingANewerReleaseDeletesTheOldOnesPartialFile() async throws {
        transport.script("a.iso", [stopped, .deliver])
        let manager = makeManager()
        _ = try? await manager.ensureLocalISO(request(version: "1")) { _, _ in }
        let local = try await manager.ensureLocalISO(request(version: "2")) { _, _ in }
        await manager.endUse(cacheKey: local.cacheKey)
        XCTAssertEqual(files(in: temporary), withoutOwn)
    }

    /// The server sent the whole file again, into a new partial file.
    func testNewerResumeDataForAnotherFileDeletesTheOlderFile() async throws {
        let second = "CFNetworkDownload_Own002.tmp"
        try TestFiles.write(temporary.appendingPathComponent(second), size: 1024)
        transport.setPartialFiles([own, second], for: "a.iso")
        transport.script("a.iso", [.lose(at: 40 * mb), stopped])
        _ = try? await makeManager().ensureLocalISO(request()) { _, _ in }
        XCTAssertEqual(files(in: temporary), [foreign, second, "unrelated.tmp"].sorted())
    }

    func testAPartialFileThatCannotBeResumedIsDeleted() async throws {
        transport.script("a.iso", [.lose(at: 40 * mb), .lose(at: 50 * mb, keepsData: false)])
        _ = try? await makeManager().ensureLocalISO(request()) { _, _ in }
        XCTAssertEqual(files(in: temporary), withoutOwn)
    }

    // MARK: - Only a regular file

    func testALinkOrAFolderWithTheNameStays() throws {
        let manager = FileManager.default
        let data = ScriptedTransport.resumeData("a.iso", 1, partial: own)
        let file = temporary.appendingPathComponent(own)
        let target = root.appendingPathComponent("precious.iso")
        try TestFiles.write(target, size: 10)
        try manager.removeItem(at: file)
        try manager.createSymbolicLink(at: file, withDestinationURL: target)
        XCTAssertFalse(PartialFiles(folder: temporary).remove(namedIn: data))
        XCTAssertEqual(files(in: temporary), withOwn)
        XCTAssertTrue(manager.fileExists(atPath: target.path))

        try manager.removeItem(at: file)
        try manager.createDirectory(at: file, withIntermediateDirectories: false)
        XCTAssertFalse(PartialFiles(folder: temporary).remove(namedIn: data))
        XCTAssertEqual(files(in: temporary), withOwn)
    }

    // MARK: - At launch

    /// The app quit while a finished download was being checked.
    func testADownloadLeftUncheckedIsDeletedAtLaunch() async throws {
        transport.script("a.iso", [stopped])
        _ = try? await makeManager().ensureLocalISO(request()) { _, _ in }
        let offer = files(in: locations.resume)
        let left = [DownloadArtifact.stagedFileName(), DownloadArtifact.stagedFileName()]
        for name in left { try TestFiles.write(locations.resume.appendingPathComponent(name), size: 5000) }
        let target = root.appendingPathComponent("precious.iso")
        try TestFiles.write(target, size: 10)
        let link = DownloadArtifact.stagedFileName()
        try FileManager.default.createSymbolicLink(at: locations.resume.appendingPathComponent(link),
                                                   withDestinationURL: target)
        try TestFiles.write(locations.resume.appendingPathComponent("download-notes.txt"), size: 10)

        let manager = makeManager()

        XCTAssertEqual(manager.reclaimedAtLaunch, 10_000)
        XCTAssertEqual(files(in: locations.resume), (offer + [link, "download-notes.txt"]).sorted())
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
        let offers = await manager.resumableDownloads()
        XCTAssertEqual(offers.count, 1)
        XCTAssertEqual(files(in: temporary), withOwn)
        XCTAssertEqual(makeManager().reclaimedAtLaunch, 0)
    }

    @MainActor
    func testWhatWasDeletedAtLaunchIsInTheHistory() async throws {
        func launch() async -> AppStore {
            let store = AppStore(locations: StoreLocations(root: root.appendingPathComponent("state")),
                                 catalogResourceURL: nil)
            await store.loadAtLaunch()
            store.startPipeline(cacheLocations: locations)
            return store
        }
        try TestFiles.write(locations.resume.appendingPathComponent(DownloadArtifact.stagedFileName()), size: 5000)
        let first = await launch()
        XCTAssertEqual(first.history.count, 1)
        XCTAssertTrue(first.history.first?.message?.contains("freed") == true)
        let second = await launch()
        XCTAssertEqual(second.history.count, 1, "said once")
    }
}
