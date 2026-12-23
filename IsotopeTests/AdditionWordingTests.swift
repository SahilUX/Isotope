import IsotopeCore
import XCTest
@testable import Isotope

/// PRD F78: an assignment with nothing installed is something to add, not an
/// update — in the counts, the confirmation, the history line and the notices.
@MainActor
final class AdditionWordingTests: XCTestCase {
    private var root: URL!
    private var volume: URL!
    private let suite = "IsotopeAdditionTests-\(UUID().uuidString)"

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("IsotopeAddTests-\(UUID().uuidString)")
        volume = root.appendingPathComponent("VENTOY", isDirectory: true)
        try FileManager.default.createDirectory(at: volume, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        UserDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    private func makeStore() async throws -> (AppStore, RecordingNotificationService, UUID) {
        let store = AppStore(locations: StoreLocations(root: root.appendingPathComponent("state")),
                             catalogResourceURL: nil,
                             settings: AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite))))
        let path = volume.path
        store.driveProbe = DriveProbe(
            info: { url in
                VolumeInfo(url: url, volumeUUID: "UUID-A", name: "VENTOY", capacityBytes: 64 << 30,
                           availableBytes: 32 << 30, isReadOnly: false, isRemovable: true)
            },
            bookmark: { _ in Data(path.utf8) },
            listISOs: { _, _ in [] })
        await store.loadAtLaunch()
        let recorder = RecordingNotificationService()
        store.notifications = recorder
        for id in ["arch", "ubuntu"] {
            store.addCustomEntry(CatalogEntry(
                id: id, name: id.capitalized, kind: .linux,
                channels: [Channel(id: "default", name: "Stable",
                                   provider: .staticURL(url: URL(string: "https://example.test/\(id).iso")!,
                                                        checksumURL: nil))],
                isBuiltIn: false))
            store.setRelease(Release(version: .parse("2.0")!,
                                     isoURL: URL(string: "https://example.test/\(id).iso")!,
                                     fileName: "\(id)-2.0.iso"),
                             for: ReleaseKey(entryID: id, channelID: "default"))
        }
        return (store, recorder, try store.registerDrive(at: volume).id)
    }

    /// One outdated Ubuntu and an Arch that was never on the drive.
    private func addMix(to store: AppStore, driveID: UUID) throws -> (add: UUID, update: UUID) {
        let added = try XCTUnwrap(store.addAssignment(entryID: "arch", channelID: "default", to: driveID))
        let updated = try XCTUnwrap(store.addAssignment(entryID: "ubuntu", channelID: "default", to: driveID))
        var drive = try XCTUnwrap(store.drive(id: driveID))
        drive.assignments[1].installed = InstalledISO(fileName: "ubuntu-1.0.iso",
                                                      version: .parse("1.0"), placedByApp: true)
        store.updateDrive(drive)
        return (added.id, updated.id)
    }

    func testAnEmptyAssignmentCountsAsToAdd() async throws {
        let (store, _, driveID) = try await makeStore()
        store.addAssignment(entryID: "arch", channelID: "default", to: driveID)
        let drive = try XCTUnwrap(store.drive(id: driveID))

        XCTAssertEqual(store.status(of: drive), .pending(PendingWork(additions: 1)))
        XCTAssertEqual(store.status(of: drive).summary, "1 to add")
    }

    func testAMixCountsBothAndWordsThePlan() async throws {
        let (store, _, driveID) = try await makeStore()
        _ = try addMix(to: store, driveID: driveID)
        let drive = try XCTUnwrap(store.drive(id: driveID))

        XCTAssertEqual(store.status(of: drive).summary, "1 update available · 1 to add")
        let plan = store.updatePlanForAllStale(driveID: driveID)
        XCTAssertEqual(plan.items.map(\.isAddition), [true, false])
        XCTAssertEqual(UpdatePlan.work(of: plan.items).verb, "Add and Update")
    }

    func testTheConnectNoticeNeverListsAnISOThatWasNeverOnTheDrive() async throws {
        let (store, recorder, driveID) = try await makeStore()
        _ = try addMix(to: store, driveID: driveID)

        store.announceUpdates(for: driveID)
        try await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(recorder.driveNotices.map(\.summaries), [["Ubuntu 2.0"]])
    }

    func testADriveWithOnlyAdditionsPostsNothing() async throws {
        let (store, recorder, driveID) = try await makeStore()
        store.addAssignment(entryID: "arch", channelID: "default", to: driveID)

        store.announceUpdates(for: driveID)
        try await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertTrue(recorder.driveNotices.isEmpty)
    }

    func testHistorySaysAddedForAFirstPlacementAndUpdatedForAReplacement() async throws {
        let (store, _, driveID) = try await makeStore()
        let ids = try addMix(to: store, driveID: driveID)

        for (assignmentID, entryID) in [(ids.add, "arch"), (ids.update, "ubuntu")] {
            let release = try XCTUnwrap(store.release(for: ReleaseKey(entryID: entryID, channelID: "default")))
            let request = UpdateRequest(driveID: driveID, driveName: "VENTOY", assignmentID: assignmentID,
                                        entryID: entryID, channelID: "default",
                                        title: entryID.capitalized, release: release)
            store.beginOperation(for: request)
            store.finishOperation(request: request, result: .success(PlacedISO(
                fileName: "\(entryID)-2.0.iso", version: release.version, sizeBytes: 10)))
        }

        let messages = store.history.compactMap(\.message)
        XCTAssertTrue(messages.contains { $0.hasPrefix("Arch 2.0 added to “VENTOY”") }, "\(messages)")
        XCTAssertTrue(messages.contains { $0.hasPrefix("Ubuntu 2.0 updated on “VENTOY”") }, "\(messages)")
    }

    func testAFlashedDriveThatRecordsNothingDoesNotClaimAnUpdate() async throws {
        let (store, _, _) = try await makeStore()
        let stick = FlashDevice(bsdName: "disk4", displayName: "Stick", sizeBytes: 32 << 30,
                                isWholeDisk: true, isExternal: true, isRemovableOrEjectable: true,
                                isUSB: true, isBootDisk: false,
                                hardwareID: HardwareID(vendorID: 1, productID: 2, serialNumber: "S"),
                                volumeNames: [], volumeUUIDs: [])
        let drive = try store.registerFlashedDrive(device: stick, entryID: "arch", channelID: "default")
        store.attachedDevices = [stick]

        XCTAssertEqual(store.status(of: try XCTUnwrap(store.drive(id: drive.id))),
                       .pending(PendingWork(flashes: 1)))
    }
}
