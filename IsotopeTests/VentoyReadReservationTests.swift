import IsotopeCore
import XCTest
@testable import Isotope

/// PRD F75 / DESIGN §22: from the moment "Check Ventoy version" is pressed
/// until the reader returns (prompt, open, read and close included), nothing
/// else may start on that physical disk, through any registration of it; an
/// operation that has passed its start check but is not yet marked in flight
/// keeps a read from starting; and every path out releases both.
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

    /// Stands in for the whole reader: asks the store about the disk before the
    /// prompt, waits at the (fake) prompt, then reads, and only then returns.
    final class StagedReader: VentoyVersionProbing, @unchecked Sendable {
        let beforeBegin = DispatchSemaphore(value: 0)
        let promptOpen = DispatchSemaphore(value: 0)
        let finishReading = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var refusalValue: String??       // outer nil = begin not called yet
        private var cancelled = false
        private var gateBeforeBegin: Bool
        let disk: String

        init(disk: String = "disk4", waitsBeforeBegin: Bool = false) {
            self.disk = disk
            self.gateBeforeBegin = waitsBeforeBegin
        }

        func readVersion(volumeURL: URL, expected: VentoyExpectedIdentity, gate: VentoyReadGate) -> VentoyVersionReading {
            if gateBeforeBegin { beforeBegin.wait() }
            let result = gate.begin(disk)
            lock.withLock { refusalValue = .some(result) }
            if let result { return .unknown(result) }
            promptOpen.wait()                                    // the administrator prompt
            if lock.withLock({ cancelled }) { return .unknown("Isotope was not given permission to read the partition.") }
            finishReading.wait()                                 // descriptor open, reading
            return .known(VentoyVersion("1.1.18")!)
        }

        func answerPrompt() { promptOpen.signal() }
        func cancelPrompt() { lock.withLock { cancelled = true }; promptOpen.signal() }
        var hasBegun: Bool { lock.withLock { refusalValue != nil } }
        var beginRefusal: String? { lock.withLock { refusalValue ?? nil } }
        /// Never leave the queue's thread parked, whatever a test did.
        func releaseEverything() { beforeBegin.signal(); promptOpen.signal(); finishReading.signal() }
    }

    /// A real `VentoyVersionReader` whose open blocks like the prompt does.
    final class BlockingOpener: VentoyPartitionOpening, @unchecked Sendable {
        let prompt = DispatchSemaphore(value: 0)
        let entered = LockedBox(false)
        let outcome: LockedBox<Result<FakePartition, Error>>
        init(_ outcome: Result<FakePartition, Error>) { self.outcome = LockedBox(outcome) }
        func openReadOnly(partitionBSDName: String) throws -> VentoyReadOnlyPartition {
            entered.mutate { $0 = true }
            prompt.wait()
            return try outcome.value.get()
        }
    }

    private func volume() -> (URL, VolumeInfo) {
        let url = URL(fileURLWithPath: "/Volumes/VENTOY", isDirectory: true)
        return (url, VolumeInfo(url: url, volumeUUID: VentoySnapshots.uuid, name: "VENTOY", capacityBytes: 64_000_000_000,
                                availableBytes: 32_000_000_000, isReadOnly: false, isRemovable: true))
    }

    private func device(_ bsd: String, volumeUUIDs: [String], serial: String, vendor: Int) -> FlashDevice {
        FlashDevice(bsdName: bsd, displayName: "Stick \(bsd)", sizeBytes: 64 << 30, isWholeDisk: true,
                    isExternal: true, isRemovableOrEjectable: true, isUSB: true, isBootDisk: false,
                    hardwareID: HardwareID(vendorID: vendor, productID: 1, serialNumber: serial),
                    volumeNames: [], volumeUUIDs: volumeUUIDs)
    }

    private func makeStore(reader: VentoyVersionProbing, folder: String = "state") async throws -> (AppStore, ManagedDrive) {
        let (url, info) = volume()
        let store = AppStore(locations: StoreLocations(root: root.appendingPathComponent(folder)), catalogResourceURL: nil)
        store.driveProbe = DriveProbe(info: { _ in info }, bookmark: { Data($0.path.utf8) }, listISOs: { _, _ in [] })
        await store.loadAtLaunch()
        store.ventoyVersionReader = reader
        let drive = try store.registerDrive(at: url)
        // A thrown assertion must not leave the reader's queue thread parked.
        if let staged = reader as? StagedReader { addTeardownBlock { staged.releaseEverything() } }
        return (store, drive)
    }

    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<400 {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("timed out", file: file, line: line)
    }

    private func request(for drive: ManagedDrive, id: UUID = UUID()) -> UpdateRequest {
        let release = Release(version: VersionToken.parse("24.04")!, isoURL: URL(string: "https://example.com/a.iso"),
                              fileName: "a.iso", sha256: "00", sizeBytes: 10)
        return UpdateRequest(id: id, driveID: drive.id, driveName: drive.displayName, assignmentID: UUID(),
                             entryID: "ubuntu", channelID: "lts", title: "Ubuntu", release: release)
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

    /// Everything that must be refused while a read has the disk.
    private func assertEverythingRefused(_ store: AppStore, _ drive: ManagedDrive, _ mine: FlashDevice,
                                         file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertTrue(store.hasOperationsInFlight(drive), file: file, line: line)
        XCTAssertFalse(store.canEject(drive), file: file, line: line)
        XCTAssertNoThrow(try store.eject(driveID: drive.id), file: file, line: line)
        XCTAssertTrue(store.isConnected(drive), "eject did not run", file: file, line: line)
        XCTAssertEqual(store.busyReason(for: drive), AppStore.ventoyReadHoldReason, file: file, line: line)
        XCTAssertEqual(store.deleteBlocker(fileName: "a.iso", on: drive), AppStore.ventoyReadHoldReason,
                       file: file, line: line)
        XCTAssertThrowsError(try store.deleteISO(fileName: "a.iso", on: drive.id), file: file, line: line)
        let before = refusedStarts(store)
        store.startUpdates(plan(for: drive))
        XCTAssertEqual(refusedStarts(store), before + 1, "update refused", file: file, line: line)
        let twin = try XCTUnwrap(store.drives.first { $0.isFlashed }, file: file, line: line)
        store.startFlash(flashPlan(drive: twin, device: mine), verify: false)
        XCTAssertEqual(refusedStarts(store), before + 2, "flash refused", file: file, line: line)
        XCTAssertTrue(store.hasOperationsInFlight(twin), file: file, line: line)
        XCTAssertFalse(store.canEject(twin), file: file, line: line)
        XCTAssertNotNil(store.admitStart(operationID: UUID(), driveID: drive.id, wholeDisk: nil), file: file, line: line)
        XCTAssertTrue(store.admittedOperations.isEmpty, "a refused admission leaves no marker", file: file, line: line)
        XCTAssertNil(store.checkVentoyVersion(driveID: drive.id), file: file, line: line)
    }

    // MARK: - The hold covers the prompt, the open, the read and the close

    func testTheHoldStartsAtTheButtonAndEndsWhenTheReaderReturns() async throws {
        let reader = StagedReader()
        let (store, drive) = try await makeStore(reader: reader)
        let mine = device("disk4", volumeUUIDs: [VentoySnapshots.uuid.lowercased()], serial: "V", vendor: 3)
        store.attachedDevices = [mine]
        _ = try store.registerFlashedDrive(device: mine, entryID: "x", channelID: "y")
        XCTAssertFalse(store.hasOperationsInFlight(drive))

        let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))
        // Already held on the main actor, before the reader has done anything.
        XCTAssertEqual(store.ventoyReadHolds.count, 1)
        await waitUntil { reader.hasBegun }
        XCTAssertNil(reader.beginRefusal)

        // The prompt is open: still held. (A prompt left open can be cancelled.)
        try assertEverythingRefused(store, drive, mine)

        reader.answerPrompt()                       // password given: descriptor open, reading
        try assertEverythingRefused(store, drive, mine)

        reader.finishReading.signal()               // descriptor closed, reader returns
        await task.value
        XCTAssertTrue(store.ventoyReadHolds.isEmpty)
        XCTAssertEqual(store.ventoyVersion(for: drive), .known(VentoyVersion("1.1.18")!))

        // Allowed again.
        XCTAssertTrue(store.canEject(drive))
        XCTAssertFalse(store.hasOperationsInFlight(drive))
        XCTAssertNotEqual(store.deleteBlocker(fileName: "a.iso", on: drive), AppStore.ventoyReadHoldReason)
        let twin = try XCTUnwrap(store.drives.first { $0.isFlashed })
        XCTAssertFalse(store.hasOperationsInFlight(twin))
        let before = refusedStarts(store)
        store.startUpdates(plan(for: drive))
        store.startFlash(flashPlan(drive: twin, device: mine), verify: false)
        XCTAssertEqual(refusedStarts(store), before, "nothing more was refused")
        XCTAssertTrue(store.admittedOperations.isEmpty, "no marker is left behind when there is no engine")
    }

    func testCancellingThePromptReleasesTheHold() async throws {
        let reader = StagedReader()
        let (store, drive) = try await makeStore(reader: reader)
        let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))
        await waitUntil { reader.hasBegun }
        XCTAssertTrue(store.hasOperationsInFlight(drive))

        reader.cancelPrompt()
        await task.value

        XCTAssertTrue(store.ventoyReadHolds.isEmpty)
        XCTAssertFalse(store.hasOperationsInFlight(drive))
        XCTAssertTrue(store.canEject(drive))
        guard case .unknown = store.ventoyVersion(for: drive) else { return XCTFail("expected unknown") }
        XCTAssertNotNil(store.checkVentoyVersion(driveID: drive.id), "and the user can try again")
        reader.releaseEverything()
    }

    func testAnotherDiskIsNotHeldWhenThisOnesKnown() async throws {
        let reader = StagedReader()
        let (store, drive) = try await makeStore(reader: reader)
        let mine = device("disk4", volumeUUIDs: [VentoySnapshots.uuid], serial: "V", vendor: 3)
        let other = device("disk9", volumeUUIDs: ["OTHER"], serial: "S", vendor: 1)
        store.attachedDevices = [mine, other]
        let elsewhere = try store.registerFlashedDrive(device: other, entryID: "x", channelID: "y")
        let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))
        await waitUntil { reader.hasBegun }

        XCTAssertFalse(store.hasOperationsInFlight(elsewhere))
        XCTAssertTrue(store.canEject(elsewhere))
        let before = refusedStarts(store)
        store.startFlash(flashPlan(drive: elsewhere, device: other), verify: false)
        XCTAssertEqual(refusedStarts(store), before)

        reader.answerPrompt(); reader.finishReading.signal()
        await task.value
    }

    // MARK: - Every way out releases the hold

    private func realReader(opener: VentoyPartitionOpening, disks: VentoyDiskInspecting? = nil) -> VentoyVersionReader {
        VentoyVersionReader(disks: disks ?? FakeDisks(VentoySnapshots.snapshot()), opener: opener)
    }

    func testEveryFailurePathReleasesTheHoldWhenTheReaderReturns() async throws {
        let good = VTOYEFITestImage.make(grubConfig: VTOYEFITestImage.grubConfig("1.1.18"))
        let swapped = FakeDisks { $0 < 1 ? VentoySnapshots.snapshot() : VentoySnapshots.snapshot(mediaUUID: "MEDIA-B") }
        let cases: [(String, VentoyDiskInspecting?, Result<FakePartition, Error>)] = [
            ("cancelled prompt", nil, .failure(VentoyOpenError.failed("Isotope was not given permission to read the partition."))),
            ("authopen failure", nil, .failure(AuthopenError.spawnFailed("boom"))),
            ("swapped during the prompt", swapped, .success(FakePartition(good))),
            ("not a Ventoy partition", nil, .success(FakePartition(Data(count: 4 * 1024 * 1024)))),
            ("read failure", nil, .success(FakePartition(good, failReads: true))),
            ("success", nil, .success(FakePartition(good))),
        ]
        for (name, disks, outcome) in cases {
            let opener = BlockingOpener(outcome)
            let (store, drive) = try await makeStore(reader: realReader(opener: opener, disks: disks), folder: name)
            let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id), name)
            await waitUntil { opener.entered.value }
            XCTAssertFalse(store.ventoyReadHolds.isEmpty, "\(name): held during the prompt")
            XCTAssertTrue(store.hasOperationsInFlight(drive), name)
            opener.prompt.signal()
            await task.value
            XCTAssertTrue(store.ventoyReadHolds.isEmpty, "\(name): released")
            XCTAssertFalse(store.hasOperationsInFlight(drive), name)
            XCTAssertTrue(store.canEject(drive), name)
            if case .success(let partition) = outcome {
                XCTAssertGreaterThanOrEqual(partition.closeCount, 1, "\(name): descriptor closed")
            }
        }
    }

    func testARefusedBeginReleasesTheHoldAndNeverShowsAPrompt() async throws {
        let opener = BlockingOpener(.success(FakePartition(Data())))
        let (store, drive) = try await makeStore(reader: realReader(opener: opener))
        // An update is admitted on another registration after the check's own
        // start check but before the reader asks: simulate with an in-flight flag.
        let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))
        store.drivesWithOperationsInFlight.insert(drive.id)
        await task.value
        XCTAssertFalse(opener.entered.value, "no prompt for a read that was refused")
        XCTAssertTrue(store.ventoyReadHolds.isEmpty)
        guard case .unknown = store.ventoyVersion(for: drive) else { return XCTFail("expected unknown") }
    }

    func testAnUnplugDuringThePromptReleasesAtOnce() async throws {
        let reader = StagedReader()
        let (store, drive) = try await makeStore(reader: reader)
        let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))
        await waitUntil { reader.hasBegun }
        XCTAssertFalse(store.ventoyReadHolds.isEmpty)

        store.markDisconnected(volumeUUID: drive.volumeUUID)
        XCTAssertTrue(store.ventoyReadHolds.isEmpty, "the device is gone; a prompt left open locks nothing")
        XCTAssertFalse(store.isCheckingVentoyVersion(drive))

        reader.cancelPrompt()
        await task.value
        XCTAssertTrue(store.ventoyReadHolds.isEmpty)
        XCTAssertNil(store.ventoyVersion(for: drive))
    }

    func testUnregisteringDuringThePromptReleasesAtOnce() async throws {
        let reader = StagedReader()
        let (store, drive) = try await makeStore(reader: reader)
        let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))
        await waitUntil { reader.hasBegun }
        store.unregisterDrive(id: drive.id)
        XCTAssertTrue(store.ventoyReadHolds.isEmpty)
        reader.cancelPrompt()
        await task.value
        XCTAssertTrue(store.ventoyReadHolds.isEmpty)
        XCTAssertTrue(store.ventoyVersions.isEmpty)
    }

    func testAnUpdateThatStartedBeforeTheReaderAskedRefusesTheRead() async throws {
        let reader = StagedReader(waitsBeforeBegin: true)
        let (store, drive) = try await makeStore(reader: reader)
        let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))
        store.drivesWithOperationsInFlight.insert(drive.id)
        reader.beforeBegin.signal()
        await task.value
        XCTAssertNotNil(reader.beginRefusal)
        XCTAssertTrue(store.ventoyReadHolds.isEmpty)
    }

    func testAFlashThatStartedBeforeTheReaderAskedRefusesTheRead() async throws {
        let reader = StagedReader(waitsBeforeBegin: true)
        let (store, drive) = try await makeStore(reader: reader)
        let mine = device("disk4", volumeUUIDs: [VentoySnapshots.uuid], serial: "V", vendor: 3)
        store.attachedDevices = [mine]
        let flashed = try store.registerFlashedDrive(device: mine, entryID: "x", channelID: "y")
        let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))
        store.drivesWithOperationsInFlight.insert(flashed.id)
        reader.beforeBegin.signal()
        await task.value
        XCTAssertNotNil(reader.beginRefusal)
        XCTAssertTrue(store.ventoyReadHolds.isEmpty)
    }

    // MARK: - Admission: check and marker are one step

    func testAnAdmittedOperationKeepsAReadFromStartingUntilTheEngineTakesOver() async throws {
        let (store, drive) = try await makeStore(reader: StagedReader())
        let mine = device("disk4", volumeUUIDs: [VentoySnapshots.uuid], serial: "V", vendor: 3)
        store.attachedDevices = [mine]
        let operation = request(for: drive)

        // Admitted, not yet enqueued: the hand-over is paused here.
        XCTAssertNil(store.admitStart(operationID: operation.id, driveID: drive.id, wholeDisk: nil))
        XCTAssertEqual(store.ventoyCheckBlocker(for: drive), AppStore.admissionPendingReason)
        XCTAssertNil(store.checkVentoyVersion(driveID: drive.id), "a read cannot start between admission and the engine")

        // The engine takes over: it marks the drive in flight and the marker goes.
        store.beginOperation(for: operation)
        XCTAssertTrue(store.admittedOperations.isEmpty)
        XCTAssertTrue(store.hasOperationsInFlight(drive))
        XCTAssertEqual(store.ventoyCheckBlocker(for: drive), "Wait for the drive's updates to finish")
        store.drivesWithOperationsInFlight.remove(drive.id)
        XCTAssertNil(store.ventoyCheckBlocker(for: drive))
    }

    func testTheHandOverEndingReleasesTheMarker() async throws {
        let (store, drive) = try await makeStore(reader: StagedReader())
        let ids = [UUID(), UUID()]
        for id in ids { XCTAssertNil(store.admitStart(operationID: id, driveID: drive.id, wholeDisk: nil)) }
        XCTAssertNotNil(store.ventoyCheckBlocker(for: drive))
        store.releaseAdmissions(ids)                  // enqueue returned, failed or never ran
        XCTAssertTrue(store.admittedOperations.isEmpty)
        XCTAssertNil(store.ventoyCheckBlocker(for: drive))
    }

    func testAMarkerThatLeakedCannotBlockAReadForever() async throws {
        let (store, drive) = try await makeStore(reader: StagedReader())
        let now = LockedBox(Date(timeIntervalSince1970: 1_000_000))
        store.admissionClock = { now.value }
        store.admissionLifetime = 30
        XCTAssertNil(store.admitStart(operationID: UUID(), driveID: drive.id, wholeDisk: nil))   // never released
        XCTAssertNotNil(store.ventoyCheckBlocker(for: drive))
        now.mutate { $0 = $0.addingTimeInterval(29) }
        XCTAssertNotNil(store.ventoyCheckBlocker(for: drive))
        now.mutate { $0 = $0.addingTimeInterval(2) }
        XCTAssertNil(store.ventoyCheckBlocker(for: drive), "after the lifetime the marker no longer counts")
        XCTAssertNotNil(store.checkVentoyVersion(driveID: drive.id))
    }

    func testAnOperationOnAnotherDiskDoesNotKeepAReadFromStarting() async throws {
        let (store, drive) = try await makeStore(reader: StagedReader())
        store.attachedDevices = [device("disk4", volumeUUIDs: [VentoySnapshots.uuid], serial: "V", vendor: 3)]
        let other = UUID()
        XCTAssertNil(store.admitStart(operationID: UUID(), driveID: other, wholeDisk: "disk9"))
        XCTAssertNil(store.ventoyCheckBlocker(for: drive))
        // ...but one that may be on this disk does.
        XCTAssertNil(store.admitStart(operationID: UUID(), driveID: other, wholeDisk: "disk4"))
        XCTAssertNotNil(store.ventoyCheckBlocker(for: drive))
    }

    func testStartsThatNeverReachAnEngineLeaveNoMarker() async throws {
        let (store, drive) = try await makeStore(reader: StagedReader())
        let mine = device("disk4", volumeUUIDs: [VentoySnapshots.uuid], serial: "V", vendor: 3)
        let twin = try store.registerFlashedDrive(device: mine, entryID: "x", channelID: "y")
        store.startUpdates(plan(for: drive))                                     // no engine
        store.startFlash(flashPlan(drive: twin, device: mine), verify: false)    // no engine
        XCTAssertTrue(store.admittedOperations.isEmpty)
        XCTAssertNil(store.ventoyCheckBlocker(for: drive))
    }

    // MARK: - Words

    func testTheDeleteMessageReadsWell() {
        XCTAssertEqual(ISODeletionError.blocked(AppStore.ventoyReadHoldReason).errorDescription,
                       "The ISO was not deleted: Isotope is checking this drive's Ventoy version. Finish or cancel the password prompt first.")
        XCTAssertEqual(ISODeletionError.blocked("Wait for the drive's updates to finish").errorDescription,
                       "The ISO was not deleted: wait for the drive's updates to finish.")
        XCTAssertEqual(ISODeletionError.blocked("The drive is mounted read-only.").errorDescription,
                       "The ISO was not deleted: the drive is mounted read-only.")
        XCTAssertFalse(AppStore.ventoyReadHoldReason.hasSuffix("."))
        XCTAssertFalse(AppStore.admissionPendingReason.hasSuffix("."))
    }
}
