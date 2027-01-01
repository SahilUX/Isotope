import IsotopeCore
import XCTest
@testable import Isotope

/// PRD F74 — the attach-time "update available" notice waits until the device
/// has said what it holds. Driven through `DriveMonitor.applyDevices` with fake
/// devices; no DiskArbitration. Positive outcomes are polled for with a deadline
/// rather than a fixed sleep; negative ones also assert `hasAnnounced`, which is true as soon
/// as a notice is handed to the service.
@MainActor
final class FlashedAnnouncementTests: XCTestCase {
    private var root: URL!
    private let suite = "IsotopeAnnounceSettings-\(UUID().uuidString)"
    private var settings: AppSettings { AppSettings(defaults: UserDefaults(suiteName: suite)!) }

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("IsotopeAnnounceTests-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        UserDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    private func makeStore() async throws -> (AppStore, ManagedDrive, RecordingNotificationService) {
        let store = AppStore(locations: StoreLocations(root: root), catalogResourceURL: nil, settings: settings)
        await store.loadAtLaunch()
        let recorder = RecordingNotificationService()
        store.notifications = recorder
        store.addCustomEntry(CatalogEntry(
            id: "clonezilla-live", name: "Clonezilla Live", kind: .tool,
            channels: [Channel(id: "default", name: "Stable",
                               provider: .staticURL(url: URL(string: "https://example.invalid/c.iso")!,
                                                    checksumURL: nil))],
            isBuiltIn: false, volumeLabelPattern: "^(\\d+\\.\\d+\\.\\d+-\\d+)-amd64$"))
        // A fresh cache, so the sweep announces straight away instead of going to the network.
        store.setRelease(Release(version: VersionToken.parse("3.3.5-3")!,
                                 isoURL: URL(string: "https://example.invalid/c.iso")!,
                                 fileName: "c.iso", sizeBytes: 1 << 30),
                         for: ReleaseKey(entryID: "clonezilla-live", channelID: "default"))
        let drive = try store.registerFlashedDrive(
            device: device(labels: ["3.3.3-37-amd64"]), entryID: "clonezilla-live", channelID: "default",
            detected: store.detectedContents(for: device(labels: ["3.3.3-37-amd64"])))
        return (store, drive, recorder)
    }

    /// `labels` are the mounted volumes; `partitions` the names the system gives
    /// partitions before (or without) mounting them.
    private func device(labels: [String], partitions: [String] = [],
                        layout: [PartitionInfo] = [], readable: Bool = true) -> FlashDevice {
        var stick = FlashDevice(bsdName: "disk4", displayName: "SanDisk Cruzer Blade", sizeBytes: 32 << 30,
                                isWholeDisk: true, isExternal: true, isRemovableOrEjectable: true,
                                isUSB: true, isBootDisk: false,
                                hardwareID: HardwareID(vendorID: 0x0781, productID: 0x5583,
                                                       serialNumber: "SERIAL-1"),
                                volumeNames: labels, volumeUUIDs: ["VOL-1"])
        stick.partitionLabels = partitions
        stick.partitions = layout
        stick.partitionsReadable = readable
        return stick
    }

