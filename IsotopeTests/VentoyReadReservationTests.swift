import IsotopeCore
import XCTest
@testable import Isotope

/// PRD F76 / DESIGN §23: from the moment "Check Ventoy version" is pressed
/// until the reader returns (prompt, open, read and close included), nothing
/// else may start on that physical disk, through any registration of it; an
/// operation that has passed its start check but is not yet marked in flight
/// keeps a read from starting; and every path out releases both.
@MainActor
final class VentoyReadReservationTests: XCTestCase {
    private var root: URL!
    /// Mount points that cannot exist, so a refused eject or delete that were ever
    /// to run could never reach a real volume; deletes are recorded by a fake too.
    private let mountA = URL(fileURLWithPath: "/Volumes/IsotopeTest-\(UUID().uuidString)", isDirectory: true)
    private let mountB = URL(fileURLWithPath: "/Volumes/IsotopeTest-\(UUID().uuidString)", isDirectory: true)
    private let volumes = LockedBox<[URL: VolumeInfo]>([:])
    private let deletions = LockedBox<[String]>([])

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
        /// What the reader's own description of the disk says: nil when IOKit gave none.
        let identity: HardwareID?
        let size: Int64?

        init(disk: String = "disk4", waitsBeforeBegin: Bool = false, identity: HardwareID? = nil, size: Int64? = nil) {
            self.disk = disk
            self.gateBeforeBegin = waitsBeforeBegin
            self.identity = identity
            self.size = size
        }

        func readVersion(volumeURL: URL, expected: VentoyExpectedIdentity, gate: VentoyReadGate) -> VentoyVersionReading {
            if gateBeforeBegin { beforeBegin.wait() }
            let result = gate.begin(VentoyHeldDisk(bsdName: disk, hardwareID: identity, sizeBytes: size))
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

    /// One staged reader per mount point, so two drives can be mid-check at once.
    final class RoutingReader: VentoyVersionProbing, @unchecked Sendable {
        let readers: [URL: StagedReader]
        init(_ readers: [URL: StagedReader]) { self.readers = readers }
        func readVersion(volumeURL: URL, expected: VentoyExpectedIdentity, gate: VentoyReadGate) -> VentoyVersionReading {
            readers[volumeURL]!.readVersion(volumeURL: volumeURL, expected: expected, gate: gate)
        }
        func releaseEverything() { readers.values.forEach { $0.releaseEverything() } }
    }

    private func info(_ url: URL, uuid: String, name: String) -> VolumeInfo {
        VolumeInfo(url: url, volumeUUID: uuid, name: name, capacityBytes: 64_000_000_000,
                   availableBytes: 32_000_000_000, isReadOnly: false, isRemovable: true)
    }

    private func device(_ bsd: String, volumeUUIDs: [String], serial: String?, vendor: Int,
                        size: Int64 = 64 << 30) -> FlashDevice {
        FlashDevice(bsdName: bsd, displayName: "Stick \(bsd)", sizeBytes: size, isWholeDisk: true,
                    isExternal: true, isRemovableOrEjectable: true, isUSB: true, isBootDisk: false,
                    hardwareID: HardwareID(vendorID: vendor, productID: 1, serialNumber: serial),
                    volumeNames: [], volumeUUIDs: volumeUUIDs, registryID: 41)
    }

    private func makeStore(reader: VentoyVersionProbing, folder: String = "state") async throws -> (AppStore, ManagedDrive) {
        volumes.mutate { $0[mountA] = info(mountA, uuid: VentoySnapshots.uuid, name: "A") }
        let table = volumes
        let deleted = deletions
        let store = AppStore(locations: StoreLocations(root: root.appendingPathComponent(folder)), catalogResourceURL: nil)
        store.driveProbe = DriveProbe(
            info: { url in
                guard let found = table.value[url] else { throw CocoaError(.fileReadNoSuchFile) }
                return found
            },
            bookmark: { Data($0.path.utf8) }, listISOs: { _, _ in [] },
            deleteISO: { _, _, _, name in deleted.mutate { $0.append(name) } })
        await store.loadAtLaunch()
        store.ventoyVersionReader = reader
        let drive = try store.registerDrive(at: mountA)
        // A thrown assertion must not leave a reader's thread parked.
        if let staged = reader as? StagedReader { addTeardownBlock { staged.releaseEverything() } }
        if let routing = reader as? RoutingReader { addTeardownBlock { routing.releaseEverything() } }
        addTeardownBlock { [deletions] in XCTAssertTrue(deletions.value.isEmpty, "a refused delete ran") }
        return (store, drive)
    }

    /// A second Ventoy stick, on its own disk.
    private func addSecondDrive(_ store: AppStore) throws -> ManagedDrive {
        volumes.mutate { $0[mountB] = info(mountB, uuid: "BBBBBBBB-0000-0000-0000-000000000002", name: "B") }
        return try store.registerDrive(at: mountB)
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
        XCTAssertThrowsError(try store.deleteISO(fileName: "a.iso", confirmedFolder: drive.isoFolder, on: drive.id), file: file, line: line)
        let before = refusedStarts(store)
        store.startUpdates(plan(for: drive))
        XCTAssertEqual(refusedStarts(store), before + 1, "update refused", file: file, line: line)
        let twin = try XCTUnwrap(store.drives.first { $0.isFlashed }, file: file, line: line)
        XCTAssertEqual(store.startFlash(flashPlan(drive: twin, device: mine), verify: false),
                       AppStore.ventoyReadHoldReason, "the sheet is told why", file: file, line: line)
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
        XCTAssertNil(store.startFlash(flashPlan(drive: twin, device: mine), verify: false))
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

    // MARK: - Which stick is held

    func testIdenticalSticksOnOtherDisksAreIndependent() async throws {
        let reader = StagedReader(identity: HardwareID(vendorID: 3, productID: 1, serialNumber: nil), size: 64 << 30)
        let (store, drive) = try await makeStore(reader: reader)
        // Same model, no serial, same capacity, a different disk.
        let held = device("disk4", volumeUUIDs: [VentoySnapshots.uuid], serial: nil, vendor: 3)
        let twinModel = device("disk9", volumeUUIDs: ["OTHER"], serial: nil, vendor: 3)
        store.attachedDevices = [twinModel, held]
        let other = try store.registerFlashedDrive(device: twinModel, entryID: "x", channelID: "y")
        let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))
        await waitUntil { reader.hasBegun }

        XCTAssertTrue(store.hasOperationsInFlight(drive))
        XCTAssertFalse(store.hasOperationsInFlight(other), "an identical stick on another disk is not held")
        XCTAssertTrue(store.canEject(other))
        XCTAssertNil(store.ventoyReadRefusal(wholeDisk: "disk9", hardwareID: twinModel.hardwareID,
                                             sizeBytes: twinModel.sizeBytes))
        XCTAssertNil(store.startFlash(flashPlan(drive: other, device: twinModel), verify: false))
        XCTAssertNotNil(store.ventoyReadRefusal(wholeDisk: "disk4", hardwareID: held.hardwareID, sizeBytes: held.sizeBytes))

        // The first match is what a flashed registration is on. When that is the held stick, the
        // registration is held too, and neither stick can be flashed or ejected through it.
        store.attachedDevices = [held, twinModel]
        XCTAssertEqual(store.wholeDiskName(for: other), "disk4")
        XCTAssertTrue(store.hasOperationsInFlight(other))
        XCTAssertFalse(store.canEject(other))
        for target in [held, twinModel] {
            XCTAssertNotNil(store.startFlash(flashPlan(drive: other, device: target), verify: false))
        }
        XCTAssertTrue(store.admittedOperations.isEmpty)

        reader.cancelPrompt()
        await task.value
    }

