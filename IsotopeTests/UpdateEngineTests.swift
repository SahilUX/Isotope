import IsotopeCore
import XCTest
@testable import Isotope

/// Phase 4 pipeline, entirely offline: the download provider and the volume
/// metadata are injected, but the copy, rename and delete run against a real
/// temporary directory standing in for the USB stick (DESIGN §4.5).
@MainActor
final class UpdateEngineTests: XCTestCase {
    private var root: URL!
    private var volume: URL!
    private var cacheDir: URL!
    /// A private defaults suite, so no test here reads or writes the installed
    /// app's real preferences (a hosted run shares its domain).
    private var defaultsName: String!

    private var settings: AppSettings {
        AppSettings(defaults: UserDefaults(suiteName: defaultsName)!)
    }

    override func setUpWithError() throws {
        defaultsName = "IsotopeUpdateTests-\(UUID().uuidString)"
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("IsotopeUpdateTests-\(UUID().uuidString)")
        volume = root.appendingPathComponent("VENTOY", isDirectory: true)
        cacheDir = root.appendingPathComponent("cache", isDirectory: true)
        try FileManager.default.createDirectory(at: volume, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        UserDefaults.standard.removePersistentDomain(forName: defaultsName)
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Fixture

    private struct Fixture {
        var store: AppStore
        var engine: UpdateEngine
        var provider: FakeISOProvider
        var writer: FakeDriveWriter
        var driveID: UUID
        var assignmentID: UUID
        var release: Release
    }

    private func makeFixture(installed: InstalledISO? = nil,
                             keepOldVersions: Bool = false,
                             sha256: String? = "abc123",
                             availableBytes: Int64 = 64 << 30,
                             isoSize: Int = 256 * 1024,
                             installedSize: Int = 64 * 1024,
                             provider behaviour: FakeISOProvider.Behaviour? = nil) async throws -> Fixture {
        let store = AppStore(locations: StoreLocations(root: root.appendingPathComponent("state")),
                             catalogResourceURL: nil, settings: settings)
        let volumePath = volume.path
        store.driveProbe = DriveProbe(
            info: { url in
                VolumeInfo(url: url, volumeUUID: "UUID-A", name: "VENTOY",
                           capacityBytes: 64 << 30, availableBytes: availableBytes,
                           isReadOnly: false, isRemovable: true)
            },
            bookmark: { _ in Data(volumePath.utf8) },
            listISOs: TestFiles.isoNames)

        await store.loadAtLaunch()
        store.addCustomEntry(CatalogEntry(
            id: "ubuntu", name: "Ubuntu Desktop", kind: .linux, channels: [
                Channel(id: "lts", name: "LTS",
                        provider: .checksumFile(url: URL(string: "https://example.test/SHA256SUMS")!,
                                                filePattern: #"ubuntu-(\d+\.\d+(?:\.\d+)?)-desktop-amd64\.iso"#))
            ], isBuiltIn: false))

        let drive = try store.registerDrive(at: volume)
        store.setKeepOldVersions(keepOldVersions, for: drive.id)
        guard let assignment = store.addAssignment(entryID: "ubuntu", channelID: "lts", to: drive.id)
        else { throw XCTSkip("assignment could not be created") }
        if let installed {
            var updated = store.drive(id: drive.id)!
            updated.assignments[0].installed = installed
            store.updateDrive(updated)
            try TestFiles.write(volume.appendingPathComponent(installed.fileName), size: installedSize)
        }

        let release = Release(version: .parse("24.04.4")!,
                              isoURL: URL(string: "https://example.test/ubuntu-24.04.4-desktop-amd64.iso"),
                              fileName: "ubuntu-24.04.4-desktop-amd64.iso",
                              sha256: sha256, sizeBytes: Int64(isoSize))
        store.setRelease(release, for: ReleaseKey(entryID: "ubuntu", channelID: "lts"))

        let cached = try TestFiles.write(cacheDir.appendingPathComponent("ubuntu-24.04.4-desktop-amd64.iso"),
                                          size: isoSize)
        let provider = FakeISOProvider(behaviour: behaviour ?? .file(cached))
        let writer = FakeDriveWriter(availableBytes: availableBytes)
        let engine = UpdateEngine(store: store, downloads: provider, drives: writer)
        store.updateEngine = engine
        let recorder = RecordingNotificationService()
        store.notifications = recorder

        return Fixture(store: store, engine: engine, provider: provider, writer: writer,
                       driveID: drive.id, assignmentID: assignment.id, release: release)
    }

    private func run(_ fixture: Fixture, keepReplacedAsPinned: Bool = false,
                     onceConfirmed change: () -> Void = {}) async {
        // What the confirmation would have shown.
        let item = fixture.store.updatePlan(driveID: fixture.driveID, assignmentIDs: [fixture.assignmentID])
            .items.first
        let request = UpdateRequest(driveID: fixture.driveID, driveName: "VENTOY",
                                    assignmentID: fixture.assignmentID, entryID: "ubuntu",
                                    channelID: "lts", title: "Ubuntu Desktop · LTS",
                                    release: fixture.release,
                                    installedFileName: item?.installedFileName,
                                    replacesFileName: item?.replacesFileName,
                                    replacesHeld: item?.nameHolder?.held ?? [],
                                    keepReplacedAsPinned: keepReplacedAsPinned)
        change()
        await fixture.engine.enqueue([request])
        await fixture.engine.drain()
    }

    private func copyLocal(_ source: URL, fixture: Fixture) async throws {
        let file = try LocalFile(url: source)
        let request = UpdateRequest(driveID: fixture.driveID, driveName: "VENTOY",
                                    assignmentID: UUID(), entryID: "local-file", channelID: "local",
                                    title: file.name, release: file.release, isLocalFile: true)
        await fixture.engine.enqueueManual(request, sourceFile: source, fileName: file.name)
        await fixture.engine.drain()
    }

    func testLocalCopyKeepsSourceAndTrackedImageWithoutDownloading() async throws {
        let installed = InstalledISO(fileName: "existing.iso", version: .parse("1"), placedByApp: true)
        let fixture = try await makeFixture(installed: installed)
        fixture.store.settings.trashManualSourceAfterPlacement = true
        let source = try TestFiles.write(root.appendingPathComponent("notes.txt"), size: 4096)
        let original = try Data(contentsOf: source)
        try await copyLocal(source, fixture: fixture)
        XCTAssertEqual(try Data(contentsOf: source), original)
        XCTAssertEqual(try Data(contentsOf: volume.appendingPathComponent("notes.txt")), original)
        XCTAssertTrue(FileManager.default.fileExists(atPath: volume.appendingPathComponent("existing.iso").path))
        XCTAssertEqual(fixture.store.drive(id: fixture.driveID)?.assignments.first?.installed, installed)
        XCTAssertTrue(fixture.provider.requests.isEmpty)
        XCTAssertEqual(fixture.store.operations.first?.phase, .completed)
    }

    func testLocalCopyRefusesExistingDestinationAndPreservesBothFiles() async throws {
        let fixture = try await makeFixture()
        let source = try TestFiles.write(root.appendingPathComponent("notes.txt"), size: 4096)
        let destination = try TestFiles.write(volume.appendingPathComponent("notes.txt"), size: 32)
        let original = try Data(contentsOf: destination)
        try await copyLocal(source, fixture: fixture)
        XCTAssertEqual(try Data(contentsOf: destination), original)
        XCTAssertEqual(TestFiles.size(source), 4096)
        XCTAssertTrue(fixture.store.operations.first?.errorMessage?.contains("already exists") == true)
    }

    func testLocalCopySupportsEmptyFiles() async throws {
        let fixture = try await makeFixture()
        let source = root.appendingPathComponent("empty.txt")
        try Data().write(to: source)
        try await copyLocal(source, fixture: fixture)
        XCTAssertEqual(TestFiles.size(volume.appendingPathComponent("empty.txt")), 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(fixture.store.operations.first?.phase, .completed)
    }

    // MARK: - Replacing a file that shares the new name (PRD F61)

    func testAnISOCanReplaceAFileOfTheSameNameOnAFullDrive() async throws {
        // The reported case: a Ventoy stick with 589 MB free holding an 8.47 GB
        // Windows ISO, asked to place the same media again under the same name.
        // The bytes it is about to reclaim are the very bytes it needs.
        let installed = InstalledISO(fileName: "ubuntu-24.04.4-desktop-amd64.iso",
                                     version: .parse("24.04.4"), placedByApp: true)
        let fixture = try await makeFixture(installed: installed,
                                            availableBytes: 200 * 1024,   // not enough on its own
                                            isoSize: 256 * 1024,
                                            installedSize: 256 * 1024)    // but this is coming back
        await run(fixture)

        let placed = volume.appendingPathComponent("ubuntu-24.04.4-desktop-amd64.iso")
        XCTAssertTrue(FileManager.default.fileExists(atPath: placed.path))
        XCTAssertEqual(TestFiles.size(placed), 256 * 1024)
        // It succeeded, so nothing complained about room.
        XCTAssertEqual(fixture.store.history.first?.outcome, .succeeded)
        XCTAssertFalse(fixture.store.history.contains { $0.message?.contains("does not have room") == true })
        // Nothing is reported as "replaced": the file kept its name.
        XCTAssertNil(fixture.store.history.first?.message.flatMap { $0.contains("replaced") ? $0 : nil })
        // And no half-written leftovers.
        let listing = try FileManager.default.contentsOfDirectory(atPath: volume.path)
        XCTAssertFalse(listing.contains { DownloadArtifact.isPartFileName($0) })
    }

    func testADriveThatIsGenuinelyTooSmallStillSaysSo() async throws {
        // The other half of the fix: reclaiming the replaced file must not turn
        // a real shortfall into a false pass.
        let installed = InstalledISO(fileName: "ubuntu-24.04.4-desktop-amd64.iso",
                                     version: .parse("24.04.4"), placedByApp: true)
        let fixture = try await makeFixture(installed: installed,
                                            availableBytes: 8 * 1024,
                                            isoSize: 512 * 1024,
                                            installedSize: 16 * 1024)
        await run(fixture)

        XCTAssertEqual(fixture.store.history.first?.outcome, .failed)
        XCTAssertTrue(fixture.store.history.first?.message?.contains("does not have room") == true,
                      fixture.store.history.first?.message ?? "no message")
        // The old file is left alone when the copy was never attempted.
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: volume.appendingPathComponent(installed.fileName).path))
    }

    func testKeepingOldVersionsStillReservesRoomForBoth() async throws {
        // PRD F6: the user asked to keep what is there, so its bytes are not
        // Isotope's to spend — even when the incoming file shares its name.
        let installed = InstalledISO(fileName: "ubuntu-24.04.3-desktop-amd64.iso",
                                     version: .parse("24.04.3"), placedByApp: true)
        let fixture = try await makeFixture(installed: installed, keepOldVersions: true,
                                            availableBytes: 200 * 1024,
                                            isoSize: 256 * 1024,
                                            installedSize: 256 * 1024)
        await run(fixture)

        XCTAssertEqual(fixture.store.history.first?.outcome, .failed)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: volume.appendingPathComponent(installed.fileName).path))
    }

    // MARK: - Happy path

    func testHappyPathCopiesRenamesAndRecordsTheAssignment() async throws {
        let fixture = try await makeFixture()
        await run(fixture)

        let placed = volume.appendingPathComponent("ubuntu-24.04.4-desktop-amd64.iso")
        XCTAssertTrue(FileManager.default.fileExists(atPath: placed.path))
        XCTAssertEqual(TestFiles.size(placed), 256 * 1024)
        // No `.part` leftovers (PRD F25).
        let listing = try FileManager.default.contentsOfDirectory(atPath: volume.path)
        XCTAssertFalse(listing.contains { DownloadArtifact.isPartFileName($0) })

        let assignment = fixture.store.drive(id: fixture.driveID)!.assignments[0]
        XCTAssertEqual(assignment.installed?.fileName, "ubuntu-24.04.4-desktop-amd64.iso")
        XCTAssertEqual(assignment.installed?.version?.raw, "24.04.4")
        XCTAssertEqual(assignment.installed?.placedByApp, true)
        XCTAssertEqual(fixture.store.staleness(of: assignment), .upToDate)

        // PRD F23/F24: the in-flight flag is released and history is written.
        XCTAssertFalse(fixture.store.drivesWithOperationsInFlight.contains(fixture.driveID))
        XCTAssertEqual(fixture.store.history.first?.outcome, .succeeded)
        XCTAssertEqual(fixture.store.operations.first?.phase, .completed)
        // The cache hold is balanced so eviction can proceed.
        XCTAssertEqual(fixture.provider.endedKeys.count, 1)
        XCTAssertEqual(fixture.writer.accessBalance, 0)
    }

    func testReplacingAnOldISODeletesExactlyThatFile() async throws {
        let fixture = try await makeFixture(installed: InstalledISO(fileName: "ubuntu-24.04.1-desktop-amd64.iso",
                                                              version: .parse("24.04.1"),
                                                              placedByApp: true))
        // A file Isotope never placed must survive untouched (PRD F22).
        try TestFiles.write(volume.appendingPathComponent("someones-other.iso"), size: 1024)
        await run(fixture)

        XCTAssertFalse(FileManager.default.fileExists(
            atPath: volume.appendingPathComponent("ubuntu-24.04.1-desktop-amd64.iso").path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: volume.appendingPathComponent("ubuntu-24.04.4-desktop-amd64.iso").path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: volume.appendingPathComponent("someones-other.iso").path))
        XCTAssertEqual(fixture.store.history.first?.message?.contains("replaced ubuntu-24.04.1"), true)
    }

    func testKeepOldVersionsLeavesThePreviousISOInPlace() async throws {
        let fixture = try await makeFixture(installed: InstalledISO(fileName: "ubuntu-24.04.1-desktop-amd64.iso",
                                                              version: .parse("24.04.1"),
                                                              placedByApp: true),
                                       keepOldVersions: true)
        await run(fixture)

        XCTAssertTrue(FileManager.default.fileExists(
            atPath: volume.appendingPathComponent("ubuntu-24.04.1-desktop-amd64.iso").path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: volume.appendingPathComponent("ubuntu-24.04.4-desktop-amd64.iso").path))
    }

    /// Two files can't have one name, so "keep" can only be honoured by not
    /// starting. Found before the download, whatever the setting is by then.
    func testAKeptOldISOWithTheNewNameIsRefusedBeforeTheDownload() async throws {
        let name = "ubuntu-24.04.4-desktop-amd64.iso"
        for turnedOffSince in [false, true] {
            let fixture = try await makeFixture(installed: InstalledISO(fileName: name, version: .parse("24.04.1"),
                                                                        placedByApp: true),
                                                keepOldVersions: true)
            let old = try Data(contentsOf: volume.appendingPathComponent(name))
            await run(fixture) {
                if turnedOffSince { fixture.store.setKeepOldVersions(false, for: fixture.driveID) }
            }

            let message = fixture.store.operations.first?.errorMessage ?? "no error"
            XCTAssertTrue(message.contains("nothing was replaced"), message)
            XCTAssertEqual(fixture.provider.requests.count, 0)
            XCTAssertEqual(try Data(contentsOf: volume.appendingPathComponent(name)), old)
            XCTAssertEqual(fixture.store.drive(id: fixture.driveID)?.assignments.first?.installed?.fileName, name)
            try FileManager.default.removeItem(at: root.appendingPathComponent("state"))
        }
    }

    // MARK: - Keep the replaced ISO as a pinned copy (PRD F35)

    func testKeepingTheReplacedISOAsAPinnedCopyLeavesTheFileAndAddsAnAssignment() async throws {
        let installed = InstalledISO(fileName: "ubuntu-24.04.1-desktop-amd64.iso",
                                     version: .parse("24.04.1"), placedByApp: true)
        let fixture = try await makeFixture(installed: installed)
        await run(fixture, keepReplacedAsPinned: true)

        // Both ISOs are on the drive: the old one was not deleted.
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: volume.appendingPathComponent("ubuntu-24.04.1-desktop-amd64.iso").path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: volume.appendingPathComponent("ubuntu-24.04.4-desktop-amd64.iso").path))