    private func waitUntil(timeout: TimeInterval = 3, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    /// Long enough for a notice that was going to be posted to have been.
    private func settle() async throws { try await Task.sleep(nanoseconds: 100_000_000) }

    func testTheNormalAttachStillAnnouncesTheUpdate() async throws {
        let (store, _, recorder) = try await makeStore()
        let monitor = DriveMonitor(store: store)
        monitor.applyDevices([device(labels: ["3.3.3-37-amd64"])])
        let posted = await waitUntil { recorder.driveNotices.count == 1 }
        XCTAssertTrue(posted)
    }

    func testNothingIsAnnouncedBeforeTheDeviceHasSaidWhatItHolds() async throws {
        let (store, drive, recorder) = try await makeStore()
        let monitor = DriveMonitor(store: store)
        monitor.labelGracePeriod = 30

        monitor.applyDevices([device(labels: [])])      // attached, nothing mounted yet
        XCTAssertTrue(monitor.isAwaitingLabels(drive.id))
        XCTAssertFalse(store.hasAnnounced(drive.id))

        monitor.applyDevices([device(labels: ["3.3.3-37-amd64"])])   // the volume mounts
        XCTAssertFalse(monitor.isAwaitingLabels(drive.id))
        let posted = await waitUntil { recorder.driveNotices.count == 1 }
        XCTAssertTrue(posted)
    }

    /// The real order: the partitions appear and are named before anything is
    /// mounted, and the non-Ventoy contents check can only use a mounted name.
    func testPartitionNamesBeforeTheMountDoNotEndTheWait() async throws {
        let (store, drive, recorder) = try await makeStore()
        let monitor = DriveMonitor(store: store)
        monitor.labelGracePeriod = 30

        monitor.applyDevices([device(labels: [], partitions: ["DT50", "EFI"])])
        XCTAssertTrue(monitor.isAwaitingLabels(drive.id), "still waiting for the mount")
        XCTAssertFalse(store.hasAnnounced(drive.id))

        // The mount shows a label that fits nothing recorded: contents changed, nothing posted.
        monitor.applyDevices([device(labels: ["DT50"], partitions: ["DT50", "EFI"])])
        XCTAssertFalse(monitor.isAwaitingLabels(drive.id))
        XCTAssertNotNil(store.flashOfferHold(for: try XCTUnwrap(store.drive(id: drive.id))))
        try await settle()
        XCTAssertTrue(recorder.driveNotices.isEmpty)
        XCTAssertFalse(store.hasAnnounced(drive.id))
    }

    func testAVentoyLayoutIsKnownAtAttachWithoutAnyMountedVolume() async throws {
        let (store, drive, recorder) = try await makeStore()
        let monitor = DriveMonitor(store: store)
        monitor.labelGracePeriod = 30

        // Only the data partition has shown up; its name is enough to know.
        monitor.applyDevices([device(labels: [], partitions: ["Ventoy"])])
        XCTAssertFalse(monitor.isAwaitingLabels(drive.id))
        XCTAssertNotNil(store.flashOfferHold(for: try XCTUnwrap(store.drive(id: drive.id))))
        XCTAssertFalse(store.hasAnnounced(drive.id))
        try await settle()
        XCTAssertTrue(recorder.driveNotices.isEmpty)
    }

    func testAVentoyShapedLayoutIsKnownAtAttachWithNoNameAtAll() async throws {
        let (store, drive, recorder) = try await makeStore()
        let monitor = DriveMonitor(store: store)
        monitor.labelGracePeriod = 30

        let shape = [PartitionInfo(index: 1, sizeBytes: (32 << 30) - (33 << 20), contentType: "Windows_NTFS",
                                   startBytes: 1 << 20),
                     PartitionInfo(index: 2, sizeBytes: 32 << 20, contentType: "0xEF",
                                   startBytes: (32 << 30) - (32 << 20))]
        monitor.applyDevices([device(labels: [], layout: shape)])
        XCTAssertFalse(monitor.isAwaitingLabels(drive.id))
        XCTAssertFalse(store.hasAnnounced(drive.id))
        try await settle()
        XCTAssertTrue(recorder.driveNotices.isEmpty)
    }

    /// A partial scan is not settled evidence: the mounted label is there, but a
    /// partition the system lists cannot be described yet, so the wait goes on.
    func testAPartialScanKeepsTheWaitGoing() async throws {
        let (store, drive, recorder) = try await makeStore()
        let monitor = DriveMonitor(store: store)
        monitor.labelGracePeriod = 30

        monitor.applyDevices([device(labels: ["3.3.3-37-amd64"], readable: false)])
        XCTAssertTrue(monitor.isAwaitingLabels(drive.id))
        XCTAssertFalse(store.hasAnnounced(drive.id))
        try await settle()
        XCTAssertTrue(recorder.driveNotices.isEmpty)

        monitor.applyDevices([device(labels: ["3.3.3-37-amd64"], readable: true)])
        XCTAssertFalse(monitor.isAwaitingLabels(drive.id))
        let posted = await waitUntil { recorder.driveNotices.count == 1 }
        XCTAssertTrue(posted)
    }

    func testAStickThatTurnsOutToBeVentoyIsNeverAnnounced() async throws {
        let (store, drive, recorder) = try await makeStore()
        let monitor = DriveMonitor(store: store)
        monitor.labelGracePeriod = 30

        monitor.applyDevices([device(labels: [])])
        monitor.applyDevices([device(labels: ["Ventoy"])])
        monitor.applyDevices([device(labels: ["Ventoy"])])
        try await settle()

        XCTAssertTrue(recorder.driveNotices.isEmpty)
        XCTAssertNotNil(store.flashOfferHold(for: try XCTUnwrap(store.drive(id: drive.id))))
        // And nothing is remembered as announced, so a later honest answer is not swallowed.
        XCTAssertFalse(store.hasAnnounced(drive.id))
    }

    func testAStickThatNeverShowsALabelIsAnnouncedAfterTheGracePeriod() async throws {
        let (store, drive, recorder) = try await makeStore()
        let monitor = DriveMonitor(store: store)
        monitor.labelGracePeriod = 0.05
        monitor.deviceSource = { [device = device(labels: [])] in [device] }

        monitor.applyDevices([device(labels: [])])
        XCTAssertTrue(monitor.isAwaitingLabels(drive.id))
        XCTAssertTrue(recorder.driveNotices.isEmpty)
        let posted = await waitUntil { recorder.driveNotices.count == 1 }
        XCTAssertTrue(posted)
        XCTAssertFalse(monitor.isAwaitingLabels(drive.id))
    }

    func testUnpluggingCancelsTheWait() async throws {
        let (store, drive, recorder) = try await makeStore()
        let monitor = DriveMonitor(store: store)
        monitor.labelGracePeriod = 0.05
        monitor.deviceSource = { [] }

        monitor.applyDevices([device(labels: [])])
        XCTAssertTrue(monitor.isAwaitingLabels(drive.id))
        monitor.applyDevices([])
        XCTAssertFalse(monitor.isAwaitingLabels(drive.id))
        try await Task.sleep(nanoseconds: 200_000_000)   // well past the grace period
        XCTAssertTrue(recorder.driveNotices.isEmpty)
        XCTAssertFalse(store.hasAnnounced(drive.id))
    }

    // MARK: - The timer re-reads the device

    /// A sweep source the test can change between attach and expiry.
    private final class Source {
        var devices: [FlashDevice] = []
    }

    /// Labels that appear after attach, with no mount callback to trigger a
    /// sweep, are found when the timer expires and the device is read again.
    func testTheGraceTimerReReadsTheDeviceBeforeAnnouncing() async throws {
        let (store, drive, recorder) = try await makeStore()
        let monitor = DriveMonitor(store: store)
        monitor.labelGracePeriod = 0.05
        let source = Source()
        monitor.deviceSource = { source.devices }

        monitor.applyDevices([device(labels: [])])
        source.devices = [device(labels: ["3.3.3-37-amd64"])]   // mounted since, unannounced

        let posted = await waitUntil { recorder.driveNotices.count == 1 }
        XCTAssertTrue(posted)
        XCTAssertFalse(monitor.isAwaitingLabels(drive.id))
    }

    func testTheGraceTimerDoesNotAnnounceAStickThatTurnedOutToBeVentoy() async throws {
        let (store, drive, recorder) = try await makeStore()
        let monitor = DriveMonitor(store: store)
        monitor.labelGracePeriod = 0.05
        let source = Source()
        monitor.deviceSource = { source.devices }

        monitor.applyDevices([device(labels: [])])
        source.devices = [device(labels: ["Ventoy"])]

        let finished = await waitUntil { !monitor.isAwaitingLabels(drive.id) }
        XCTAssertTrue(finished)
        try await settle()
        XCTAssertTrue(recorder.driveNotices.isEmpty)
        XCTAssertFalse(store.hasAnnounced(drive.id))
        XCTAssertNotNil(store.flashOfferHold(for: try XCTUnwrap(store.drive(id: drive.id))))
    }

    // MARK: - The grace timer does not announce on an incomplete scan

    func testAnIncompleteScanAtExpiryIsNotAnnouncedAndTheWaitContinues() async throws {
        let (store, drive, recorder) = try await makeStore()
        let monitor = DriveMonitor(store: store)
        monitor.labelGracePeriod = 0.03
        var reads = 0
        monitor.deviceSource = {
            reads += 1
            // Two expiries see a half-read device; the third sees the whole of it.
            return reads <= 2 ? [self.device(labels: [], readable: false)]
                              : [self.device(labels: ["Ventoy"], partitions: ["Ventoy"])]
        }

        monitor.applyDevices([device(labels: [], readable: false)])
        let finished = await waitUntil { !monitor.isAwaitingLabels(drive.id) }
        XCTAssertTrue(finished)
        XCTAssertGreaterThanOrEqual(reads, 3, "it kept waiting while the scan was incomplete")
        try await settle()
        XCTAssertTrue(recorder.driveNotices.isEmpty)
        XCTAssertFalse(store.hasAnnounced(drive.id))
        XCTAssertNotNil(store.flashOfferHold(for: try XCTUnwrap(store.drive(id: drive.id))))
    }

    func testAScanThatNeverCompletesIsGivenUpOnWithoutAnnouncing() async throws {
        let (store, drive, recorder) = try await makeStore()
        let monitor = DriveMonitor(store: store)
        monitor.labelGracePeriod = 0.02
        monitor.labelGraceExtensions = 2
        var reads = 0
        monitor.deviceSource = {
            reads += 1
            return [self.device(labels: [], readable: false)]
        }

        monitor.applyDevices([device(labels: [], readable: false)])
        let finished = await waitUntil { !monitor.isAwaitingLabels(drive.id) }
        XCTAssertTrue(finished)
        XCTAssertEqual(reads, 3, "the first period and two extensions, then it stops")
        try await settle()
        XCTAssertEqual(reads, 3, "and nothing keeps polling")
        XCTAssertTrue(recorder.driveNotices.isEmpty)
        XCTAssertFalse(store.hasAnnounced(drive.id))
    }

    /// Giving up on the timer must not give up on the notice: a later sweep that
    /// finds the device complete and matching announces it, once.
    func testANoticeSkippedWhenTheWaitRanOutIsResolvedByALaterCompleteSweep() async throws {
        let (store, drive, recorder) = try await makeStore()
        let monitor = DriveMonitor(store: store)
        monitor.labelGracePeriod = 0.02
        monitor.labelGraceExtensions = 1
        monitor.deviceSource = { [self.device(labels: [], readable: false)] }

        monitor.applyDevices([device(labels: [], readable: false)])
        let gaveUp = await waitUntil { !monitor.isAwaitingLabels(drive.id) }
        XCTAssertTrue(gaveUp)
        try await settle()
        XCTAssertTrue(recorder.driveNotices.isEmpty)

        // The drive was never unplugged. A mount brings a complete, matching scan.
        monitor.applyDevices([device(labels: ["3.3.3-37-amd64"], partitions: ["3.3.3-37-amd64"],
                                     layout: [], readable: true)])
        let posted = await waitUntil { recorder.driveNotices.count == 1 }
        XCTAssertTrue(posted)
        // And only once: the next sweep has nothing left to resolve.
        monitor.applyDevices([device(labels: ["3.3.3-37-amd64"])])
        try await settle()
        XCTAssertEqual(recorder.driveNotices.count, 1)
    }

    /// A device that never mounts anything has no label to wait for: a complete
    /// scan is enough to resolve a skipped notice (and a Ventoy drive is still
    /// kept quiet by the hold).
    func testANoticeSkippedOnAnIncompleteScanIsResolvedByACompleteScanWithNoLabels() async throws {
        let (store, drive, recorder) = try await makeStore()
        let monitor = DriveMonitor(store: store)
        monitor.labelGracePeriod = 0.02
        monitor.labelGraceExtensions = 0
        monitor.deviceSource = { [self.device(labels: [], readable: false)] }

        monitor.applyDevices([device(labels: [], readable: false)])
        let gaveUp = await waitUntil { monitor.isUnannounced(drive.id) }
        XCTAssertTrue(gaveUp)
        XCTAssertTrue(recorder.driveNotices.isEmpty)

        // Rescan: nothing mounted, no names, but every partition was read and it is a plain image.
        let image = [PartitionInfo(index: 1, sizeBytes: 450 << 20, contentType: "0x00", startBytes: 64 * 512)]
        monitor.applyDevices([device(labels: [], layout: image, readable: true)])
        XCTAssertFalse(monitor.isUnannounced(drive.id))
        let posted = await waitUntil { recorder.driveNotices.count == 1 }
        XCTAssertTrue(posted)
        monitor.applyDevices([device(labels: [], layout: image, readable: true)])
        try await settle()
        XCTAssertEqual(recorder.driveNotices.count, 1)
    }

    func testASkippedNoticeIsNotResolvedForAVentoyDrive() async throws {
        let (store, drive, recorder) = try await makeStore()
        let monitor = DriveMonitor(store: store)
        monitor.labelGracePeriod = 0.02
        monitor.labelGraceExtensions = 0
        monitor.deviceSource = { [self.device(labels: [], readable: false)] }
        monitor.applyDevices([device(labels: [], readable: false)])
        let gaveUp = await waitUntil { monitor.isUnannounced(drive.id) }
        XCTAssertTrue(gaveUp)

        monitor.applyDevices([device(labels: [], partitions: ["Ventoy"], readable: true)])
        XCTAssertFalse(monitor.isUnannounced(drive.id))
        try await settle()
        XCTAssertTrue(recorder.driveNotices.isEmpty)
        XCTAssertFalse(store.hasAnnounced(drive.id))
    }

    /// Unplug forgets a skipped notice: the same stick plugged back in is a new
    /// attach, waits as one, and is announced once when a complete matching scan arrives.
    func testANoticeSkippedOnAnIncompleteScanIsForgottenWhenTheDriveIsUnplugged() async throws {
        let (store, drive, recorder) = try await makeStore()
        let monitor = DriveMonitor(store: store)
        monitor.labelGracePeriod = 0.02
        monitor.labelGraceExtensions = 0
        monitor.deviceSource = { [self.device(labels: [], readable: false)] }

        monitor.applyDevices([device(labels: [], readable: false)])
        let gaveUp = await waitUntil { monitor.isUnannounced(drive.id) }
        XCTAssertTrue(gaveUp)
        monitor.applyDevices([])                                   // unplugged
        XCTAssertFalse(monitor.isUnannounced(drive.id))
        XCTAssertFalse(monitor.isAwaitingLabels(drive.id))

        monitor.labelGracePeriod = 30
        monitor.applyDevices([device(labels: [], readable: false)])  // plugged back in, still half-read
        XCTAssertTrue(monitor.isAwaitingLabels(drive.id), "a new attach waits as one")
        try await settle()
        XCTAssertTrue(recorder.driveNotices.isEmpty)

        monitor.applyDevices([device(labels: ["3.3.3-37-amd64"])])   // the complete, matching scan
        let posted = await waitUntil { recorder.driveNotices.count == 1 }
        XCTAssertTrue(posted)
        monitor.applyDevices([device(labels: ["3.3.3-37-amd64"])])
        try await settle()
        XCTAssertEqual(recorder.driveNotices.count, 1)
        XCTAssertFalse(monitor.isUnannounced(drive.id))
    }

    // MARK: - A sweep during Isotope's own write adds nothing to history (PRD F74)

    private func beginFlash(_ store: AppStore, drive: ManagedDrive) -> UUID {
        let request = FlashRequest(
            driveID: drive.id, driveName: drive.displayName, assignmentID: drive.assignments[0].id,
            entryID: "clonezilla-live", channelID: "default", title: "Clonezilla Live",
            release: Release(version: VersionToken.parse("3.3.5-3")!,
                             isoURL: URL(string: "https://example.invalid/c.iso")!,
                             fileName: "c.iso", sizeBytes: 1 << 30),
            bsdName: "disk4", deviceName: "SanDisk Cruzer Blade", verifyAfterWrite: false,
            expectedHardwareID: drive.hardwareID!, expectedSizeBytes: 32 << 30)
        store.beginFlashOperation(for: request)
        return request.id
    }

    func testAMountSweepWhileTheFlashIsWritingWritesNoFalseHistoryLine() async throws {
        let (store, drive, _) = try await makeStore()
        var recorded = try XCTUnwrap(store.drive(id: drive.id))
        recorded.assignments[0].installed = InstalledISO(fileName: "3.3.3-37-amd64",
                                                         version: VersionToken.parse("3.3.3-37"), placedByApp: true)
        store.updateDrive(recorded)
        let monitor = DriveMonitor(store: store)
        monitor.labelGracePeriod = 30
        let operation = beginFlash(store, drive: recorded)

        // Control: while the image is still downloading, the sweep works as before
        // (the engine's second gate check needs it to).
        store.updateOperationPhase(id: operation, phase: .downloading, totalBytes: nil)
        monitor.applyDevices([device(labels: ["3.3.4-1-amd64"])])
        XCTAssertEqual(store.history.count, 1)
        XCTAssertEqual(store.drive(id: drive.id)?.assignments[0].installed?.version, VersionToken.parse("3.3.4-1"))

        // Once the write begins, the new image's own mount is not "re-imaged elsewhere".
        var reset = try XCTUnwrap(store.drive(id: drive.id))
        reset.assignments[0].installed = InstalledISO(fileName: "x", version: VersionToken.parse("3.3.3-37"),
                                                      placedByApp: true)
        store.updateDrive(reset)
        let before = store.history.count
        for phase in [UpdateOperationState.Phase.flashing, .verifyingDevice, .finishing] {
            store.updateOperationPhase(id: operation, phase: phase, totalBytes: 1 << 30)
            monitor.applyDevices([device(labels: ["3.3.5-3-amd64"])])
            XCTAssertEqual(store.history.count, before, "\(phase)")
            let installed = try XCTUnwrap(store.drive(id: drive.id)?.assignments[0].installed)
            XCTAssertEqual(installed.version, VersionToken.parse("3.3.3-37"), "\(phase)")
            XCTAssertTrue(installed.placedByApp, "\(phase)")
        }
    }
}

@MainActor
private extension AppStore {
    func hasAnnounced(_ driveID: UUID) -> Bool {
        announcementsInFlight[driveID]?.isEmpty == false
            || drive(id: driveID)?.announcedReleases?.isEmpty == false
    }
}
