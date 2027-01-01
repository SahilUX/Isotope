import IsotopeCore
import XCTest
@testable import Isotope

/// PRD F86: a failed download can go on without a relaunch. The real
/// `DownloadManager`, engine and store, over a scripted transport.
@MainActor
final class ResumeInSessionTests: XCTestCase {
    private let kept: Int64 = 40 << 20
    private let oldName = "ubuntu-24.04.1-desktop-amd64.iso"
    private let newName = "ubuntu-24.04.4-desktop-amd64.iso"
    private var root: URL!
    private var volume: URL!
    private var locations: CacheLocations!
    private var settings: AppSettings!
    private var defaultsName = ""
    private var transport: ScriptedTransport!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("IsotopeResumeTests-\(UUID().uuidString)")
        volume = root.appendingPathComponent("VENTOY", isDirectory: true)
        try FileManager.default.createDirectory(at: volume, withIntermediateDirectories: true)
        locations = CacheLocations(root: root.appendingPathComponent("cache"))
        try locations.ensureDirectoriesExist()
        defaultsName = "IsotopeResumeTests-\(UUID().uuidString)"
        settings = AppSettings(defaults: UserDefaults(suiteName: defaultsName)!)
        transport = ScriptedTransport(folder: root)
    }

    override func tearDownWithError() throws {
        UserDefaults.standard.removePersistentDomain(forName: defaultsName)
        try? FileManager.default.removeItem(at: root)
    }

    private struct Fixture {
        var store: AppStore
        var driveID: UUID
        var assignmentID: UUID
        var release: Release
        var writer: FakeDriveWriter
    }

    /// A drive holding the old ISO, with a newer release known. The checksum is
    /// that of what `ScriptedTransport` delivers.
    private func makeFixture(
        sha256: String = "e0e4548df88a35d5854d052281c5deedad16f286f82cb2c23f2f9dea494834ac",
        withPipeline: Bool = true) async throws -> Fixture {
        let store = AppStore(locations: StoreLocations(root: root.appendingPathComponent("state")),
                             catalogResourceURL: nil, settings: settings)
        let path = volume.path
        store.driveProbe = DriveProbe(
            info: { url in
                VolumeInfo(url: url, volumeUUID: "UUID-A", name: "VENTOY", capacityBytes: 64 << 30,
                           availableBytes: 64 << 30, isReadOnly: false, isRemovable: true)
            },
            bookmark: { _ in Data(path.utf8) },
            listISOs: { _, _ in [] })
        store.notifications = RecordingNotificationService()
        await store.loadAtLaunch()
        store.addCustomEntry(CatalogEntry(id: "ubuntu", name: "Ubuntu", kind: .linux, channels: [
            Channel(id: "lts", name: "LTS", provider: .checksumFile(
                url: URL(string: "https://origin.test/SHA256SUMS")!,
                filePattern: #"ubuntu-(\d+\.\d+(?:\.\d+)?)-desktop-amd64\.iso"#)),
            Channel(id: "hwe", name: "HWE", provider: .checksumFile(
                url: URL(string: "https://origin.test/hwe/SHA256SUMS")!,
                filePattern: #"ubuntu-(\d+\.\d+(?:\.\d+)?)-desktop-amd64\.iso"#))
        ], isBuiltIn: false))
        let driveID = try store.registerDrive(at: volume).id
        let assignment = try XCTUnwrap(store.addAssignment(entryID: "ubuntu", channelID: "lts", to: driveID))
        var drive = try XCTUnwrap(store.drive(id: driveID))
        drive.assignments[0].installed = InstalledISO(fileName: oldName, version: .parse("24.04.1"), placedByApp: true)
        store.updateDrive(drive)
        try TestFiles.write(volume.appendingPathComponent(oldName), size: 1024)
        let release = Release(version: .parse("24.04.4")!, isoURL: URL(string: "https://origin.test/\(newName)"),
                              fileName: newName, sha256: sha256, sizeBytes: 100 << 20)
        store.setRelease(release, for: ReleaseKey(entryID: "ubuntu", channelID: "lts"))

        let writer = FakeDriveWriter()
        if withPipeline {
            let manager = DownloadManager(cache: ISOCache(locations: locations), locations: locations,
                                          hashing: CryptoKitHashing(), transport: transport,
                                          reconnectWait: { _ in }, probesMirrors: false)
            store.downloadManager = manager
            store.updateEngine = UpdateEngine(store: store, downloads: manager, drives: writer)
        }
        return Fixture(store: store, driveID: driveID, assignmentID: assignment.id, release: release, writer: writer)
    }

    private func confirm(_ fixture: Fixture) {
        fixture.store.startUpdates(fixture.store.updatePlan(driveID: fixture.driveID,
                                                            assignmentIDs: [fixture.assignmentID]))
    }

    /// Runs an update whose connection is lost for good with `kept` on the Mac.
    private func failedDownload(in fixture: Fixture, then steps: [ScriptedTransport.Step] = [])
        async throws -> UpdateOperationState {
        transport.script(newName, [.lose(at: kept), .drop, .drop, .drop, .drop] + steps)
        confirm(fixture)
        await waitUntil { !fixture.store.interruptedDownloads.isEmpty }
        return try XCTUnwrap(fixture.store.operations.first)
    }

    private func onDrive(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: volume.appendingPathComponent(name).path)
    }

    // MARK: - Going on

    func testAFailedDownloadGoesOnWithoutARelaunch() async throws {
        let fixture = try await makeFixture()
        let store = fixture.store
        let failed = try await failedDownload(in: fixture, then: [.deliver])
        XCTAssertNotNil(failed.errorMessage)
        XCTAssertEqual(store.keptDownload(for: failed)?.bytesDownloaded, kept)
        XCTAssertTrue(store.listedInterruptedDownloads.isEmpty, "its operation already offers it")

        XCTAssertTrue(store.resumeFailedOperation(failed))
        await waitUntil { store.operations.first?.phase == .completed }

        XCTAssertEqual(transport.starts(newName).last, "resume \(kept)")
        XCTAssertEqual(store.operations.count, 1, "the new try takes the failed one's place")
        XCTAssertTrue(store.interruptedDownloads.isEmpty)
        XCTAssertTrue(onDrive(newName))
        XCTAssertFalse(onDrive(oldName), "as confirmed")
    }

    /// Resuming takes the offer off the list; the drive then turns out to be gone.
    func testAnOfferComesBackWhenItsResumeFailsBeforeTheDownload() async throws {
        for fromOperation in [true, false] {
            let fixture = try await makeFixture()
            let store = fixture.store
            let failed = try await failedDownload(in: fixture, then: [.deliver])
            let offer = try XCTUnwrap(store.interruptedDownloads.first)
            fixture.writer.resolveError = CocoaError(.fileNoSuchFile)
            if fromOperation {
                XCTAssertTrue(store.resumeFailedOperation(failed))
            } else {
                store.clearFinishedOperations()
                XCTAssertTrue(store.resumeInterruptedDownload(offer))
                XCTAssertTrue(store.interruptedDownloads.isEmpty)
            }
            await waitUntil { store.operations.first.map { $0.id != failed.id && !$0.isActive } == true }
            XCTAssertNotNil(store.operations.first?.errorMessage)
            XCTAssertNil(store.operations.first?.failedDownload)
            await waitUntil { !store.interruptedDownloads.isEmpty }
            XCTAssertEqual(store.listedInterruptedDownloads.map(\.id), [offer.id])

            fixture.writer.resolveError = nil
            XCTAssertTrue(store.resumeInterruptedDownload(try XCTUnwrap(store.interruptedDownloads.first)))
            await waitUntil { store.operations.contains { $0.phase == .completed } }
            XCTAssertEqual(transport.starts(newName).last, "resume \(kept)")
            try tearDownWithError()
            try setUpWithError()
        }
    }

    func testTheOfferIsListedOnceItsOperationIsCleared() async throws {
        let fixture = try await makeFixture()
        let store = fixture.store
        _ = try await failedDownload(in: fixture, then: [.deliver])
        store.clearFinishedOperations()

        let offer = try XCTUnwrap(store.listedInterruptedDownloads.first)
        XCTAssertTrue(store.resumeInterruptedDownload(offer))
        await waitUntil { store.operations.first?.phase == .completed }
        XCTAssertFalse(onDrive(oldName))
    }

    func testADownloadOfWhichNothingWasKeptStartsOver() async throws {
        let fixture = try await makeFixture()
        let store = fixture.store
        transport.script(newName, [.lose(at: kept, keepsData: false), .deliver])
        confirm(fixture)
        await waitUntil { store.operations.first?.failedDownload != nil }
        let failed = try XCTUnwrap(store.operations.first)
        XCTAssertNil(store.keptDownload(for: failed))

        XCTAssertTrue(store.resumeFailedOperation(failed))
        await waitUntil { store.operations.first?.phase == .completed }
        XCTAssertEqual(transport.starts(newName), ["origin.test", "origin.test"])
    }

    /// The offer stands, but macOS has deleted what was downloaded.
    func testAnOfferWithoutItsBytesSaysThatItStartsOver() async throws {
        let store = try await makeFixture().store
        XCTAssertTrue(interruptedSummary(InterruptedDownload(id: "a", sourceURL: URL(string: "https://origin.test/a.iso")!,
                                                             fileName: "a.iso", bytesDownloaded: 40 << 20))
            .hasPrefix("Interrupted at 41"))
        let gone = InterruptedDownload(id: "a", sourceURL: URL(string: "https://origin.test/a.iso")!, fileName: "a.iso",
                                       bytesDownloaded: 0, driveName: "VENTOY", wasPaused: true)
        XCTAssertTrue(interruptedSummary(gone).hasPrefix("Paused, starts from the beginning · for “VENTOY” · "),
                      interruptedSummary(gone))
        var failed = UpdateOperationState(id: UUID(), driveID: UUID(), driveName: "VENTOY", assignmentID: UUID(),
                                          entryID: "a", channelID: "main", title: "a", fileName: "a.iso", version: "1")
        failed.cacheKey = "a"
        failed.failedDownload = .init(confirmed: nil)
        store.interruptedDownloads = [gone]
        XCTAssertNil(store.keptDownload(for: failed))
    }

    func testConfirmingAgainTakesTheFailedOnesPlace() async throws {
        let fixture = try await makeFixture()
        let store = fixture.store
        _ = try await failedDownload(in: fixture, then: [.deliver])
        confirm(fixture)
        await waitUntil { store.operations.first?.phase == .completed }
        XCTAssertEqual(store.operations.count, 1)
        XCTAssertEqual(transport.starts(newName).last, "resume \(kept)")
    }

    func testAWrongChecksumIsNotOfferedForResume() async throws {
        let fixture = try await makeFixture(sha256: "abc")
        let store = fixture.store
        transport.script(newName, [.deliver])
        confirm(fixture)
        await waitUntil { store.operations.first?.isActive == false }
        let failed = try XCTUnwrap(store.operations.first)
        XCTAssertNotNil(failed.errorMessage)
        XCTAssertNil(store.resumeAnswer(for: failed))
        XCTAssertEqual(store.driveToRetry(for: failed)?.id, fixture.driveID)
    }

    // MARK: - Ending the offer

    func testCancellingAResumeEndsTheOffer() async throws {
        let fixture = try await makeFixture()
        let store = fixture.store
        let failed = try await failedDownload(in: fixture, then: [.hold(at: kept + 1, carriesOnFrom: kept)])
        XCTAssertTrue(store.resumeFailedOperation(failed))
        await waitUntil { self.transport.starts(self.newName).count == 6 }

        store.cancelOperation(id: try XCTUnwrap(store.operations.first).id)

        await waitUntil { store.operations.first?.isActive == false && store.interruptedDownloads.isEmpty }
        XCTAssertTrue(store.listedInterruptedDownloads.isEmpty)
    }

    func testAResumeThatFailsAfterItsDownloadEndsTheOffer() async throws {
        let fixture = try await makeFixture()
        let store = fixture.store
        // Nothing on the drive may go, so the space below is really short.
        store.setKeepOldVersions(true, for: fixture.driveID)
        let failed = try await failedDownload(in: fixture, then: [.deliver])
        fixture.writer.availableBytes = 0
        XCTAssertTrue(store.resumeFailedOperation(failed))

        await waitUntil { store.operations.first?.isActive == false && store.interruptedDownloads.isEmpty }
        let ended = try XCTUnwrap(store.operations.first)
        XCTAssertNotNil(ended.errorMessage)
        XCTAssertNil(ended.failedDownload, "it was not the download that failed")
        XCTAssertTrue(store.listedInterruptedDownloads.isEmpty)
    }

    // MARK: - A file another assignment holds

    /// A second channel that leads to the same ISO, holding `installed`.
    private func addSecondChannel(to fixture: Fixture, holding installed: InstalledISO? = nil) throws -> UUID {
        let store = fixture.store
        let before = try XCTUnwrap(store.drive(id: fixture.driveID)?.assignments.first)
        let added = try XCTUnwrap(store.addAssignment(entryID: "ubuntu", channelID: "hwe", to: fixture.driveID))
        // Adding it scans the drive, which the probe reports as empty.
        var drive = try XCTUnwrap(store.drive(id: fixture.driveID))
        drive.assignments[0] = before
        drive.assignments[1].installed = installed
        store.updateDrive(drive)
        store.setRelease(fixture.release, for: ReleaseKey(entryID: "ubuntu", channelID: "hwe"))
        return added.id
    }

    func testTwoChannelsWithTheSameISOBothUpdateWhenOneIsResumed() async throws {
        let fixture = try await makeFixture()
        let store = fixture.store
        let failed = try await failedDownload(in: fixture, then: [.deliver, .deliver])
        let second = try addSecondChannel(to: fixture)
        store.startUpdates(store.updatePlan(driveID: fixture.driveID, assignmentIDs: [second]))
        await waitUntil { store.operations.contains { $0.assignmentID == second && $0.phase == .completed } }

        XCTAssertTrue(store.resumeFailedOperation(failed))
        await waitUntil {
            store.operations.contains { $0.assignmentID == fixture.assignmentID && $0.phase == .completed }
        }

        XCTAssertEqual(store.drive(id: fixture.driveID)?.assignments.map(\.installed?.fileName), [newName, newName])
        XCTAssertTrue(onDrive(newName))
        XCTAssertFalse(onDrive(oldName))
    }

    func testAFileOfTheNewNameThatAnotherAssignmentHoldsIsConfirmedFirst() async throws {
        let fixture = try await makeFixture()
        let store = fixture.store
        let failed = try await failedDownload(in: fixture, then: [.deliver])
        _ = try addSecondChannel(to: fixture, holding: InstalledISO(
            fileName: newName.uppercased(), version: fixture.release.version, placedByApp: false))
        // A new URL each time: one keeps the size it has read.
        func sizeOnDrive() -> Int64 { TestFiles.size(volume.appendingPathComponent(newName)) }
        try TestFiles.write(volume.appendingPathComponent(newName), size: 2048)

        guard case .confirm(let plan, let reason)? = store.resumeAnswer(for: failed) else {
            return XCTFail("nobody was asked")
        }
        XCTAssertEqual(plan.nameHolders.map(\.fileName), [newName.uppercased()])
        XCTAssertEqual(plan.nameHolders.map(\.title), ["Ubuntu · HWE"])
        XCTAssertEqual(plan.nameHolders.map(\.isKeptAsIs), [false])
        XCTAssertTrue(reason.contains("Ubuntu · HWE"), reason)
        XCTAssertFalse(store.resumeFailedOperation(failed))
        XCTAssertEqual(sizeOnDrive(), 2048)

        confirm(fixture)
        await waitUntil { store.operations.first?.phase == .completed }
        XCTAssertEqual(sizeOnDrive(), 3, "what the transport delivers")
    }

    /// Confirming would not help: the engine never replaces a kept file.
    func testAFileOfTheNewNameThatIsKeptAsItIsMakesResumeUnavailable() async throws {
        let fixture = try await makeFixture()
        let store = fixture.store
        let failed = try await failedDownload(in: fixture)
        let second = try addSecondChannel(to: fixture, holding: InstalledISO(
            fileName: newName, version: fixture.release.version, placedByApp: true))
        XCTAssertTrue(store.setUpdatePolicy(.keepAsIs, forAssignment: second, on: fixture.driveID))

        guard case .unavailable(let reason)? = store.resumeAnswer(for: failed) else {
            return XCTFail("the engine would refuse this")
        }
        XCTAssertTrue(reason.contains("Ubuntu · HWE") && reason.contains("Keep as is"), reason)
        XCTAssertFalse(store.resumeFailedOperation(failed))
    }

    func testAPlanNamesTheOtherISOItWouldReplace() async throws {
        let fixture = try await makeFixture(withPipeline: false)
        let store = fixture.store
        func holders() -> [UpdatePlanItem.NameHolder] {
            store.updatePlan(driveID: fixture.driveID, assignmentIDs: [fixture.assignmentID]).nameHolders
        }
        XCTAssertEqual(holders(), [])

        let second = try addSecondChannel(to: fixture, holding: InstalledISO(
            fileName: newName, version: fixture.release.version, placedByApp: false))
        XCTAssertEqual(holders().map(\.held.first?.assignmentID), [second])
        XCTAssertEqual(holders().map(\.title), ["Ubuntu · HWE"])
        XCTAssertEqual(holders().map(\.isKeptAsIs), [false])

        var drive = try XCTUnwrap(store.drive(id: fixture.driveID))
        drive.assignments[1].installed?.placedByApp = true
        store.updateDrive(drive)
        XCTAssertEqual(holders(), [], "the same ISO, from a second channel")

        XCTAssertTrue(store.setUpdatePolicy(.keepAsIs, forAssignment: second, on: fixture.driveID))
        XCTAssertEqual(holders().map(\.isKeptAsIs), [true])
    }

    // MARK: - Asking again

    func testAnythingThatChangedOpensTheConfirmation() async throws {
        let fixture = try await makeFixture()
        let store = fixture.store
        let failed = try await failedDownload(in: fixture)
        let original = try XCTUnwrap(store.drive(id: fixture.driveID))
        let key = ReleaseKey(entryID: "ubuntu", channelID: "lts")
        var newer = fixture.release
        newer.version = .parse("24.04.5")!
        newer.sha256 = "def"

        func assertAsks(_ what: String, line: UInt = #line, _ change: () -> Void) {
            change()
            if case .confirm(let plan, _) = store.resumeAnswer(for: failed) {
                XCTAssertEqual(plan.items.map(\.id), [fixture.assignmentID], what, line: line)
            } else {
                XCTFail("\(what) went unnoticed", line: line)
            }
            XCTAssertFalse(store.resumeFailedOperation(failed), what, line: line)
            store.updateDrive(original)
            store.setRelease(fixture.release, for: key)
            guard case .goAhead = store.resumeAnswer(for: failed) else {
                return XCTFail("\(what) was not undone", line: line)
            }
        }
        assertAsks("a newer release") { store.setRelease(newer, for: key) }
        assertAsks("keep old versions") { store.setKeepOldVersions(true, for: fixture.driveID) }
        assertAsks("another ISO folder") {
            var drive = original
            drive.isoFolder = "ISOs"
            store.updateDrive(drive)
        }
        assertAsks("another installed ISO") {
            var drive = original
            drive.assignments[0].installed?.fileName = "other.iso"
            store.updateDrive(drive)
        }
        XCTAssertEqual(transport.starts(newName).count, 5, "nothing was downloaded")
    }

    func testAskingAgainRemembersThatTheOldISOIsKept() async throws {
        let fixture = try await makeFixture()
        let store = fixture.store
        transport.script(newName, [.lose(at: kept), .drop, .drop, .drop, .drop])
        var confirmed = store.updatePlan(driveID: fixture.driveID, assignmentIDs: [fixture.assignmentID])
        confirmed.items[0].keepReplacedAsPinned = true
        store.startUpdates(confirmed)
        await waitUntil { !store.interruptedDownloads.isEmpty }
        let failed = try XCTUnwrap(store.operations.first)

        let newest = "ubuntu-24.04.5-desktop-amd64.iso"
        var newer = fixture.release
        newer.version = .parse("24.04.5")!
        newer.fileName = newest
        newer.sha256 = nil
        newer.sizeBytes = nil
        newer.isoURL = URL(string: "https://origin.test/\(newest)")
        store.setRelease(newer, for: ReleaseKey(entryID: "ubuntu", channelID: "lts"))
        func planToConfirm() throws -> UpdatePlan {
            guard case .confirm(let plan, _)? = store.resumeAnswer(for: failed) else { throw CocoaError(.featureUnsupported) }
            return plan
        }

        // The choice was about the ISO that was installed then.
        let original = try XCTUnwrap(store.drive(id: fixture.driveID))
        var drive = original
        drive.assignments[0].installed?.fileName = "other.iso"
        store.updateDrive(drive)
        XCTAssertEqual(try planToConfirm().items.map(\.keepReplacedAsPinned), [false])
        store.updateDrive(original)

        let plan = try planToConfirm()
        XCTAssertEqual(plan.items.map(\.keepReplacedAsPinned), [true])
        transport.script(newest, [.deliver])
        store.startUpdates(plan)
        await waitUntil { store.operations.last?.phase == .completed }
        XCTAssertTrue(onDrive(oldName))
        XCTAssertTrue(onDrive(newest))
    }

    func testWhatAConfirmationCannotSolveIsRefused() async throws {
        let fixture = try await makeFixture()
        let store = fixture.store
        let failed = try await failedDownload(in: fixture)
        func isUnavailable() -> Bool {
            if case .unavailable? = store.resumeAnswer(for: failed) { return true }
            return false
        }
        XCTAssertFalse(isUnavailable())

        let volumes = store.connectedVolumes
        store.connectedVolumes = [:]
        XCTAssertTrue(isUnavailable())
        store.connectedVolumes = volumes
        XCTAssertFalse(isUnavailable())

        XCTAssertTrue(store.setUpdatePolicy(.keepAsIs, forAssignment: fixture.assignmentID, on: fixture.driveID))
        XCTAssertTrue(isUnavailable())
        XCTAssertFalse(store.resumeFailedOperation(failed))
    }

    // MARK: - At launch

    /// A record from an earlier build stays an offer.
    func testResumingAutomaticallyStartsNothingThatIsNotProven() async throws {
        let fixture = try await makeFixture(withPipeline: false)
        let store = fixture.store
        settings.autoResumeDownloads = true
        let key = try XCTUnwrap(UpdateEngine.cacheKey(for: fixture.release))
        try JSONStore.save([InterruptedDownload(id: key, sourceURL: fixture.release.isoURL!, fileName: newName,
                                                sha256: fixture.release.sha256, bytesDownloaded: kept,
                                                driveID: fixture.driveID, assignmentID: fixture.assignmentID)],
                           to: locations.resumeManifest)
        try Data("partial".utf8).write(to: locations.resume.appendingPathComponent("\(key).resume"))

        store.startPipeline(cacheLocations: locations)

        // The offers and the automatic start are one step on the main actor.
        await waitUntil { !store.interruptedDownloads.isEmpty }
        XCTAssertEqual(store.listedInterruptedDownloads.map(\.id), [key])
        XCTAssertTrue(store.operations.isEmpty)
        XCTAssertTrue(store.admittedOperations.isEmpty)
    }

    func testResumingAutomaticallyLeavesAFileAnotherAssignmentHolds() async throws {
        let fixture = try await makeFixture(withPipeline: false)
        let store = fixture.store
        _ = try addSecondChannel(to: fixture, holding: InstalledISO(
            fileName: newName, version: fixture.release.version, placedByApp: false))
        settings.autoResumeDownloads = true
        let key = try XCTUnwrap(UpdateEngine.cacheKey(for: fixture.release))
        let record = InterruptedDownload(id: key, sourceURL: fixture.release.isoURL!, fileName: newName,
                                         sha256: fixture.release.sha256, bytesDownloaded: kept,
                                         driveID: fixture.driveID, assignmentID: fixture.assignmentID,
                                         installedFileName: oldName, replacesFileName: oldName,
                                         confirmedVersion: fixture.release.version.raw, keepsOldVersions: false,
                                         keepsReplacedAsPinned: false, isoFolder: "")
        try JSONStore.save([record], to: locations.resumeManifest)
        try Data("partial".utf8).write(to: locations.resume.appendingPathComponent("\(key).resume"))

        store.startPipeline(cacheLocations: locations)

        await waitUntil { !store.interruptedDownloads.isEmpty }
        XCTAssertTrue(store.operations.isEmpty)
        XCTAssertTrue(store.admittedOperations.isEmpty)
        var drive = try XCTUnwrap(store.drive(id: fixture.driveID))
        drive.assignments.removeLast()
        store.updateDrive(drive)
        guard case .goAhead = store.resumeAnswer(for: record) else {
            return XCTFail("only the held file was in the way")
        }
    }
}
