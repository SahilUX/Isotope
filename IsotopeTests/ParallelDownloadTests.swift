import IsotopeCore
import XCTest
@testable import Isotope

/// PRD F83: one drive's ISOs download side by side and are copied one at a time.
///
/// The copies are real, into temporary folders. Order is forced with gates;
/// "did not happen" is always asserted on the log of a finished run, never on
/// the state after a pause.
@MainActor
final class ParallelDownloadTests: XCTestCase {
    private var root: URL!
    private var defaultsName: String!
    private let isoSize = 64 * 1024

    override func setUpWithError() throws {
        defaultsName = "IsotopeParallelTests-\(UUID().uuidString)"
        root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(defaultsName)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        GatedServer.current = GatedServer()
    }

    override func tearDownWithError() throws {
        UserDefaults.standard.removePersistentDomain(forName: defaultsName)
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Fixture

    private struct Fixture {
        var store: AppStore
        var engine: UpdateEngine
        var provider: StagedISOProvider
        var writer: FakeDriveWriter
        var drives: [UUID]
    }

    private func volume(_ index: Int = 0) -> URL {
        root.appendingPathComponent("VENTOY\(index)", isDirectory: true)
    }

    private func makeStore(driveCount: Int) async throws -> (AppStore, [UUID]) {
        let store = AppStore(locations: StoreLocations(root: root.appendingPathComponent("state")),
                             catalogResourceURL: nil,
                             settings: AppSettings(defaults: UserDefaults(suiteName: defaultsName)!))
        store.driveProbe = DriveProbe(
            info: { url in
                VolumeInfo(url: url, volumeUUID: "UUID-\(url.lastPathComponent)", name: url.lastPathComponent,
                           capacityBytes: 64 << 30, availableBytes: 64 << 30,
                           isReadOnly: false, isRemovable: true)
            },
            bookmark: { url in Data(url.path.utf8) },
            listISOs: TestFiles.isoNames)
        store.notifications = RecordingNotificationService()
        await store.loadAtLaunch()
        var drives: [UUID] = []
        for index in 0..<driveCount {
            try FileManager.default.createDirectory(at: volume(index), withIntermediateDirectories: true)
            drives.append(try store.registerDrive(at: volume(index)).id)
        }
        return (store, drives)
    }

    private func makeFixture(driveCount: Int = 1, room: FakeRoom = FakeRoom()) async throws -> Fixture {
        let (store, drives) = try await makeStore(driveCount: driveCount)
        let provider = StagedISOProvider(folder: root.appendingPathComponent("cache"), fileSize: isoSize)
        let writer = FakeDriveWriter()
        let engine = UpdateEngine(store: store, downloads: provider, drives: writer, headroom: room.headroom)
        store.updateEngine = engine
        return Fixture(store: store, engine: engine, provider: provider, writer: writer, drives: drives)
    }

    /// An update placing `<name>.iso` on a drive, for a catalog entry called `name`.
    private func request(_ name: String, in store: AppStore, on driveID: UUID, sha256: String? = nil,
                         sizeBytes: Int64? = 64 * 1024, host: String = "example.test") throws -> UpdateRequest {
        if store.entry(id: name) == nil {
            store.addCustomEntry(CatalogEntry(id: name, name: name, kind: .linux, channels: [
                Channel(id: "main", name: "main", provider: .checksumFile(
                    url: URL(string: "https://example.test/SHA256SUMS")!,
                    filePattern: name + #"-(\d+)\.iso"#))
            ], isBuiltIn: false))
        }
        let assignment = try XCTUnwrap(store.addAssignment(entryID: name, channelID: "main", to: driveID))
        let release = Release(version: .parse("1.0")!, isoURL: URL(string: "https://\(host)/\(name).iso"),
                              fileName: "\(name).iso", sha256: sha256, sizeBytes: sizeBytes)
        return UpdateRequest(driveID: driveID, driveName: "VENTOY", assignmentID: assignment.id,
                             entryID: name, channelID: "main", title: name, release: release)
    }

    private func phase(_ request: UpdateRequest, in store: AppStore) -> UpdateOperationState.Phase? {
        store.operations.first { $0.id == request.id }?.phase
    }

    private func isOnDrive(_ name: String, drive index: Int = 0) -> Bool {
        FileManager.default.fileExists(atPath: volume(index).appendingPathComponent("\(name).iso").path)
    }

    /// `first` is written and keeps the drive; `others` are downloaded and wait
    /// for it, in that order. Opening the returned gate lets `first` go.
    private func holdDrive(with first: UpdateRequest, waiting others: [UpdateRequest],
                           in fixture: Fixture) async -> TestGate {
        let provider = fixture.provider
        let gate = provider.holdDrive(after: "\(first.entryID).iso")
        await fixture.engine.enqueue([first] + others)
        await waitUntil { ([first] + others).allSatisfy { provider.hasStarted("\($0.entryID).iso") } }
        provider.download("\(first.entryID).iso").open()
        await waitUntil { gate.waiting == 1 }
        for other in others {
            provider.download("\(other.entryID).iso").open()
            await waitUntil { self.phase(other, in: fixture.store) == .waitingForDrive }
        }
        return gate
    }

    // MARK: - Downloads side by side, with the real DownloadManager

    private func runTwoDownloads(maxConcurrent: Int, whileHeld check: @MainActor (AppStore) async -> Void) async throws {
        let (store, drives) = try await makeStore(driveCount: 1)
        let locations = CacheLocations(root: root.appendingPathComponent("cache"))
        let downloads = DownloadManager(cache: ISOCache(locations: locations), locations: locations,
                                        hashing: CryptoKitHashing(), maxConcurrent: maxConcurrent,
                                        sessionConfiguration: GatedServer.configuration, probesMirrors: false)
        let engine = UpdateEngine(store: store, downloads: downloads, drives: FakeDriveWriter(),
                                  headroom: FakeRoom().headroom)
        store.updateEngine = engine
        let requests = try ["a", "b"].map {
            try request($0, in: store, on: drives[0], host: GatedServer.host)
        }
        await engine.enqueue(requests)
        await check(store)
        GatedServer.current.gate.open()
        await engine.drain()

        XCTAssertEqual(requests.map { phase($0, in: store) }, [.completed, .completed])
        XCTAssertTrue(isOnDrive("a") && isOnDrive("b"))
    }

    func testTwoDownloadsForOneDriveRunAtOnceWithTheSettingAtTwo() async throws {
        try await runTwoDownloads(maxConcurrent: 2) { store in
            await waitUntil { GatedServer.current.started.count == 2 }
            // Both rows in Activity say so.
            await waitUntil { store.operations.filter { $0.phase == .downloading }.count == 2 }
        }
        XCTAssertEqual(GatedServer.current.mostActive, 2)
    }

    func testOneDownloadRunsAtATimeWithTheSettingAtOne() async throws {
        try await runTwoDownloads(maxConcurrent: 1) { _ in
            await waitUntil { GatedServer.current.started.count == 1 }
        }
        XCTAssertEqual(GatedServer.current.mostActive, 1)
        XCTAssertEqual(GatedServer.current.started.count, 2)
    }

    // MARK: - The drive's turn

    func testCopiesToOneDriveNeverOverlap() async throws {
        let fixture = try await makeFixture()
        let a = try request("a", in: fixture.store, on: fixture.drives[0])
        let b = try request("b", in: fixture.store, on: fixture.drives[0])
        let gate = await holdDrive(with: a, waiting: [b], in: fixture)

        // `b` is downloaded, and nothing of it is on the drive while `a` has it.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: volume().path), ["a.iso"])
        let waiting = try XCTUnwrap(fixture.store.operations.first { $0.id == b.id })
        XCTAssertFalse(waiting.canPause)
        XCTAssertTrue(waiting.isActive)
        XCTAssertNil(waiting.fractionCompleted)
        // Eject, Unregister, delete and flash all ask this.
        let drive = try XCTUnwrap(fixture.store.drive(id: fixture.drives[0]))
        XCTAssertTrue(fixture.store.hasOperationsInFlight(drive))
        // Neither a download nor a wait keeps the drive's security scope.
        XCTAssertEqual(fixture.writer.accessBalance, 0)

        gate.open()
        await fixture.engine.drain()
        XCTAssertEqual([a, b].map { phase($0, in: fixture.store) }, [.completed, .completed])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: volume().path).sorted(), ["a.iso", "b.iso"])
        XCTAssertFalse(fixture.store.hasOperationsInFlight(drive))
        XCTAssertEqual(fixture.writer.accessBalance, 0)
        XCTAssertEqual(fixture.provider.unbalancedHolds, [:])
    }

    func testTheDownloadThatFinishesFirstIsCopiedFirst() async throws {
        let fixture = try await makeFixture()
        let a = try request("a", in: fixture.store, on: fixture.drives[0])
        let b = try request("b", in: fixture.store, on: fixture.drives[0])
        await fixture.engine.enqueue([a, b])
        await waitUntil { fixture.provider.hasStarted("a.iso") && fixture.provider.hasStarted("b.iso") }

        fixture.provider.download("b.iso").open()
        await waitUntil { self.phase(b, in: fixture.store) == .completed }
        XCTAssertEqual(phase(a, in: fixture.store), .downloading)
        XCTAssertTrue(isOnDrive("b"))

        fixture.provider.download("a.iso").open()
        await fixture.engine.drain()
        XCTAssertEqual(phase(a, in: fixture.store), .completed)
    }

    func testALocalFileWaitsForItsTurnToo() async throws {
        let fixture = try await makeFixture()
        let a = try request("a", in: fixture.store, on: fixture.drives[0])
        let gate = await holdDrive(with: a, waiting: [], in: fixture)
        let source = try TestFiles.write(root.appendingPathComponent("notes.txt"), size: 4096)
        let file = try LocalFile(url: source)
        let local = UpdateRequest(driveID: fixture.drives[0], driveName: "VENTOY", assignmentID: UUID(),
                                  entryID: "local-file", channelID: "local", title: file.name,
                                  release: file.release, isLocalFile: true)
        await fixture.engine.enqueueManual(local, sourceFile: source, fileName: file.name)
        await waitUntil { self.phase(local, in: fixture.store) == .waitingForDrive }

        gate.open()
        await fixture.engine.drain()
        XCTAssertEqual(phase(local, in: fixture.store), .completed)
        XCTAssertEqual(TestFiles.size(volume().appendingPathComponent("notes.txt")), 4096)
    }

    func testCancellingOneThatWaitsForTheDrivePassesItsPlaceOn() async throws {
        let fixture = try await makeFixture()
        let requests = try ["a", "b", "c"].map { try request($0, in: fixture.store, on: fixture.drives[0]) }
        let gate = await holdDrive(with: requests[0], waiting: Array(requests[1...]), in: fixture)

        fixture.store.cancelOperation(id: requests[1].id)
        // It ends while the drive is still busy with `a`.
        await waitUntil { self.phase(requests[1], in: fixture.store) == .cancelled }
        XCTAssertEqual(gate.waiting, 1)

        gate.open()
        await fixture.engine.drain()
        XCTAssertEqual(requests.map { phase($0, in: fixture.store) }, [.completed, .cancelled, .completed])
        XCTAssertFalse(isOnDrive("b"))
        // The download is kept for a retry, and its hold is given back once.
        XCTAssertEqual(fixture.provider.discarded, ["a.iso", "c.iso"])
        XCTAssertEqual(fixture.provider.unbalancedHolds, [:])
        XCTAssertEqual(fixture.store.history.filter { $0.outcome == .cancelled }.count, 1)
    }

    /// Also shows that the drive's free space is read again for every copy.
    func testTheNextInLineGetsTheDriveAfterAFailure() async throws {
        let fixture = try await makeFixture()
        fixture.writer.availableBytes = 1024
        let a = try request("a", in: fixture.store, on: fixture.drives[0])
        let b = try request("b", in: fixture.store, on: fixture.drives[0])
        let gate = await holdDrive(with: a, waiting: [b], in: fixture)
        fixture.writer.availableBytes = 64 << 30

        gate.open()
        await fixture.engine.drain()
        let failed = fixture.store.operations.first { $0.id == a.id }
        XCTAssertTrue(failed?.errorMessage?.contains("does not have room") == true, failed?.errorMessage ?? "none")
        XCTAssertEqual(phase(b, in: fixture.store), .completed)
        XCTAssertEqual(fixture.provider.discarded, ["b.iso"])
        XCTAssertEqual(fixture.provider.unbalancedHolds, [:])
    }

    func testPauseDoesNothingWhenThereIsNoTransferToPause() async throws {
        let fixture = try await makeFixture()
        let a = try request("a", in: fixture.store, on: fixture.drives[0])
        let b = try request("b", in: fixture.store, on: fixture.drives[0])
        await fixture.engine.enqueue([a])
        await waitUntil { fixture.provider.hasStarted("a.iso") }
        // Queued for a slot: the download manager has nothing to pause.
        await fixture.engine.pause(operationID: a.id)
        XCTAssertEqual(fixture.provider.pausedKeys.count, 1)
        XCTAssertEqual(fixture.store.operations.first?.isPaused, false)

        let gate = fixture.provider.holdDrive(after: "a.iso")
        fixture.provider.download("a.iso").open()
        await waitUntil { gate.waiting == 1 }
        await fixture.engine.enqueue([b])
        fixture.provider.download("b.iso").open()
        await waitUntil { self.phase(b, in: fixture.store) == .waitingForDrive }
        await fixture.engine.pause(operationID: b.id)
        XCTAssertEqual(fixture.provider.pausedKeys.count, 1, "a finished download is not asked to pause")
        XCTAssertEqual(fixture.store.operations.first { $0.id == b.id }?.isPaused, false)

        gate.open()
        await fixture.engine.drain()
        XCTAssertEqual(phase(b, in: fixture.store), .completed)
    }

    // MARK: - What changed during the download

    func testUnpluggingBetweenDownloadAndCopyKeepsTheDownload() async throws {
        let fixture = try await makeFixture()
        let a = try request("a", in: fixture.store, on: fixture.drives[0])
        await fixture.engine.enqueue([a])
        await waitUntil { fixture.provider.hasStarted("a.iso") }
        fixture.store.markDisconnected(volumeUUID: "UUID-VENTOY0")
        fixture.provider.download("a.iso").open()
        await fixture.engine.drain()

        let message = fixture.store.operations.first?.errorMessage ?? ""
        XCTAssertTrue(message.contains("is not connected"), message)
        XCTAssertFalse(isOnDrive("a"))
        XCTAssertEqual(fixture.provider.discarded, [])
        XCTAssertEqual(fixture.provider.unbalancedHolds, [:])
        XCTAssertEqual(fixture.writer.accessBalance, 0)
    }

    /// Records `name` as the drive's installed ISO for `request` and puts a file
    /// of that name in the ISO folder, as a rescan after a copy by hand would.
    private func install(_ name: String, for request: UpdateRequest, in store: AppStore,
                         folder: String = "", size: Int = 16) throws {
        var drive = try XCTUnwrap(store.drive(id: request.driveID))
        let index = try XCTUnwrap(drive.assignments.firstIndex { $0.id == request.assignmentID })
        drive.isoFolder = folder
        drive.assignments[index].installed = InstalledISO(fileName: name, version: .parse("0.9"), placedByApp: true)
        store.updateDrive(drive)
        try TestFiles.write(volume().appendingPathComponent(folder).appendingPathComponent(name), size: size)
    }

    /// A request whose confirmation said it replaces `old`, which is installed.
    private func request(_ name: String, replacing old: String, size: Int = 16,
                         in fixture: Fixture) throws -> UpdateRequest {
        var request = try request(name, in: fixture.store, on: fixture.drives[0])
        try install(old, for: request, in: fixture.store, size: size)
        request.installedFileName = old
        request.replacesFileName = old
        return request
    }

    private func files(in folder: String = "") throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: volume().appendingPathComponent(folder).path).sorted()
    }

    private func message(_ request: UpdateRequest, in fixture: Fixture) -> String {
        fixture.store.operations.first { $0.id == request.id }?.errorMessage ?? "no error"
    }

    func testTheCopyUsesTheFolderOfItsTurnAndKeepsAFileNobodyConfirmed() async throws {
        let fixture = try await makeFixture()
        let a = try request("a", replacing: "before.iso", in: fixture)
        await fixture.engine.enqueue([a])
        await waitUntil { fixture.provider.hasStarted("a.iso") }
        try install("during.iso", for: a, in: fixture.store, folder: "ISOs")
        fixture.provider.download("a.iso").open()
        await fixture.engine.drain()

        XCTAssertEqual(phase(a, in: fixture.store), .completed)
        XCTAssertEqual(try files(in: "ISOs"), ["a.iso", "during.iso"])
        XCTAssertTrue(isOnDrive("before"))
    }

    func testAnUnconfirmedFileIsNotDeletedToMakeRoom() async throws {
        let fixture = try await makeFixture()
        let a = try request("a", replacing: "before.iso", in: fixture)
        await fixture.engine.enqueue([a])
        await waitUntil { fixture.provider.hasStarted("a.iso") }
        try install("during.iso", for: a, in: fixture.store, size: 2 * isoSize)
        fixture.writer.availableBytes = 1024
        fixture.provider.download("a.iso").open()
        await fixture.engine.drain()

        let message = message(a, in: fixture)
        XCTAssertTrue(message.contains("does not have room") && message.contains("during.iso"), message)
        XCTAssertEqual(try files(), ["before.iso", "during.iso"])
    }

    func testAFileThatTookTheNewNameIsNotOverwritten() async throws {
        let fixture = try await makeFixture()
        let a = try request("a", replacing: "before.iso", in: fixture)
        await fixture.engine.enqueue([a])
        await waitUntil { fixture.provider.hasStarted("a.iso") }
        try install("a.iso", for: a, in: fixture.store)
        fixture.provider.download("a.iso").open()
        await fixture.engine.drain()

        let message = message(a, in: fixture)
        XCTAssertTrue(message.contains("is already on"), message)
        XCTAssertEqual(try files(), ["a.iso", "before.iso"])
        XCTAssertEqual(TestFiles.size(volume().appendingPathComponent("a.iso")), 16)
    }

    func testAnISOPinnedDuringTheWaitIsKept() async throws {
        let fixture = try await makeFixture()
        let a = try request("a", in: fixture.store, on: fixture.drives[0])
        let b = try request("b", replacing: "b-old.iso", in: fixture)
        let gate = await holdDrive(with: a, waiting: [b], in: fixture)
        XCTAssertTrue(fixture.store.setUpdatePolicy(.keepAsIs, forAssignment: b.assignmentID, on: b.driveID))
        gate.open()
        await fixture.engine.drain()

        let message = message(b, in: fixture)
        XCTAssertTrue(message.contains("kept as it is"), message)
        XCTAssertEqual(try files(), ["a.iso", "b-old.iso"])
        let assignment = fixture.store.drive(id: b.driveID)?.assignments.first { $0.id == b.assignmentID }
        XCTAssertEqual(assignment?.installed?.fileName, "b-old.iso")
        XCTAssertEqual(fixture.provider.discarded, ["a.iso"], "the download is kept")
        XCTAssertEqual(fixture.provider.unbalancedHolds, [:])
    }

    /// The confirmation said the old version is kept; the drive's setting was
    /// turned off afterwards.
    func testAnISOConfirmedAsKeptIsNotDeleted() async throws {
        let fixture = try await makeFixture()
        var a = try request("a", replacing: "before.iso", in: fixture)
        a.replacesFileName = nil
        fixture.provider.download("a.iso").open()
        await fixture.engine.enqueue([a])
        await fixture.engine.drain()
        XCTAssertEqual(phase(a, in: fixture.store), .completed)
        XCTAssertEqual(try files(), ["a.iso", "before.iso"])
    }

    /// Two channels of one system can resolve to the same ISO.
    func testTwoAssignmentsThatPlaceTheSameFileBothSucceed() async throws {
        let fixture = try await makeFixture()
        let a = try request("a", in: fixture.store, on: fixture.drives[0])
        var b = try request("b", in: fixture.store, on: fixture.drives[0])
        b.release = a.release
        fixture.provider.download("a.iso").open()
        await fixture.engine.enqueue([a, b])
        await fixture.engine.drain()
        XCTAssertEqual([a, b].map { phase($0, in: fixture.store) }, [.completed, .completed])
        XCTAssertEqual(try files(), ["a.iso"])
    }

    func testTheOldISOStaysWhenTheDownloadIsGone() async throws {
        let fixture = try await makeFixture()
        let a = try request("a", in: fixture.store, on: fixture.drives[0])
        let b = try request("b", replacing: "b-old.iso", size: 2 * isoSize, in: fixture)
        let gate = await holdDrive(with: a, waiting: [b], in: fixture)
        fixture.writer.availableBytes = 1024
        try FileManager.default.removeItem(at: root.appendingPathComponent("cache/b.iso"))
        gate.open()
        await fixture.engine.drain()

        let message = message(b, in: fixture)
        XCTAssertTrue(message.contains("could not be read"), message)
        XCTAssertEqual(try files(), ["a.iso", "b-old.iso"])
    }

    /// A resume shows no confirmation, so it is held to the one before the quit.
    func testAResumedDownloadDeletesOnlyWhatWasConfirmed() async throws {
        for keeps in [true, false] {
            let fixture = try await makeFixture()
            var a = try request("a", replacing: "before.iso", in: fixture)
            a.release.sha256 = "abc"
            fixture.store.setRelease(a.release, for: ReleaseKey(entryID: "a", channelID: "main"))
            fixture.provider.download("a.iso").open()
            XCTAssertTrue(fixture.store.resumeInterruptedDownload(InterruptedDownload(
                id: try XCTUnwrap(UpdateEngine.cacheKey(for: a.release)), sourceURL: a.release.isoURL!,
                fileName: "a.iso", sha256: "abc", driveID: a.driveID,
                assignmentID: a.assignmentID, installedFileName: "before.iso",
                replacesFileName: keeps ? nil : "before.iso", confirmedVersion: a.release.version.raw,
                keepsOldVersions: false, keepsReplacedAsPinned: keeps, isoFolder: "")))
            await waitUntil { fixture.store.operations.first?.phase == .completed }
            XCTAssertEqual(try files(), keeps ? ["a.iso", "before.iso"] : ["a.iso"])
            try tearDownWithError()
            try setUpWithError()
        }
    }

    // MARK: - Room that an earlier operation will free

    /// `a` replaces a large ISO with a small one. The others do not fit before.
    private func makeTightFixture(others: [String]) async throws -> (Fixture, UpdateRequest, [UpdateRequest]) {
        let fixture = try await makeFixture()
        let a = try request("a", replacing: "a-old.iso", size: 4 * isoSize, in: fixture)
        let rest = try others.map { try request($0, in: fixture.store, on: fixture.drives[0]) }
        fixture.writer.volumeCapacity = Int64(4 * isoSize + 16 * 1024)
        await fixture.engine.enqueue([a] + rest)
        await waitUntil { ([a] + rest).allSatisfy { fixture.provider.hasStarted("\($0.entryID).iso") } }
        for request in rest.reversed() {
            fixture.provider.download("\(request.entryID).iso").open()
            await waitUntil { self.phase(request, in: fixture.store) == .waitingForDrive }
        }
        return (fixture, a, rest)
    }

    func testOnesShortOfRoomWaitForAnEarlierOneAndThenGoInOrder() async throws {
        let (fixture, a, rest) = try await makeTightFixture(others: ["b", "c"])
        XCTAssertEqual(try files(), ["a-old.iso"])
        fixture.provider.download("a.iso").open()
        await fixture.engine.drain()

        XCTAssertEqual(([a] + rest).map { phase($0, in: fixture.store) }, [.completed, .completed, .completed])
        XCTAssertEqual(try files(), ["a.iso", "b.iso", "c.iso"])
        XCTAssertEqual(fixture.provider.events.suffix(3), ["end a.iso", "end b.iso", "end c.iso"])
        XCTAssertEqual(fixture.provider.unbalancedHolds, [:])
        XCTAssertEqual(fixture.writer.accessBalance, 0)
    }

    func testOneShortOfRoomFailsWhenNoEarlierOneIsLeft() async throws {
        let (fixture, a, rest) = try await makeTightFixture(others: ["b"])
        fixture.store.cancelOperation(id: a.id)
        await fixture.engine.drain()
        XCTAssertEqual(phase(a, in: fixture.store), .cancelled)
        let message = message(rest[0], in: fixture)
        XCTAssertTrue(message.contains("does not have room"), message)
        XCTAssertEqual(try files(), ["a-old.iso"])
        XCTAssertEqual(fixture.provider.unbalancedHolds, [:])
    }

    func testCancellingOneThatWaitsForRoom() async throws {
        let (fixture, a, rest) = try await makeTightFixture(others: ["b"])
        fixture.store.cancelOperation(id: rest[0].id)
        await waitUntil { self.phase(rest[0], in: fixture.store) == .cancelled }
        XCTAssertEqual(phase(a, in: fixture.store)?.isTerminal, false)
        fixture.provider.download("a.iso").open()
        await fixture.engine.drain()
        XCTAssertEqual(phase(a, in: fixture.store), .completed)
        XCTAssertEqual(try files(), ["a.iso"])
        XCTAssertEqual(fixture.provider.unbalancedHolds, [:])
    }

    // MARK: - Quitting

    func testNoCopyStartsOnceTheQuitHasBegun() async throws {
        let fixture = try await makeFixture(driveCount: 2)
        let a = try request("a", in: fixture.store, on: fixture.drives[0])
        let b = try request("b", in: fixture.store, on: fixture.drives[0])
        let other = try request("c", in: fixture.store, on: fixture.drives[1])
        await fixture.engine.enqueue([other])
        let gate = await holdDrive(with: a, waiting: [b], in: fixture)

        await fixture.store.prepareForQuit()
        // Its drive is free, and it is still not given the turn.
        fixture.provider.download("c.iso").open()
        await waitUntil { self.phase(other, in: fixture.store) == .waitingForDrive }
        gate.open()
        await waitUntil { self.phase(a, in: fixture.store) == .completed }

        // Waiting ones can still be cancelled, which lets the engine drain.
        await fixture.engine.cancel(operationID: b.id)
        await fixture.engine.cancel(operationID: other.id)
        await fixture.engine.drain()
        XCTAssertEqual([b, other].map { phase($0, in: fixture.store) }, [.cancelled, .cancelled])
        XCTAssertFalse(isOnDrive("b") || isOnDrive("c", drive: 1))
        XCTAssertEqual(fixture.provider.unbalancedHolds, [:])
    }

    // MARK: - Downloading ahead

    /// Three ISOs on one drive, one after the other: each starts only once the
    /// one before it has given its file back.
    private func assertOneAtATime(room: FakeRoom, sizeBytes: Int64? = 64 * 1024, sha256: String? = nil,
                                  file: StaticString = #filePath, line: UInt = #line) async throws {
        let fixture = try await makeFixture(room: room)
        let names = ["a", "b", "c"]
        let requests = try names.map {
            try request($0, in: fixture.store, on: fixture.drives[0], sha256: sha256, sizeBytes: sizeBytes)
        }
        for name in names { fixture.provider.download("\(name).iso").open() }
        await fixture.engine.enqueue(requests)
        await fixture.engine.drain()

        XCTAssertEqual(requests.map { phase($0, in: fixture.store) }, [.completed, .completed, .completed],
                       file: file, line: line)
        XCTAssertEqual(fixture.provider.events, names.flatMap { ["start \($0).iso", "end \($0).iso"] },
                       file: file, line: line)
    }

    func testLittleFreeSpaceOnTheMacMeansOneAtATime() async throws {
        try await assertOneAtATime(room: FakeRoom(freeBytes: DownloadAhead.freeSpaceMarginBytes + 32 * 1024))
    }

    func testAFullCacheLimitMeansOneAtATime() async throws {
        try await assertOneAtATime(room: FakeRoom(capacityBytes: 100 * 1024))
    }

    func testAnUnknownSizeMeansOneAtATime() async throws {
        try await assertOneAtATime(room: FakeRoom(), sizeBytes: nil)
    }

    func testOneFileForTwoAssignmentsIsNotDownloadedAhead() async throws {
        try await assertOneAtATime(room: FakeRoom(), sha256: "same")
    }

    func testAMissingSizeIsAskedForSoTheNextCanStart() async throws {
        let room = FakeRoom()
        let fixture = try await makeFixture(room: room)
        let requests = try ["a", "b"].map {
            try request($0, in: fixture.store, on: fixture.drives[0], sizeBytes: nil)
        }
        for request in requests { room.setRemoteSize(64 * 1024, for: request.release.isoURL!) }
        await fixture.engine.enqueue(requests)
        await waitUntil { fixture.provider.hasStarted("a.iso") && fixture.provider.hasStarted("b.iso") }
        fixture.provider.download("a.iso").open()
        fixture.provider.download("b.iso").open()
        await fixture.engine.drain()
        XCTAssertEqual(requests.map { phase($0, in: fixture.store) }, [.completed, .completed])
    }

    func testCancellingOneThatHasNotBeenLetThrough() async throws {
        let fixture = try await makeFixture(room: FakeRoom(freeBytes: 0))
        let requests = try ["a", "b", "c"].map { try request($0, in: fixture.store, on: fixture.drives[0]) }
        await fixture.engine.enqueue(requests)
        await waitUntil { fixture.provider.hasStarted("a.iso") }
        fixture.store.cancelOperation(id: requests[1].id)
        await waitUntil { self.phase(requests[1], in: fixture.store) == .cancelled }
        XCTAssertEqual(phase(requests[0], in: fixture.store)?.isTerminal, false)

        for name in ["a", "b", "c"] { fixture.provider.download("\(name).iso").open() }
        await fixture.engine.drain()
        XCTAssertEqual(requests.map { phase($0, in: fixture.store) }, [.completed, .cancelled, .completed])
        XCTAssertEqual(fixture.provider.events, ["start a.iso", "end a.iso", "start c.iso", "end c.iso"])
    }

    // MARK: - Shared ISOs (PRD F47)

    func testASharedISOIsDeletedOnlyAfterItsLastUser() async throws {
        try await assertSharedISOIsDeletedAfterItsLastUser(publishedAs: "shared.iso")
    }

    /// The unpacked ISO is cached under a key of its own, which no claim has.
    func testAnISOFromASharedArchiveIsDeletedOnlyAfterItsLastUser() async throws {
        try await assertSharedISOIsDeletedAfterItsLastUser(publishedAs: "shared.iso.zip")
    }

    private func assertSharedISOIsDeletedAfterItsLastUser(publishedAs fileName: String) async throws {
        let fixture = try await makeFixture(driveCount: 2)
        // The second drive is busy with `a` while the shared ISO waits for it.
        let a = try request("a", in: fixture.store, on: fixture.drives[1])
        let shared = try fixture.drives.map { driveID -> UpdateRequest in
            var request = try request("shared", in: fixture.store, on: driveID)
            request.release.fileName = fileName
            return request
        }
        let gate = fixture.provider.holdDrive(after: "a.iso")
        await fixture.engine.enqueue([a] + shared)
        fixture.provider.download("a.iso").open()
        await waitUntil { gate.waiting == 1 }
        fixture.provider.download("shared.iso").open()
        await waitUntil {
            self.phase(shared[0], in: fixture.store) == .completed
                && self.phase(shared[1], in: fixture.store) == .waitingForDrive
        }
        XCTAssertEqual(fixture.provider.discarded, [])

        gate.open()
        await fixture.engine.drain()
        XCTAssertEqual(phase(shared[1], in: fixture.store), .completed)
        XCTAssertEqual(fixture.provider.discarded, ["a.iso", "shared.iso"])
        XCTAssertEqual(fixture.provider.unbalancedHolds, [:])
    }

    // MARK: - Operation state

    func testALateReportDoesNotMoveAnOperationBack() async throws {
        let (store, _) = try await makeStore(driveCount: 0)
        let id = UUID()
        let late = TransferProgress(completedBytes: 1, totalBytes: 2)
        for phase in [UpdateOperationState.Phase.waitingForDrive, .copying, .finishing, .completed, .cancelled] {
            var operation = UpdateOperationState(id: id, driveID: UUID(), driveName: "Stick",
                                                 assignmentID: UUID(), entryID: "a", channelID: "b",
                                                 title: "A", fileName: "a.iso", version: "1")
            operation.phase = phase
            operation.completedBytes = 7
            store.operations = [operation]
            store.updateOperationProgress(id: id, stage: .downloading, progress: late)
            store.markOperationPaused(id: id, paused: true)
            XCTAssertEqual(store.operations.first, operation, phase.label)
        }
    }

    func testALatePhaseDoesNotReviveAFinishedOperation() async throws {
        let (store, _) = try await makeStore(driveCount: 0)
        for phase in [UpdateOperationState.Phase.completed, .failed("no"), .cancelled] {
            var operation = UpdateOperationState(id: UUID(), driveID: UUID(), driveName: "Stick",
                                                 assignmentID: UUID(), entryID: "a", channelID: "b",
                                                 title: "A", fileName: "a.iso", version: "1")
            operation.phase = phase
            store.operations = [operation]
            store.updateOperationPhase(id: operation.id, phase: .finishing, totalBytes: 9)
            XCTAssertEqual(store.operations.first, operation, phase.label)
            XCTAssertFalse(store.isWritingToDrive(id: operation.driveID))
        }
    }

    func testAReplugLeavesThePartFileOfARunningCopyAlone() async throws {
        let (store, drives) = try await makeStore(driveCount: 1)
        let drive = try XCTUnwrap(store.drive(id: drives[0]))
        let info = VolumeInfo(url: volume(), volumeUUID: drive.volumeUUID, name: "VENTOY0",
                              capacityBytes: 64 << 30, availableBytes: 64 << 30,
                              isReadOnly: false, isRemovable: true)
        let monitor = DriveMonitor(store: store)
        var cleaned: [UUID] = []
        monitor.removePartFiles = { cleaned.append($0.id) }
        var operation = UpdateOperationState(id: UUID(), driveID: drive.id, driveName: "VENTOY0",
                                             assignmentID: UUID(), entryID: "a", channelID: "b",
                                             title: "A", fileName: "a.iso", version: "1")
        operation.phase = .copying
        store.operations = [operation]
        monitor.connect(drive: drive, info: info)
        XCTAssertEqual(cleaned, [])

        operation.phase = .waitingForDrive
        store.operations = [operation]
        monitor.connect(drive: drive, info: info)
        XCTAssertEqual(cleaned, [drive.id])
        monitor.stop()
    }

    /// PRD F25: a replug cleans up `.part` files, but not one being written.
    func testOnlyACopyKeepsPartFilesFromBeingCleanedUp() async throws {
        let (store, _) = try await makeStore(driveCount: 0)
        let driveID = UUID()
        func isWriting(_ phase: UpdateOperationState.Phase) -> Bool {
            var operation = UpdateOperationState(id: UUID(), driveID: driveID, driveName: "Stick",
                                                 assignmentID: UUID(), entryID: "a", channelID: "b",
                                                 title: "A", fileName: "a.iso", version: "1")
            operation.phase = phase
            store.operations = [operation]
            return store.isWritingToDrive(id: driveID)
        }
        XCTAssertTrue(isWriting(.copying))
        XCTAssertTrue(isWriting(.finishing))
        for phase in [UpdateOperationState.Phase.queued, .downloading, .waitingForDrive, .completed] {
            XCTAssertFalse(isWriting(phase), phase.label)
        }
        XCTAssertFalse(store.isWritingToDrive(id: UUID()))
    }
}

