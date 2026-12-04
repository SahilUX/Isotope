import IsotopeCore
import XCTest
@testable import Isotope

/// PRD F74 — the attach-time "update available" notice waits until the device
/// has said what it holds. Driven through `DriveMonitor.applyDevices` with fake
/// devices; no DiskArbitration, no timers beyond the monitor's own grace period.
@MainActor
final class FlashedAnnouncementTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("IsotopeAnnounceTests-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeStore() async throws -> (AppStore, ManagedDrive, RecordingNotificationService) {
        let store = AppStore(locations: StoreLocations(root: root), catalogResourceURL: nil)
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

    private func device(labels: [String], partitions: [String] = []) -> FlashDevice {
        var stick = FlashDevice(bsdName: "disk4", displayName: "SanDisk Cruzer Blade", sizeBytes: 32 << 30,
                                isWholeDisk: true, isExternal: true, isRemovableOrEjectable: true,
                                isUSB: true, isBootDisk: false,
                                hardwareID: HardwareID(vendorID: 0x0781, productID: 0x5583,
                                                       serialNumber: "SERIAL-1"),
                                volumeNames: labels, volumeUUIDs: ["VOL-1"])
        stick.partitionLabels = partitions
        return stick
    }

    private func settle() async throws { try await Task.sleep(nanoseconds: 120_000_000) }

    func testTheNormalAttachStillAnnouncesTheUpdate() async throws {
        let (store, _, recorder) = try await makeStore()
        let monitor = DriveMonitor(store: store)
        monitor.applyDevices([device(labels: ["3.3.3-37-amd64"])])
        try await settle()
        XCTAssertEqual(recorder.driveNotices.count, 1)
    }

    func testNothingIsAnnouncedBeforeTheDeviceHasSaidWhatItHolds() async throws {
        let (store, _, recorder) = try await makeStore()
        let monitor = DriveMonitor(store: store)
        monitor.labelGracePeriod = 30

        monitor.applyDevices([device(labels: [])])      // attached, nothing mounted yet
        try await settle()
        XCTAssertTrue(recorder.driveNotices.isEmpty)

        monitor.applyDevices([device(labels: ["3.3.3-37-amd64"])])   // the volume mounts
        try await settle()
        XCTAssertEqual(recorder.driveNotices.count, 1)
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
        XCTAssertNil(store.lastAnnouncedUpdates[drive.id])
    }

    func testAnUnmountedVentoyStickIsKnownAtAttach() async throws {
        let (store, _, recorder) = try await makeStore()
        let monitor = DriveMonitor(store: store)
        monitor.labelGracePeriod = 30

        // DiskArbitration names the partitions at attach, mounted or not.
        monitor.applyDevices([device(labels: [], partitions: ["Ventoy", "VTOYEFI"])])
        try await settle()
        XCTAssertTrue(recorder.driveNotices.isEmpty)
    }

    func testAStickThatNeverShowsALabelIsAnnouncedAfterTheGracePeriod() async throws {
        let (store, _, recorder) = try await makeStore()
        let monitor = DriveMonitor(store: store)
        monitor.labelGracePeriod = 0.05

        monitor.applyDevices([device(labels: [])])
        XCTAssertTrue(recorder.driveNotices.isEmpty)
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(recorder.driveNotices.count, 1)
    }

    func testUnpluggingCancelsTheWait() async throws {
        let (store, _, recorder) = try await makeStore()
        let monitor = DriveMonitor(store: store)
        monitor.labelGracePeriod = 0.05

        monitor.applyDevices([device(labels: [])])
        monitor.applyDevices([])
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertTrue(recorder.driveNotices.isEmpty)
    }
}