        let assignments = fixture.store.drive(id: fixture.driveID)!.assignments
        XCTAssertEqual(assignments.count, 2)
        let tracker = try XCTUnwrap(assignments.first { $0.id == fixture.assignmentID })
        XCTAssertEqual(tracker.updatePolicy, .trackLatest)
        XCTAssertEqual(tracker.installed?.fileName, "ubuntu-24.04.4-desktop-amd64.iso")

        let pinned = try XCTUnwrap(assignments.first { $0.id != fixture.assignmentID })
        XCTAssertEqual(pinned.updatePolicy, .keepAsIs)
        XCTAssertEqual(pinned.entryID, "ubuntu")
        XCTAssertEqual(pinned.channelID, "lts")
        XCTAssertEqual(pinned.installed?.fileName, "ubuntu-24.04.1-desktop-amd64.iso")
        XCTAssertEqual(pinned.installed?.version?.raw, "24.04.1")
        // Provenance is carried over, not invented (PRD F7/F22).
        XCTAssertEqual(pinned.installed?.placedByApp, true)

        // PRD F36: the pinned copy is not stale and not part of "Update All".
        XCTAssertEqual(fixture.store.staleness(of: pinned), .pinned)
        XCTAssertTrue(fixture.store.staleAssignments(on: fixture.store.drive(id: fixture.driveID)!).isEmpty)
        XCTAssertNil(fixture.store.history.first?.message?.range(of: "replaced"))