    func testAReplugNeedsASerialAndTheSameCapacityToBeTheHeldStick() async throws {
        let id = HardwareID(vendorID: 3, productID: 1, serialNumber: "SER")
        let reader = StagedReader(identity: id, size: 64 << 30)
        let (store, drive) = try await makeStore(reader: reader)
        store.attachedDevices = [device("disk4", volumeUUIDs: [VentoySnapshots.uuid], serial: "SER", vendor: 3)]
        let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))
        await waitUntil { reader.hasBegun }
        store.markDisconnected(volumeUUID: drive.volumeUUID)
        store.attachedDevices = []                                    // disk4 is gone

        // The same stick under a new name.
        XCTAssertNotNil(store.ventoyReadRefusal(wholeDisk: "disk7", hardwareID: id, sizeBytes: 64 << 30))
        // The same model and serial but another capacity: a different stick.
        XCTAssertNil(store.ventoyReadRefusal(wholeDisk: "disk7", hardwareID: id, sizeBytes: 32 << 30))
        // The same model, capacity and no serial: not provably the same.
        XCTAssertNil(store.ventoyReadRefusal(
            wholeDisk: "disk7", hardwareID: HardwareID(vendorID: 3, productID: 1, serialNumber: nil), sizeBytes: 64 << 30))
        // Another serial.
        XCTAssertNil(store.ventoyReadRefusal(
            wholeDisk: "disk7", hardwareID: HardwareID(vendorID: 3, productID: 1, serialNumber: "OTHER"), sizeBytes: 64 << 30))

        reader.cancelPrompt()
        await task.value
    }

    func testTheReadersOwnIdentityIsKeptWhenTheCachedDeviceListHasNone() async throws {
        let id = HardwareID(vendorID: 3, productID: 1, serialNumber: "SER")
        let reader = StagedReader(identity: id, size: 64 << 30)
        let (store, drive) = try await makeStore(reader: reader)
        store.attachedDevices = []                                    // the device list has not caught up
        let twin = try store.registerFlashedDrive(
            device: device("disk4", volumeUUIDs: ["TWIN"], serial: "SER", vendor: 3), entryID: "x", channelID: "y")
        let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))
        await waitUntil { reader.hasBegun }
        let hold = try XCTUnwrap(store.ventoyReadHolds.values.first)
        XCTAssertEqual(hold.wholeDisk, "disk4")
        XCTAssertEqual(hold.hardwareID, id, "taken from the reader's own description")
        XCTAssertEqual(hold.sizeBytes, 64 << 30)

        store.markDisconnected(volumeUUID: drive.volumeUUID)
        let replugged = device("disk7", volumeUUIDs: ["TWIN"], serial: "SER", vendor: 3)
        store.attachedDevices = [replugged]
        XCTAssertNotNil(store.startFlash(flashPlan(drive: twin, device: replugged), verify: false),
                        "a flash admission to the replugged stick is refused")
        let unrelated = device("disk9", volumeUUIDs: ["U"], serial: "OTHER", vendor: 3)
        XCTAssertNil(store.ventoyReadRefusal(wholeDisk: "disk9", hardwareID: unrelated.hardwareID, sizeBytes: unrelated.sizeBytes))

        reader.cancelPrompt()
        await task.value
    }

    func testAKnownIdentityIsNeverReplacedByNothing() async throws {
        let reader = StagedReader(identity: nil, size: nil)           // IOKit gave the reader no identity
        let (store, drive) = try await makeStore(reader: reader)
        let known = device("disk4", volumeUUIDs: [VentoySnapshots.uuid], serial: "SER", vendor: 3)
        store.attachedDevices = [known]
        let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))
        await waitUntil { reader.hasBegun }
        XCTAssertEqual(store.ventoyReadHolds.values.first?.hardwareID, known.hardwareID)
        XCTAssertEqual(store.ventoyReadHolds.values.first?.sizeBytes, known.sizeBytes)
        reader.cancelPrompt()
        await task.value
    }

    func testWhenNoIdentityCanBeEstablishedAStickThatCannotBeNamedStaysBlocked() async throws {
        let reader = StagedReader(identity: nil, size: nil)
        let (store, drive) = try await makeStore(reader: reader)
        store.attachedDevices = []
        let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))
        await waitUntil { reader.hasBegun }
        store.markDisconnected(volumeUUID: drive.volumeUUID)

        // Fail closed for a registration whose disk cannot be told apart from the held one...
        let unnamed = try store.registerFlashedDrive(
            device: device("disk6", volumeUUIDs: ["W"], serial: "W", vendor: 5), entryID: "x", channelID: "y")
        store.attachedDevices = []
        XCTAssertTrue(store.hasOperationsInFlight(unnamed))
        // ...but not for a clearly different attached disk.
        let attached = device("disk9", volumeUUIDs: ["U"], serial: "OTHER", vendor: 3)
        store.attachedDevices = [attached]
        XCTAssertNil(store.ventoyReadRefusal(wholeDisk: "disk9", hardwareID: attached.hardwareID, sizeBytes: attached.sizeBytes))

        reader.cancelPrompt()
        await task.value
    }

    // MARK: - One resolver, and the real flash target

    private func flashRequest(for drive: ManagedDrive, bsdName: String) -> FlashRequest {
        let release = Release(version: VersionToken.parse("1.0")!, isoURL: URL(string: "https://example.com/a.iso"),
                              fileName: "a.iso", sha256: "00", sizeBytes: 10)
        return FlashRequest(driveID: drive.id, driveName: drive.displayName, assignmentID: UUID(), entryID: "x",
                            channelID: "y", title: "X", release: release, bsdName: bsdName, deviceName: "Stick",
                            verifyAfterWrite: false,
                            expectedHardwareID: drive.hardwareID ?? HardwareID(vendorID: 0, productID: 0, serialNumber: nil),
                            expectedSizeBytes: 64 << 30)
    }

    func testAFlashInFlightOnADiskBlocksAChecksStartThereWhateverARegistrationThinks() async throws {
        let (store, ventoy) = try await makeStore(reader: StagedReader())
        // Two identical sticks without serials: the Ventoy one on disk4, the flashed registration's on disk9.
        let ventoyStick = device("disk4", volumeUUIDs: [VentoySnapshots.uuid], serial: nil, vendor: 3)
        let flashedStick = device("disk9", volumeUUIDs: ["FL"], serial: nil, vendor: 3)
        store.attachedDevices = [flashedStick, ventoyStick]
        let flashed = try store.registerFlashedDrive(device: flashedStick, entryID: "x", channelID: "y")

        // One resolver for checks and actions: both say disk9, the first match.
        XCTAssertEqual(store.attachedDevice(for: flashed)?.bsdName, "disk9")
        XCTAssertEqual(store.wholeDiskName(for: flashed), "disk9")
        XCTAssertNil(store.ventoyCheckBlocker(for: ventoy))

        // The flash is in flight on disk4, which is what the user picked, whatever the registration resolves to.
        let request = flashRequest(for: flashed, bsdName: "disk4")
        store.beginFlashOperation(for: request)
        XCTAssertEqual(store.flashTargetDisks.values.sorted(), ["disk4"])
        XCTAssertEqual(store.ventoyCheckBlocker(for: ventoy), "Wait for the flash to finish")
        XCTAssertNil(store.checkVentoyVersion(driveID: ventoy.id), "no read on the disk being flashed")

        store.finishFlashOperation(request: request, result: .failure(.cancelled))
        XCTAssertTrue(store.flashTargetDisks.isEmpty)
        XCTAssertNil(store.ventoyCheckBlocker(for: ventoy))
    }

    func testTheSecondOfTwoIdenticalSticksIsNotFlashedEvenIfTheDriveWasLastSeenThere() async throws {
        let (store, _) = try await makeStore(reader: StagedReader())
        enableFlashEngine(store)
        let first = device("disk7", volumeUUIDs: ["A"], serial: nil, vendor: 3)
        let second = device("disk9", volumeUUIDs: ["B"], serial: nil, vendor: 3)
        store.attachedDevices = [second]
        let flashed = try store.registerFlashedDrive(device: second, entryID: "x", channelID: "y")
        XCTAssertTrue(store.localFlashTargetIsCurrent(driveID: flashed.id, bsdName: "disk9"))
        let handedOver = LockedBox(0)
        store.operationHandOff = { ids in handedOver.mutate { $0 += ids.count } }

        store.attachedDevices = [first, second]
        XCTAssertNotNil(store.startFlash(flashPlan(drive: flashed, device: second), verify: false))
        // The engine's own check, for a twin plugged in after the start.
        XCTAssertFalse(store.localFlashTargetIsCurrent(driveID: flashed.id, bsdName: "disk9"))
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(store.admittedOperations.isEmpty)
        XCTAssertTrue(store.operations.isEmpty)
        XCTAssertEqual(handedOver.value, 0)
    }

    func testTheFlashTargetIsClearedWhateverTheOutcome() async throws {
        let (store, _) = try await makeStore(reader: StagedReader())
        let stick = device("disk9", volumeUUIDs: ["FL"], serial: "F", vendor: 3)
        store.attachedDevices = [stick]
        let flashed = try store.registerFlashedDrive(device: stick, entryID: "x", channelID: "y")
        let request = flashRequest(for: flashed, bsdName: "disk9")
        store.beginFlashOperation(for: request)
        XCTAssertFalse(store.flashTargetDisks.isEmpty)
        store.finishFlashOperation(request: request, result: .failure(.cancelled))
        XCTAssertTrue(store.flashTargetDisks.isEmpty)
    }

    // MARK: - A BSD name another stick has taken

    func testAReusedBSDNameDoesNotHideTheHeldSticksReturn() async throws {
        let a = HardwareID(vendorID: 3, productID: 1, serialNumber: "A")
        let reader = StagedReader(identity: a, size: 64 << 30)
        let (store, drive) = try await makeStore(reader: reader)
        let stickA = device("disk4", volumeUUIDs: [VentoySnapshots.uuid], serial: "A", vendor: 3)
        store.attachedDevices = [stickA]
        let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))
        await waitUntil { reader.hasBegun }

        store.attachedDevices = []                                           // A leaves disk4...
        XCTAssertTrue(store.ventoyReadHolds.values.first?.detached == true, "remembered, whatever comes next")
        let stickB = device("disk4", volumeUUIDs: ["B"], serial: "B", vendor: 3)
        store.attachedDevices = [stickB]                                     // ...B takes the name...
        let returned = device("disk7", volumeUUIDs: ["A2"], serial: "A", vendor: 3)
        store.attachedDevices = [stickB, returned]                           // ...and A comes back as disk7.

        XCTAssertNotNil(store.ventoyReadRefusal(wholeDisk: "disk7", hardwareID: returned.hardwareID,
                                                sizeBytes: returned.sizeBytes), "A on disk7 is still the held stick")
        XCTAssertNotNil(store.ventoyReadRefusal(wholeDisk: "disk4", hardwareID: stickB.hardwareID,
                                                sizeBytes: stickB.sizeBytes), "the name itself stays refused while it is held")
        let unrelated = device("disk9", volumeUUIDs: ["U"], serial: "U", vendor: 3)
        XCTAssertNil(store.ventoyReadRefusal(wholeDisk: "disk9", hardwareID: unrelated.hardwareID, sizeBytes: unrelated.sizeBytes))

        reader.cancelPrompt()
        await task.value
    }

    func testAReusedNameIsNoticedEvenIfTheDeviceListNeverShowedTheGap() async throws {
        let a = HardwareID(vendorID: 3, productID: 1, serialNumber: "A")
        let reader = StagedReader(identity: a, size: 64 << 30)
        let (store, drive) = try await makeStore(reader: reader)
        store.attachedDevices = [device("disk4", volumeUUIDs: [VentoySnapshots.uuid], serial: "A", vendor: 3)]
        let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))
        await waitUntil { reader.hasBegun }

        // One scan swaps A for B at the same name and shows A at disk7: nothing "disappeared".
        let stickB = device("disk4", volumeUUIDs: ["B"], serial: "B", vendor: 3)
        let returned = device("disk7", volumeUUIDs: ["A2"], serial: "A", vendor: 3)
        store.attachedDevices = [stickB, returned]
        XCTAssertFalse(store.ventoyReadHolds.values.first?.detached == true)
        XCTAssertNotNil(store.ventoyReadRefusal(wholeDisk: "disk7", hardwareID: returned.hardwareID,
                                                sizeBytes: returned.sizeBytes),
                        "the device at disk4 is not A, so A is not 'still there'")

        reader.cancelPrompt()
        await task.value
    }

    func testAStickWithoutASerialThatStaysUnderItsNameIsStillThere() async throws {
        let reader = StagedReader(identity: HardwareID(vendorID: 3, productID: 1, serialNumber: nil), size: 64 << 30)
        let (store, drive) = try await makeStore(reader: reader)
        store.attachedDevices = [device("disk4", volumeUUIDs: [VentoySnapshots.uuid], serial: nil, vendor: 3)]
        let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))
        await waitUntil { reader.hasBegun }
        let other = device("disk9", volumeUUIDs: ["O"], serial: nil, vendor: 3)
        store.attachedDevices = [device("disk4", volumeUUIDs: [VentoySnapshots.uuid], serial: nil, vendor: 3), other]
        XCTAssertNil(store.ventoyReadRefusal(wholeDisk: "disk9", hardwareID: other.hardwareID, sizeBytes: other.sizeBytes))
        reader.cancelPrompt()
        await task.value
    }

    func testAnIdentityFromAnotherNameIsNeverTaken() async throws {
        // At the button the device list put the drive's stick (serial X) on disk4;
        // the reader then found the partition on disk6 and could say nothing about it.
        let reader = StagedReader(disk: "disk6", identity: nil, size: nil)
        let (store, drive) = try await makeStore(reader: reader)
        store.attachedDevices = [device("disk4", volumeUUIDs: [VentoySnapshots.uuid], serial: "X", vendor: 3)]
        let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))
        XCTAssertEqual(store.ventoyReadHolds.values.first?.hardwareID?.serialNumber, "X", "known at the button")
        await waitUntil { reader.hasBegun }
        let hold = try XCTUnwrap(store.ventoyReadHolds.values.first)
        XCTAssertEqual(hold.wholeDisk, "disk6")
        XCTAssertNil(hold.hardwareID, "the entry under disk4 says nothing about disk6")
        XCTAssertNil(hold.sizeBytes)
        reader.cancelPrompt()
        await task.value
    }

    // MARK: - An unanswered prompt gives up

    func testAnUnansweredPromptTimesOutAndReleasesTheHold() async throws {
        let opener = LiveVentoyPartitionOpener(authopen: { _, timeout in
            Thread.sleep(forTimeInterval: timeout)            // nobody answers
            throw AuthopenError.timedOut
        }, promptTimeout: 0.05)
        let (store, drive) = try await makeStore(reader: realReader(opener: opener))
        let started = Date()
        let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))
        XCTAssertTrue(store.hasOperationsInFlight(drive))
        await task.value
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        XCTAssertTrue(store.ventoyReadHolds.isEmpty, "the hold is released when the prompt gives up")
        XCTAssertFalse(store.hasOperationsInFlight(drive))
        guard case .unknown(let reason)? = store.ventoyVersion(for: drive) else { return XCTFail("expected unknown") }
        XCTAssertTrue(reason.contains("not answered in time"), reason)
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

    // MARK: - The hold outlives the drive until the reader returns (an orphaned prompt)

    func testARemountDuringThePromptStaysBlockedUntilTheReaderReturns() async throws {
        let reader = StagedReader()
        let (store, drive) = try await makeStore(reader: reader)
        let stick = device("disk4", volumeUUIDs: [VentoySnapshots.uuid], serial: "V", vendor: 3)
        store.attachedDevices = [stick]
        let twin = try store.registerFlashedDrive(device: stick, entryID: "x", channelID: "y")
        let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))
        await waitUntil { reader.hasBegun }

        // Unmounted and unplugged while the prompt is still up...
        store.markDisconnected(volumeUUID: drive.volumeUUID)
        store.attachedDevices = []
        XCTAssertFalse(store.isCheckingVentoyVersion(drive), "the check is forgotten")
        XCTAssertEqual(store.ventoyReadHolds.count, 1, "but the reader still has its prompt")

        // ...and plugged back in under a new BSD name.
        let replugged = device("disk7", volumeUUIDs: [VentoySnapshots.uuid], serial: "V", vendor: 3)
        store.attachedDevices = [replugged]
        store.markConnected(drive, info: info(mountA, uuid: VentoySnapshots.uuid, name: "A"))

        XCTAssertTrue(store.hasOperationsInFlight(drive), "the same registration")
        XCTAssertTrue(store.hasOperationsInFlight(twin), "the same stick, found by its USB identity")
        XCTAssertFalse(store.canEject(drive))
        XCTAssertNil(store.checkVentoyVersion(driveID: drive.id), "no second prompt on top of the first")
        let before = refusedStarts(store)
        store.startFlash(flashPlan(drive: twin, device: replugged), verify: false)
        XCTAssertEqual(refusedStarts(store), before + 1, "a flash is refused until the reader returns")
        XCTAssertNotNil(store.ventoyReadRefusal(wholeDisk: "disk7", hardwareID: replugged.hardwareID,
                                                sizeBytes: replugged.sizeBytes))
        XCTAssertNil(store.ventoyReadRefusal(wholeDisk: "disk9",
                                             hardwareID: HardwareID(vendorID: 9, productID: 9, serialNumber: "Z"),
                                             sizeBytes: 64 << 30))

        reader.cancelPrompt()                 // the orphaned prompt is cancelled
        await task.value
        XCTAssertTrue(store.ventoyReadHolds.isEmpty)
        XCTAssertFalse(store.hasOperationsInFlight(twin))
        store.startFlash(flashPlan(drive: twin, device: replugged), verify: false)
        XCTAssertEqual(refusedStarts(store), before + 1, "and allowed afterwards")
        XCTAssertNil(store.ventoyVersion(for: drive), "the forgotten check records nothing")
    }

    func testUnregisterIsRefusedDuringThePromptAndSaysWhy() async throws {
        let reader = StagedReader()
        let (store, drive) = try await makeStore(reader: reader)
        let stick = device("disk4", volumeUUIDs: [VentoySnapshots.uuid], serial: "V", vendor: 3)
        store.attachedDevices = [stick]
        let twin = try store.registerFlashedDrive(device: stick, entryID: "x", channelID: "y")
        let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))
        await waitUntil { reader.hasBegun }

        for held in [drive, twin] {
            XCTAssertEqual(store.unregisterBlocker(for: held), AppStore.ventoyReadHoldReason + ".")
            XCTAssertFalse(store.unregisterDrive(id: held.id))
            XCTAssertNotNil(store.drive(id: held.id))
        }

        reader.cancelPrompt()
        await task.value
        XCTAssertNil(store.unregisterBlocker(for: drive))
        XCTAssertTrue(store.unregisterDrive(id: drive.id))
        XCTAssertTrue(store.ventoyVersions.isEmpty)
    }

    func testARegistrationThatIsDroppedDuringThePromptLeavesTheHold() async throws {
        let reader = StagedReader()
        let (store, drive) = try await makeStore(reader: reader)
        let stick = device("disk4", volumeUUIDs: [VentoySnapshots.uuid], serial: "V", vendor: 3)
        store.attachedDevices = [stick]
        let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))
        await waitUntil { reader.hasBegun }
        store.forgetDrive(id: drive.id)
        XCTAssertEqual(store.ventoyReadHolds.count, 1)
        XCTAssertTrue(store.isVentoyReadHolding(wholeDisk: "disk4", hardwareID: stick.hardwareID))
        reader.cancelPrompt()
        await task.value
        XCTAssertTrue(store.ventoyReadHolds.isEmpty)
        XCTAssertTrue(store.ventoyVersions.isEmpty)
    }

    func testAnotherDrivesCheckIsIndependentOfAnOrphanedPrompt() async throws {
        let a = StagedReader(disk: "disk4")
        let b = StagedReader(disk: "disk5")
        let routing = RoutingReader([mountA: a, mountB: b])
        let (store, driveA) = try await makeStore(reader: routing)
        let driveB = try addSecondDrive(store)
        store.attachedDevices = [
            device("disk4", volumeUUIDs: [driveA.volumeUUID], serial: "A", vendor: 3),
            device("disk5", volumeUUIDs: [driveB.volumeUUID], serial: "B", vendor: 4),
        ]
        let taskA = try XCTUnwrap(store.checkVentoyVersion(driveID: driveA.id))
        await waitUntil { a.hasBegun }
        store.markDisconnected(volumeUUID: driveA.volumeUUID)       // A's prompt is now orphaned

        // B is not A: its buttons say nothing about A's prompt, and its own check runs.
        XCTAssertFalse(store.hasOperationsInFlight(driveB))
        XCTAssertEqual(store.busyReason(for: driveB), "Wait for the drive's updates to finish")
        XCTAssertNil(store.ventoyCheckBlocker(for: driveB))
        let taskB = try XCTUnwrap(store.checkVentoyVersion(driveID: driveB.id))
        await waitUntil { b.hasBegun }
        XCTAssertNil(b.beginRefusal)
        XCTAssertEqual(store.ventoyReadHolds.count, 2)
        b.answerPrompt(); b.finishReading.signal()
        await taskB.value                                            // B finishes while A's prompt is open
        XCTAssertEqual(store.ventoyVersion(for: driveB), .known(VentoyVersion("1.1.18")!))
        XCTAssertEqual(store.ventoyReadHolds.count, 1, "B's hold is gone, A's remains")
        XCTAssertFalse(store.hasOperationsInFlight(driveB))
        XCTAssertTrue(store.isVentoyReadHolding(wholeDisk: "disk4"))

        a.cancelPrompt()
        await taskA.value
        XCTAssertTrue(store.ventoyReadHolds.isEmpty)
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

    func testAFlashOnTheDiskTheReaderFoundRefusesTheReadEvenIfTheDeviceListSaysAnother() async throws {
        for (target, refused) in [("disk6", true), ("disk4", true), ("disk9", false)] {
            let reader = StagedReader(disk: "disk6", waitsBeforeBegin: true)
            let (store, drive) = try await makeStore(reader: reader, folder: target)
            // The list still has the Ventoy stick on disk4; the reader finds it on disk6.
            store.attachedDevices = [device("disk4", volumeUUIDs: [VentoySnapshots.uuid], serial: "V", vendor: 3)]
            let flashed = try store.registerFlashedDrive(
                device: device("disk9", volumeUUIDs: ["FL"], serial: "F", vendor: 4), entryID: "x", channelID: "y")
            let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))
            store.beginFlashOperation(for: flashRequest(for: flashed, bsdName: target))
            reader.releaseEverything()
            await task.value
            XCTAssertEqual(reader.beginRefusal, refused ? "Wait for the flash to finish" : nil, target)
            XCTAssertTrue(store.ventoyReadHolds.isEmpty, target)
        }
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

    func testASlowHandOverKeepsReadsOutUntilItFinishesHoweverLongItTakes() async throws {
        let (store, drive) = try await makeStore(reader: StagedReader())
        let open = LockedBox(false)
        store.operationHandOff = { _ in
            while !open.value { try? await Task.sleep(nanoseconds: 5_000_000) }
        }
        store.startUpdates(plan(for: drive))
        XCTAssertEqual(store.admittedOperations.count, 1)
        // There is no clock anywhere in this: waiting longer changes nothing.
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(store.admittedOperations.count, 1)
        XCTAssertEqual(store.ventoyCheckBlocker(for: drive), AppStore.admissionPendingReason)
        XCTAssertNil(store.checkVentoyVersion(driveID: drive.id))

        open.mutate { $0 = true }
        await waitUntil { store.admittedOperations.isEmpty }
        XCTAssertNil(store.ventoyCheckBlocker(for: drive), "released when the hand-over ended")
    }

    func testAHandOverThatIsCancelledStillReleasesItsMarkers() async throws {
        let (store, drive) = try await makeStore(reader: StagedReader())
        store.operationHandOff = { _ in
            do { try await Task.sleep(nanoseconds: 60_000_000_000) } catch { return }   // cancelled → returns early
        }
        // Run the hand-over by hand so it can be cancelled.
        XCTAssertNil(store.admitStart(operationID: UUID(), driveID: drive.id, wholeDisk: nil))
        let ids = Array(store.admittedOperations.keys)
        let task = Task { [weak store] in
            defer { store?.releaseAdmissions(ids) }
            await store?.operationHandOff?(ids)
        }
        task.cancel()
        await task.value
        XCTAssertTrue(store.admittedOperations.isEmpty)
    }

    /// Two registrations on one stick: the Ventoy partition and the one after it.
    func testACopyToAnotherPartitionOfTheStickKeepsAReadFromStarting() async throws {
        let (store, drive) = try await makeStore(reader: StagedReader())
        let other = try addSecondDrive(store)
        store.attachedDevices = [device("disk4", volumeUUIDs: [VentoySnapshots.uuid, other.volumeUUID], serial: "V", vendor: 3)]
        XCTAssertNil(store.ventoyCheckBlocker(for: drive))
        let copy = request(for: other)
        store.beginOperation(for: copy)
        XCTAssertEqual(store.ventoyCheckBlocker(for: drive), "Wait for the updates on this stick to finish")
        XCTAssertNil(store.checkVentoyVersion(driveID: drive.id))

        // On a stick of its own it is no reason to wait, nor where nobody knows.
        store.attachedDevices = [device("disk4", volumeUUIDs: [VentoySnapshots.uuid], serial: "V", vendor: 3),
                                 device("disk9", volumeUUIDs: [other.volumeUUID], serial: "W", vendor: 3)]
        XCTAssertNil(store.ventoyCheckBlocker(for: drive))
        store.attachedDevices = []
        XCTAssertNil(store.ventoyCheckBlocker(for: drive))
    }

    /// The device list learns of the stick only after the button was pressed.
    func testACopyOnTheDiskTheReaderFoundStopsTheRead() async throws {
        let (store, drive) = try await makeStore(reader: StagedReader())
        let other = try addSecondDrive(store)
        store.attachedDevices = [device("disk4", volumeUUIDs: [other.volumeUUID], serial: "V", vendor: 3)]
        let token = UUID()
        store.ventoyChecks[drive.id] = token
        store.ventoyReadHolds[token] = VentoyReadHold(driveID: drive.id)
        store.beginOperation(for: request(for: other))
        let found = { VentoyHeldDisk(bsdName: $0, hardwareID: nil, sizeBytes: nil) }
        XCTAssertEqual(store.beginVentoyRead(token: token, disk: found("disk4")),
                       "Wait for the updates on this stick to finish")
        XCTAssertNil(store.beginVentoyRead(token: token, disk: found("disk5")))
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

    func testAResumeOfferIsBlockedWhileTheDriveIsHeld() async throws {
        let reader = StagedReader()
        let (store, drive) = try await makeStore(reader: reader)
        var download = InterruptedDownload(id: "k", sourceURL: URL(string: "https://example.com/a.iso")!, fileName: "a.iso")
        download.driveID = drive.id
        XCTAssertNil(store.resumeBlocker(download))
        let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))
        XCTAssertEqual(store.resumeBlocker(download), AppStore.ventoyReadHoldReason)
        reader.cancelPrompt()
        await task.value
        XCTAssertNil(store.resumeBlocker(download))
        var unrelated = download
        unrelated.driveID = nil
        XCTAssertNil(store.resumeBlocker(unrelated))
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

    // MARK: - Starts that arrived with the redesign and after it

    func testUnregisterWaitsForAnAdmittedOperation() async throws {
        let (store, drive) = try await makeStore(reader: StagedReader())
        let id = UUID()
        XCTAssertNil(store.admitStart(operationID: id, driveID: drive.id, wholeDisk: nil))
        XCTAssertEqual(store.unregisterBlocker(for: drive), AppStore.admissionPendingReason + ".")
        XCTAssertFalse(store.unregisterDrive(id: drive.id))
        store.releaseAdmissions([id])
        XCTAssertTrue(store.unregisterDrive(id: drive.id))
    }

    func testAResolvedWindowsDownloadIsRefusedWhileHeldAndAdmittedOtherwise() async throws {
        let reader = StagedReader()
        let (store, drive) = try await makeStore(reader: reader)
        let item = try XCTUnwrap(plan(for: drive).items.first)
        let link = WindowsResolvedDownload(url: URL(string: "https://example.com/w.iso")!, fileName: "w.iso", sha256: nil)
        let handedOver = LockedBox(0)
        store.operationHandOff = { ids in handedOver.mutate { $0 += ids.count } }
        let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))

        let flow = WindowsAutoDownloadFlow()
        await flow.run { .resolved(link) }
        let start: (WindowsResolvedDownload) -> String? = {
            store.startResolvedWindowsDownload($0, for: item) ? nil : AppStore.ventoyReadHoldReason
        }
        flow.confirm(start: start)
        XCTAssertEqual(flow.attempt, .awaitingConfirmation(link), "the sheet still asks")
        XCTAssertEqual(flow.startRefusal, AppStore.ventoyReadHoldReason)
        XCTAssertTrue(store.admittedOperations.isEmpty)

        reader.cancelPrompt()
        await task.value
        flow.confirm(start: start)
        XCTAssertNil(flow.startRefusal)
        XCTAssertEqual(flow.attempt, .started(fileName: "w.iso", verified: false))
        XCTAssertEqual(store.admittedOperations.count, 1)
        await waitUntil { store.admittedOperations.isEmpty }
        XCTAssertEqual(handedOver.value, 1)
    }

    func testAReadDoesNotHideAContentsWarning() async throws {
        let reader = StagedReader()
        let (store, drive) = try await makeStore(reader: reader)
        let stick = device("disk4", volumeUUIDs: [VentoySnapshots.uuid], serial: "V", vendor: 3)
        store.attachedDevices = [stick]
        let twin = try store.registerFlashedDrive(device: stick, entryID: "x", channelID: "y")
        store.setIssue(.contentsChanged(label: "OTHER", expected: "X"), for: twin.id)
        let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))
        XCTAssertTrue(store.hasOperationsInFlight(twin))
        XCTAssertNotNil(store.visibleIssue(for: twin))
        store.drivesWithOperationsInFlight.insert(twin.id)
        XCTAssertNil(store.visibleIssue(for: twin), "moot while a flash replaces the contents")
        store.drivesWithOperationsInFlight.remove(twin.id)
        reader.releaseEverything()
        await task.value
    }

    // MARK: - Flash and local flash pass both sets of checks

    private func enableFlashEngine(_ store: AppStore) {
        store.flashEngine = FlashEngine(
            store: store,
            downloads: FakeISOProvider(behaviour: .failure(DownloadError.httpStatus(500, host: "example.test"))),
            io: FakeFlashDeviceIO(description: nil), hashing: store.hashing)
    }

    func testAFlashThatFailsAnIdentityCheckIsNeverAdmitted() async throws {
        let (store, _) = try await makeStore(reader: StagedReader())
        let stick = device("disk9", volumeUUIDs: ["FL"], serial: "F", vendor: 3)
        store.attachedDevices = [stick]
        let flashed = try store.registerFlashedDrive(device: stick, entryID: "x", channelID: "y")
        let plan = flashPlan(drive: flashed, device: stick)
        let handedOver = LockedBox(0)
        store.operationHandOff = { ids in handedOver.mutate { $0 += ids.count } }

        store.attachedDevices = [device("disk9", volumeUUIDs: ["FL"], serial: "SWAPPED", vendor: 3)]
        XCTAssertTrue(try XCTUnwrap(store.startFlash(plan, verify: false)).contains("not the device you confirmed"))
        var held = plan
        held.hold = .ventoyLayout(deviceName: "Stick")
        store.attachedDevices = [stick]
        XCTAssertEqual(store.startFlash(held, verify: false), held.hold?.reason)
        XCTAssertTrue(store.admittedOperations.isEmpty)

        XCTAssertNil(store.startFlash(plan, verify: false))
        XCTAssertEqual(store.admittedOperations.count, 1, "admitted before the hand-over")
        await waitUntil { store.admittedOperations.isEmpty }
        XCTAssertEqual(handedOver.value, 1, "only the allowed one was handed over")
    }

    func testALocalFlashOnAHeldDiskIsRefusedWithTheReasonAndRegistersNothing() async throws {
        let reader = StagedReader(disk: "disk9")
        let (store, drive) = try await makeStore(reader: reader)
        enableFlashEngine(store)
        let handedOver = LockedBox(0)
        store.operationHandOff = { ids in handedOver.mutate { $0 += ids.count } }
        let file = try LocalFile(url: TestFiles.write(root.appendingPathComponent("local.iso"), size: 4096))
        // The device list does not say yet that this is the Ventoy drive's stick.
        let stick = device("disk9", volumeUUIDs: ["FL"], serial: "F", vendor: 3)
        store.attachedDevices = [stick]
        let plan = try store.localFlashPlan(file, device: stick)
        let task = try XCTUnwrap(store.checkVentoyVersion(driveID: drive.id))
        await waitUntil { reader.hasBegun }

        XCTAssertThrowsError(try store.startLocalFlash(plan, verify: false)) { error in
            XCTAssertEqual(error.localizedDescription, AppStore.ventoyReadHoldReason)
        }
        XCTAssertEqual(store.drives.map(\.id), [drive.id], "no registration is left behind")
        XCTAssertTrue(store.admittedOperations.isEmpty)
        XCTAssertEqual(handedOver.value, 0)

        reader.cancelPrompt()
        await task.value
        XCTAssertNoThrow(try store.startLocalFlash(plan, verify: false))
        XCTAssertEqual(store.admittedOperations.count, 1)
        await waitUntil { store.admittedOperations.isEmpty }
        XCTAssertEqual(handedOver.value, 1)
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

/// What the flash confirmation sheet says when its flash is refused.
final class FlashRefusalTextTests: XCTestCase {
    func testTheHoldReasonGetsOneFullStopAndATryAgain() {
        XCTAssertEqual(FlashConfirmationSheet.refusalText(AppStore.ventoyReadHoldReason),
                       "Not started: \(AppStore.ventoyReadHoldReason). Nothing was written. Try again once that is done.")
        XCTAssertEqual(FlashConfirmationSheet.refusalText(AppStore.ventoyReadHoldReason + "."),
                       FlashConfirmationSheet.refusalText(AppStore.ventoyReadHoldReason))
        XCTAssertFalse(FlashConfirmationSheet.refusalText(AppStore.ventoyReadHoldReason).contains(".."))
    }

    func testABusyDriveAlsoSaysTryAgain() {
        let busy = LocalFileError.busy.errorDescription!
        XCTAssertTrue(FlashConfirmationSheet.refusalText(busy).hasSuffix("Try again once that is done."))
        XCTAssertFalse(FlashConfirmationSheet.refusalText(busy).contains(".."))
    }

    func testAReasonThatSaysNothingWasWrittenIsNotRepeated() {
        let text = FlashConfirmationSheet.refusalText("“Stick” is not the device you confirmed any more. Nothing was written. Check the device and confirm again.")
        XCTAssertEqual(text.components(separatedBy: "Nothing was written").count, 2)
    }

    func testOtherReasonsDoNotPromiseThatWaitingHelps() {
        let text = FlashConfirmationSheet.refusalText(LocalFileError.sourceOnDestination.errorDescription!)
        XCTAssertFalse(text.contains("Try again"))
        XCTAssertTrue(text.hasPrefix("Not started: The image is on the USB device being erased"))
        XCTAssertFalse(text.contains(".."))
    }
}
