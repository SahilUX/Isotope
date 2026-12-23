import IsotopeCore
import XCTest
@testable import Isotope

/// PRD F76 at the store: the check runs only when asked, only on an idle,
/// connected Ventoy drive, and its result lives in memory.
@MainActor
final class VentoyVersionCheckTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("IsotopeVentoyCheckTests-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// Counts calls; optionally blocks until released, like an open admin prompt.
    final class SpyReader: VentoyVersionProbing, @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private let blocker: DispatchSemaphore?
        private let result: VentoyVersionReading
        private(set) var urls: [URL] = []
        private(set) var identities: [VentoyExpectedIdentity] = []

        init(result: VentoyVersionReading = .known(VentoyVersion("1.1.18")!), gate: DispatchSemaphore? = nil) {
            self.result = result
            self.blocker = gate
        }

        var callCount: Int { lock.withLock { count } }

        func readVersion(volumeURL: URL, expected: VentoyExpectedIdentity, gate: VentoyReadGate) -> VentoyVersionReading {
            lock.withLock { count += 1; urls.append(volumeURL); identities.append(expected) }
            blocker?.wait()
            return result
        }
    }

    /// A mount point that cannot exist, so nothing here could ever reach a real volume.
    private let mountName = "IsotopeTest-\(UUID().uuidString)"

    private func volume(uuid: String = "UUID-A", name: String? = nil) -> (URL, VolumeInfo) {
        let name = name ?? mountName
        let url = URL(fileURLWithPath: "/Volumes/\(name)", isDirectory: true)
        return (url, VolumeInfo(url: url, volumeUUID: uuid, name: name, capacityBytes: 64_000_000_000,
                                availableBytes: 32_000_000_000, isReadOnly: false, isRemovable: true))
    }

    private func makeStore(reader: SpyReader) async throws -> (AppStore, ManagedDrive) {
        let (url, info) = volume()
        let store = AppStore(locations: StoreLocations(root: root), catalogResourceURL: nil)
        store.driveProbe = DriveProbe(info: { _ in info }, bookmark: { Data($0.path.utf8) }, listISOs: { _, _ in [] })
        await store.loadAtLaunch()
        store.ventoyVersionReader = reader
        let drive = try store.registerDrive(at: url)
        return (store, drive)
    }

    private func drivesJSON() throws -> Data {
        try Data(contentsOf: StoreLocations(root: root).drives)
    }

    // MARK: - On demand only

    func testNothingReadsTheStickUntilAskedTo() async throws {
        let reader = SpyReader()
        let (store, drive) = try await makeStore(reader: reader)
        store.markConnected(drive, info: volume().1)
        store.scanAndReconcile(driveID: drive.id)
        store.markDisconnected(volumeUUID: drive.volumeUUID)
        store.markConnected(drive, info: volume().1)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(reader.callCount, 0)
        XCTAssertNil(store.ventoyVersion(for: drive))
    }

    func testTheCheckRecordsTheVersionInMemoryOnly() async throws {
        let reader = SpyReader()
        let (store, drive) = try await makeStore(reader: reader)
        let before = try drivesJSON()

        let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))
        XCTAssertTrue(store.isCheckingVentoyVersion(drive))
        await task.value

        XCTAssertEqual(reader.callCount, 1)
        XCTAssertEqual(reader.urls, [volume().0])
        XCTAssertEqual(reader.identities, [VentoyExpectedIdentity(volumeUUID: "UUID-A")])
        XCTAssertEqual(store.ventoyVersion(for: drive), .known(VentoyVersion("1.1.18")!))
        XCTAssertFalse(store.isCheckingVentoyVersion(drive))
        XCTAssertEqual(try drivesJSON(), before, "drives.json is untouched by a check")
        // And a reload knows nothing of it.
        let reloaded = AppStore(locations: StoreLocations(root: root), catalogResourceURL: nil)
        await reloaded.loadAtLaunch()
        XCTAssertNil(reloaded.ventoyVersion(for: try XCTUnwrap(reloaded.drives.first)))
    }

    func testAnUnknownResultIsShownAsSuch() async throws {
        let reader = SpyReader(result: .unknown("The drive is not Ventoy"))
        let (store, drive) = try await makeStore(reader: reader)
        await store.checkVentoyVersion(driveID: drive.id)?.value
        XCTAssertEqual(store.ventoyVersion(for: drive), .unknown("The drive is not Ventoy"))
        XCTAssertFalse(store.ventoyVersion(for: drive)!.needsSecureBootCANotice)
    }

    /// The notice is keyed by catalog id, so a renamed entry would silence it.
    func testTheNoticesEntriesExistInTheCatalog() async throws {
        let catalog = try XCTUnwrap(Bundle.main.url(forResource: "catalog", withExtension: "json"))
        let store = AppStore(locations: StoreLocations(root: root), catalogResourceURL: catalog)
        await store.loadAtLaunch()
        for id in ["ubuntu-server", "nixos"] {
            XCTAssertNotNil(store.entry(id: id), id)
            XCTAssertNotNil(VentoyVersion("1.1.18")!.notice(trackedEntryIDs: [id]), id)
        }
    }

    // MARK: - When it is available

    func testNotAvailableWhileTheDriveIsNotConnected() async throws {
        let reader = SpyReader()
        let (store, drive) = try await makeStore(reader: reader)
        store.markDisconnected(volumeUUID: drive.volumeUUID)
        XCTAssertNotNil(store.ventoyCheckBlocker(for: drive))
        XCTAssertNil(store.checkVentoyVersion(driveID: drive.id))
        XCTAssertEqual(reader.callCount, 0)
    }

    func testNotAvailableWhileAnUpdateCopyOrFlashIsRunningOnIt() async throws {
        let reader = SpyReader()
        let (store, drive) = try await makeStore(reader: reader)
        XCTAssertNil(store.ventoyCheckBlocker(for: drive))
        store.drivesWithOperationsInFlight.insert(drive.id)
        XCTAssertNotNil(store.ventoyCheckBlocker(for: drive))
        XCTAssertNil(store.checkVentoyVersion(driveID: drive.id))
        XCTAssertEqual(reader.callCount, 0)
        store.drivesWithOperationsInFlight.remove(drive.id)
        XCTAssertNil(store.ventoyCheckBlocker(for: drive))
    }

    func testNotAvailableWhileAFlashRunsAndTheStickCannotBeTold() async throws {
        let reader = SpyReader()
        let (store, drive) = try await makeStore(reader: reader)
        let flashed = try store.registerFlashedDrive(
            device: FlashDevice(bsdName: "disk9", displayName: "Other", sizeBytes: 8 << 30, isWholeDisk: true,
                                isExternal: true, isRemovableOrEjectable: true, isUSB: true, isBootDisk: false,
                                hardwareID: HardwareID(vendorID: 1, productID: 2, serialNumber: "S"),
                                volumeNames: [], volumeUUIDs: ["FLASHED-UUID"]),
            entryID: "x", channelID: "y")
        store.drivesWithOperationsInFlight.insert(flashed.id)
        // The device list does not say which disk is this drive's, so any flash blocks.
        XCTAssertNotNil(store.ventoyCheckBlocker(for: drive))
        store.drivesWithOperationsInFlight.remove(flashed.id)
        XCTAssertNil(store.ventoyCheckBlocker(for: drive))
    }

    func testAFlashOnAnotherDiskDoesNotBlockWhenThisDisksKnown() async throws {
        let reader = SpyReader()
        let (store, drive) = try await makeStore(reader: reader)
        let other = FlashDevice(bsdName: "disk9", displayName: "Other", sizeBytes: 8 << 30, isWholeDisk: true,
                                isExternal: true, isRemovableOrEjectable: true, isUSB: true, isBootDisk: false,
                                hardwareID: HardwareID(vendorID: 1, productID: 2, serialNumber: "S"),
                                volumeNames: [], volumeUUIDs: ["FLASHED-UUID"])
        let mine = FlashDevice(bsdName: "disk4", displayName: "Ventoy", sizeBytes: 64 << 30, isWholeDisk: true,
                               isExternal: true, isRemovableOrEjectable: true, isUSB: true, isBootDisk: false,
                               hardwareID: HardwareID(vendorID: 3, productID: 4, serialNumber: "V"),
                               volumeNames: ["VENTOY"], volumeUUIDs: ["uuid-a"])
        let flashed = try store.registerFlashedDrive(device: other, entryID: "x", channelID: "y")
        store.attachedDevices = [mine, other]
        store.drivesWithOperationsInFlight.insert(flashed.id)
        XCTAssertNil(store.ventoyCheckBlocker(for: drive))
        // The same physical stick registered both ways: blocked. Registration refuses
        // a Ventoy layout, so it was registered before the stick became a Ventoy drive.
        var before = mine
        before.volumeNames = []
        before.volumeUUIDs = []
        let twin = try store.registerFlashedDrive(device: before, entryID: "x", channelID: "y")
        store.drivesWithOperationsInFlight = [twin.id]
        XCTAssertNotNil(store.ventoyCheckBlocker(for: drive))
    }

    func testDisabledWhileACheckRuns() async throws {
        let gate = DispatchSemaphore(value: 0)
        let reader = SpyReader(gate: gate)
        let (store, drive) = try await makeStore(reader: reader)
        let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))
        XCTAssertNotNil(store.ventoyCheckBlocker(for: drive))
        XCTAssertNil(store.checkVentoyVersion(driveID: drive.id), "a second check cannot start")
        gate.signal()
        await task.value
        XCTAssertEqual(reader.callCount, 1)
        XCTAssertNil(store.ventoyCheckBlocker(for: drive))
    }

    func testAFlashedDriveHasNoVentoyCheck() async throws {
        let reader = SpyReader()
        let (store, _) = try await makeStore(reader: reader)
        let flashed = try store.registerFlashedDrive(
            device: FlashDevice(bsdName: "disk9", displayName: "Other", sizeBytes: 8 << 30, isWholeDisk: true,
                                isExternal: true, isRemovableOrEjectable: true, isUSB: true, isBootDisk: false,
                                hardwareID: HardwareID(vendorID: 1, productID: 2, serialNumber: "S"),
                                volumeNames: [], volumeUUIDs: ["FLASHED-UUID"]),
            entryID: "x", channelID: "y")
        XCTAssertNotNil(store.ventoyCheckBlocker(for: flashed))
        XCTAssertNil(store.checkVentoyVersion(driveID: flashed.id))
    }

    // MARK: - A result belongs to the connection it was made on

    func testUnplugDuringTheCheckDropsTheResult() async throws {
        let gate = DispatchSemaphore(value: 0)
        let reader = SpyReader(gate: gate)
        let (store, drive) = try await makeStore(reader: reader)
        let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))
        store.markDisconnected(volumeUUID: drive.volumeUUID)
        gate.signal()
        await task.value
        XCTAssertNil(store.ventoyVersion(for: drive))
        XCTAssertFalse(store.isCheckingVentoyVersion(drive))
    }

    func testUnplugClearsAnEarlierReading() async throws {
        let (store, drive) = try await makeStore(reader: SpyReader())
        await store.checkVentoyVersion(driveID: drive.id)?.value
        XCTAssertNotNil(store.ventoyVersion(for: drive))
        store.markDisconnected(volumeUUID: drive.volumeUUID)
        XCTAssertNil(store.ventoyVersion(for: drive))
        store.markConnected(drive, info: volume().1)
        XCTAssertNil(store.ventoyVersion(for: drive), "a replugged stick is a new stick: check again")
    }

    func testUnregisteringClearsTheReading() async throws {
        let (store, drive) = try await makeStore(reader: SpyReader())
        await store.checkVentoyVersion(driveID: drive.id)?.value
        store.unregisterDrive(id: drive.id)
        XCTAssertTrue(store.ventoyVersions.isEmpty)
    }

    func testAnUpdateThatStartsDuringTheCheckTurnsTheResultIntoUnknown() async throws {
        let gate = DispatchSemaphore(value: 0)
        let reader = SpyReader(gate: gate)
        let (store, drive) = try await makeStore(reader: reader)
        let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))
        store.drivesWithOperationsInFlight.insert(drive.id)
        gate.signal()
        await task.value
        guard case .unknown = store.ventoyVersion(for: drive) else {
            return XCTFail("expected unknown, got \(String(describing: store.ventoyVersion(for: drive)))")
        }
    }

    func testCheckingAgainReplacesTheOldReading() async throws {
        let (store, drive) = try await makeStore(reader: SpyReader())
        await store.checkVentoyVersion(driveID: drive.id)?.value
        let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))
        XCTAssertNil(store.ventoyVersion(for: drive), "while checking, the old answer is not shown")
        await task.value
        XCTAssertNotNil(store.ventoyVersion(for: drive))
    }
}
