import IsotopeCore
import XCTest
@testable import Isotope

/// PRD F75 / DESIGN §22: while a Ventoy read holds partition 2 open, nothing
/// else may start on that physical disk, through any registration of it; the
/// hold is taken only once the administrator prompt has been answered and ends
/// when the descriptor is closed, however the check itself ends.
@MainActor
final class VentoyReadReservationTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("IsotopeVentoyHoldTests-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// Behaves like the real reader around its descriptor: waits (the prompt),
    /// takes the disk through the gate, waits again (reading), closes, releases.
    final class StagedReader: VentoyVersionProbing, @unchecked Sendable {
        let promptOpen = DispatchSemaphore(value: 0)
        let finishReading = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private(set) var refusal: String??     // nil = begin not called yet
        private(set) var holding = false
        let disk: String

        init(disk: String = "disk4") { self.disk = disk }

        func readVersion(volumeURL: URL, expected: VentoyExpectedIdentity, gate: VentoyReadGate) -> VentoyVersionReading {
            promptOpen.wait()
            let result = gate.begin(disk)
            lock.withLock { refusal = .some(result); holding = result == nil }
            guard result == nil else { return .unknown(result!) }
            finishReading.wait()
            lock.withLock { holding = false }
            gate.end(disk)
            return .known(VentoyVersion("1.1.18")!)
        }

        var hasTriedToBegin: Bool { lock.withLock { refusal != nil } }
        var isHolding: Bool { lock.withLock { holding } }
        var beginRefusal: String? { lock.withLock { refusal ?? nil } }
    }

    private func volume() -> (URL, VolumeInfo) {
        let url = URL(fileURLWithPath: "/Volumes/VENTOY", isDirectory: true)
        return (url, VolumeInfo(url: url, volumeUUID: "UUID-A", name: "VENTOY", capacityBytes: 64_000_000_000,
                                availableBytes: 32_000_000_000, isReadOnly: false, isRemovable: true))
    }

    private func device(_ bsd: String, volumeUUIDs: [String], serial: String, vendor: Int) -> FlashDevice {
        FlashDevice(bsdName: bsd, displayName: "Stick \(bsd)", sizeBytes: 64 << 30, isWholeDisk: true,
                    isExternal: true, isRemovableOrEjectable: true, isUSB: true, isBootDisk: false,
                    hardwareID: HardwareID(vendorID: vendor, productID: 1, serialNumber: serial),
                    volumeNames: [], volumeUUIDs: volumeUUIDs)
    }

    private func makeStore(reader: VentoyVersionProbing) async throws -> (AppStore, ManagedDrive) {
        let (url, info) = volume()
        let store = AppStore(locations: StoreLocations(root: root), catalogResourceURL: nil)
        store.driveProbe = DriveProbe(info: { _ in info }, bookmark: { Data($0.path.utf8) }, listISOs: { _, _ in [] })
        await store.loadAtLaunch()
        store.ventoyVersionReader = reader
        let drive = try store.registerDrive(at: url)
        return (store, drive)
    }

    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<400 {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("timed out", file: file, line: line)
    }

    private func plan(for drive: ManagedDrive) -> UpdatePlan {
        let release = Release(version: VersionToken.parse("24.04")!, isoURL: URL(string: "https://example.com/a.iso"),
                              fileName: "a.iso", sha256: "00", sizeBytes: 10)
        let item = UpdatePlanItem(id: UUID(), driveID: drive.id, driveName: drive.displayName, entryID: "ubuntu",
                                  channelID: "lts", title: "Ubuntu", fromVersion: nil, toVersion: "24.04",
                                  fileName: "a.iso", sizeBytes: 10, isVerifiable: true, replacesFileName: nil,
                                  needsManualDownload: false, release: release, installedFileName: nil,
                                  driveKeepsOldVersions: false)
        return UpdatePlan(items: [item], driveName: drive.displayName)
    }

    private func flashPlan(drive: ManagedDrive, device: FlashDevice) -> FlashPlan {
        let release = Release(version: VersionToken.parse("1.0")!, isoURL: URL(string: "https://example.com/a.iso"),
                              fileName: "a.iso", sha256: "00", sizeBytes: 10)
        return FlashPlan(driveID: drive.id, driveName: drive.displayName, assignmentID: UUID(), entryID: "x",
                         channelID: "y", title: "X", release: release, device: device, fromVersion: nil,
                         toVersion: "1.0", fileName: "a.iso", isoSizeBytes: 10, isVerifiable: true, gateFailure: nil)
    }

    private func refusedStarts(_ store: AppStore) -> Int {
        store.history.filter { $0.message?.hasPrefix("Not started:") == true }.count
    }

    // MARK: - Held only while the descriptor is open

    func testNothingIsHeldDuringThePromptAndTheHoldEndsWhenTheReadDoes() async throws {
        let reader = StagedReader()
        let (store, drive) = try await makeStore(reader: reader)
        store.attachedDevices = [device("disk4", volumeUUIDs: ["uuid-a"], serial: "V", vendor: 3)]
        let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))

        // The prompt is open: the user is not locked out of their own drive.
        XCTAssertTrue(store.ventoyReadReservations.isEmpty)
        XCTAssertFalse(store.hasOperationsInFlight(drive))
        XCTAssertTrue(store.canEject(drive))

        reader.promptOpen.signal()                       // password entered, descriptor open
        await waitUntil { reader.isHolding }
        XCTAssertNil(reader.beginRefusal, "begin was refused")
        XCTAssertEqual(store.ventoyReadReservations.keys.sorted(), ["disk4"])
        XCTAssertTrue(store.hasOperationsInFlight(drive))

        reader.finishReading.signal()                    // descriptor closed
        await task.value
        XCTAssertTrue(store.ventoyReadReservations.isEmpty)
        XCTAssertFalse(store.hasOperationsInFlight(drive))
        XCTAssertTrue(store.canEject(drive))
        XCTAssertEqual(store.ventoyVersion(for: drive), .known(VentoyVersion("1.1.18")!))
    }

    // MARK: - Every operation is refused during the read, then allowed

    func testEjectDeleteCopyUpdateAndFlashAreRefusedDuringTheReadAndAllowedAfter() async throws {
        let reader = StagedReader()
        let (store, drive) = try await makeStore(reader: reader)
        let mine = device("disk4", volumeUUIDs: ["uuid-a"], serial: "V", vendor: 3)
        store.attachedDevices = [mine]
        let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))
        reader.promptOpen.signal()
        await waitUntil { reader.isHolding }

        // Eject: the button's gate, and the action itself (which would throw if it ran).
        XCTAssertFalse(store.canEject(drive))
        XCTAssertNoThrow(try store.eject(driveID: drive.id))
        XCTAssertTrue(store.isConnected(drive), "eject did not run")
        XCTAssertEqual(store.busyReason(for: drive), AppStore.ventoyReadHoldReason)
        // Delete.
        XCTAssertEqual(store.deleteBlocker(fileName: "a.iso", on: drive), AppStore.ventoyReadHoldReason)
        XCTAssertThrowsError(try store.deleteISO(fileName: "a.iso", on: drive.id))
        // Copy: the same gate `copyLocalFile` and `startLocalFlash` use.
        XCTAssertTrue(store.hasOperationsInFlight(drive))
        // Update (Update, Update All, a Windows download and a manual placement all pass through here).
        let before = refusedStarts(store)
        store.startUpdates(plan(for: drive))
        XCTAssertEqual(refusedStarts(store), before + 1)
        // Flash to this disk, whichever registration it comes from.
        let flashed = try store.registerFlashedDrive(device: mine, entryID: "x", channelID: "y")
        store.startFlash(flashPlan(drive: flashed, device: mine), verify: false)
        XCTAssertEqual(refusedStarts(store), before + 2)
        XCTAssertTrue(store.hasOperationsInFlight(flashed), "the same physical disk, registered as flashed")
        XCTAssertFalse(store.canEject(flashed))
        // A second check cannot start either.
        XCTAssertNil(store.checkVentoyVersion(driveID: drive.id))

        reader.finishReading.signal()
        await task.value

        // Allowed again.
        XCTAssertTrue(store.canEject(drive))
        XCTAssertNotEqual(store.deleteBlocker(fileName: "a.iso", on: drive), AppStore.ventoyReadHoldReason)
        XCTAssertNil(store.ventoyReadRefusal(for: drive))
        XCTAssertNil(store.ventoyReadRefusal(for: flashed, wholeDisk: "disk4"))
        store.startUpdates(plan(for: drive))
        store.startFlash(flashPlan(drive: flashed, device: mine), verify: false)
        XCTAssertEqual(refusedStarts(store), before + 2, "nothing more was refused")
        XCTAssertFalse(store.hasOperationsInFlight(flashed))
    }

    func testAnotherDiskIsNotHeldWhenThisOnesKnown() async throws {
        let reader = StagedReader()
        let (store, drive) = try await makeStore(reader: reader)
        let mine = device("disk4", volumeUUIDs: ["uuid-a"], serial: "V", vendor: 3)
        let other = device("disk9", volumeUUIDs: ["OTHER"], serial: "S", vendor: 1)
        store.attachedDevices = [mine, other]
        let elsewhere = try store.registerFlashedDrive(device: other, entryID: "x", channelID: "y")
        let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))
        reader.promptOpen.signal()
        await waitUntil { reader.isHolding }

        XCTAssertFalse(store.hasOperationsInFlight(elsewhere))
        XCTAssertTrue(store.canEject(elsewhere))
        XCTAssertNil(store.ventoyReadRefusal(for: elsewhere, wholeDisk: "disk9"))
        let before = refusedStarts(store)
        store.startFlash(flashPlan(drive: elsewhere, device: other), verify: false)
        XCTAssertEqual(refusedStarts(store), before)

        reader.finishReading.signal()
        await task.value
    }

    // MARK: - Ending

    func testAForgottenCheckStillReleasesTheDisk() async throws {
        let reader = StagedReader()
        let (store, drive) = try await makeStore(reader: reader)
        store.attachedDevices = [device("disk4", volumeUUIDs: ["uuid-a"], serial: "V", vendor: 3)]
        let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))
        reader.promptOpen.signal()
        await waitUntil { reader.isHolding }

        store.markDisconnected(volumeUUID: drive.volumeUUID)       // prunes the check's token
        XCTAssertFalse(store.isCheckingVentoyVersion(drive))
        XCTAssertEqual(store.ventoyReadReservations.keys.sorted(), ["disk4"], "the reader still has its descriptor")

        reader.finishReading.signal()
        await task.value
        XCTAssertTrue(store.ventoyReadReservations.isEmpty, "released by the reader, not by the token")
        XCTAssertNil(store.ventoyVersion(for: drive))
    }

    func testAnUpdateThatStartedDuringThePromptRefusesTheHold() async throws {
        let reader = StagedReader()
        let (store, drive) = try await makeStore(reader: reader)
        let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))
        store.drivesWithOperationsInFlight.insert(drive.id)         // started while the prompt was open
        reader.promptOpen.signal()
        await task.value

        XCTAssertNotNil(reader.beginRefusal)
        XCTAssertTrue(store.ventoyReadReservations.isEmpty)
        guard case .unknown = store.ventoyVersion(for: drive) else { return XCTFail("expected unknown") }
    }

    func testAFlashThatStartedDuringThePromptRefusesTheHold() async throws {
        let reader = StagedReader()
        let (store, drive) = try await makeStore(reader: reader)
        let mine = device("disk4", volumeUUIDs: ["uuid-a"], serial: "V", vendor: 3)
        store.attachedDevices = [mine]
        let flashed = try store.registerFlashedDrive(device: mine, entryID: "x", channelID: "y")
        let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))
        store.drivesWithOperationsInFlight.insert(flashed.id)
        reader.promptOpen.signal()
        await task.value
        XCTAssertNotNil(reader.beginRefusal)
        XCTAssertTrue(store.ventoyReadReservations.isEmpty)
    }

    func testAnUnpluggedDriveRefusesTheHold() async throws {
        let reader = StagedReader()
        let (store, drive) = try await makeStore(reader: reader)
        let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))
        store.markDisconnected(volumeUUID: drive.volumeUUID)
        reader.promptOpen.signal()
        await task.value
        XCTAssertNotNil(reader.beginRefusal)
        XCTAssertTrue(store.ventoyReadReservations.isEmpty)
    }

    func testAnUnknownDiskIsHeldConservativelyAndOnlyWhileAReadHolds() async throws {
        let reader = StagedReader()
        let (store, drive) = try await makeStore(reader: reader)    // no attached devices: disk unknown
        XCTAssertFalse(store.isVentoyReadHolding(drive))
        let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))
        reader.promptOpen.signal()
        await waitUntil { reader.isHolding }
        XCTAssertTrue(store.isVentoyReadHolding(drive))
        reader.finishReading.signal()
        await task.value
        XCTAssertFalse(store.isVentoyReadHolding(drive))
    }
}