/// The cache holds and the quit rule that downloading ahead relies on.
final class DownloadHoldTests: XCTestCase {
    private var root: URL!
    private var locations: CacheLocations!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("IsotopeHoldTests-\(UUID().uuidString)")
        locations = CacheLocations(root: root)
        try locations.ensureDirectoriesExist()
        GatedServer.current = GatedServer()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeManager(maxConcurrent: Int,
                             extractor: ArchiveExtracting = DittoArchiveExtractor()) -> DownloadManager {
        DownloadManager(cache: ISOCache(locations: locations), locations: locations,
                        hashing: CryptoKitHashing(), extractor: extractor, maxConcurrent: maxConcurrent,
                        sessionConfiguration: GatedServer.configuration, probesMirrors: false)
    }

    private func request(_ name: String) -> ISORequest {
        ISORequest(sourceURL: URL(string: "https://\(GatedServer.host)/\(name)")!, fileName: name)
    }

    private func waitForStart(count: Int) async {
        await waitUntil { GatedServer.current.started.count >= count }
    }

    func testAnAdoptedFileIsHeldBeforeAnythingCanEvictIt() async throws {
        let cache = ISOCache(locations: locations, capacityBytes: 1024)
        func adopt(_ key: String) async throws -> URL {
            let source = try TestFiles.write(root.appendingPathComponent("scratch-\(key)"), size: 1024)
            let artifact = try await cache.adopt(fileAt: source, key: key, fileName: "\(key).iso", sha256: key,
                                                 sourceURL: nil, holds: 1)
            return await cache.fileURL(artifact)
        }
        let first = try await adopt("a")
        // Over the limit: without its hold, `a` is the one that goes.
        let second = try await adopt("b")
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))

        // A hit is held in the same way.
        let hit = await cache.holdHit(sourceURL: nil, sha256: "a", isArchive: false)
        XCTAssertEqual(hit?.key, "a")
        await cache.release(key: "a")
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        await cache.release(key: "a")
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path), "one release per hold, then the limit applies")
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
    }

    private func waitForCallers(_ count: Int, of iso: ISORequest, in manager: DownloadManager) async throws {
        let deadline = Date().addingTimeInterval(5)
        while await manager.callers[iso.cacheKey] != count {
            guard Date() < deadline else { return XCTFail("the second caller never joined") }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    func testALoweredLimitIsReachedAsTransfersEnd() async throws {
        let manager = makeManager(maxConcurrent: 2)
        let requests = ["a.iso", "b.iso", "c.iso"].map(request)
        let running = requests[..<2].map { iso in Task { try await manager.ensureLocalISO(iso) { _, _ in } } }
        await waitForStart(count: 2)
        let queued = Task { try await manager.ensureLocalISO(requests[2]) { _, _ in } }
        try await waitForQueue(1, in: manager)

        await manager.setMaxConcurrent(1)
        await manager.cancel(cacheKey: requests[0].cacheKey)
        _ = await running[0].result
        // Passed on, the slot would still be counted.
        let count = await manager.runningCount
        XCTAssertEqual(count, 1)

        GatedServer.current.gate.open()
        _ = try await running[1].value
        _ = try await queued.value
        XCTAssertEqual(GatedServer.current.started.last, "c.iso")
    }

    private func waitForQueue(_ count: Int, in manager: DownloadManager) async throws {
        let deadline = Date().addingTimeInterval(5)
        while await manager.queuedCount != count {
            guard Date() < deadline else { return XCTFail("nothing joined the queue") }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    func testEveryCallerSharingADownloadHasItsOwnHold() async throws {
        let manager = makeManager(maxConcurrent: 2)
        let iso = request("shared.iso")
        let first = Task { try await manager.ensureLocalISO(iso) { _, _ in } }
        await waitForStart(count: 1)
        let second = Task { try await manager.ensureLocalISO(iso) { _, _ in } }
        try await waitForCallers(2, of: iso, in: manager)
        GatedServer.current.gate.open()
        let local = try await first.value
        _ = try await second.value
        XCTAssertEqual(GatedServer.current.started, ["shared.iso"])

        let kept = await manager.endUse(cacheKey: local.cacheKey, discard: true)
        XCTAssertEqual(kept, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: local.url.path))
        let freed = await manager.endUse(cacheKey: local.cacheKey, discard: true)
        XCTAssertEqual(freed, Int64(GatedServer.totalBytes))
    }

    // MARK: - One of several operations sharing a download (PRD F92)

    private struct Shared {
        let manager: DownloadManager
        let key: String
        let ids = [UUID(), UUID()]
        var runs: [Task<LocalISO, Error>] = []
        func cancel(_ index: Int) async { await manager.cancel(cacheKey: key, operationID: ids[index]) }
        func pause(_ index: Int) async -> Bool { await manager.pause(cacheKey: key, operationID: ids[index]) }
        func resume(_ index: Int) async { await manager.resume(cacheKey: key, operationID: ids[index]) }
    }

    private func shareDownload(of name: String = "shared.iso", maxConcurrent: Int = 2,
                               extractor: ArchiveExtracting = DittoArchiveExtractor()) async throws -> Shared {
        let manager = makeManager(maxConcurrent: maxConcurrent, extractor: extractor)
        var iso = request(name)
        var shared = Shared(manager: manager, key: iso.cacheKey)
        for (index, id) in shared.ids.enumerated() {
            iso.operationID = id
            iso.context = DownloadContext(driveID: id, driveName: "drive \(index)", entryID: "e", channelID: "c",
                                          assignmentID: id)
            shared.runs.append(Task { [iso] in try await manager.ensureLocalISO(iso) { _, _ in } })
            if index == 0 { await waitForStart(count: 1) }
            try await waitForCallers(index + 1, of: iso, in: manager)
        }
        return shared
    }

    private func assertCancelled(_ run: Task<LocalISO, Error>, line: UInt = #line) async {
        do {
            _ = try await run.value
            XCTFail("it was not cancelled", line: line)
        } catch { XCTAssertEqual(error as? DownloadError, .cancelled, line: line) }
    }

    /// One hold, so one release lets it go.
    private func assertOneHold(on local: LocalISO, in manager: DownloadManager, line: UInt = #line) async {
        let freed = await manager.endUse(cacheKey: local.cacheKey, discard: true)
        XCTAssertEqual(freed, Int64(GatedServer.totalBytes), line: line)
    }

    func testCancellingOneOfTwoLeavesTheDownloadToTheOther() async throws {
        let shared = try await shareDownload()
        await shared.cancel(0)
        await assertCancelled(shared.runs[0])
        GatedServer.current.gate.open()
        let local = try await shared.runs[1].value
        XCTAssertEqual(GatedServer.current.started, ["shared.iso"])
        await assertOneHold(on: local, in: shared.manager)
    }

    func testPausingOneOfTwoHoldsOnlyThatOne() async throws {
        let shared = try await shareDownload()
        let paused = await shared.pause(0)
        XCTAssertTrue(paused)
        GatedServer.current.gate.open()
        let local = try await shared.runs[1].value
        let kept = await shared.manager.endUse(cacheKey: local.cacheKey, discard: true)
        XCTAssertEqual(kept, 0, "the paused one still needs it")

        await shared.resume(0)
        let same = try await shared.runs[0].value
        XCTAssertEqual(same.url, local.url)
        XCTAssertEqual(GatedServer.current.started, ["shared.iso"])
        await assertOneHold(on: same, in: shared.manager)
    }

    func testCancellingAPausedOneWhoseDownloadIsDoneFreesTheFile() async throws {
        let shared = try await shareDownload()
        _ = await shared.pause(0)
        GatedServer.current.gate.open()
        let local = try await shared.runs[1].value
        await shared.cancel(0)
        await assertCancelled(shared.runs[0])
        await assertOneHold(on: local, in: shared.manager)
    }

    func testCancellingBothStopsTheDownload() async throws {
        let shared = try await shareDownload()
        await shared.cancel(0)
        await shared.cancel(1)
        for run in shared.runs { await assertCancelled(run) }
        let running = await shared.manager.runningCount
        XCTAssertEqual(running, 0)
    }

    func testTheTransferStopsWhenOnlyPausedOnesAreLeft() async throws {
        let shared = try await shareDownload()
        _ = await shared.pause(0)
        var running = await shared.manager.runningCount
        XCTAssertEqual(running, 1)
        await shared.cancel(1)
        await assertCancelled(shared.runs[1])
        try await waitUntilIdle(shared.manager)

        GatedServer.current.gate.open()
        await shared.resume(0)
        _ = try await shared.runs[0].value
        running = await shared.manager.runningCount
        XCTAssertEqual(running, 0)
    }

    func testJoiningAPausedDownloadCarriesItOn() async throws {
        let shared = try await shareDownload()
        _ = await shared.pause(0)
        _ = await shared.pause(1)
        try await waitUntilIdle(shared.manager)
        GatedServer.current.gate.open()
        var iso = request("shared.iso")
        iso.operationID = UUID()
        _ = try await shared.manager.ensureLocalISO(iso) { _, _ in }
        for index in 0...1 {
            await shared.resume(index)
            _ = try await shared.runs[index].value
        }
    }

    func testAQuitOffersTheDownloadToTheDriveThatStillWantsIt() async throws {
        let shared = try await shareDownload()
        await shared.cancel(0)
        await shared.manager.suspendForQuit()
        XCTAssertEqual(try offeredDriveNames(), ["drive 1"])
    }

    /// What a relaunch would offer.
    private func offeredDriveNames() throws -> [String?] {
        try XCTUnwrap(JSONStore.load([InterruptedDownload].self, from: locations.resumeManifest)).map(\.driveName)
    }

    func testTheOfferOfAPausedDownloadPassesToTheDriveThatStillWantsIt() async throws {
        let shared = try await shareDownload()
        _ = await shared.pause(0)
        _ = await shared.pause(1)
        try await waitUntilIdle(shared.manager)
        XCTAssertEqual(try offeredDriveNames(), ["drive 0"])
        await shared.cancel(0)
        await assertCancelled(shared.runs[0])
        XCTAssertEqual(try offeredDriveNames(), ["drive 1"])
        await shared.cancel(1)
        await assertCancelled(shared.runs[1])
    }

    func testCancellingThePausedLastOneWhileItUnpacksEndsItsWait() async throws {
        let extractor = GatedExtractor()
        let shared = try await shareDownload(of: "shared.iso.zip", extractor: extractor)
        _ = await shared.pause(0)
        GatedServer.current.gate.open()
        await waitUntil { extractor.hasStarted }
        await shared.cancel(1)
        await assertCancelled(shared.runs[1])
        await shared.cancel(0)
        extractor.release()
        let ended = expectation(description: "the wait of the cancelled one ends")
        let run = shared.runs[0]
        Task { _ = await run.result; ended.fulfill() }
        await fulfillment(of: [ended], timeout: 5)
    }

    func testADriveThatJoinsWhileTheLastOneIsBeingCancelledGetsItsOwnDownload() async throws {
        let transport = ScriptedTransport(folder: root)
        let stopping = TestGate()
        transport.set(beforeHandingOver: { await stopping.wait() })
        transport.script("shared.iso", [.hold(at: 5), .deliver])
        let manager = DownloadManager(cache: ISOCache(locations: locations), locations: locations,
                                      hashing: CryptoKitHashing(), transport: transport, probesMirrors: false)
        var iso = request("shared.iso")
        let first = UUID()
        iso.operationID = first
        let cancelled = Task { [iso] in try await manager.ensureLocalISO(iso) { _, _ in } }
        await waitUntil { transport.starts("shared.iso").count == 1 }
        await manager.cancel(cacheKey: iso.cacheKey, operationID: first)
        iso.operationID = UUID()
        let joined = Task { [iso] in try await manager.ensureLocalISO(iso) { _, _ in } }
        let deadline = Date().addingTimeInterval(5)
        while await manager.callsWaitingForAnEnd == 0 {
            guard Date() < deadline else { stopping.open(); return XCTFail("the second call never came") }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        stopping.open()
        await assertCancelled(cancelled)
        _ = try await joined.value
        XCTAssertEqual(transport.starts("shared.iso").count, 2)
    }

    func testAQueuedDownloadThatOnlyPausedOnesWantDoesNotStart() async throws {
        // The server refuses the partial file, so the download queues for a fresh start.
        let transport = RefusingTransport()
        let manager = DownloadManager(cache: ISOCache(locations: locations), locations: locations,
                                      hashing: CryptoKitHashing(), maxConcurrent: 1,
                                      transport: transport, probesMirrors: false)
        var iso = request("shared.iso")
        try Data("partial".utf8).write(to: locations.resume.appendingPathComponent("\(iso.cacheKey).resume"))
        let ids = [UUID(), UUID()]
        var runs: [Task<LocalISO, Error>] = []
        for (index, id) in ids.enumerated() {
            iso.operationID = id
            runs.append(Task { [iso] in try await manager.ensureLocalISO(iso) { _, _ in } })
            if index == 0 { await waitUntil { transport.starts.count == 1 } }
            try await waitForCallers(index + 1, of: iso, in: manager)
        }
        let paused = await manager.pause(cacheKey: iso.cacheKey, operationID: ids[0])
        XCTAssertTrue(paused)
        let other = Task { [other = request("other.iso")] in try await manager.ensureLocalISO(other) { _, _ in } }
        try await waitForQueue(1, in: manager)
        transport.refuseFirst()                      // `other` gets the slot, `shared` queues
        await waitUntil { transport.starts.count == 2 }
        try await waitForQueue(1, in: manager)
        await manager.cancel(cacheKey: iso.cacheKey, operationID: ids[1])
        await assertCancelled(runs[1])
        await manager.cancel(cacheKey: request("other.iso").cacheKey)
        _ = await other.result
        try await waitUntilIdle(manager)
        XCTAssertEqual(transport.starts.count, 2, "nobody wants it now")

        await manager.resume(cacheKey: iso.cacheKey, operationID: ids[0])
        await waitUntil { transport.starts.count == 3 }
        XCTAssertEqual(transport.starts.count, 3)
        await manager.cancel(cacheKey: iso.cacheKey, operationID: ids[0])
        await assertCancelled(runs[0])
    }

    /// Two drives share a download whose first server refuses. `inBetween` runs
    /// after the refusal, before the next server is asked.
    private func refuseTheFirstServer(
        pausingFirst: Bool,
        inBetween: (DownloadManager, String, [UUID]) async -> Void
    ) async throws -> (transport: RefusingTransport, manager: DownloadManager, key: String, ids: [UUID],
                       runs: [Task<LocalISO, Error>]) {
        let transport = RefusingTransport(), refused = TestGate()
        let manager = DownloadManager(
            cache: ISOCache(locations: locations), locations: locations, hashing: CryptoKitHashing(),
            transport: transport, beforeNextSource: { await refused.wait() },
            prober: FakeProber { urls in
                urls.map { MirrorProbeResult(url: $0, statusCode: 206, contentRangeTotal: 1 << 20,
                                             bytesReceived: 1 << 20, elapsed: 1) }
            })
        var iso = request("shared.iso")
        iso.alternateURLs = [URL(string: "https://mirror.test/shared.iso")!]
        let ids = [UUID(), UUID()]
        var runs: [Task<LocalISO, Error>] = []
        for (index, id) in ids.enumerated() {
            iso.operationID = id
            runs.append(Task { [iso] in try await manager.ensureLocalISO(iso) { _, _ in } })
            if index == 0 { await waitUntil { transport.starts.count == 1 } }
            try await waitForCallers(index + 1, of: iso, in: manager)
        }
        if pausingFirst {
            let paused = await manager.pause(cacheKey: iso.cacheKey, operationID: ids[0])
            XCTAssertTrue(paused)
        }
        transport.refuseFirst()
        await waitUntil { refused.waiting == 1 }
        await inBetween(manager, iso.cacheKey, ids)
        refused.open()
        return (transport, manager, iso.cacheKey, ids, runs)
    }

    func testNoServerIsAskedForADownloadCancelledBetweenTwoServers() async throws {
        let shared = try await refuseTheFirstServer(pausingFirst: false) { manager, key, ids in
            // No transfer to stop, so the row shows no pause that isn't one.
            let paused = await manager.pause(cacheKey: key, operationID: ids[0])
            XCTAssertFalse(paused)
            for id in ids { await manager.cancel(cacheKey: key, operationID: id) }
        }
        let ended = expectation(description: "both calls end")
        Task { for run in shared.runs { _ = await run.result }; ended.fulfill() }
        await fulfillment(of: [ended], timeout: 5)
        XCTAssertEqual(shared.transport.starts.count, 1)
        guard shared.transport.starts.count == 1 else { return }
        for run in shared.runs { await assertCancelled(run) }
    }

    func testNoServerIsAskedForAPausedDriveWhenTheOtherLeavesBetweenTwoServers() async throws {
        let shared = try await refuseTheFirstServer(pausingFirst: true) { manager, key, ids in
            await manager.cancel(cacheKey: key, operationID: ids[1])
        }
        await assertCancelled(shared.runs[1])
        try await waitUntilIdle(shared.manager)
        XCTAssertEqual(shared.transport.starts.count, 1, "the only one left has paused it")

        await shared.manager.resume(cacheKey: shared.key, operationID: shared.ids[0])
        await waitUntil { shared.transport.starts.count == 2 }
        await shared.manager.cancel(cacheKey: shared.key, operationID: shared.ids[0])
        await assertCancelled(shared.runs[0])
    }

    func testACancelThatComesBeforeTheCallIsNotLost() async throws {
        let manager = makeManager(maxConcurrent: 2)
        GatedServer.current.gate.open()
        var iso = request("early.iso")
        let id = UUID()
        iso.operationID = id
        await manager.cancel(cacheKey: iso.cacheKey, operationID: id)
        await assertCancelled(Task { [iso] in try await manager.ensureLocalISO(iso) { _, _ in } })
        XCTAssertEqual(GatedServer.current.started, [])
    }

    private func waitUntilIdle(_ manager: DownloadManager) async throws {
        let deadline = Date().addingTimeInterval(5)
        while await manager.runningCount != 0 {
            guard Date() < deadline else { return XCTFail("the transfer did not stop") }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    func testTheSizeLookupBelievesOnlyAFile() async throws {
        let url = URL(string: "https://example.test/a.iso")!
        func size(_ status: Int, _ headers: [String: String]) async -> Int64? {
            let response = HTTPResponse(url: url, statusCode: status, headers: headers)
            return await DownloadHeadroom.live(cache: ISOCache(locations: locations), folder: root,
                                               head: { _ in response }).remoteSize(url)
        }
        let file = await size(200, ["Content-Length": "4096", "Content-Type": "application/octet-stream"])
        XCTAssertEqual(file, 4096)
        let noTotal = await size(206, ["Content-Length": "1", "Content-Range": "bytes 0-0/*"])
        XCTAssertNil(noTotal)
        let headRefused = await size(405, ["Content-Length": "4096"])
        XCTAssertNil(headRefused)
        let page = await size(200, ["Content-Length": "4096", "Content-Type": "text/html; charset=utf-8"])
        XCTAssertNil(page)
        let refusal = await size(403, ["Content-Length": "4096"])
        XCTAssertNil(refusal)
    }

    func testNoSlotIsGrantedOnceTheQuitHasBegun() async throws {
        let manager = makeManager(maxConcurrent: 1)
        let first = request("running.iso")
        let second = request("queued.iso")
        let firstRun = Task { try await manager.ensureLocalISO(first) { _, _ in } }
        await waitForStart(count: 1)
        let secondRun = Task { try await manager.ensureLocalISO(second) { _, _ in } }
        // Nothing of it is running, so there is nothing to pause.
        let paused = await manager.pause(cacheKey: second.cacheKey)
        XCTAssertFalse(paused)

        await manager.suspendForQuit()
        await manager.setMaxConcurrent(4)
        // Ending the parked download gives its slot back for certain.
        await manager.cancel(cacheKey: first.cacheKey)
        _ = await firstRun.result
        let third = request("late.iso")
        let thirdRun = Task { try await manager.ensureLocalISO(third) { _, _ in } }
        for (key, run) in [(second.cacheKey, secondRun), (third.cacheKey, thirdRun)] {
            // A cancel that arrives before the call has registered does nothing.
            let cancelling = Task {
                while !Task.isCancelled {
                    await manager.cancel(cacheKey: key)
                    await Task.yield()
                }
            }
            _ = await run.result
            cancelling.cancel()
        }
        XCTAssertEqual(GatedServer.current.started, ["running.iso"])
    }
}