        // And it survives a relaunch.
        let reloaded = AppStore(locations: StoreLocations(root: root.appendingPathComponent("state")),
                                catalogResourceURL: nil, settings: settings)
        await reloaded.loadAtLaunch()
        XCTAssertEqual(reloaded.drives.first?.assignments.map(\.updatePolicy),
                       [.trackLatest, .keepAsIs])
    }

    func testAPinnedCopyIsOnlyMadeWhenTheUserAsksForIt() async throws {
        let installed = InstalledISO(fileName: "ubuntu-24.04.1-desktop-amd64.iso",
                                     version: .parse("24.04.1"), placedByApp: true)
        let fixture = try await makeFixture(installed: installed)
        await run(fixture)

        XCTAssertEqual(fixture.store.drive(id: fixture.driveID)!.assignments.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: volume.appendingPathComponent("ubuntu-24.04.1-desktop-amd64.iso").path))
    }

    func testPlanOffersTheKeepAsPinnedCopyCheckboxOnlyWhenAFileWouldBeDeleted() async throws {
        let installed = InstalledISO(fileName: "ubuntu-24.04.1-desktop-amd64.iso",
                                     version: .parse("24.04.1"), placedByApp: true)
        let fixture = try await makeFixture(installed: installed)
        let item = try XCTUnwrap(fixture.store.updatePlan(driveID: fixture.driveID,
                                                          assignmentIDs: [fixture.assignmentID]).items.first)
        XCTAssertTrue(item.canKeepReplacedAsPinned)
        XCTAssertEqual(item.installedFileName, "ubuntu-24.04.1-desktop-amd64.iso")
    }

    func testTheKeepAsPinnedCopyCheckboxIsHiddenWhenNothingIsInstalled() async throws {
        // Nothing installed → nothing to keep.
        let fresh = try await makeFixture()
        let item = try XCTUnwrap(fresh.store.updatePlan(driveID: fresh.driveID,
                                                        assignmentIDs: [fresh.assignmentID]).items.first)
        XCTAssertNil(item.installedFileName)
        XCTAssertFalse(item.canKeepReplacedAsPinned)
    }

    func testTheKeepAsPinnedCopyCheckboxIsHiddenWhenTheDriveKeepsOldVersions() async throws {
        // PRD F6 already retains the file, so the F35 offer would be redundant.
        let installed = InstalledISO(fileName: "ubuntu-24.04.1-desktop-amd64.iso",
                                     version: .parse("24.04.1"), placedByApp: true)
        let keeping = try await makeFixture(installed: installed, keepOldVersions: true)
        let item = try XCTUnwrap(keeping.store.updatePlan(driveID: keeping.driveID,
                                                          assignmentIDs: [keeping.assignmentID]).items.first)
        XCTAssertTrue(item.driveKeepsOldVersions)
        XCTAssertFalse(item.canKeepReplacedAsPinned)
    }

    func testAPinnedAssignmentIsNeverPlanned() async throws {
        let fixture = try await makeFixture()
        XCTAssertTrue(fixture.store.setUpdatePolicy(.keepAsIs, forAssignment: fixture.assignmentID,
                                                    on: fixture.driveID))
        XCTAssertTrue(fixture.store.updatePlan(driveID: fixture.driveID,
                                               assignmentIDs: [fixture.assignmentID]).isEmpty)
        XCTAssertTrue(fixture.store.updatePlanForAllStale(driveID: fixture.driveID).isEmpty)
    }

    // MARK: - Resuming an interrupted download (PRD F84, F86)

    private let oldISO = InstalledISO(fileName: "ubuntu-24.04.1-desktop-amd64.iso",
                                      version: .parse("24.04.1"), placedByApp: true)

    /// What a quit during this fixture's download leaves behind.
    private func interrupted(_ fixture: Fixture, keepsReplacedAsPinned: Bool = false) throws -> InterruptedDownload {
        let release = fixture.release
        let drive = try XCTUnwrap(fixture.store.drive(id: fixture.driveID))
        let installed = drive.assignments.first { $0.id == fixture.assignmentID }?.installed?.fileName
        return InterruptedDownload(id: try XCTUnwrap(UpdateEngine.cacheKey(for: release)),
                                   sourceURL: try XCTUnwrap(release.isoURL), fileName: release.fileName,
                                   sha256: release.sha256, driveID: fixture.driveID,
                                   entryID: "ubuntu", channelID: "lts",
                                   assignmentID: fixture.assignmentID, installedFileName: installed,
                                   replacesFileName: keepsReplacedAsPinned ? nil : installed,
                                   confirmedVersion: release.version.raw,
                                   keepsOldVersions: drive.keepOldVersions,
                                   keepsReplacedAsPinned: keepsReplacedAsPinned, isoFolder: drive.isoFolder)
    }

    /// The version a resume asks to confirm, or nil when it asks nothing.
    private func versionToConfirm(_ download: InterruptedDownload, in store: AppStore) -> String? {
        guard case .confirm(let plan, _) = store.resumeAnswer(for: download) else { return nil }
        return plan.items.first?.toVersion
    }

    private func onDrive(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: volume.appendingPathComponent(name).path)
    }

    func testAResumeKeepsTheOldISOTheUserChoseToKeep() async throws {
        let fixture = try await makeFixture(installed: oldISO)
        let download = try interrupted(fixture, keepsReplacedAsPinned: true)
        fixture.store.interruptedDownloads = [download]

        XCTAssertTrue(fixture.store.resumeInterruptedDownload(download))
        await waitUntil { fixture.store.operations.first?.isActive == false }

        XCTAssertEqual(fixture.store.operations.first?.phase, .completed)
        XCTAssertEqual(fixture.store.operations.first?.keepsOldISO, true)
        XCTAssertTrue(onDrive(oldISO.fileName))
        XCTAssertTrue(onDrive(fixture.release.fileName))
        let assignments = fixture.store.drive(id: fixture.driveID)!.assignments
        XCTAssertEqual(assignments.first { $0.isPinned }?.installed?.fileName, oldISO.fileName)
        XCTAssertTrue(fixture.store.interruptedDownloads.isEmpty)
    }

    func testResumingWithoutRoomForBothDeletesNothing() async throws {
        // Fits only if the old ISO went first.
        let fixture = try await makeFixture(installed: oldISO, availableBytes: 128 * 1024,
                                            isoSize: 256 * 1024, installedSize: 256 * 1024)
        XCTAssertTrue(fixture.store.resumeInterruptedDownload(try interrupted(fixture, keepsReplacedAsPinned: true)))
        await waitUntil { fixture.store.operations.first?.isActive == false }

        let message = try XCTUnwrap(fixture.store.operations.first?.errorMessage)
        XCTAssertTrue(message.contains("nothing was deleted"), message)
        XCTAssertTrue(onDrive(oldISO.fileName))
        XCTAssertFalse(onDrive(fixture.release.fileName))
    }

    func testAChangedReleaseIsNotResumed() async throws {
        let fixture = try await makeFixture(installed: oldISO)
        let download = try interrupted(fixture)
        fixture.store.interruptedDownloads = [download]
        let newer = Release(version: .parse("24.04.5")!,
                            isoURL: URL(string: "https://example.test/ubuntu-24.04.5-desktop-amd64.iso"),
                            fileName: "ubuntu-24.04.5-desktop-amd64.iso", sha256: "def456", sizeBytes: 1)
        fixture.store.setRelease(newer, for: ReleaseKey(entryID: "ubuntu", channelID: "lts"))

        XCTAssertFalse(fixture.store.resumeInterruptedDownload(download))
        XCTAssertEqual(versionToConfirm(download, in: fixture.store), "24.04.5")
        XCTAssertEqual(fixture.store.interruptedDownloads, [download])
        XCTAssertTrue(fixture.store.operations.isEmpty)
        XCTAssertTrue(fixture.provider.requests.isEmpty)
    }

    /// An earlier build could confirm and download this, though it could not be placed.
    func testAResumeThatCouldNotKeepTheOldISOSaysSo() async throws {
        let fixture = try await makeFixture(installed: InstalledISO(fileName: "ubuntu-24.04.4-desktop-amd64.iso",
                                                                    version: .parse("24.04.1"), placedByApp: true),
                                            keepOldVersions: true)
        let download = try interrupted(fixture)
        XCTAssertFalse(fixture.store.resumeInterruptedDownload(download))
        guard case .unavailable(let reason) = fixture.store.resumeAnswer(for: download) else {
            return XCTFail("it was offered")
        }
        XCTAssertTrue(reason.contains("The old version on “VENTOY” has the same file name"), reason)
    }

    /// What earlier builds recorded can't prove what was confirmed.
    func testARecordWithoutTheConfirmationIsConfirmedAgain() async throws {
        let fixture = try await makeFixture(installed: oldISO)
        var download = try interrupted(fixture)
        download.keepsReplacedAsPinned = nil
        XCTAssertFalse(fixture.store.resumeInterruptedDownload(download))
        XCTAssertEqual(versionToConfirm(download, in: fixture.store), "24.04.4")
        XCTAssertTrue(fixture.store.operations.isEmpty)
    }

    func testAResumeNeverOverwritesAFileTheRecordsDoNotKnow() async throws {
        let fixture = try await makeFixture(installed: oldISO)
        let final = volume.appendingPathComponent(fixture.release.fileName)
        try TestFiles.write(final, size: 1024)
        XCTAssertTrue(fixture.store.resumeInterruptedDownload(try interrupted(fixture)))
        await waitUntil { fixture.store.operations.first?.isActive == false }

        XCTAssertTrue(try XCTUnwrap(fixture.store.operations.first?.errorMessage).contains("nothing was replaced"))
        XCTAssertEqual(try Data(contentsOf: final).count, 1024)
        XCTAssertTrue(onDrive(oldISO.fileName))
    }

    func testAFileThatAppearsDuringAResumedDownloadIsNotOverwritten() async throws {
        let fixture = try await makeFixture(installed: oldISO)
        let final = volume.appendingPathComponent(fixture.release.fileName)
        fixture.provider.beforeReturn = { try? Data(count: 1024).write(to: final) }
        XCTAssertTrue(fixture.store.resumeInterruptedDownload(try interrupted(fixture)))
        await waitUntil { fixture.store.operations.first?.isActive == false }

        XCTAssertTrue(try XCTUnwrap(fixture.store.operations.first?.errorMessage).contains("nothing was replaced"))
        XCTAssertEqual(try Data(contentsOf: final).count, 1024)
        XCTAssertTrue(onDrive(oldISO.fileName))
        XCTAssertFalse(onDrive(DownloadArtifact.partFileName(for: fixture.release.fileName)))
    }

    func testAFileThatAppearsDuringAResumedCopyIsNotOverwritten() async throws {
        let fixture = try await makeFixture(installed: oldISO)
        let final = volume.appendingPathComponent(fixture.release.fileName)
        let writer = fixture.writer
        fixture.provider.beforeReturn = {
            // The turn asks twice: when it opens the drive, and for the free
            // space, after it has looked for a file in the way.
            let asked = Counter()
            writer.onVolumeInfo = {
                if asked.next() == 2 { try? Data(count: 1024).write(to: final) }
            }
        }
        XCTAssertTrue(fixture.store.resumeInterruptedDownload(try interrupted(fixture)))
        await waitUntil { fixture.store.operations.first?.isActive == false }

        XCTAssertTrue(try XCTUnwrap(fixture.store.operations.first?.errorMessage).contains("nothing was replaced"))
        XCTAssertEqual(try Data(contentsOf: final).count, 1024)
        XCTAssertFalse(onDrive(DownloadArtifact.partFileName(for: fixture.release.fileName)))
    }

    /// Adds an assignment that holds `file` beside the fixture's tracker.
    private func hold(_ file: InstalledISO, in fixture: Fixture, policy: UpdatePolicy = .keepAsIs) {
        var drive = fixture.store.drive(id: fixture.driveID)!
        drive.assignments.append(Assignment(entryID: "ubuntu", channelID: "lts",
                                            installed: file, updatePolicy: policy))
        fixture.store.updateDrive(drive)
    }

    func testAConfirmedUpdateNeverOverwritesAPinnedISOOfTheSameName() async throws {
        let fixture = try await makeFixture()
        let pinned = InstalledISO(fileName: fixture.release.fileName, version: .parse("24.04.1"),
                                  placedByApp: true)
        let file = volume.appendingPathComponent(pinned.fileName)
        try TestFiles.write(file, size: 1024)
        hold(pinned, in: fixture)
        await run(fixture)

        XCTAssertTrue(try XCTUnwrap(fixture.store.operations.first?.errorMessage).contains("nothing was replaced"))
        XCTAssertEqual(try Data(contentsOf: file).count, 1024)
    }

    func testTwoTrackedChannelsWithTheSameISOBothUpdate() async throws {
        let fixture = try await makeFixture(installed: oldISO)
        let placed = InstalledISO(fileName: fixture.release.fileName, version: fixture.release.version,
                                  placedByApp: true)
        try TestFiles.write(volume.appendingPathComponent(placed.fileName), size: 256 * 1024)
        hold(placed, in: fixture, policy: .trackLatest)
        await run(fixture)

        XCTAssertEqual(fixture.store.operations.first?.phase, .completed)
        XCTAssertTrue(onDrive(placed.fileName))
        XCTAssertFalse(onDrive(oldISO.fileName))
    }

    func testAConfirmedUpdateKeepsAnOldISOThatAPinAlsoHolds() async throws {
        let fixture = try await makeFixture(installed: oldISO)
        hold(oldISO, in: fixture)
        await run(fixture)

        XCTAssertEqual(fixture.store.operations.first?.phase, .completed)
        XCTAssertTrue(onDrive(oldISO.fileName))
        XCTAssertTrue(onDrive(fixture.release.fileName))
        XCTAssertEqual(fixture.store.drive(id: fixture.driveID)?.assignments.count, 2)
    }

    func testAResumeMayOverwriteTheFileItsConfirmationNamed() async throws {
        let sameName = InstalledISO(fileName: "Ubuntu-24.04.4-desktop-amd64.iso",
                                    version: .parse("24.04.1"), placedByApp: true)
        let fixture = try await makeFixture(installed: sameName)
        let download = try interrupted(fixture)
        XCTAssertTrue(fixture.store.resumeInterruptedDownload(download))
        await waitUntil { fixture.store.operations.first?.isActive == false }
        XCTAssertEqual(fixture.store.operations.first?.phase, .completed)
        XCTAssertEqual(fixture.store.drive(id: fixture.driveID)?.assignments.count, 1)
    }

    /// The old ISO's name was confirmed, and a pin took the new name meanwhile.
    func testAFilePinnedDuringTheCopyIsNotOverwritten() async throws {
        let fixture = try await makeFixture(installed: oldISO)
        let pinned = InstalledISO(fileName: fixture.release.fileName.uppercased(), version: .parse("24.04.4"),
                                  placedByApp: true)
        let final = volume.appendingPathComponent(fixture.release.fileName)
        let store = fixture.store, driveID = fixture.driveID
        let writer = fixture.writer
        fixture.provider.beforeReturn = {
            let asked = Counter()
            writer.onVolumeInfo = {
                guard asked.next() == 2 else { return }
                try? Data(count: 1024).write(to: final)
                DispatchQueue.main.sync {
                    MainActor.assumeIsolated {
                        var drive = store.drive(id: driveID)!
                        drive.assignments.append(Assignment(entryID: "ubuntu", channelID: "lts",
                                                            installed: pinned, updatePolicy: .keepAsIs))
                        store.updateDrive(drive)
                    }
                }
            }
        }
        await run(fixture)

        XCTAssertTrue(try XCTUnwrap(fixture.store.operations.first?.errorMessage).contains("nothing was replaced"))
        XCTAssertEqual(try Data(contentsOf: final).count, 1024)
        XCTAssertTrue(onDrive(oldISO.fileName))
        XCTAssertFalse(onDrive(DownloadArtifact.partFileName(for: fixture.release.fileName)))
    }

    func testAReleaseWithoutAChecksumIsResumedOnlyAtTheConfirmedVersion() async throws {
        let fixture = try await makeFixture(installed: oldISO, sha256: nil)
        var download = try interrupted(fixture)
        download.confirmedVersion = "24.04.3"
        XCTAssertFalse(fixture.store.resumeInterruptedDownload(download))
        XCTAssertEqual(versionToConfirm(download, in: fixture.store), "24.04.4")
        XCTAssertTrue(fixture.store.resumeInterruptedDownload(try interrupted(fixture)))
        await waitUntil { fixture.store.operations.first?.phase == .completed }
        XCTAssertFalse(onDrive(oldISO.fileName))
    }

    func testAnOfferWaitsWhileTheSameISOIsBeingUpdated() async throws {
        let fixture = try await makeFixture(installed: oldISO)
        let download = try interrupted(fixture)
        fixture.store.operations = [UpdateOperationState(
            id: UUID(), driveID: fixture.driveID, driveName: "VENTOY", assignmentID: fixture.assignmentID,
            entryID: "ubuntu", channelID: "lts", title: "Ubuntu", fileName: "a.iso", version: "1",
            phase: .downloading)]
        XCTAssertNotNil(fixture.store.resumeBlocker(download))
        XCTAssertFalse(fixture.store.resumeInterruptedDownload(download))
    }

    func testAnOfferEndsWhenTheSameUpdateIsConfirmedAgain() async throws {
        let fixture = try await makeFixture(installed: oldISO)
        fixture.store.interruptedDownloads = [try interrupted(fixture)]
        await run(fixture)
        XCTAssertEqual(fixture.store.operations.first?.phase, .completed)
        XCTAssertTrue(fixture.store.interruptedDownloads.isEmpty)
    }

    func testTwoOffersForOneDriveCanBothResumeAtOnce() async throws {
        let fixture = try await makeFixture(installed: oldISO)
        let first = try interrupted(fixture)
        fixture.store.addCustomEntry(CatalogEntry(
            id: "debian", name: "Debian", kind: .linux, channels: [
                Channel(id: "stable", name: "Stable",
                        provider: .checksumFile(url: URL(string: "https://example.test/debian/SHA256SUMS")!,
                                                filePattern: #"debian-(\d+)\.iso"#))
            ], isBuiltIn: false))
        let assignment = try XCTUnwrap(fixture.store.addAssignment(entryID: "debian", channelID: "stable",
                                                                   to: fixture.driveID))
        let release = Release(version: .parse("13")!, isoURL: URL(string: "https://example.test/debian-13.iso"),
                              fileName: "debian-13.iso", sha256: "feed", sizeBytes: 1)
        fixture.store.setRelease(release, for: ReleaseKey(entryID: "debian", channelID: "stable"))
        var second = first
        second.id = try XCTUnwrap(UpdateEngine.cacheKey(for: release))
        second.sha256 = release.sha256
        second.assignmentID = assignment.id
        second.installedFileName = nil
        second.replacesFileName = nil
        second.confirmedVersion = release.version.raw

        XCTAssertTrue(fixture.store.resumeInterruptedDownload(first))
        XCTAssertTrue(fixture.store.resumeInterruptedDownload(second))
        await waitUntil { fixture.store.operations.filter { $0.phase == .completed }.count == 2 }
    }

    func testAnInstalledNameThatDiffersOnlyInCaseIsNotDeletedAfterTheCopy() async throws {
        let fixture = try await makeFixture(installed: InstalledISO(
            fileName: "Ubuntu-24.04.4-desktop-amd64.iso", version: .parse("24.04.1"), placedByApp: true))
        await run(fixture)
        XCTAssertEqual(fixture.store.operations.first?.phase, .completed)
        XCTAssertTrue(onDrive(fixture.release.fileName))
    }

    func testAnAssignmentPinnedSinceIsNotResumed() async throws {
        let fixture = try await makeFixture(installed: oldISO)
        let download = try interrupted(fixture)
        XCTAssertTrue(fixture.store.setUpdatePolicy(.keepAsIs, forAssignment: fixture.assignmentID,
                                                    on: fixture.driveID))
        XCTAssertFalse(fixture.store.resumeInterruptedDownload(download))
        XCTAssertTrue(fixture.store.operations.isEmpty)
    }

    func testAnInterruptedAdditionResumesWithNothingToKeep() async throws {
        let fixture = try await makeFixture()
        let download = try interrupted(fixture)
        XCTAssertTrue(fixture.store.resumeInterruptedDownload(download))
        await waitUntil { fixture.store.operations.first?.isActive == false }
        XCTAssertEqual(fixture.store.operations.first?.phase, .completed)
        XCTAssertEqual(fixture.store.drive(id: fixture.driveID)?.assignments.count, 1)
    }

    // MARK: - Failures (PRD F25)

    func testChecksumMismatchFailsWithTheActionableMessageAndPlacesNothing() async throws {
        let fixture = try await makeFixture(provider: .failure(
            DownloadError.checksumMismatch(fileName: "ubuntu-24.04.4-desktop-amd64.iso")))
        await run(fixture)

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: volume.path), [])
        let message = fixture.store.operations.first?.errorMessage ?? ""
        XCTAssertTrue(message.contains("Checksum mismatch"), message)
        XCTAssertTrue(message.contains("discarded"), message)
        XCTAssertEqual(fixture.store.history.first?.outcome, .failed)
        XCTAssertNil(fixture.store.drive(id: fixture.driveID)!.assignments[0].installed)
        XCTAssertFalse(fixture.store.drivesWithOperationsInFlight.contains(fixture.driveID))
    }

    func testInsufficientSpaceReportsTheExactShortfall() async throws {
        // 10 MB ISO, 1 MB free, nothing reclaimable → 9 MB + margin short.
        let isoSize = 10 * 1024 * 1024
        let fixture = try await makeFixture(availableBytes: 1024 * 1024, isoSize: isoSize)
        await run(fixture)

        let expected = SpacePlan(requiredBytes: Int64(isoSize), availableBytes: 1024 * 1024)
        let message = fixture.store.operations.first?.errorMessage ?? ""
        XCTAssertTrue(message.contains("short"), message)
        XCTAssertTrue(message.contains(ByteCountFormatter.string(fromByteCount: expected.shortfallBytes,
                                                                  countStyle: .file)), message)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: volume.path), [])
    }

    func testReclaimableOldISOLetsATightUpdateThrough() async throws {
        // 10 MB free is not enough for a 12 MB ISO, but the 8 MB file it
        // replaces is (PRD F18) — the engine deletes it first and proceeds.
        let installed = InstalledISO(fileName: "ubuntu-24.04.1-desktop-amd64.iso",
                                     version: .parse("24.04.1"), placedByApp: true)
        let fixture = try await makeFixture(installed: installed, availableBytes: 10 * 1024 * 1024,
                                            isoSize: 12 * 1024 * 1024)
        try TestFiles.write(volume.appendingPathComponent(installed.fileName), size: 8 * 1024 * 1024)
        await run(fixture)

        XCTAssertTrue(FileManager.default.fileExists(
            atPath: volume.appendingPathComponent("ubuntu-24.04.4-desktop-amd64.iso").path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: volume.appendingPathComponent(installed.fileName).path))
    }

    func testReadOnlyVolumeIsRefusedAtPreFlight() async throws {
        let fixture = try await makeFixture()
        fixture.writer.isReadOnly = true
        await run(fixture)

        let message = fixture.store.operations.first?.errorMessage ?? ""
        XCTAssertTrue(message.contains("read-only"), message)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: volume.path), [])
        // Security scope is released even on the failure path.
        XCTAssertEqual(fixture.writer.accessBalance, 0)
    }

    func testDriveVanishingMidCopyFailsCleanlyAndLeavesNoUsableFile() async throws {
        // 8 MB copied 4 KB at a time gives the "unplug" plenty of chances to land.
        let fixture = try await makeFixture(isoSize: 8 * 1024 * 1024)
        await fixture.engine.setCopyChunkSize(4096)
        let volumePath = volume.path
        fixture.provider.beforeReturn = {
            // Pull the stick out as soon as the copy starts writing.
            Task.detached {
                let part = URL(fileURLWithPath: volumePath)
                    .appendingPathComponent(".ubuntu-24.04.4-desktop-amd64.iso.part")
                for _ in 0..<2000 {
                    if FileManager.default.fileExists(atPath: part.path) {
                        try? FileManager.default.removeItem(atPath: volumePath)
                        return
                    }
                    try? await Task.sleep(nanoseconds: 200_000)
                }
            }
        }
        await run(fixture)

        let message = fixture.store.operations.first?.errorMessage ?? ""
        XCTAssertTrue(message.contains("disconnected"), message)
        // Whatever survived, it is never a finished-looking ISO.
        let listing = (try? FileManager.default.contentsOfDirectory(atPath: volume.path)) ?? []
        XCTAssertFalse(listing.contains("ubuntu-24.04.4-desktop-amd64.iso"))
        XCTAssertNil(fixture.store.drive(id: fixture.driveID)!.assignments[0].installed)
        XCTAssertFalse(fixture.store.drivesWithOperationsInFlight.contains(fixture.driveID))
    }

    func testUnresolvableBookmarkIsActionable() async throws {
        let fixture = try await makeFixture()
        fixture.writer.resolveError = CocoaError(.fileNoSuchFile)
        await run(fixture)

        let message = fixture.store.operations.first?.errorMessage ?? ""
        XCTAssertTrue(message.contains("permission"), message)
        XCTAssertTrue(message.contains("register it again"), message)
    }

    func testStaleBookmarkIsRefreshedAndPersisted() async throws {
        let fixture = try await makeFixture()
        fixture.writer.refreshedBookmark = Data("refreshed:\(volume.path)".utf8)
        await run(fixture)

        XCTAssertEqual(fixture.store.drive(id: fixture.driveID)?.bookmark,
                       Data("refreshed:\(volume.path)".utf8))
    }

    // MARK: - Batching (PRD F17 "Update all")

    func testOperationsOnOneDriveRunSequentially() async throws {
        let fixture = try await makeFixture()
        // A second assignment on the same drive.
        fixture.store.addCustomEntry(CatalogEntry(
            id: "debian", name: "Debian", kind: .linux, channels: [
                Channel(id: "netinst", name: "netinst",
                        provider: .checksumFile(url: URL(string: "https://example.test/SHA256SUMS")!,
                                                filePattern: #"debian-(\d+\.\d+\.\d+)-amd64-netinst\.iso"#))
            ], isBuiltIn: false))
        let second = fixture.store.addAssignment(entryID: "debian", channelID: "netinst",
                                                  to: fixture.driveID)!
        let debianRelease = Release(version: .parse("12.7.0")!,
                                    isoURL: URL(string: "https://example.test/debian-12.7.0-amd64-netinst.iso"),
                                    fileName: "debian-12.7.0-amd64-netinst.iso",
                                    sha256: "def456", sizeBytes: 256 * 1024)
        fixture.store.setRelease(debianRelease, for: ReleaseKey(entryID: "debian", channelID: "netinst"))

        let plan = fixture.store.updatePlanForAllStale(driveID: fixture.driveID)
        XCTAssertEqual(plan.items.count, 2)
        let requests = plan.automatableItems.map {
            UpdateRequest(driveID: $0.driveID, driveName: $0.driveName, assignmentID: $0.id,
                          entryID: $0.entryID, channelID: $0.channelID, title: $0.title,
                          release: $0.release)
        }
        await fixture.engine.enqueue(requests)
        await fixture.engine.drain()

        // The fake provider hands both operations the same file; what matters is
        // that both completed and neither trampled the other's `.part`.
        XCTAssertEqual(fixture.store.operations.filter { $0.phase == .completed }.count, 2)
        XCTAssertNotNil(fixture.store.drive(id: fixture.driveID)!.assignments
            .first { $0.id == second.id }?.installed)
        let listing = try FileManager.default.contentsOfDirectory(atPath: volume.path)
        XCTAssertFalse(listing.contains { DownloadArtifact.isPartFileName($0) })
    }

    // MARK: - Cancel from the Activity view

    /// A second assignment on the fixture's drive, so two operations queue on it.
    private func addDebian(to fixture: Fixture) -> UpdateRequest {
        fixture.store.addCustomEntry(CatalogEntry(
            id: "debian", name: "Debian", kind: .linux, channels: [
                Channel(id: "netinst", name: "netinst",
                        provider: .checksumFile(url: URL(string: "https://example.test/SHA256SUMS")!,
                                                filePattern: #"debian-(\d+\.\d+\.\d+)-amd64-netinst\.iso"#))
            ], isBuiltIn: false))
        let assignment = fixture.store.addAssignment(entryID: "debian", channelID: "netinst",
                                                      to: fixture.driveID)!
        let release = Release(version: .parse("12.7.0")!,
                              isoURL: URL(string: "https://example.test/debian-12.7.0-amd64-netinst.iso"),
                              fileName: "debian-12.7.0-amd64-netinst.iso",
                              sha256: "def456", sizeBytes: 256 * 1024)
        return UpdateRequest(driveID: fixture.driveID, driveName: "VENTOY",
                             assignmentID: assignment.id, entryID: "debian", channelID: "netinst",
                             title: "Debian · netinst", release: release)
    }

    private func ubuntuRequest(_ fixture: Fixture) -> UpdateRequest {
        UpdateRequest(driveID: fixture.driveID, driveName: "VENTOY",
                      assignmentID: fixture.assignmentID, entryID: "ubuntu", channelID: "lts",
                      title: "Ubuntu Desktop · LTS", release: fixture.release)
    }

    private func gate(_ fixture: Fixture) throws -> (UpdateEngine, GatedISOProvider) {
        let file = try TestFiles.write(cacheDir.appendingPathComponent("gated.iso"), size: 256 * 1024)
        let gated = GatedISOProvider(file: file)
        let engine = UpdateEngine(store: fixture.store, downloads: gated, drives: fixture.writer)
        fixture.store.updateEngine = engine
        return (engine, gated)
    }

    func testCancellingADownloadStopsItAndSaysSoAtOnce() async throws {
        let fixture = try await makeFixture()
        let (engine, gated) = try gate(fixture)
        let request = ubuntuRequest(fixture)
        await engine.enqueue([request])
        await waitUntil { gated.started.count == 1 }

        fixture.store.cancelOperation(id: request.id)
        // The row changes before the engine has done anything.
        XCTAssertEqual(fixture.store.operations.first?.isCancelling, true)

        await engine.drain()
        XCTAssertEqual(fixture.store.operations.first?.phase, .cancelled)
        XCTAssertEqual(gated.cancelledKeys, [gated.started[0]])
        XCTAssertNil(fixture.store.drive(id: fixture.driveID)!.assignments[0].installed)
    }

    /// The reported bug's other half: an update waiting behind another one on
    /// the same drive ignored Cancel until its turn came.
    func testCancellingAQueuedUpdateEndsItWithoutWaitingForItsTurn() async throws {
        let fixture = try await makeFixture()
        let (engine, gated) = try gate(fixture)
        let first = ubuntuRequest(fixture)
        let second = addDebian(to: fixture)
        await engine.enqueue([first, second])
        await waitUntil { gated.started.count == 1 }

        fixture.store.cancelOperation(id: second.id)
        await waitUntil { fixture.store.operations.first { $0.id == second.id }?.phase == .cancelled }
        // The first is still downloading, untouched.
        XCTAssertEqual(fixture.store.operations.first { $0.id == first.id }?.isActive, true)

        gated.release()
        await engine.drain()
        XCTAssertEqual(fixture.store.operations.first { $0.id == first.id }?.phase, .completed)
        XCTAssertEqual(fixture.store.operations.first { $0.id == second.id }?.phase, .cancelled)
        // The cancelled one never started a download.
        XCTAssertEqual(gated.started.count, 1)
        XCTAssertEqual(fixture.store.history.filter { $0.outcome == .cancelled }.count, 1)
    }

    // MARK: - In-flight flag and Unregister (PRD F5/F23, TASK-2026-00641)

    /// The flag that disables Unregister is set while an update runs and
    /// cleared after it succeeds.
    func testInFlightFlagClearsAfterASuccessfulUpdate() async throws {
        let fixture = try await makeFixture()
        let (engine, gated) = try gate(fixture)
        let drive = try XCTUnwrap(fixture.store.drive(id: fixture.driveID))
        await engine.enqueue([ubuntuRequest(fixture)])
        await waitUntil { gated.started.count == 1 }
        XCTAssertTrue(fixture.store.hasOperationsInFlight(drive))
        XCTAssertNotNil(fixture.store.unregisterBlocker(for: drive))
        // Refused while in flight, by the store itself and not only the button.
        XCTAssertFalse(fixture.store.unregisterDrive(id: fixture.driveID))
        XCTAssertNotNil(fixture.store.drive(id: fixture.driveID))

        gated.release()
        await engine.drain()
        XCTAssertFalse(fixture.store.hasOperationsInFlight(drive))
        XCTAssertNil(fixture.store.unregisterBlocker(for: drive))
    }

    func testInFlightFlagClearsAfterAFailedDownload() async throws {
        let fixture = try await makeFixture(provider: .failure(DownloadError.httpStatus(503, host: "example.test")))
        await run(fixture)
        let drive = try XCTUnwrap(fixture.store.drive(id: fixture.driveID))
        XCTAssertNotNil(fixture.store.operations.first?.errorMessage)
        XCTAssertFalse(fixture.store.hasOperationsInFlight(drive))
        XCTAssertNil(fixture.store.unregisterBlocker(for: drive))
    }

    func testInFlightFlagClearsAfterAnUpdateThatThrowsAtPreFlight() async throws {
        let fixture = try await makeFixture()
        // The drive goes away before the engine gets to it (DESIGN §4.5 step 1).
        fixture.store.markDisconnected(volumeUUID: "UUID-A")
        await run(fixture)
        let drive = try XCTUnwrap(fixture.store.drive(id: fixture.driveID))
        XCTAssertNotNil(fixture.store.operations.first?.errorMessage)
        XCTAssertFalse(fixture.store.hasOperationsInFlight(drive))
    }

    func testInFlightFlagClearsAfterCancellingARunningAndAQueuedUpdate() async throws {
        let fixture = try await makeFixture()
        let (engine, gated) = try gate(fixture)
        let first = ubuntuRequest(fixture)
        let second = addDebian(to: fixture)
        await engine.enqueue([first, second])
        await waitUntil { gated.started.count == 1 }

        // Cancelling the queued one alone leaves the running one holding the drive.
        fixture.store.cancelOperation(id: second.id)
        await waitUntil { fixture.store.operations.first { $0.id == second.id }?.phase == .cancelled }
        XCTAssertTrue(fixture.store.drivesWithOperationsInFlight.contains(fixture.driveID))

        fixture.store.cancelOperation(id: first.id)
        await engine.drain()
        XCTAssertEqual(fixture.store.operations.first { $0.id == first.id }?.phase, .cancelled)
        XCTAssertFalse(fixture.store.drivesWithOperationsInFlight.contains(fixture.driveID))
        XCTAssertTrue(fixture.store.unregisterDrive(id: fixture.driveID))
    }

    /// A paused download really is still in flight, so Unregister stays off;
    /// the reason says so instead of leaving a grey button unexplained.
    func testAPausedDownloadExplainsWhyUnregisterIsUnavailable() async throws {
        let fixture = try await makeFixture()
        let (engine, gated) = try gate(fixture)
        let request = ubuntuRequest(fixture)
        await engine.enqueue([request])
        await waitUntil { gated.started.count == 1 }
        await waitUntil { fixture.store.operations.first?.cacheKey != nil }
        fixture.store.pauseOperation(id: request.id)
        await waitUntil { fixture.store.operations.first?.isPaused == true }

        let drive = try XCTUnwrap(fixture.store.drive(id: fixture.driveID))
        let reason = try XCTUnwrap(fixture.store.unregisterBlocker(for: drive))
        XCTAssertTrue(reason.contains("paused"), reason)

        fixture.store.cancelOperation(id: request.id)
        await engine.drain()
        XCTAssertNil(fixture.store.unregisterBlocker(for: drive))
    }

    /// PRD F5: Unregister forgets the drive and its assignments and touches
    /// nothing on the drive: the ISO the update placed is still there.
    func testUnregisterAfterAnUpdateLeavesTheFilesOnTheDrive() async throws {
        let fixture = try await makeFixture()
        await run(fixture)
        let placed = volume.appendingPathComponent("ubuntu-24.04.4-desktop-amd64.iso")
        XCTAssertTrue(FileManager.default.fileExists(atPath: placed.path))
        let before = try FileManager.default.contentsOfDirectory(atPath: volume.path).sorted()

        XCTAssertTrue(fixture.store.unregisterDrive(id: fixture.driveID))
        XCTAssertNil(fixture.store.drive(id: fixture.driveID))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: volume.path).sorted(), before)
    }

    // MARK: - Plans (PRD F17/F21)

    func testPlanLabelsUnverifiedSourcesAndSkipsManualOnes() async throws {
        let fixture = try await makeFixture(sha256: nil)
        let plan = fixture.store.updatePlanForAllStale(driveID: fixture.driveID)
        XCTAssertEqual(plan.items.count, 1)
        XCTAssertFalse(plan.items[0].isVerifiable)
        XCTAssertTrue(plan.hasUnverified)

        // A windowsManual entry is in the plan but not automatable (PRD §5.4).
        fixture.store.addCustomEntry(CatalogEntry(
            id: "windows-11", name: "Windows 11", kind: .windows, channels: [
                Channel(id: "default", name: "Current",
                        provider: .windowsManual(infoURL: URL(string: "https://example.test/info")!,
                                                 downloadPage: URL(string: "https://example.test/dl")!))
            ], isBuiltIn: false))
        let windows = fixture.store.addAssignment(entryID: "windows-11", channelID: "default",
                                                  to: fixture.driveID)!
        fixture.store.setRelease(Release(version: .parse("26100.1742")!, isoURL: nil, fileName: ""),
                                 for: ReleaseKey(entryID: "windows-11", channelID: "default"))

        let updated = fixture.store.updatePlanForAllStale(driveID: fixture.driveID)
        XCTAssertEqual(updated.items.count, 2)
        XCTAssertEqual(updated.manualItems.map(\.id), [windows.id])
        XCTAssertEqual(updated.automatableItems.count, 1)
    }

    // MARK: - Orphan cleanup (DESIGN §6)

    func testPartFileCleanupRemovesOnlyPartLeftovers() throws {
        try TestFiles.write(volume.appendingPathComponent(".ubuntu-24.04.4-desktop-amd64.iso.part"), size: 16)
        try TestFiles.write(volume.appendingPathComponent("keep-me.iso"), size: 16)
        try TestFiles.write(volume.appendingPathComponent(".DS_Store"), size: 16)

        let removed = PartFileCleanup.run(volume: volume, isoFolder: "")
        XCTAssertEqual(removed, [".ubuntu-24.04.4-desktop-amd64.iso.part"])
        let listing = try FileManager.default.contentsOfDirectory(atPath: volume.path).sorted()
        XCTAssertEqual(listing, [".DS_Store", "keep-me.iso"])
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int { lock.withLock { count += 1; return count } }
}
