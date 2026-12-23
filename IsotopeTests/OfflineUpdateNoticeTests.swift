import IsotopeCore
import XCTest
@testable import Isotope

/// What the next catalog check answers; nil means the Mac is offline.
private final class SwitchableProvider: VersionProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var _version: String?
    var version: String? {
        get { lock.withLock { _version } }
        set { lock.withLock { _version = newValue } }
    }

    func fetchLatest(config: ProviderConfig) async throws -> Release {
        guard let version else { throw URLError(.notConnectedToInternet) }
        return Release(version: VersionToken.parse(version)!, fileName: "ubuntu-\(version).iso")
    }
}

/// PRD F80: update notices for drives that are not plugged in, once per release
/// per drive. Real catalog checks against a fake source; nothing touches a drive.
@MainActor
final class OfflineUpdateNoticeTests: XCTestCase {
    private var root: URL!
    private var volume: URL!
    private let provider = SwitchableProvider()
    private let suite = "IsotopeOfflineNoticeTests-\(UUID().uuidString)"

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("IsotopeOfflineNotice-\(UUID().uuidString)")
        volume = root.appendingPathComponent("VENTOY", isDirectory: true)
        try FileManager.default.createDirectory(at: volume, withIntermediateDirectories: true)
        provider.version = "24.04"
    }

    override func tearDownWithError() throws {
        UserDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    private func makeStore() async throws -> (AppStore, RecordingNotificationService) {
        let store = AppStore(locations: StoreLocations(root: root.appendingPathComponent("state")),
                             catalogResourceURL: nil,
                             catalogService: CatalogService(resolver: provider),
                             settings: AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite))))
        let path = volume.path
        store.driveProbe = DriveProbe(
            info: { url in
                VolumeInfo(url: url, volumeUUID: "UUID-A", name: "VENTOY", capacityBytes: 64 << 30,
                           availableBytes: 32 << 30, isReadOnly: false, isRemovable: true)
            },
            bookmark: { _ in Data(path.utf8) },
            listISOs: { _, _ in ["ubuntu-22.04.iso"] })
        await store.loadAtLaunch()
        let recorder = RecordingNotificationService()
        store.notifications = recorder
        return (store, recorder)
    }

    /// A registered drive holding 22.04, then unplugged.
    private func makeAwayDrive(in store: AppStore) throws -> ManagedDrive {
        store.addCustomEntry(CatalogEntry(
            id: "ubuntu", name: "Ubuntu", kind: .linux,
            channels: [Channel(id: "lts", name: "LTS",
                               provider: .staticURL(url: URL(string: "https://example.test/u.iso")!,
                                                    checksumURL: nil))],
            isBuiltIn: false))
        var drive = try store.registerDrive(at: volume)
        drive.assignments = [Assignment(entryID: "ubuntu", channelID: "lts", installed: InstalledISO(
            fileName: "ubuntu-22.04.iso", version: VersionToken.parse("22.04"), placedByApp: true))]
        store.updateDrive(drive)
        store.markDisconnected(volumeUUID: drive.volumeUUID)
        return drive
    }

    private func settle() async throws { try await Task.sleep(nanoseconds: 100_000_000) }

    func testAnUnpluggedDriveIsToldOnceAcrossChecksAndRelaunches() async throws {
        let (store, recorder) = try await makeStore()
        let drive = try makeAwayDrive(in: store)

        await store.refreshCatalog()
        try await settle()
        XCTAssertEqual(recorder.driveNotices.map(\.summaries), [["Ubuntu 24.04"]])
        XCTAssertEqual(recorder.driveNotices.first?.connected, false)
        XCTAssertEqual(store.drive(id: drive.id)?.announcedReleases, ["ubuntu#lts@24.04"])

        await store.refreshCatalog()
        try await settle()
        XCTAssertEqual(recorder.driveNotices.count, 1)

        let (relaunched, second) = try await makeStore()
        await relaunched.refreshCatalog()
        try await settle()
        XCTAssertTrue(second.driveNotices.isEmpty)

        provider.version = "26.04"
        await relaunched.refreshCatalog()
        try await settle()
        XCTAssertEqual(second.driveNotices.map(\.summaries), [["Ubuntu 26.04"]])
    }

    func testNothingIsRememberedWhileNotificationsAreOffOrRefused() async throws {
        let (store, recorder) = try await makeStore()
        let drive = try makeAwayDrive(in: store)

        store.settings.notificationsEnabled = false
        await store.refreshCatalog()
        try await settle()
        XCTAssertNil(store.drive(id: drive.id)?.announcedReleases)

        store.settings.notificationsEnabled = true
        recorder.refuseDriveNotices(true)
        await store.refreshCatalog()
        try await settle()
        XCTAssertNil(store.drive(id: drive.id)?.announcedReleases)

        recorder.refuseDriveNotices(false)
        await store.refreshCatalog()
        try await settle()
        XCTAssertEqual(recorder.driveNotices.count, 1)
    }

    func testAnOfflineCheckAnnouncesNothingFromTheCache() async throws {
        let (store, recorder) = try await makeStore()
        _ = try makeAwayDrive(in: store)
        store.settings.notificationsEnabled = false
        await store.refreshCatalog()                  // caches 24.04 without telling
        store.settings.notificationsEnabled = true

        provider.version = nil
        await store.refreshCatalog()
        try await settle()
        XCTAssertTrue(recorder.driveNotices.isEmpty)
    }

    func testARemovedSourceIsNotAnnounced() async throws {
        let (store, recorder) = try await makeStore()
        let drive = try makeAwayDrive(in: store)
        store.settings.notificationsEnabled = false
        await store.refreshCatalog()
        store.settings.notificationsEnabled = true
        store.removeCustomEntry(id: "ubuntu")

        // Its release and check result are still in memory.
        store.announceUpdates(for: drive.id)
        try await settle()
        XCTAssertTrue(recorder.driveNotices.isEmpty)
    }

    func testARunningOperationOnOneISOLeavesTheOthersAnnounced() async throws {
        let (store, recorder) = try await makeStore()
        var drive = try makeAwayDrive(in: store)
        store.addCustomEntry(CatalogEntry(
            id: "debian", name: "Debian", kind: .linux,
            channels: [Channel(id: "stable", name: "Stable",
                               provider: .staticURL(url: URL(string: "https://example.test/d.iso")!,
                                                    checksumURL: nil))],
            isBuiltIn: false))
        drive = try XCTUnwrap(store.drive(id: drive.id))
        drive.assignments.append(Assignment(entryID: "debian", channelID: "stable", installed: InstalledISO(
            fileName: "debian-22.04.iso", version: VersionToken.parse("22.04"), placedByApp: true)))
        store.updateDrive(drive)
        var busy = UpdateOperationState(id: UUID(), driveID: drive.id, driveName: drive.displayName,
                                        assignmentID: drive.assignments[0].id, entryID: "ubuntu",
                                        channelID: "lts", title: "Ubuntu",
                                        fileName: "ubuntu-24.04.iso", version: "24.04")
        busy.isPaused = true
        store.operations = [busy]

        await store.refreshCatalog()
        try await settle()
        XCTAssertEqual(recorder.driveNotices.map(\.summaries), [["Debian 24.04"]])
    }

    func testAConnectedDriveIsLeftToTheMonitor() async throws {
        let (store, recorder) = try await makeStore()
        let drive = try makeAwayDrive(in: store)
        let info = VolumeInfo(url: volume, volumeUUID: drive.volumeUUID, name: "VENTOY",
                              capacityBytes: 64 << 30, availableBytes: 32 << 30,
                              isReadOnly: false, isRemovable: true)
        store.markConnected(try XCTUnwrap(store.drive(id: drive.id)), info: info)

        await store.refreshCatalog()                  // no monitor: nothing scans it
        try await settle()
        XCTAssertTrue(recorder.driveNotices.isEmpty)

        let monitor = DriveMonitor(store: store)
        await store.refreshCatalog()
        try await settle()
        XCTAssertEqual(recorder.driveNotices.map(\.connected), [true])
        withExtendedLifetime(monitor) {}
    }

    func testTheStatusNamesTheUpdatesAnUnpluggedDriveIsWaitingFor() async throws {
        let (store, _) = try await makeStore()
        let drive = try makeAwayDrive(in: store)
        await store.refreshCatalog()
        let away = try XCTUnwrap(store.drive(id: drive.id))

        XCTAssertEqual(store.status(of: away), .disconnected)
        XCTAssertEqual(store.statusSummary(of: away), "Not connected · 1 update available")
        XCTAssertNotNil(store.awayNote(for: away))

        store.setIssue(.changed(volumeName: "OTHER", foundUUID: "B"), for: drive.id)
        XCTAssertTrue(store.knownUpdatesWhileAway(on: away).isEmpty)
    }
}
