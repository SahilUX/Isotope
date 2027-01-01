import IsotopeCore
import XCTest
@testable import Isotope

/// PRD F40/F74 — a registered flashed drive whose volume label no longer fits
/// its record must not keep offering "Flash Update…". Everything is offline:
/// the "sticks" are `FlashDevice` values carrying the labels DiskArbitration
/// would report, matched to the registration by USB serial.
@MainActor
final class FlashedContentsChangedTests: XCTestCase {
    private var root: URL!
    private let suite = "IsotopeContentsSettings-\(UUID().uuidString)"
    private var settings: AppSettings { AppSettings(defaults: UserDefaults(suiteName: suite)!) }

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("IsotopeContentsChangedTests-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        UserDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Fixtures

    private let clonezilla = ReleaseKey(entryID: "clonezilla-live", channelID: "default")

    /// Clonezilla's real label pattern: a dd-flashed image is labelled
    /// "3.3.3-37-amd64".
    private func makeStore(labelPattern: String? = "^(\\d+\\.\\d+\\.\\d+-\\d+)-amd64$") async -> AppStore {
        let store = AppStore(locations: StoreLocations(root: root), catalogResourceURL: nil, settings: settings)
        await store.loadAtLaunch()
        store.notifications = RecordingNotificationService()
        store.addCustomEntry(CatalogEntry(
            id: "clonezilla-live", name: "Clonezilla Live", kind: .tool,
            organization: "Tools & rescue",
            channels: [Channel(id: "default", name: "Stable",
                               provider: .staticURL(url: URL(string: "https://example.invalid/clonezilla.iso")!,
                                                    checksumURL: nil))],
            isBuiltIn: false, volumeLabelPattern: labelPattern))
        store.setRelease(Release(version: VersionToken.parse("3.3.5-3")!,
                                 isoURL: URL(string: "https://example.invalid/clonezilla-live-3.3.5-3-amd64.iso")!,
                                 fileName: "clonezilla-live-3.3.5-3-amd64.iso",
                                 sha256: String(repeating: "a", count: 64), sizeBytes: 1 << 30),
                         for: clonezilla)
        return store
    }

    private func device(labels: [String], partitions: [String] = [], layout: [PartitionInfo] = [],
                        readable: Bool = true, scanned: Bool = false,
                        bsdName: String = "disk4", serial: String? = "SERIAL-1") -> FlashDevice {
        var stick = FlashDevice(bsdName: bsdName, displayName: "SanDisk Cruzer Blade", sizeBytes: 32 << 30,
                    isWholeDisk: true, isExternal: true, isRemovableOrEjectable: true, isUSB: true,
                    isBootDisk: false,
                    hardwareID: HardwareID(vendorID: 0x0781, productID: 0x5583, serialNumber: serial),
                    volumeNames: labels, volumeUUIDs: ["VOL-1"])
        stick.partitionLabels = partitions
        stick.partitions = layout
        stick.registryID = 41
        stick.partitionsReadable = readable
        stick.partitionsScanned = scanned
        return stick
    }

    /// A stick registered while it held Clonezilla 3.3.3-37, as the user did.
    private func registeredClonezilla(in store: AppStore) throws -> ManagedDrive {
        let stick = device(labels: ["3.3.3-37-amd64"])
        let detected = try XCTUnwrap(store.detectedContents(for: stick))
        let drive = try store.registerFlashedDrive(device: stick, entryID: "clonezilla-live",
                                                   channelID: "default", detected: detected)
        XCTAssertEqual(drive.assignments.first?.installed?.version, VersionToken.parse("3.3.3-37"))
        return drive
    }

    /// What the attach path does for a device it matches by hardware ID.
    private func attach(_ stick: FlashDevice, to drive: ManagedDrive, in store: AppStore) {
        store.attachedDevices = [stick]
        store.reconcileFlashedContents(driveID: drive.id, labels: stick.volumeNames,
                                       partitionLabels: stick.partitionLabels,
                                       partitions: stick.partitions,
                                       deviceSizeBytes: stick.sizeBytes,
                                       scanComplete: stick.partitionsReadable,
                                       scanned: stick.partitionsScanned)
    }

    private func offersFlash(_ drive: ManagedDrive, in store: AppStore) -> Bool {
        store.flashPlan(driveID: drive.id)?.canFlash ?? false
    }

    // MARK: - (d) unchanged label: exactly as before

    func testAnUnchangedLabelStillOffersTheUpdate() async throws {
        let store = await makeStore()
        let drive = try registeredClonezilla(in: store)
        attach(device(labels: ["3.3.3-37-amd64"]), to: drive, in: store)

        let current = try XCTUnwrap(store.drive(id: drive.id))
        XCTAssertNil(store.driveIssues[drive.id])
        XCTAssertEqual(store.status(of: current), .pending(PendingWork(updates: 1)))
        XCTAssertEqual(store.staleness(of: current.assignments[0], on: current), .stale)
        XCTAssertTrue(offersFlash(current, in: store))
    }

    func testAStickThatMountsNothingStillOffersTheUpdate() async throws {
        // Silence is not evidence: a freshly flashed Linux image mounts nothing.
        let store = await makeStore()
        let drive = try registeredClonezilla(in: store)
        attach(device(labels: []), to: drive, in: store)

        XCTAssertNil(store.driveIssues[drive.id])
        XCTAssertTrue(offersFlash(drive, in: store))
    }

    // MARK: - (c) label changed, same entry: the version updates

    func testALabelThatStillMatchesTheEntryRecordsTheNewVersion() async throws {
        let store = await makeStore()
        let drive = try registeredClonezilla(in: store)
        let stick = device(labels: ["3.3.4-1-amd64"])
        store.attachedDevices = [stick]

        XCTAssertEqual(store.reconcileFlashedContents(driveID: drive.id, labels: stick.volumeNames),
                       .versionUpdated(VersionToken.parse("3.3.4-1")!))
        let current = try XCTUnwrap(store.drive(id: drive.id))
        XCTAssertEqual(current.assignments[0].installed?.version, VersionToken.parse("3.3.4-1"))
        XCTAssertNil(store.driveIssues[drive.id])
        // Still behind 3.3.5-3, so the update is offered, against the new baseline.
        XCTAssertEqual(store.staleness(of: current.assignments[0], on: current), .stale)
        XCTAssertTrue(offersFlash(current, in: store))
    }

    // MARK: - (a) label no longer matches: contents changed, no update offered

    func testALabelThatNoLongerMatchesFlagsContentsChangedAndOffersNoUpdate() async throws {
        let store = await makeStore()
        let drive = try registeredClonezilla(in: store)
        attach(device(labels: ["3.3.3-37-amd64"]), to: drive, in: store)
        XCTAssertTrue(offersFlash(drive, in: store), "precondition: the update is offered while the label matches")

        let stick = device(labels: ["DT50"])
        store.attachedDevices = [stick]
        XCTAssertEqual(store.reconcileFlashedContents(driveID: drive.id, labels: stick.volumeNames),
                       .contentsChanged)

        let current = try XCTUnwrap(store.drive(id: drive.id))
        XCTAssertEqual(store.driveIssues[drive.id],
                       .contentsChanged(label: "DT50", expected: "Clonezilla Live"))
        XCTAssertEqual(store.status(of: current), .needsAttention)
        XCTAssertFalse(offersFlash(current, in: store),
                       "a stick that no longer holds what is recorded must not offer Flash Update")
        // The recorded install is left alone: the flag is a warning, not a guess.
        XCTAssertEqual(current.assignments[0].installed?.version, VersionToken.parse("3.3.3-37"))
    }

    // MARK: - (b) the stick is a Ventoy drive now

    private let ventoyLabels = ["Ventoy", "VTOYEFI"]

    func testAVentoyLayoutFlagsContentsChangedAndOffersNoUpdate() async throws {
        let store = await makeStore()
        let drive = try registeredClonezilla(in: store)
        attach(device(labels: ventoyLabels), to: drive, in: store)

        let current = try XCTUnwrap(store.drive(id: drive.id))
        guard case .ventoyLayout(let label, let expected)? = store.driveIssues[drive.id] else {
            return XCTFail("expected a Ventoy-layout issue, got \(String(describing: store.driveIssues[drive.id]))")
        }
        XCTAssertTrue(label.contains("Ventoy"))
        XCTAssertEqual(expected, "Clonezilla Live")
        XCTAssertEqual(store.status(of: current), .needsAttention)
        XCTAssertFalse(offersFlash(current, in: store))
    }

    func testAVentoyLayoutBlocksTheOfferEvenWithoutAnyLabelEvidenceOrAnInstall() async throws {
        // An entry with no label pattern can never be contradicted by a label,
        // and a never-flashed registration has nothing recorded to contradict —
        // but a Ventoy layout is positive evidence on its own.
        let store = await makeStore(labelPattern: nil)
        let drive = try store.registerFlashedDrive(device: device(labels: ["UNTITLED"]),
                                                   entryID: "clonezilla-live", channelID: "default")
        XCTAssertNil(drive.assignments.first?.installed)
        // The same stick (same serial), after Ventoy was installed on it.
        attach(device(labels: ventoyLabels), to: drive, in: store)

        XCTAssertNotNil(store.driveIssues[drive.id])
        XCTAssertFalse(offersFlash(drive, in: store))
    }

    func testAVentoyLayoutWithOnlyTheDataVolumeMountedIsStillRefused() async throws {
        // macOS does not always mount the small VTOYEFI partition.
        let store = await makeStore()
        let drive = try registeredClonezilla(in: store)
        attach(device(labels: ["Ventoy"]), to: drive, in: store)
        XCTAssertFalse(offersFlash(drive, in: store))
    }

    func testALabelThatMatchesAgainRetractsTheWarning() async throws {
        let store = await makeStore()
        let drive = try registeredClonezilla(in: store)
        attach(device(labels: ventoyLabels), to: drive, in: store)
        XCTAssertFalse(offersFlash(drive, in: store))

        // Re-flashed with a Clonezilla image elsewhere: the label fits again.
        attach(device(labels: ["3.3.5-3-amd64"]), to: drive, in: store)
        let current = try XCTUnwrap(store.drive(id: drive.id))
        XCTAssertNil(store.driveIssues[drive.id])
        XCTAssertEqual(store.staleness(of: current.assignments[0], on: current), .upToDate)
        XCTAssertTrue(offersFlash(current, in: store))
        XCTAssertEqual(current.assignments[0].installed?.version, VersionToken.parse("3.3.5-3"))
    }

    // MARK: - No notification for an update that is not offered

    func testNoUpdateNoticeForAStickWhoseContentsChanged() async throws {
        let store = await makeStore()
        let recorder = RecordingNotificationService()
        store.notifications = recorder
        let drive = try registeredClonezilla(in: store)
        attach(device(labels: ventoyLabels), to: drive, in: store)

        store.announceUpdates(for: drive.id)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(recorder.driveNotices.isEmpty)
    }

    // MARK: - The hold itself (PRD F74)

    func testTheHoldNamesWhyTheOfferIsWithheld() async throws {
        let store = await makeStore()
        let drive = try registeredClonezilla(in: store)

        attach(device(labels: ["3.3.3-37-amd64"]), to: drive, in: store)
        XCTAssertNil(store.flashOfferHold(for: drive))

        attach(device(labels: ["DT50"]), to: drive, in: store)
        let changed = try XCTUnwrap(store.flashOfferHold(for: drive))
        XCTAssertEqual(changed, .contentsChanged(label: "DT50", expected: "Clonezilla Live"))
        let plan = try XCTUnwrap(store.flashPlan(driveID: drive.id))
        XCTAssertEqual(plan.hold, changed)
        XCTAssertFalse(plan.canFlash)
        XCTAssertTrue(changed.reason.contains("Clonezilla Live"))

        attach(device(labels: ventoyLabels), to: drive, in: store)
        XCTAssertEqual(store.flashOfferHold(for: drive), .ventoyLayout(deviceName: "SanDisk Cruzer Blade"))
        // The Ventoy gate says the same thing independently of the hold.
        XCTAssertEqual(store.flashPlan(driveID: drive.id)?.gateFailure,
                       .ventoyLayout(deviceName: "SanDisk Cruzer Blade"))
    }

    func testNothingIsHeldWhileTheDeviceIsAway() async throws {
        let store = await makeStore()
        let drive = try registeredClonezilla(in: store)
        attach(device(labels: ["DT50"]), to: drive, in: store)
        store.attachedDevices = []
        XCTAssertNil(store.flashOfferHold(for: drive))
        XCTAssertNil(store.flashPlan(driveID: drive.id))
    }

    func testAFirstFlashIsStillOfferedToAStickThatWasNeverFlashed() async throws {
        // Nothing is recorded as installed, so there is nothing to contradict:
        // the user registered a stick whose label says something else on
        // purpose and the confirmation names the device either way.
        let store = await makeStore()
        let stick = device(labels: ["UNTITLED"])
        let drive = try store.registerFlashedDrive(device: stick, entryID: "clonezilla-live",
                                                   channelID: "default")
        attach(stick, to: drive, in: store)
        // No banner either: a warning that says "no update is offered" would
        // contradict the enabled "Flash Now…" beside it.
        XCTAssertNil(store.driveIssues[drive.id])
        XCTAssertNil(store.visibleIssue(for: drive))
        XCTAssertNil(store.flashOfferHold(for: drive))
        XCTAssertTrue(offersFlash(drive, in: store))
    }

    // MARK: - Answering the warning

    func testChoosingTheSameImageAgainConfirmsWhatTheDeviceShouldHold() async throws {
        let store = await makeStore()
        let drive = try registeredClonezilla(in: store)
        attach(device(labels: ["DT50"]), to: drive, in: store)
        XCTAssertFalse(offersFlash(drive, in: store))

        store.setFlashedAssignment(entryID: "clonezilla-live", channelID: "default", on: drive.id)

        let current = try XCTUnwrap(store.drive(id: drive.id))
        XCTAssertNil(store.driveIssues[drive.id], "the warning goes with the record it was about")
        XCTAssertNil(current.assignments[0].installed, "the stale record is dropped")
        XCTAssertEqual(current.assignments[0].id, drive.assignments[0].id)
        XCTAssertNil(store.flashOfferHold(for: current))
        XCTAssertTrue(offersFlash(current, in: store))
    }

    func testChoosingTheSameImageIsStillANoOpWhenNothingChanged() async throws {
        let store = await makeStore()
        let drive = try registeredClonezilla(in: store)
        attach(device(labels: ["3.3.3-37-amd64"]), to: drive, in: store)

        store.setFlashedAssignment(entryID: "clonezilla-live", channelID: "default", on: drive.id)
        XCTAssertEqual(store.drive(id: drive.id)?.assignments[0].installed?.version,
                       VersionToken.parse("3.3.3-37"))
    }

    func testChoosingTheImageTheLabelMatchesRetractsTheWarning() async throws {
        let store = await makeStore()
        store.addCustomEntry(CatalogEntry(
            id: "dt", name: "Disk Tool", kind: .tool,
            channels: [Channel(id: "default", name: "Stable",
                               provider: .staticURL(url: URL(string: "https://example.invalid/dt.iso")!,
                                                    checksumURL: nil))],
            isBuiltIn: false, volumeLabelPattern: "^DT(\\d+)$"))
        let drive = try registeredClonezilla(in: store)
        attach(device(labels: ["DT50"]), to: drive, in: store)
        XCTAssertNotNil(store.driveIssues[drive.id])

        store.setFlashedAssignment(entryID: "dt", channelID: "default", on: drive.id)

        XCTAssertNil(store.driveIssues[drive.id])
        XCTAssertEqual(store.drive(id: drive.id)?.assignments[0].installed?.version,
                       VersionToken.parse("50"))
    }

    func testAVentoyLayoutCannotBeAnsweredAway() async throws {
        let store = await makeStore()
        let drive = try registeredClonezilla(in: store)
        attach(device(labels: ventoyLabels), to: drive, in: store)

        store.setFlashedAssignment(entryID: "clonezilla-live", channelID: "default", on: drive.id)

        let current = try XCTUnwrap(store.drive(id: drive.id))
        XCTAssertEqual(current.assignments[0].installed?.version, VersionToken.parse("3.3.3-37"))
        XCTAssertFalse(offersFlash(current, in: store))
        XCTAssertNotNil(store.flashOfferHold(for: current))
    }

    // MARK: - Registration and the engine

    func testAVentoyStickCannotBeRegisteredAsAFlashedDrive() async throws {
        let store = await makeStore()
        XCTAssertThrowsError(try store.registerFlashedDrive(
            device: device(labels: ventoyLabels), entryID: "clonezilla-live", channelID: "default")) { error in
            XCTAssertEqual(error as? FlashRegistrationError,
                           .ineligible(.ventoyLayout(deviceName: "SanDisk Cruzer Blade")))
        }
        XCTAssertTrue(store.drives.isEmpty)
    }

    /// A plan is a display object: it can be minutes old by the time the user
    /// presses the button, and the stick may have been swapped since.
    func testAStalePlanDoesNotFlashAStickThatHasSinceChanged() async throws {
        let store = await makeStore()
        let io = FakeFlashDeviceIO(description: nil)
        let provider = FakeISOProvider(behaviour: .failure(DownloadError.httpStatus(500, host: "example.test")))
        store.flashEngine = FlashEngine(store: store, downloads: provider, io: io, hashing: store.hashing)
        let drive = try registeredClonezilla(in: store)

        // Control: while the label still fits, a confirmed plan reaches the engine.
        attach(device(labels: ["3.3.3-37-amd64"]), to: drive, in: store)
        let plan = try XCTUnwrap(store.flashPlan(driveID: drive.id))
        XCTAssertTrue(plan.canFlash)
        store.startFlash(plan, verify: false)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(store.operations.count, 1)

        // The same plan after the stick became something else goes nowhere.
        store.operations.removeAll()
        store.drivesWithOperationsInFlight.removeAll()
        attach(device(labels: ["DT50"]), to: drive, in: store)
        store.startFlash(plan, verify: false)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(store.operations.isEmpty)
    }

    func testTheContentsHoldStepsAsideWhileTheAppsOwnFlashReplacesThem() async throws {
        let store = await makeStore()
        let drive = try registeredClonezilla(in: store)
        attach(device(labels: ["DT50"]), to: drive, in: store)
        XCTAssertNotNil(store.flashOfferHold(for: drive))

        store.drivesWithOperationsInFlight.insert(drive.id)
        XCTAssertNil(store.flashOfferHold(for: drive))
        store.drivesWithOperationsInFlight.remove(drive.id)
        XCTAssertNotNil(store.flashOfferHold(for: drive))
    }

    /// A local image is the user naming the file and the device, so changed
    /// contents do not stop it — but a Ventoy layout does.
    func testALocalFileFlashIsRefusedForAVentoyLayoutAndNotForChangedContents() async throws {
        let store = await makeStore()
        store.flashEngine = FlashEngine(store: store,
                                        downloads: FakeISOProvider(behaviour: .failure(DownloadError.httpStatus(500, host: "example.test"))),
                                        io: FakeFlashDeviceIO(description: nil), hashing: store.hashing)
        let image = try TestFiles.write(root.appendingPathComponent("local.iso"), size: 4096)
        let file = try LocalFile(url: image)
        let drive = try registeredClonezilla(in: store)

        let changed = device(labels: ["DT50"])
        attach(changed, to: drive, in: store)
        let allowed = try store.localFlashPlan(file, device: changed)
        XCTAssertTrue(allowed.canFlash)

        let ventoy = device(labels: ventoyLabels)
        attach(ventoy, to: drive, in: store)
        let refused = try store.localFlashPlan(file, device: ventoy)
        XCTAssertEqual(refused.gateFailure, .ventoyLayout(deviceName: "SanDisk Cruzer Blade"))
        XCTAssertFalse(refused.canFlash)
    }

    // MARK: - Ventoy partitions that are not mounted

    func testAnUnmountedVentoyStickIsRefused() async throws {
        // Nothing mounted at all; DiskArbitration still names the partitions.
        let store = await makeStore()
        let drive = try registeredClonezilla(in: store)
        let stick = device(labels: [], partitions: ["Ventoy", "VTOYEFI"])
        attach(stick, to: drive, in: store)

        XCTAssertEqual(store.flashOfferHold(for: drive), .ventoyLayout(deviceName: "SanDisk Cruzer Blade"))
        XCTAssertNotNil(store.driveIssues[drive.id])
        XCTAssertFalse(offersFlash(drive, in: store))
        XCTAssertEqual(store.flashPlan(driveID: drive.id)?.gateFailure,
                       .ventoyLayout(deviceName: "SanDisk Cruzer Blade"))
    }

    func testARenamedVentoyDataVolumeIsStillCaughtByItsEFIPartition() async throws {
        let store = await makeStore()
        let drive = try registeredClonezilla(in: store)
        attach(device(labels: ["MyISOs"], partitions: ["MyISOs", "VTOYEFI"]), to: drive, in: store)
        XCTAssertNotNil(store.flashOfferHold(for: drive))
        XCTAssertFalse(offersFlash(drive, in: store))
    }

    func testAnUnmountedVentoyStickCannotBeRegistered() async throws {
        let store = await makeStore()
        XCTAssertThrowsError(try store.registerFlashedDrive(
            device: device(labels: [], partitions: ["VTOYEFI"]),
            entryID: "clonezilla-live", channelID: "default")) { error in
            XCTAssertEqual(error as? FlashRegistrationError,
                           .ineligible(.ventoyLayout(deviceName: "SanDisk Cruzer Blade")))
        }
    }

    func testPartitionNamesDoNotFeedTheLabelMatch() async throws {
        // Label matching (F40) stays on mounted volumes: an unrelated partition
        // name must neither raise nor retract a contents warning.
        let store = await makeStore()
        let drive = try registeredClonezilla(in: store)
        attach(device(labels: ["3.3.3-37-amd64"], partitions: ["EFI", "3.3.3-37-amd64"]), to: drive, in: store)
        XCTAssertNil(store.driveIssues[drive.id])
        XCTAssertTrue(offersFlash(drive, in: store))
    }

    // MARK: - The warning and the button agree

    func testAnsweringTheWarningDoesNotRaiseItAgain() async throws {
        let store = await makeStore()
        let drive = try registeredClonezilla(in: store)
        let stick = device(labels: ["DT50"])
        attach(stick, to: drive, in: store)
        store.setFlashedAssignment(entryID: "clonezilla-live", channelID: "default", on: drive.id)

        // The next attach sweep sees the same label and has nothing to contradict.
        attach(stick, to: drive, in: store)
        let current = try XCTUnwrap(store.drive(id: drive.id))
        XCTAssertNil(store.driveIssues[drive.id])
        XCTAssertNil(store.visibleIssue(for: current))
        XCTAssertNotEqual(store.status(of: current), .needsAttention)
        XCTAssertTrue(offersFlash(current, in: store))
    }

    func testAWarningIsVisibleExactlyWhenTheOfferIsHeld() async throws {
        let store = await makeStore()
        let drive = try registeredClonezilla(in: store)
        for labels in [["3.3.3-37-amd64"], ["DT50"], [], ["UNTITLED"], ["3.3.4-1-amd64"]] {
            attach(device(labels: labels), to: drive, in: store)
            let current = try XCTUnwrap(store.drive(id: drive.id))
            XCTAssertEqual(store.visibleIssue(for: current) != nil,
                           store.flashOfferHold(for: current) != nil,
                           "labels \(labels)")
        }
    }

    func testAVentoyWarningClearsWhenTheLayoutIsGoneEvenWithoutALabelPattern() async throws {
        let store = await makeStore(labelPattern: nil)
        let drive = try store.registerFlashedDrive(device: device(labels: ["UNTITLED"]),
                                                   entryID: "clonezilla-live", channelID: "default")
        attach(device(labels: ventoyLabels), to: drive, in: store)
        XCTAssertNotNil(store.driveIssues[drive.id])

        // Erased and used for something else: any label that is not Ventoy.
        attach(device(labels: ["BACKUP"]), to: drive, in: store)
        XCTAssertNil(store.driveIssues[drive.id])
        XCTAssertNil(store.flashOfferHold(for: drive))

        // Silence is not evidence either way: the warning stays until a label speaks.
        attach(device(labels: ventoyLabels), to: drive, in: store)
        attach(device(labels: []), to: drive, in: store)
        XCTAssertNotNil(store.driveIssues[drive.id])
    }

    func testStartFlashSaysWhyItRefused() async throws {
        let store = await makeStore()
        store.flashEngine = FlashEngine(store: store,
                                        downloads: FakeISOProvider(behaviour: .failure(DownloadError.httpStatus(500, host: "example.test"))),
                                        io: FakeFlashDeviceIO(description: nil), hashing: store.hashing)
        let drive = try registeredClonezilla(in: store)
        attach(device(labels: ["3.3.3-37-amd64"]), to: drive, in: store)
        let plan = try XCTUnwrap(store.flashPlan(driveID: drive.id))

        attach(device(labels: ["DT50"]), to: drive, in: store)
        let reason = try XCTUnwrap(store.startFlash(plan, verify: false))
        XCTAssertTrue(reason.contains("Clonezilla Live"), reason)

        // A plan that was refused when it was built says so as well.
        let held = try XCTUnwrap(store.flashPlan(driveID: drive.id))
        XCTAssertNotNil(store.startFlash(held, verify: false))
        XCTAssertTrue(store.operations.isEmpty)
    }

    // MARK: - A Ventoy hold is not lost to a quiet sweep

    /// Ventoy's shape on the 32 GiB test stick: data from 1 MiB, then a 32 MiB EFI
    /// partition at the very end.
    private let ventoyShape = [
        PartitionInfo(index: 1, sizeBytes: (32 << 30) - (33 << 20), contentType: "Windows_NTFS",
                      volumeName: "MyISOs", startBytes: 1 << 20),
        PartitionInfo(index: 2, sizeBytes: 32 << 20, contentType: "0xEF", startBytes: (32 << 30) - (32 << 20))]

    func testAVentoyHoldSurvivesASweepThatSeesNoLabels() async throws {
        let store = await makeStore()
        let drive = try registeredClonezilla(in: store)
        attach(device(labels: ventoyLabels), to: drive, in: store)
        XCTAssertEqual(store.flashOfferHold(for: drive), .ventoyLayout(deviceName: "SanDisk Cruzer Blade"))

        // Re-plugged mid-mount: nothing reported at all.
        attach(device(labels: []), to: drive, in: store)
        let current = try XCTUnwrap(store.drive(id: drive.id))
        XCTAssertEqual(store.flashOfferHold(for: current), .ventoyLayout(deviceName: "SanDisk Cruzer Blade"))
        XCTAssertFalse(offersFlash(current, in: store))

        // And Change Image does not lift it, even for the image already recorded.
        store.setFlashedAssignment(entryID: "clonezilla-live", channelID: "default", on: drive.id)
        XCTAssertEqual(store.drive(id: drive.id)?.assignments[0].installed?.version,
                       VersionToken.parse("3.3.3-37"))
        XCTAssertNotNil(store.flashOfferHold(for: try XCTUnwrap(store.drive(id: drive.id))))
    }

    func testAVentoyHoldSurvivesASweepThatSeesNoLabelsWithNothingRecorded() async throws {
        let store = await makeStore()
        store.addCustomEntry(CatalogEntry(
            id: "other", name: "Other", kind: .tool,
            channels: [Channel(id: "default", name: "Stable",
                               provider: .staticURL(url: URL(string: "https://example.invalid/o.iso")!,
                                                    checksumURL: nil))],
            isBuiltIn: false))
        let drive = try store.registerFlashedDrive(device: device(labels: ["UNTITLED"]),
                                                   entryID: "clonezilla-live", channelID: "default")
        XCTAssertNil(drive.assignments.first?.installed)
        attach(device(labels: ventoyLabels), to: drive, in: store)
        attach(device(labels: []), to: drive, in: store)

        XCTAssertEqual(store.flashOfferHold(for: drive), .ventoyLayout(deviceName: "SanDisk Cruzer Blade"))
        XCTAssertFalse(offersFlash(drive, in: store))
        // Choosing another image does not lift it either.
        store.setFlashedAssignment(entryID: "other", channelID: "default", on: drive.id)
        let current = try XCTUnwrap(store.drive(id: drive.id))
        XCTAssertNotNil(store.flashOfferHold(for: current))
        XCTAssertFalse(store.flashPlan(driveID: drive.id)?.canFlash ?? false)
    }

    func testOnlyPositiveNonVentoyEvidenceLiftsTheVentoyHold() async throws {
        let store = await makeStore()
        let drive = try registeredClonezilla(in: store)
        attach(device(labels: ventoyLabels), to: drive, in: store)
        attach(device(labels: []), to: drive, in: store)
        XCTAssertNotNil(store.flashOfferHold(for: drive))

        attach(device(labels: ["BACKUP"]), to: drive, in: store)
        let current = try XCTUnwrap(store.drive(id: drive.id))
        // The Ventoy warning is gone; the plain contents warning (recorded
        // install, label fits nothing) takes its place, which Change Image can answer.
        XCTAssertEqual(store.flashOfferHold(for: current),
                       .contentsChanged(label: "BACKUP", expected: "Clonezilla Live"))
    }

    // MARK: - The layout alone

    func testAVentoyShapedLayoutWithNoVentoyNameIsCaught() async throws {
        let store = await makeStore()
        let drive = try registeredClonezilla(in: store)
        // A renamed data volume, and the EFI partition DiskArbitration never names.
        attach(device(labels: ["MyISOs"], partitions: ["MyISOs"], layout: ventoyShape), to: drive, in: store)

        XCTAssertEqual(store.flashOfferHold(for: drive), .ventoyLayout(deviceName: "SanDisk Cruzer Blade"))
        let issue = try XCTUnwrap(store.driveIssues[drive.id])
        guard case .ventoyLayout(let seen, _) = issue else { return XCTFail("expected a Ventoy-layout issue") }
        XCTAssertTrue(seen.contains(VentoyLayout.structuralDescription))
        XCTAssertTrue(issue.isVentoyLayout)
        XCTAssertTrue(issue.message.contains("Ventoy"))
        XCTAssertFalse(offersFlash(drive, in: store))

        // The layout going away, with a label that is not Ventoy, clears it.
        attach(device(labels: ["BACKUP"]), to: drive, in: store)
        XCTAssertFalse(store.driveIssues[drive.id]?.isVentoyLayout ?? false)
    }

    func testAHybridImageLayoutIsNotMistakenForVentoy() async throws {
        let store = await makeStore()
        let drive = try registeredClonezilla(in: store)
        // Void's shape: a 32 MiB 0xEF partition starting inside the ISO's own partition.
        let hybrid = [PartitionInfo(index: 1, sizeBytes: 1_446 << 20, contentType: "0x00", startBytes: 0),
                      PartitionInfo(index: 2, sizeBytes: 32 << 20, contentType: "0xEF", startBytes: 156 * 512)]
        attach(device(labels: ["3.3.3-37-amd64"], layout: hybrid), to: drive, in: store)
        XCTAssertNil(store.driveIssues[drive.id])
        XCTAssertNil(store.flashOfferHold(for: drive))
        XCTAssertTrue(offersFlash(drive, in: store))
    }

    // MARK: - An entry with nothing to recognise it by (PRD F74)

    private let dataShape = [PartitionInfo(index: 1, sizeBytes: (32 << 30) - (1 << 20), contentType: "Windows_NTFS",
                                           volumeName: "Photos", startBytes: 1 << 20)]
    private let imageShape = [PartitionInfo(index: 1, sizeBytes: 450 << 20, contentType: "0x00", startBytes: 64 * 512),
                              PartitionInfo(index: 2, sizeBytes: 5 << 20, contentType: "0xEF", startBytes: 450 << 20)]

    private func flashedWithoutAPattern(in store: AppStore) throws -> ManagedDrive {
        var drive = try store.registerFlashedDrive(device: device(labels: []), entryID: "clonezilla-live",
                                                   channelID: "default")
        drive.assignments[0].installed = InstalledISO(fileName: "clonezilla-live-3.3.3-37-amd64.iso",
                                                      version: VersionToken.parse("3.3.3-37"), placedByApp: true)
        store.updateDrive(drive)
        return drive
    }

    func testAStickReusedForFilesIsHeldEvenWithoutALabelPattern() async throws {
        let store = await makeStore(labelPattern: nil)
        let drive = try flashedWithoutAPattern(in: store)
        attach(device(labels: [], layout: imageShape), to: drive, in: store)
        XCTAssertNil(store.driveIssues[drive.id], "freshly flashed")
        XCTAssertTrue(offersFlash(drive, in: store))

        attach(device(labels: ["Photos"], layout: dataShape), to: drive, in: store)
        XCTAssertEqual(store.flashOfferHold(for: drive), .contentsChanged(label: "Photos", expected: "Clonezilla Live"))
        XCTAssertFalse(offersFlash(drive, in: store))

        // Neither a scan that could not read everything nor a mounted volume on a
        // stick with no partitions takes the warning back; a full scan does.
        attach(device(labels: [], layout: imageShape, readable: false), to: drive, in: store)
        XCTAssertNotNil(store.flashOfferHold(for: drive))
        attach(device(labels: ["Photos"], layout: [], scanned: true), to: drive, in: store)
        XCTAssertNotNil(store.flashOfferHold(for: drive))
        attach(device(labels: [], layout: imageShape), to: drive, in: store)
        XCTAssertNil(store.driveIssues[drive.id])
        XCTAssertTrue(offersFlash(drive, in: store))
    }

    func testAnIncompleteScanDoesNotRaiseTheDataStickWarning() async throws {
        let store = await makeStore(labelPattern: nil)
        let drive = try flashedWithoutAPattern(in: store)
        attach(device(labels: [], layout: dataShape, readable: false), to: drive, in: store)
        XCTAssertNil(store.driveIssues[drive.id])
    }

    func testABlankStickTakesTheDataStickWarningBack() async throws {
        let store = await makeStore(labelPattern: nil)
        let drive = try flashedWithoutAPattern(in: store)
        attach(device(labels: ["Photos"], layout: dataShape), to: drive, in: store)
        XCTAssertNotNil(store.flashOfferHold(for: drive))
        attach(device(labels: [], layout: [], scanned: true), to: drive, in: store)
        XCTAssertNil(store.driveIssues[drive.id])
    }

    func testAnsweringTheDataStickWarningLetsTheUserFlashIt() async throws {
        let store = await makeStore(labelPattern: nil)
        let drive = try flashedWithoutAPattern(in: store)
        let stick = device(labels: ["Photos"], layout: dataShape)
        attach(stick, to: drive, in: store)
        store.setFlashedAssignment(entryID: "clonezilla-live", channelID: "default", on: drive.id)
        attach(stick, to: drive, in: store)
        XCTAssertNil(store.driveIssues[drive.id])
        XCTAssertTrue(offersFlash(try XCTUnwrap(store.drive(id: drive.id)), in: store))
    }

    // MARK: - A partial scan is not evidence (PRD F74)

    func testAPartialScanDoesNotLiftARetainedVentoyHold() async throws {
        let store = await makeStore()
        let drive = try registeredClonezilla(in: store)
        attach(device(labels: ["MyISOs"], partitions: ["MyISOs"], layout: ventoyShape), to: drive, in: store)
        XCTAssertEqual(store.flashOfferHold(for: drive), .ventoyLayout(deviceName: "SanDisk Cruzer Blade"))

        // Next sweep: the renamed data partition reads fine, but the EFI partition
        // cannot be described yet. The data partition alone looks like anything.
        let partial = device(labels: ["MyISOs"], partitions: ["MyISOs"], layout: [ventoyShape[0]], readable: false)
        attach(partial, to: drive, in: store)
        XCTAssertEqual(store.flashOfferHold(for: try XCTUnwrap(store.drive(id: drive.id))),
                       .ventoyLayout(deviceName: "SanDisk Cruzer Blade"))
        XCTAssertNotNil(store.driveIssues[drive.id])
        XCTAssertFalse(offersFlash(try XCTUnwrap(store.drive(id: drive.id)), in: store))

        // The complete scan that follows shows Ventoy again and the hold stands.
        attach(device(labels: ["MyISOs"], partitions: ["MyISOs"], layout: ventoyShape), to: drive, in: store)
        XCTAssertNotNil(store.flashOfferHold(for: drive))
    }

    // MARK: - Complete structural evidence clears the hold (PRD F74)

    func testACompleteUnnamedNonVentoyLayoutLiftsTheRetainedHold() async throws {
        let store = await makeStore()
        let drive = try registeredClonezilla(in: store)
        attach(device(labels: ventoyLabels), to: drive, in: store)
        XCTAssertNotNil(store.driveIssues[drive.id])

        // Re-imaged with something that mounts nothing and names nothing, but whose
        // partitions were all described and are not Ventoy's shape.
        let hybrid = [PartitionInfo(index: 1, sizeBytes: 450 << 20, contentType: "0x00", startBytes: 64 * 512),
                      PartitionInfo(index: 2, sizeBytes: 5 << 20, contentType: "0xEF", startBytes: 450 << 20)]
        attach(device(labels: [], layout: hybrid), to: drive, in: store)

        XCTAssertNil(store.driveIssues[drive.id])
        XCTAssertNil(store.flashOfferHold(for: try XCTUnwrap(store.drive(id: drive.id))))
        XCTAssertTrue(offersFlash(try XCTUnwrap(store.drive(id: drive.id)), in: store))
    }

    func testAnEmptyOrPartialLayoutProvesNothing() async throws {
        let store = await makeStore()
        let drive = try registeredClonezilla(in: store)
        attach(device(labels: ventoyLabels), to: drive, in: store)

        attach(device(labels: [], layout: []), to: drive, in: store)           // nothing at all
        XCTAssertNotNil(store.flashOfferHold(for: drive))
        let hybrid = [PartitionInfo(index: 1, sizeBytes: 450 << 20, contentType: "0x00", startBytes: 64 * 512)]
        attach(device(labels: [], layout: hybrid, readable: false), to: drive, in: store)   // incomplete
        XCTAssertNotNil(store.flashOfferHold(for: drive))
    }

    // MARK: - The same stick is the stick that starts (PRD F74)

    func testAStartAfterTheStickWasSwappedIsRefusedWithAReason() async throws {
        let store = await makeStore()
        store.flashEngine = FlashEngine(store: store,
                                        downloads: FakeISOProvider(behaviour: .failure(DownloadError.httpStatus(500, host: "example.test"))),
                                        io: FakeFlashDeviceIO(description: nil), hashing: store.hashing)
        let drive = try registeredClonezilla(in: store)
        attach(device(labels: ["3.3.3-37-amd64"]), to: drive, in: store)
        let plan = try XCTUnwrap(store.flashPlan(driveID: drive.id))

        // Someone else's stick of the same model comes up at the same BSD name.
        store.attachedDevices = [device(labels: ["3.3.3-37-amd64"], serial: "SERIAL-2")]
        let reason = try XCTUnwrap(store.startFlash(plan, verify: false))
        XCTAssertTrue(reason.contains("not the device you confirmed"), reason)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(store.operations.isEmpty)

        // The confirmed stick back at a different BSD name is not the one confirmed either.
        store.attachedDevices = [device(labels: ["3.3.3-37-amd64"], bsdName: "disk9")]
        XCTAssertNotNil(store.startFlash(plan, verify: false))
    }

    // MARK: - A blank device is evidence once the whole device was read (PRD F74)

    func testACompleteScanOfABlankDeviceLiftsTheRetainedHold() async throws {
        let store = await makeStore()
        let drive = try registeredClonezilla(in: store)
        attach(device(labels: ventoyLabels), to: drive, in: store)
        XCTAssertNotNil(store.flashOfferHold(for: drive))

        // Erased to nothing (a partition scheme with no partitions, as after
        // `diskutil eraseDisk free`, which still reports its scheme): the whole
        // device was read, it was idle, and it lists no partitions.
        attach(device(labels: [], layout: [], scanned: true), to: drive, in: store)
        XCTAssertNil(store.driveIssues[drive.id])
        XCTAssertNil(store.flashOfferHold(for: try XCTUnwrap(store.drive(id: drive.id))))

        // A device that was never scanned, or whose scan was partial, proves nothing.
        attach(device(labels: ventoyLabels), to: drive, in: store)
        attach(device(labels: [], layout: [], readable: false, scanned: true), to: drive, in: store)
        XCTAssertNotNil(store.flashOfferHold(for: drive))
        attach(device(labels: [], layout: [], scanned: false), to: drive, in: store)
        XCTAssertNotNil(store.flashOfferHold(for: drive))
    }

    // MARK: - Local-file flashes carry the same identity check (PRD F74)

    private func localFile() throws -> LocalFile {
        try LocalFile(url: TestFiles.write(root.appendingPathComponent("local.iso"), size: 4096))
    }

    private func enableEngine(_ store: AppStore) {
        store.flashEngine = FlashEngine(
            store: store,
            downloads: FakeISOProvider(behaviour: .failure(DownloadError.httpStatus(500, host: "example.test"))),
            io: FakeFlashDeviceIO(description: nil), hashing: store.hashing)
    }

    func testALocalFlashRefusedAtStartSaysWhy() async throws {
        let store = await makeStore()
        enableEngine(store)
        // Two sticks of the same model that report no serial: the weak identity
        // cannot tell them apart, so the registration resolves to the first.
        let first = device(labels: ["UNTITLED"], bsdName: "disk4", serial: nil)
        let second = device(labels: ["UNTITLED"], bsdName: "disk9", serial: nil)
        store.attachedDevices = [first, second]
        _ = try store.registerFlashedDrive(device: first, entryID: "clonezilla-live", channelID: "default")

        let plan = try store.localFlashPlan(try localFile(), device: second)
        XCTAssertThrowsError(try store.startLocalFlash(plan, verify: false)) { error in
            guard case LocalFileError.refused(let reason)? = error as? LocalFileError else {
                return XCTFail("expected a refusal with a reason, got \(error)")
            }
            XCTAssertTrue(reason.contains("not the device you confirmed"), reason)
            XCTAssertEqual(error.localizedDescription, reason, "the sheet shows the reason")
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(store.operations.isEmpty)
    }

    func testALocalFlashThatCannotBeConfirmedLeavesNoRegistrationBehind() async throws {
        let store = await makeStore()
        enableEngine(store)
        let first = device(labels: ["UNTITLED"], bsdName: "disk4", serial: nil)
        let second = device(labels: ["UNTITLED"], bsdName: "disk9", serial: nil)
        store.attachedDevices = [first, second]
        let plan = try store.localFlashPlan(try localFile(), device: second)
        XCTAssertTrue(store.drives.isEmpty)

        XCTAssertThrowsError(try store.startLocalFlash(plan, verify: false)) { error in
            guard case LocalFileError.refused? = error as? LocalFileError else {
                return XCTFail("expected a refusal, got \(error)")
            }
        }
        XCTAssertTrue(store.drives.isEmpty, "nothing is registered by a flash that did not start")
    }

    func testAStartWhoseConfirmedSerialHasGoneIsRefused() async throws {
        let store = await makeStore()
        enableEngine(store)
        let drive = try registeredClonezilla(in: store)
        attach(device(labels: ["3.3.3-37-amd64"]), to: drive, in: store)
        let plan = try XCTUnwrap(store.flashPlan(driveID: drive.id))

        // Same model, same size, same address, but the serial is no longer reported.
        store.attachedDevices = [device(labels: ["3.3.3-37-amd64"], serial: nil)]
        XCTAssertNotNil(store.startFlash(plan, verify: false))
    }

    // MARK: - TrueNAS: a flashed image's ISOIMAGE volume (TASK-2026-00720)

    private let truenas = ReleaseKey(entryID: "truenas-scale", channelID: "default")

    /// A store with the bundled catalog (the real `truenas-scale` pattern) and a
    /// stick registered as holding TrueNAS 27.0.0, as a flash by Isotope records.
    private func registeredTrueNAS() async throws -> (AppStore, ManagedDrive) {
        let catalog = try XCTUnwrap(Bundle.main.url(forResource: "catalog", withExtension: "json"),
                                    "catalog.json must be bundled with the app")
        let store = AppStore(locations: StoreLocations(root: root), catalogResourceURL: catalog, settings: settings)
        await store.loadAtLaunch()
        store.notifications = RecordingNotificationService()
        store.setRelease(Release(version: VersionToken.parse("27.0.1")!,
                                 isoURL: URL(string: "https://example.invalid/TrueNAS-27.0.1.iso")!,
                                 fileName: "TrueNAS-27.0.1.iso",
                                 sha256: String(repeating: "a", count: 64), sizeBytes: 2 << 30),
                         for: truenas)
        let stick = device(labels: ["ISOIMAGE", "NO NAME"])
        let installed = VolumeLabelMatch(entryID: "truenas-scale", channelID: nil,
                                         version: VersionToken.parse("27.0.0"), label: "TrueNAS-27.0.0")
        let drive = try store.registerFlashedDrive(device: stick, entryID: "truenas-scale",
                                                   channelID: "default", detected: installed)
        XCTAssertEqual(drive.assignments.first?.installed?.version, VersionToken.parse("27.0.0"))
        return (store, drive)
    }

    func testAFlashedTrueNASStickShowingISOIMAGEAndNoNameStaysUnchanged() async throws {
        let (store, drive) = try await registeredTrueNAS()
        let stick = device(labels: ["ISOIMAGE", "NO NAME"])
        store.attachedDevices = [stick]

        XCTAssertEqual(store.reconcileFlashedContents(driveID: drive.id, labels: stick.volumeNames),
                       .unchanged)
        XCTAssertNil(store.driveIssues[drive.id])
        let current = try XCTUnwrap(store.drive(id: drive.id))
        XCTAssertEqual(current.assignments[0].installed?.version, VersionToken.parse("27.0.0"))
        XCTAssertEqual(store.staleness(of: current.assignments[0], on: current), .stale)
        XCTAssertTrue(offersFlash(current, in: store),
                      "TrueNAS 27.0.1 is newer, so Flash Update must be offered")
    }

    func testAReformattedTrueNASStickStillReadsContentsChanged() async throws {
        let (store, drive) = try await registeredTrueNAS()
        let stick = device(labels: ["UNTITLED"])
        store.attachedDevices = [stick]

        XCTAssertEqual(store.reconcileFlashedContents(driveID: drive.id, labels: stick.volumeNames),
                       .contentsChanged)
        XCTAssertEqual(store.driveIssues[drive.id],
                       .contentsChanged(label: "UNTITLED", expected: "TrueNAS"))
        let current = try XCTUnwrap(store.drive(id: drive.id))
        XCTAssertFalse(offersFlash(current, in: store))
    }
}
