import DiskArbitration
import IsotopeCore
import XCTest
@testable import Isotope

/// The whole flash pipeline (DESIGN §9) against fakes: no device, no authopen,
/// no administrator prompt, nothing written outside a temporary directory.
@MainActor
final class FlashEngineTests: XCTestCase {
    private var root: URL!
    private var isoURL: URL!
    private let isoSize = 300 * 1024      // several 64 KiB chunks

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("IsotopeFlashTests-\(UUID().uuidString)")
        isoURL = try TestFiles.write(root.appendingPathComponent("arch-2026.08.01.iso"), size: isoSize)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Fixtures

    private func makeRelease() -> Release {
        Release(version: VersionToken.parse("2026.08.01")!,
                isoURL: URL(string: "https://example.com/arch-2026.08.01.iso")!,
                fileName: "arch-2026.08.01.iso",
                sha256: nil,
                sizeBytes: Int64(isoSize),
                checkedAt: Date())
    }

    private func makeStore() async -> (AppStore, ManagedDrive) {
        let store = AppStore(locations: StoreLocations(root: root), catalogResourceURL: nil)
        await store.loadAtLaunch()
        store.notifications = RecordingNotificationService()
        let drive = ManagedDrive(volumeUUID: "", displayName: "SanDisk Cruzer Blade",
                                 bookmark: Data(),
                                 assignments: [Assignment(entryID: "arch", channelID: "default")],
                                 capacityBytes: 32 << 30, kind: .flashed,
                                 hardwareID: HardwareID(vendorID: 0x0781, productID: 0x5583,
                                                        serialNumber: "SERIAL-1"),
                                 lastBSDName: "disk4")
        store.addDrive(drive)
        store.setRelease(makeRelease(), for: ReleaseKey(entryID: "arch", channelID: "default"))
        return (store, drive)
    }

    private func device(sizeBytes: Int64 = 32 << 30,
                        mutate: (inout FlashDeviceDescription) -> Void = { _ in })
        -> FlashDeviceDescription {
        var description = FlashDeviceDescription(bsdName: "disk4",
                                                 displayName: "SanDisk Cruzer Blade",
                                                 sizeBytes: sizeBytes,
                                                 hardwareID: confirmedStick,
                                                 registryID: attachment)
        mutate(&description)
        return description
    }

    private func makeEngine(store: AppStore, io: FakeFlashDeviceIO) -> FlashEngine {
        FlashEngine(store: store, downloads: FakeISOProvider(behaviour: .file(isoURL)),
                    io: io, hashing: store.hashing)
    }

    private func request(drive: ManagedDrive, verify: Bool = true,
                         confirmedAt: Date = Date()) -> FlashRequest {
        FlashRequest(driveID: drive.id, driveName: drive.displayName,
                     assignmentID: drive.assignments[0].id, entryID: "arch", channelID: "default",
                     title: "Arch Linux", release: makeRelease(), bsdName: "disk4",
                     deviceName: "SanDisk Cruzer Blade", verifyAfterWrite: verify,
                     confirmedAt: confirmedAt,
                     expectedHardwareID: confirmedStick, expectedSizeBytes: 32 << 30,
                     expectedRegistryID: attachment)
    }

    private func run(_ engine: FlashEngine, _ request: FlashRequest) async {
        await engine.setChunkSize(64 * 1024)
        await engine.enqueue(request)
        await engine.drain()
    }

    private func attachLocalDevice(to store: AppStore, mount: URL? = nil) {
        store.attachedDevices = [FlashDevice(bsdName: "disk4", displayName: "SanDisk Cruzer Blade",
                                            sizeBytes: 32 << 30, isWholeDisk: true, isExternal: true,
                                            isRemovableOrEjectable: true, isUSB: true, isBootDisk: false,
                                            hardwareID: store.drives.first?.hardwareID,
                                            volumeNames: [], volumeUUIDs: [],
                                            volumeMountPoints: mount.map { [$0] } ?? [],
                                            registryID: attachment)]
    }

    /// The buttons, as Activity presses them: the download is held and carries on,
    /// and nothing is written meanwhile.
    func testAFlashsDownloadCanBePausedAndResumed() async throws {
        let (store, drive) = await makeStore()
        let provider = GatedISOProvider(file: isoURL)
        let io = FakeFlashDeviceIO(description: device())
        let engine = FlashEngine(store: store, downloads: provider, io: io, hashing: store.hashing)
        store.flashEngine = engine
        let flash = request(drive: drive)
        await engine.setChunkSize(64 * 1024)
        await engine.enqueue(flash)
        await waitUntil { !provider.started.isEmpty && store.operations.first?.phase == .downloading }
        XCTAssertEqual(store.operations.first?.canPause, true)

        store.pauseOperation(id: flash.id)
        await waitUntil { store.operations.first?.isPaused == true }
        XCTAssertEqual(io.unmountCount, 0)
        XCTAssertTrue(io.written.isEmpty)

        store.resumeOperation(id: flash.id)
        await waitUntil { store.operations.first?.isPaused == false }
        XCTAssertEqual(provider.resumedKeys, provider.started)
        provider.release()
        await engine.drain()
        XCTAssertEqual(store.operations.first?.phase, .completed)
    }

    /// A paused flash whose image arrives because another operation resumed the
    /// download they share.
    private func holdFlash() async -> (AppStore, FlashEngine, FakeFlashDeviceIO, FlashRequest) {
        let (store, drive) = await makeStore()
        let provider = GatedISOProvider(file: isoURL)
        let io = FakeFlashDeviceIO(description: device())
        let engine = FlashEngine(store: store, downloads: provider, io: io, hashing: store.hashing)
        store.flashEngine = engine
        let flash = request(drive: drive)
        await engine.setChunkSize(64 * 1024)
        await engine.enqueue(flash)
        await waitUntil { !provider.started.isEmpty && store.operations.first?.phase == .downloading }
        await engine.pause(operationID: flash.id)
        XCTAssertEqual(store.operations.first?.isPaused, true)
        provider.release()
        await waitUntil { store.operations.first?.isHeldAfterDownload == true || io.unmountCount > 0 }
        return (store, engine, io, flash)
    }

    func testAPausedFlashWaitsWhenAnotherOperationFinishesTheSharedDownload() async throws {
        let (store, engine, io, flash) = await holdFlash()
        store.updateOperationProgress(id: flash.id, stage: .verifying,
                                      progress: TransferProgress(completedBytes: 0, totalBytes: nil))
        XCTAssertEqual(store.operations.first?.isPaused, true)
        XCTAssertEqual(store.operations.first?.canPause, true, "the row must keep its Resume button")
        XCTAssertEqual(io.unmountCount, 0)
        XCTAssertTrue(io.written.isEmpty)

        await engine.resume(operationID: flash.id)
        await engine.drain()
        XCTAssertEqual(store.operations.first?.phase, .completed)
        XCTAssertEqual(io.written.count, isoSize)
    }

    func testCancellingAHeldFlashEndsItWithNothingWritten() async throws {
        let (store, engine, io, flash) = await holdFlash()
        await engine.cancel(operationID: flash.id)
        await engine.drain()
        XCTAssertEqual(store.operations.first?.phase, .cancelled)
        assertNothingIsSaidToBeRuined(store)
        XCTAssertEqual(io.unmountCount, 0)
        XCTAssertTrue(io.written.isEmpty)
    }

    /// The device that is back reads as the same stick, but it left meanwhile.
    func testADeviceThatDroppedOutDuringTheDownloadMustBeConfirmedAgain() async throws {
        let (store, drive) = await makeStore()
        attachLocalDevice(to: store)
        let provider = GatedISOProvider(file: isoURL)
        let io = FakeFlashDeviceIO(description: device())
        let engine = FlashEngine(store: store, downloads: provider, io: io, hashing: store.hashing)
        await engine.enqueue(request(drive: drive))
        await waitUntil { !provider.started.isEmpty }
        store.attachedDevices = []
        attachLocalDevice(to: store)
        provider.release()
        await engine.drain()
        XCTAssertEqual(store.operations.first?.phase,
                       .failed(FlashError.deviceReconnected(deviceName: "SanDisk Cruzer Blade").localizedDescription))
        XCTAssertEqual(io.unmountCount, 0)
        XCTAssertTrue(io.written.isEmpty)
        XCTAssertTrue(store.flashTargetsDetached.isEmpty)
    }

    /// Once the image is there, the same download may belong to another drive.
    func testPauseAndCancelDuringTheWriteLeaveTheDownloadAlone() async throws {
        let (store, drive) = await makeStore()
        let provider = FakeISOProvider(behaviour: .file(isoURL))
        let io = FakeFlashDeviceIO(description: device())
        let engine = FlashEngine(store: store, downloads: provider, io: io, hashing: store.hashing)
        let flash = request(drive: drive)
        io.set(beforeOpen: {
            await engine.pause(operationID: flash.id)
            await engine.cancel(operationID: flash.id)
        })
        await run(engine, flash)
        XCTAssertEqual(provider.pausedKeys, [])
        XCTAssertEqual(provider.cancelledKeys, [])
        XCTAssertEqual(store.operations.first?.isPaused, false)
        XCTAssertEqual(store.operations.first?.phase, .cancelled)
        XCTAssertFalse(io.finished)
        // Cancelled while the password prompt was open.
        XCTAssertTrue(io.written.isEmpty)
        XCTAssertEqual(io.remountCount, 1)
        assertNothingIsSaidToBeRuined(store)
    }

    private func assertNothingIsSaidToBeRuined(_ store: AppStore, line: UInt = #line) {
        XCTAssertNil(store.drives.first?.flashFailure, line: line)
        XCTAssertEqual(store.history.first?.outcome, .cancelled, line: line)
        XCTAssertEqual(store.history.first?.message, "The flash was cancelled. Nothing was written to the device.",
                       line: line)
    }

    func testCancellingAQueuedFlashDoesNotFlagTheStick() async throws {
        let (store, drive) = await makeStore()
        let provider = GatedISOProvider(file: isoURL)
        let engine = FlashEngine(store: store, downloads: provider,
                                 io: FakeFlashDeviceIO(description: device()), hashing: store.hashing)
        let running = request(drive: drive), queued = request(drive: drive)
        await engine.enqueue(running)
        await engine.enqueue(queued)
        await waitUntil { !provider.started.isEmpty }
        await engine.cancel(operationID: queued.id)
        assertNothingIsSaidToBeRuined(store)
        provider.release()
        await engine.drain()
    }

    func testCancellingDuringTheWriteStillFlagsTheStick() async throws {
        let (store, drive) = await makeStore()
        let io = FakeFlashDeviceIO(description: device())
        let engine = makeEngine(store: store, io: io)
        await engine.setChunkSize(4096)
        let flash = request(drive: drive)
        io.set(afterFirstWrite: {
            let cancelled = DispatchSemaphore(value: 0)
            Task { await engine.cancel(operationID: flash.id); cancelled.signal() }
            cancelled.wait()
        })
        await run(engine, flash)
        XCTAssertFalse(io.written.isEmpty)
        XCTAssertEqual(store.operations.first?.phase, .cancelled)
        XCTAssertNotNil(store.drive(id: drive.id)?.flashFailure)
    }

    func testLocalFlashUsesOwnImageAndPreservesItWithoutCacheAccess() async throws {
        let (store, drive) = await makeStore()
        attachLocalDevice(to: store)
        let provider = FakeISOProvider(behaviour: .failure(DownloadError.httpStatus(500, host: "example.test")))
        let io = FakeFlashDeviceIO(description: device())
        let engine = FlashEngine(store: store, downloads: provider, io: io, hashing: store.hashing)
        var localRequest = request(drive: drive)
        localRequest.localFile = isoURL
        localRequest.entryID = "local-file"
        localRequest.assignmentID = UUID()
        await run(engine, localRequest)
        XCTAssertEqual(io.written, try Data(contentsOf: isoURL))
        XCTAssertEqual(io.readOpenCount, 1)
        XCTAssertTrue(provider.requests.isEmpty)
        XCTAssertTrue(provider.endedKeys.isEmpty)
        XCTAssertEqual(store.operations.first?.phase, .completed)
        XCTAssertEqual(store.drive(id: drive.id)?.singleAssignment?.installed?.fileName, isoURL.lastPathComponent)
        XCTAssertTrue(store.drive(id: drive.id)?.singleAssignment?.isPinned == true)
    }

    func testLocalFlashRefusesImageOnDestinationBeforeUnmounting() async throws {
        let (store, drive) = await makeStore()
        attachLocalDevice(to: store, mount: root)
        let io = FakeFlashDeviceIO(description: device())
        var localRequest = request(drive: drive)
        localRequest.localFile = isoURL
        await run(makeEngine(store: store, io: io), localRequest)
        XCTAssertEqual(io.unmountCount, 0)
        XCTAssertTrue(io.written.isEmpty)
        XCTAssertTrue(store.operations.first?.errorMessage?.contains("being erased") == true)
        XCTAssertNil(store.drive(id: drive.id)?.flashFailure)
    }

    func testMissingLocalImageDoesNotUnmountOrEraseUSB() async throws {
        let (store, drive) = await makeStore()
        attachLocalDevice(to: store)
        let io = FakeFlashDeviceIO(description: device())
        var localRequest = request(drive: drive)
        localRequest.localFile = root.appendingPathComponent("missing.img")
        await run(makeEngine(store: store, io: io), localRequest)
        XCTAssertEqual(io.unmountCount, 0)
        XCTAssertTrue(io.written.isEmpty)
        XCTAssertNil(store.drive(id: drive.id)?.flashFailure)
    }

    func testLocalFlashRefusesDeviceWhoseIdentityChangedAfterConfirmation() async throws {
        let (store, drive) = await makeStore()
        attachLocalDevice(to: store)
        store.attachedDevices[0].hardwareID = HardwareID(vendorID: 1, productID: 2, serialNumber: "OTHER")
        let io = FakeFlashDeviceIO(description: device())
        var localRequest = request(drive: drive)
        localRequest.localFile = isoURL
        await run(makeEngine(store: store, io: io), localRequest)
        XCTAssertEqual(io.unmountCount, 0)
        XCTAssertTrue(io.written.isEmpty)
        XCTAssertTrue(store.operations.first?.errorMessage?.contains("expired") == true)
    }

    // MARK: - Happy path

    func testSuccessfulFlashWritesVerifiesAndRecordsTheResult() async throws {
        let (store, drive) = await makeStore()
        let io = FakeFlashDeviceIO(description: device())
        let engine = makeEngine(store: store, io: io)

        await run(engine, request(drive: drive))

        // Every byte of the ISO reached the device, exactly once.
        XCTAssertEqual(io.written.count, isoSize)
        XCTAssertEqual(io.written, try Data(contentsOf: isoURL))
        XCTAssertTrue(io.finished)
        XCTAssertFalse(io.aborted)
        XCTAssertEqual(io.unmountCount, 1)
        XCTAssertEqual(io.writeOpenCount, 1)
        XCTAssertEqual(io.readOpenCount, 1)          // read-back verification
        // Gates run before the download *and* immediately before the write.
        XCTAssertGreaterThanOrEqual(io.describeCount, 2)

        let updated = try XCTUnwrap(store.drive(id: drive.id))
        let installed = try XCTUnwrap(updated.singleAssignment?.installed)
        XCTAssertEqual(installed.fileName, "arch-2026.08.01.iso")
        XCTAssertEqual(installed.version?.raw, "2026.08.01")
        XCTAssertTrue(installed.placedByApp)
        // PRD F27: the volume UUID the new image exposes is re-recorded.
        XCTAssertEqual(updated.volumeUUID, "NEW-VOLUME-UUID")
        XCTAssertNil(updated.flashFailure)

        XCTAssertEqual(store.operations.first?.phase, .completed)
        XCTAssertEqual(store.history.first?.outcome, .succeeded)
        XCTAssertTrue(store.history.first?.message?.contains("verified") == true)
        // PRD F23: the eject is offered once nothing is in flight.
        XCTAssertTrue(store.flashEjectOffers.contains(drive.id))
        XCTAssertFalse(store.drivesWithOperationsInFlight.contains(drive.id))
    }

    func testTheHistorySaysFlashedToOnceAndUpdatedOnAfterThat() async throws {
        let (store, drive) = await makeStore()
        let engine = makeEngine(store: store, io: FakeFlashDeviceIO(description: device()))
        await run(engine, request(drive: drive))
        await run(engine, request(drive: drive))
        let lines = store.history.compactMap(\.message)
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines.last?.contains(" 2026.08.01 flashed to “SanDisk Cruzer Blade”") == true, "\(lines)")
        XCTAssertTrue(lines.first?.contains(" 2026.08.01 updated on “SanDisk Cruzer Blade”") == true, "\(lines)")
    }

    /// One report per chunk floods the main actor on a real stick.
    func testTheReadBackCheckReportsAFewTimesASecondAndAtTheEnd() async throws {
        let (store, drive) = await makeStore()
        let io = FakeFlashDeviceIO(description: device())
        let seen = SeenBytes()
        // The reports so far are ahead of this in the main queue.
        io.set(duringReadBack: {
            DispatchQueue.main.sync {
                MainActor.assumeIsolated { seen.values.append(store.operations.first?.completedBytes ?? -1) }
            }
        })
        let engine = makeEngine(store: store, io: io)
        await engine.setChunkSize(4 * 1024)
        await engine.enqueue(request(drive: drive))
        await engine.drain()

        XCTAssertEqual(store.operations.first?.phase, .completed)
        XCTAssertEqual(seen.values.count, 76, "75 chunks and the end")
        XCTAssertLessThan(Set(seen.values).count, 40)
        XCTAssertEqual(seen.values.last, Int64(isoSize))
    }

    @MainActor
    private final class SeenBytes { var values: [Int64] = [] }

    // MARK: - Resume offers (PRD F86)

    private func interrupted(_ release: Release, drive: ManagedDrive) throws -> InterruptedDownload {
        InterruptedDownload(id: try XCTUnwrap(UpdateEngine.cacheKey(for: release)),
                            sourceURL: try XCTUnwrap(release.isoURL), fileName: release.fileName,
                            bytesDownloaded: 1024, driveID: drive.id, assignmentID: drive.assignments[0].id)
    }

    func testASuccessfulFlashEndsItsResumeOfferOnly() async throws {
        let (store, drive) = await makeStore()
        var other = try interrupted(makeRelease(), drive: drive)
        other.id = "another-download"
        store.interruptedDownloads = [try interrupted(makeRelease(), drive: drive), other]

        await run(makeEngine(store: store, io: FakeFlashDeviceIO(description: device())), request(drive: drive))

        XCTAssertEqual(store.operations.first?.phase, .completed)
        XCTAssertEqual(store.interruptedDownloads.map(\.id), ["another-download"])
    }

    func testAFailedFlashDownloadIsConfirmedAgainOnTheDrivesPage() async throws {
        let (store, drive) = await makeStore()
        store.interruptedDownloads = [try interrupted(makeRelease(), drive: drive)]
        let io = FakeFlashDeviceIO(description: device())
        let provider = FakeISOProvider(behaviour: .failure(DownloadError.httpStatus(500, host: "example.test")))

        await run(FlashEngine(store: store, downloads: provider, io: io, hashing: store.hashing),
                  request(drive: drive))

        let failed = try XCTUnwrap(store.operations.first)
        XCTAssertNotNil(failed.failedDownload)
        guard case .unavailable? = store.resumeAnswer(for: failed) else {
            return XCTFail("a flash must never start from a resume")
        }
        XCTAssertFalse(store.resumeFailedOperation(failed))
        XCTAssertEqual(store.driveToRetry(for: failed)?.id, drive.id)
        XCTAssertTrue(io.written.isEmpty)
    }

    /// A flash whose download stopped part-way, over the real `DownloadManager`.
    private func stoppedFlash(then next: ScriptedTransport.Step) async throws
        -> (store: AppStore, drive: ManagedDrive, manager: DownloadManager, transport: ScriptedTransport) {
        let (store, drive) = await makeStore()
        let locations = CacheLocations(root: root.appendingPathComponent("cache"))
        try locations.ensureDirectoriesExist()
        let transport = ScriptedTransport(folder: root)
        transport.script(makeRelease().fileName, [.lose(at: 1024, code: NSURLErrorCannotWriteToFile), next])
        let manager = DownloadManager(cache: ISOCache(locations: locations), locations: locations,
                                      hashing: store.hashing, transport: transport)
        store.downloadManager = manager
        await run(FlashEngine(store: store, downloads: manager,
                              io: FakeFlashDeviceIO(description: device()), hashing: store.hashing),
                  request(drive: drive))
        await waitUntil { store.interruptedDownloads.count == 1 }
        return (store, drive, manager, transport)
    }

    func testAFlashThatFailsAfterItsResumedDownloadLeavesNoOffer() async throws {
        let (store, drive, manager, transport) = try await stoppedFlash(then: .deliver)
        let io = FakeFlashDeviceIO(description: device())
        io.set(openBehaviour: .authorizationCancelled)

        await run(FlashEngine(store: store, downloads: manager, io: io, hashing: store.hashing),
                  request(drive: drive))

        XCTAssertEqual(transport.starts(makeRelease().fileName).last, "resume 1024")
        XCTAssertNotNil(store.operations.first?.errorMessage)
        await waitUntil { store.interruptedDownloads.isEmpty }
    }

    func testAFlashCancelledDuringItsResumedDownloadLeavesNoOffer() async throws {
        let (store, drive, manager, transport) = try await stoppedFlash(then: .hold(at: 2048, carriesOnFrom: 1024))
        let engine = FlashEngine(store: store, downloads: manager,
                                 io: FakeFlashDeviceIO(description: device()), hashing: store.hashing)
        store.flashEngine = engine
        let flash = request(drive: drive)
        await engine.enqueue(flash)
        await waitUntil { transport.starts(self.makeRelease().fileName).count == 2 }

        store.cancelOperation(id: flash.id)
        await engine.drain()

        XCTAssertEqual(store.operations.first?.phase, .cancelled)
        await waitUntil { store.interruptedDownloads.isEmpty }
    }

    func testVerificationCanBeSkipped() async throws {
        let (store, drive) = await makeStore()
        let io = FakeFlashDeviceIO(description: device())
        let engine = makeEngine(store: store, io: io)

        await run(engine, request(drive: drive, verify: false))

        XCTAssertEqual(io.readOpenCount, 0)
        XCTAssertEqual(io.written.count, isoSize)
        XCTAssertEqual(store.operations.first?.phase, .completed)
        XCTAssertFalse(store.history.first?.message?.contains("verified") == true)
    }

    // MARK: - Cancel from the Activity view

    /// The Activity row's Cancel used to reach only the update engine, so a
    /// flash could not be stopped from there at all.
    func testCancelInActivityReachesAFlash() async throws {
        let (store, drive) = await makeStore()
        let io = FakeFlashDeviceIO(description: device())
        let gated = GatedISOProvider(file: isoURL)
        let engine = FlashEngine(store: store, downloads: gated, io: io, hashing: store.hashing)
        store.flashEngine = engine
        let flash = request(drive: drive)
        await engine.enqueue(flash)
        await waitUntil { gated.started.count == 1 }

        store.cancelOperation(id: flash.id)
        await engine.drain()

        XCTAssertEqual(store.operations.first?.phase, .cancelled)
        XCTAssertTrue(io.written.isEmpty)
        XCTAssertEqual(io.unmountCount, 0)
        assertNothingIsSaidToBeRuined(store)
    }

    // MARK: - Gates (PRD F29/F31)

    func testBootDiskIsRefusedBeforeAnythingIsWritten() async throws {
        let (store, drive) = await makeStore()
        let io = FakeFlashDeviceIO(description: device { $0.isBootDisk = true })
        let engine = makeEngine(store: store, io: io)

        await run(engine, request(drive: drive))

        XCTAssertTrue(io.written.isEmpty)
        XCTAssertEqual(io.unmountCount, 0)
        XCTAssertEqual(io.writeOpenCount, 0)
        XCTAssertEqual(store.history.first?.outcome, .failed)
        XCTAssertTrue(store.operations.first?.errorMessage?.contains("macOS is running from") == true)
        // Nothing was written, so the stick is not left in an undefined state.
        XCTAssertNil(store.drive(id: drive.id)?.flashFailure)
    }

    /// PRD F74: the engine's own re-check at write time refuses a Ventoy layout,
    /// whatever the store believed when the confirmation was built.
    func testAVentoyLayoutIsRefusedBeforeAnythingIsWritten() async throws {
        let (store, drive) = await makeStore()
        let io = FakeFlashDeviceIO(description: device { $0.volumeLabels = ["Ventoy", "VTOYEFI"] })
        let engine = makeEngine(store: store, io: io)

        await run(engine, request(drive: drive))

        XCTAssertTrue(io.written.isEmpty)
        XCTAssertEqual(io.unmountCount, 0)
        XCTAssertEqual(io.writeOpenCount, 0)
        XCTAssertEqual(store.history.first?.outcome, .failed)
        XCTAssertTrue(store.operations.first?.errorMessage?.contains("Ventoy") == true)
        XCTAssertNil(store.drive(id: drive.id)?.flashFailure)
    }

    /// The same refusal when the stick has nothing mounted at all: the write-time
    /// check runs on a fresh enumeration, before the engine unmounts anything.
    func testAnUnmountedVentoyStickIsRefusedAtTheWriteTimeCheck() async throws {
        let (store, drive) = await makeStore()
        var enumerated = DeviceEnumerator.makeDevice(
            bsdName: "disk4",
            description: [kDADiskDescriptionDeviceVendorKey as String: "SanDisk ",
                          kDADiskDescriptionDeviceModelKey as String: "Cruzer Blade",
                          kDADiskDescriptionDeviceInternalKey as String: false,
                          kDADiskDescriptionMediaRemovableKey as String: true,
                          kDADiskDescriptionDeviceProtocolKey as String: "USB",
                          kDADiskDescriptionMediaWholeKey as String: true,
                          kDADiskDescriptionMediaSizeKey as String: NSNumber(value: 32 << 30)],
            hardwareID: drive.hardwareID, bootDiskNames: [], volumes: [],
            partitionLabels: ["Ventoy", "VTOYEFI"])
        enumerated.registryID = attachment
        XCTAssertTrue(enumerated.volumeNames.isEmpty)
        let io = FakeFlashDeviceIO(description: enumerated.gateDescription())
        let engine = makeEngine(store: store, io: io)

        await run(engine, request(drive: drive))

        XCTAssertTrue(io.written.isEmpty)
        XCTAssertEqual(io.unmountCount, 0)
        XCTAssertEqual(io.writeOpenCount, 0)
        XCTAssertTrue(store.operations.first?.errorMessage?.contains("Ventoy") == true)
    }

    /// PRD F74: a partition the system lists but cannot describe yet could be the
    /// Ventoy one, so the write-time check refuses with a retry reason instead of
    /// falling back to the names it did get.
    func testAnUnreadablePartitionTableIsRefusedWithARetryReasonBeforeAnythingIsWritten() async throws {
        let (store, drive) = await makeStore()
        let io = FakeFlashDeviceIO(description: device { $0.partitionsReadable = false; $0.volumeLabels = ["UNTITLED"] })
        let engine = makeEngine(store: store, io: io)

        await run(engine, request(drive: drive))

        XCTAssertTrue(io.written.isEmpty)
        XCTAssertEqual(io.unmountCount, 0)
        XCTAssertEqual(io.writeOpenCount, 0)
        XCTAssertTrue(store.operations.first?.errorMessage?.contains("try again") == true)
        XCTAssertNil(store.drive(id: drive.id)?.flashFailure)
    }

    /// The layout alone (no name read for the EFI partition, which is what a
    /// real stick gives) is refused at the write-time check.
    func testAVentoyShapedPartitionTableWithNoNamesIsRefusedAtTheWriteTimeCheck() async throws {
        let (store, drive) = await makeStore()
        let io = FakeFlashDeviceIO(description: device {
            $0.partitions = [PartitionInfo(index: 1, sizeBytes: (32 << 30) - (33 << 20),
                                           contentType: "Windows_FAT_32", startBytes: 1 << 20),
                             PartitionInfo(index: 2, sizeBytes: 32 << 20, contentType: "0xEF",
                                           startBytes: (32 << 30) - (32 << 20))]
        })
        let engine = makeEngine(store: store, io: io)

        await run(engine, request(drive: drive))

        XCTAssertTrue(io.written.isEmpty)
        XCTAssertEqual(io.unmountCount, 0)
        XCTAssertTrue(store.operations.first?.errorMessage?.contains("Ventoy") == true)
    }

    // MARK: - The confirmed stick is the stick written (PRD F74)

    private let attachment: UInt64 = 41
    private let confirmedStick = HardwareID(vendorID: 0x0781, productID: 0x5583, serialNumber: "SERIAL-1")
    private let otherStick = HardwareID(vendorID: 0x0781, productID: 0x5583, serialNumber: "SERIAL-2")

    private func confirmedRequest(drive: ManagedDrive) -> FlashRequest {
        request(drive: drive, verify: false)
    }

    private func stick(_ id: HardwareID) -> FlashDeviceDescription {
        device { $0.hardwareID = id }
    }

    func testTheConfirmedStickIsFlashedWhenNothingChanged() async throws {
        let (store, drive) = await makeStore()
        let io = FakeFlashDeviceIO(description: stick(confirmedStick))
        await run(makeEngine(store: store, io: io), confirmedRequest(drive: drive))

        XCTAssertEqual(io.written, try Data(contentsOf: isoURL))
        XCTAssertEqual(store.operations.first?.phase, .completed)
        XCTAssertGreaterThanOrEqual(io.describeCount, 3, "before the download, before the unmount, after the prompt")
    }

    /// (a) The stick behind the BSD name changes between the confirmation and
    /// the second gate check (during the download).
    func testASwapBeforeTheSecondGateCheckIsRefusedWithNothingWritten() async throws {
        let (store, drive) = await makeStore()
        let io = FakeFlashDeviceIO(description: nil)
        let (a, b) = (stick(confirmedStick), stick(otherStick))
        io.set(descriptionByCall: { $0 <= 1 ? a : b })
        await run(makeEngine(store: store, io: io), confirmedRequest(drive: drive))

        XCTAssertTrue(io.written.isEmpty)
        XCTAssertEqual(io.unmountCount, 0)
        XCTAssertEqual(io.writeOpenCount, 0)
        XCTAssertTrue(store.operations.first?.errorMessage?.contains("no longer") == true)
        XCTAssertNil(store.drive(id: drive.id)?.flashFailure)
    }

    /// (b) The swap happens while the administrator prompt is open: the
    /// descriptor it returns is for the other stick, so it is closed unused.
    func testASwapDuringTheAuthorisationPromptIsRefusedAndTheDescriptorClosed() async throws {
        let (store, drive) = await makeStore()
        let io = FakeFlashDeviceIO(description: nil)
        let (a, b) = (stick(confirmedStick), stick(otherStick))
        io.set(descriptionByCall: { $0 <= 2 ? a : b })
        await run(makeEngine(store: store, io: io), confirmedRequest(drive: drive))

        XCTAssertEqual(io.writeOpenCount, 1, "the prompt was answered")
        XCTAssertTrue(io.written.isEmpty, "but not one byte went to the other stick")
        XCTAssertTrue(io.aborted, "and the descriptor was closed")
        XCTAssertFalse(io.finished)
        XCTAssertTrue(store.operations.first?.errorMessage?.contains("no longer") == true)
        XCTAssertNil(store.drive(id: drive.id)?.flashFailure, "nothing was written, so nothing is half-written")
    }

    /// Two sticks that no identity tells apart: without a serial, or with one
    /// that the maker gave to all of them. Nothing at all is done to the second.
    func testAnIdenticalStickSwappedInDuringThePromptIsRefusedAndNotTouched() async throws {
        for id in [silentStick, confirmedStick] {
            for other in [attachment + 1, 0, nil] as [UInt64?] {
                let (store, drive) = await makeStore()
                let io = FakeFlashDeviceIO(description: nil)
                let (a, b) = (stick(id), device { $0.hardwareID = id; $0.registryID = other })
                io.set(descriptionByCall: { $0 <= 2 ? a : b })
                var request = confirmedRequest(drive: drive)
                request.expectedHardwareID = id
                await run(makeEngine(store: store, io: io), request)

                XCTAssertEqual(io.writeOpenCount, 1, "the prompt was answered")
                XCTAssertTrue(io.written.isEmpty)
                XCTAssertTrue(io.aborted)
                XCTAssertEqual(io.remountCount, 0)
                XCTAssertEqual(store.operations.first?.errorMessage,
                               FlashError.deviceReconnected(deviceName: "SanDisk Cruzer Blade").errorDescription)
                // The same message is shown when it happened while the sheet was still open.
                XCTAssertTrue(store.operations.first?.errorMessage?.contains("after the confirmation opened") == true)
                XCTAssertNil(store.drive(id: drive.id)?.flashFailure)
            }
        }
    }

    /// The prompt is cancelled after the swap.
    func testACancelledPromptDoesNotRemountAnIdenticalStick() async throws {
        let (store, drive) = await makeStore()
        let io = FakeFlashDeviceIO(description: nil)
        let (a, b) = (stick(confirmedStick), device { $0.registryID = 42 })
        io.set(descriptionByCall: { $0 <= 2 ? a : b })
        io.set(openBehaviour: .authorizationCancelled)
        await run(makeEngine(store: store, io: io), confirmedRequest(drive: drive))
        XCTAssertEqual(io.unmountCount, 1)
        XCTAssertEqual(io.remountCount, 0)
    }

    func testAnAttachmentThatWasNeverKnownIsNotFlashed() async throws {
        for unknown in [nil, 0] as [UInt64?] {
            let (store, drive) = await makeStore()
            let io = FakeFlashDeviceIO(description: device { $0.registryID = unknown })
            var request = confirmedRequest(drive: drive)
            request.expectedRegistryID = unknown
            await run(makeEngine(store: store, io: io), request)
            XCTAssertTrue(io.written.isEmpty)
            XCTAssertEqual(io.unmountCount, 0)
        }
    }

    /// As most sticks are: partitioned, and listed as empty while it is open for writing.
    func testAPartitionedStickIsFlashedWhenNothingChanged() async throws {
        let (store, drive) = await makeStore()
        let io = FakeFlashDeviceIO(description: device {
            $0.partitions = [PartitionInfo(index: 1, sizeBytes: 31 << 30, contentType: "Windows_NTFS",
                                           volumeName: "PHOTOS", startBytes: 1 << 20)]
            $0.volumeLabels = ["PHOTOS"]
        })
        await run(makeEngine(store: store, io: io), request(drive: drive))

        XCTAssertEqual(io.written, try Data(contentsOf: isoURL))
        XCTAssertTrue(io.finished)
        XCTAssertEqual(store.operations.first?.phase, .completed, store.operations.first?.errorMessage ?? "")
    }

    func testABlankStickPartitionedDuringThePromptIsNotWritten() async throws {
        let (store, drive) = await makeStore()
        let io = FakeFlashDeviceIO(description: nil)
        let (a, b) = (device(), device {
            $0.partitions = [PartitionInfo(index: 1, sizeBytes: 31 << 30, contentType: "Windows_NTFS", startBytes: 1 << 20)]
        })
        io.set(descriptionByCall: { $0 <= 2 ? a : b })
        await run(makeEngine(store: store, io: io), confirmedRequest(drive: drive))

        XCTAssertTrue(io.written.isEmpty)
        XCTAssertTrue(io.aborted)
        XCTAssertTrue(store.operations.first?.errorMessage?.contains("changed after you confirmed") == true)
    }

    /// Before or after the download makes no difference to what the user confirmed.
    func testABlankStickPartitionedDuringTheDownloadIsNotTouched() async throws {
        let (store, drive) = await makeStore()
        let io = FakeFlashDeviceIO(description: nil)
        let (a, b) = (device(), device {
            $0.partitions = [PartitionInfo(index: 1, sizeBytes: 31 << 30, contentType: "Windows_NTFS", startBytes: 1 << 20)]
        })
        io.set(descriptionByCall: { $0 <= 1 ? a : b })
        await run(makeEngine(store: store, io: io), confirmedRequest(drive: drive))

        XCTAssertTrue(io.written.isEmpty)
        XCTAssertEqual(io.unmountCount, 0)
        XCTAssertEqual(io.writeOpenCount, 0)
        XCTAssertTrue(store.operations.first?.errorMessage?.contains("changed after you confirmed") == true)
        XCTAssertNil(store.drive(id: drive.id)?.flashFailure)
    }

    func testAStickMadeAVentoyDriveDuringThePromptIsNotWritten() async throws {
        let (store, drive) = await makeStore()
        let io = FakeFlashDeviceIO(description: nil)
        let (a, b) = (device(), device {
            $0.partitions = [PartitionInfo(index: 1, sizeBytes: (32 << 30) - (33 << 20),
                                           contentType: "Windows_NTFS", startBytes: 1 << 20),
                             PartitionInfo(index: 2, sizeBytes: 32 << 20, contentType: "0xEF",
                                           startBytes: (32 << 30) - (32 << 20))]
        })
        io.set(descriptionByCall: { $0 <= 2 ? a : b })
        await run(makeEngine(store: store, io: io), confirmedRequest(drive: drive))

        XCTAssertTrue(io.written.isEmpty)
        XCTAssertTrue(io.aborted)
        XCTAssertTrue(store.operations.first?.errorMessage?.contains("Ventoy") == true)
    }

    /// The very stick that was confirmed, erased in Disk Utility meanwhile.
    func testAStickGivenOtherPartitionsDuringThePromptIsNotWritten() async throws {
        let before = [PartitionInfo(index: 1, sizeBytes: 31 << 30, contentType: "Windows_NTFS", startBytes: 1 << 20)]
        var renamed = before, moved = before, resized = before, retyped = before
        renamed[0].volumeName = "PHOTOS"
        moved[0].startBytes = 2 << 20
        resized[0].sizeBytes = 30 << 30
        retyped[0].contentType = "Apple_HFS"
        for (after, isRefused) in [(before, false), (renamed, false), (moved, true), (resized, true), (retyped, true), ([], true)] {
            let (store, drive) = await makeStore()
            let io = FakeFlashDeviceIO(description: nil)
            let (a, b) = (device { $0.partitions = before }, device { $0.partitions = after })
            io.set(descriptionByCall: { $0 <= 2 ? a : b })
            await run(makeEngine(store: store, io: io), confirmedRequest(drive: drive))

            XCTAssertEqual(io.written.isEmpty, isRefused, "\(after)")
            guard isRefused else { continue }
            XCTAssertTrue(io.aborted)
            XCTAssertEqual(io.remountCount, 1, "it is the confirmed stick, so it is left as it was found")
            let message = store.operations.first?.errorMessage ?? ""
            XCTAssertTrue(message.contains("changed after you confirmed"), message)
            XCTAssertTrue(message.contains("Nothing was written"), message)
            XCTAssertNil(store.drive(id: drive.id)?.flashFailure)
        }
    }

    /// The confirmation shows what was on the stick when it opened.
    func testAStickWhosePartitionsChangedWhileTheConfirmationWasOpenIsNotTouched() async throws {
        let one = [PartitionInfo(index: 1, sizeBytes: 31 << 30, contentType: "Windows_NTFS",
                                 volumeName: "PHOTOS", startBytes: 1 << 20)]
        var other = one, unnamed = one
        other[0].sizeBytes = 16 << 30
        unnamed[0].volumeName = nil
        for (shown, isComplete, now, isRefused) in [
            (one, true, other, true), ([], true, one, true), (one, true, [], true),
            (one, true, one, false), (one, true, unnamed, false), ([], true, [], false),
            // Read while macOS was still listing them: nothing to compare with.
            ([], false, one, false),
        ] {
            let (store, drive) = await makeStore()
            attachLocalDevice(to: store)
            store.attachedDevices[0].partitions = shown
            store.attachedDevices[0].partitionsScanned = true
            let io = FakeFlashDeviceIO(description: device { $0.partitions = now })
            let engine = makeEngine(store: store, io: io)
            await engine.setChunkSize(64 * 1024)
            store.flashEngine = engine
            var plan = try store.localFlashPlan(LocalFile(url: isoURL), device: store.attachedDevices[0])
            plan.device.partitionsReadable = isComplete
            try store.startLocalFlash(plan, verify: true)
            await waitUntil { store.operations.first?.isActive == false }

            let message = store.operations.first?.errorMessage ?? ""
            XCTAssertEqual(io.written.isEmpty, isRefused, message)
            XCTAssertEqual(message.contains("changed after you confirmed"), isRefused, message)
            guard isRefused else { continue }
            XCTAssertEqual(io.unmountCount, 0)
            XCTAssertEqual(io.writeOpenCount, 0)
            XCTAssertNil(store.drive(id: drive.id)?.flashFailure)
        }
    }

    func testAStickThatReportsNoIdentityAtAllIsNotTakenForTheConfirmedOne() async throws {
        let (store, drive) = await makeStore()
        let io = FakeFlashDeviceIO(description: device { $0.hardwareID = nil })
        await run(makeEngine(store: store, io: io), confirmedRequest(drive: drive))
        XCTAssertTrue(io.written.isEmpty)
        XCTAssertEqual(io.unmountCount, 0)
    }

    /// The prompt was cancelled: nothing was written, and the stick that was
    /// unmounted for the write is put back as it was found.
    func testACancelledPromptRemountsTheStick() async throws {
        let (store, drive) = await makeStore()
        let io = FakeFlashDeviceIO(description: stick(confirmedStick))
        io.set(openBehaviour: .authorizationCancelled)
        await run(makeEngine(store: store, io: io), confirmedRequest(drive: drive))

        XCTAssertEqual(io.unmountCount, 1)
        XCTAssertEqual(io.writeOpenCount, 1)
        XCTAssertTrue(io.written.isEmpty)
        XCTAssertEqual(io.remountCount, 1)
        XCTAssertNil(store.drive(id: drive.id)?.flashFailure)
    }

    /// The prompt is cancelled after the stick was swapped or pulled: what is at
    /// that address now is not ours to remount.
    func testACancelledPromptDoesNotRemountASwappedOrVanishedStick() async throws {
        for replacement in [stick(otherStick), nil] as [FlashDeviceDescription?] {
            let (store, drive) = await makeStore()
            let io = FakeFlashDeviceIO(description: nil)
            let confirmed = stick(confirmedStick)
            // Calls 1 and 2 are the gates; call 3 is the look before deciding to remount.
            io.set(descriptionByCall: { $0 <= 2 ? confirmed : replacement })
            io.set(openBehaviour: .authorizationCancelled)
            await run(makeEngine(store: store, io: io), confirmedRequest(drive: drive))

            XCTAssertEqual(io.unmountCount, 1)
            XCTAssertEqual(io.remountCount, 0, replacement == nil ? "vanished" : "swapped")
            XCTAssertTrue(io.written.isEmpty)
        }
    }

    /// The confirmed stick reported a serial; one that reports none is not it, even
    /// though the tracking match would take it for the same model and capacity.
    private let silentStick = HardwareID(vendorID: 0x0781, productID: 0x5583)

    func testAStickThatLosesItsSerialBeforeTheSecondGateCheckIsRefused() async throws {
        let (store, drive) = await makeStore()
        let io = FakeFlashDeviceIO(description: nil)
        let (a, b) = (stick(confirmedStick), stick(silentStick))
        io.set(descriptionByCall: { $0 <= 1 ? a : b })
        await run(makeEngine(store: store, io: io), confirmedRequest(drive: drive))

        XCTAssertTrue(io.written.isEmpty)
        XCTAssertEqual(io.unmountCount, 0)
        XCTAssertEqual(io.writeOpenCount, 0)
        XCTAssertTrue(store.operations.first?.errorMessage?.contains("no longer") == true)
    }

    func testAStickThatLosesItsSerialDuringThePromptIsRefusedAndTheDescriptorClosed() async throws {
        let (store, drive) = await makeStore()
        let io = FakeFlashDeviceIO(description: nil)
        let (a, b) = (stick(confirmedStick), stick(silentStick))
        io.set(descriptionByCall: { $0 <= 2 ? a : b })
        await run(makeEngine(store: store, io: io), confirmedRequest(drive: drive))

        XCTAssertEqual(io.writeOpenCount, 1)
        XCTAssertTrue(io.written.isEmpty)
        XCTAssertTrue(io.aborted)
        XCTAssertFalse(io.finished)
        XCTAssertEqual(io.remountCount, 0, "a different stick is not ours to remount")
    }

    /// A transient refusal after the prompt (the partition table cannot be read
    /// for a moment) leaves the same stick as it was found.
    func testATransientRefusalAfterThePromptRemountsTheSameStick() async throws {
        let (store, drive) = await makeStore()
        let io = FakeFlashDeviceIO(description: stick(confirmedStick))
        io.set(tableError: FlashIOError.io("Input/output error"))
        await run(makeEngine(store: store, io: io), confirmedRequest(drive: drive))

        XCTAssertTrue(io.written.isEmpty)
        XCTAssertTrue(io.aborted)
        XCTAssertEqual(io.remountCount, 1)
        XCTAssertTrue(store.operations.first?.errorMessage?.contains("try again") == true)
    }

    /// The contents of the drive changed (or it became a Ventoy drive) while the
    /// download ran: the offer the user confirmed is withdrawn at the second check.
    func testAnOfferWithdrawnDuringTheDownloadIsRefusedBeforeTheUnmount() async throws {
        let (store, drive) = await makeStore()
        var recorded = try XCTUnwrap(store.drive(id: drive.id))
        recorded.assignments[0].installed = InstalledISO(fileName: "x", version: VersionToken.parse("2026.01.01"),
                                                         placedByApp: false)
        store.updateDrive(recorded)
        var attached = DeviceEnumerator.makeDevice(
            bsdName: "disk4",
            description: [kDADiskDescriptionDeviceVendorKey as String: "SanDisk ",
                          kDADiskDescriptionDeviceModelKey as String: "Cruzer Blade",
                          kDADiskDescriptionDeviceInternalKey as String: false,
                          kDADiskDescriptionMediaRemovableKey as String: true,
                          kDADiskDescriptionDeviceProtocolKey as String: "USB",
                          kDADiskDescriptionMediaWholeKey as String: true,
                          kDADiskDescriptionMediaSizeKey as String: NSNumber(value: 32 << 30)],
            hardwareID: confirmedStick, bootDiskNames: [], volumes: [])
        attached.volumeNames = ["DT50"]
        store.attachedDevices = [attached]
        store.setIssue(.contentsChanged(label: "DT50", expected: "Arch Linux"), for: drive.id)

        let io = FakeFlashDeviceIO(description: stick(confirmedStick))
        await run(makeEngine(store: store, io: io), confirmedRequest(drive: drive))

        XCTAssertTrue(io.written.isEmpty)
        XCTAssertEqual(io.unmountCount, 0)
        XCTAssertTrue(store.operations.first?.errorMessage?.contains("Nothing was written") == true)
    }

    func testADetachedDeviceFailsWithoutWriting() async throws {
        let (store, drive) = await makeStore()
        let io = FakeFlashDeviceIO(description: nil)
        let engine = makeEngine(store: store, io: io)

        await run(engine, request(drive: drive))

        XCTAssertEqual(io.writeOpenCount, 0)
        XCTAssertTrue(store.operations.first?.errorMessage?.contains("not attached") == true)
    }

    func testTooSmallDeviceIsRefused() async throws {
        let (store, drive) = await makeStore()
        let io = FakeFlashDeviceIO(description: device(sizeBytes: Int64(isoSize) - 1))
        let engine = makeEngine(store: store, io: io)

        await run(engine, request(drive: drive))

        XCTAssertTrue(io.written.isEmpty)
        XCTAssertTrue(store.operations.first?.errorMessage?.contains("larger device") == true)
    }

    /// PRD F31: a confirmation from an old session must not flash anything.
    func testStaleConfirmationIsRefused() async throws {
        let (store, drive) = await makeStore()
        let io = FakeFlashDeviceIO(description: device())
        let engine = makeEngine(store: store, io: io)

        await run(engine, request(drive: drive,
                                  confirmedAt: Date().addingTimeInterval(-2 * FlashEngine.confirmationLifetime)))

        XCTAssertEqual(io.describeCount, 0)
        XCTAssertTrue(io.written.isEmpty)
        XCTAssertTrue(store.operations.first?.errorMessage?.contains("expired") == true)
    }

    // MARK: - Failures that leave the stick undefined (DESIGN §9)

    func testDeviceVanishingMidWriteFailsCleanlyAndFlagsTheDrive() async throws {
        let (store, drive) = await makeStore()
        let io = FakeFlashDeviceIO(description: device())
        io.vanish(afterBytes: Int64(isoSize) / 2)
        let engine = makeEngine(store: store, io: io)

        await run(engine, request(drive: drive))

        XCTAssertTrue(io.aborted)
        XCTAssertFalse(io.finished)
        XCTAssertEqual(io.readOpenCount, 0)
        XCTAssertLessThan(io.written.count, isoSize)
        let failure = try XCTUnwrap(store.drive(id: drive.id)?.flashFailure)
        XCTAssertTrue(failure.reason.contains("disconnected"))
        XCTAssertTrue(failure.message.contains("Flash it again"))
        // The assignment is not marked installed by a flash that never finished.
        XCTAssertNil(store.drive(id: drive.id)?.singleAssignment?.installed)
        // DESIGN §9: staleness reflects the undefined state.
        let updated = try XCTUnwrap(store.drive(id: drive.id))
        XCTAssertEqual(store.status(of: updated), .needsAttention)
        XCTAssertEqual(store.history.first?.outcome, .failed)
    }

    func testReadBackMismatchFailsAndFlagsTheDrive() async throws {
        let (store, drive) = await makeStore()
        let io = FakeFlashDeviceIO(description: device())
        io.corruptReadBack()
        let engine = makeEngine(store: store, io: io)

        await run(engine, request(drive: drive))

        XCTAssertEqual(io.written.count, isoSize)     // the write itself finished
        XCTAssertEqual(io.readOpenCount, 1)
        XCTAssertTrue(store.operations.first?.errorMessage?.contains("does not match") == true)
        XCTAssertNotNil(store.drive(id: drive.id)?.flashFailure)
        XCTAssertNil(store.drive(id: drive.id)?.singleAssignment?.installed)
    }

    // MARK: - Failures before the first byte, and after the last (PRD F92)

    func testDismissingTheReadBackPromptDoesNotSayNothingWasChanged() async throws {
        let (store, drive) = await makeStore()
        let io = FakeFlashDeviceIO(description: device())
        io.set(readOpenError: AuthopenError.authorizationCancelled)
        await run(makeEngine(store: store, io: io), request(drive: drive))

        XCTAssertEqual(io.written.count, isoSize)
        let message = try XCTUnwrap(store.operations.first?.errorMessage)
        XCTAssertFalse(message.contains("Nothing was"), message)
        XCTAssertTrue(message.contains("read back"), message)
        XCTAssertNotNil(store.drive(id: drive.id)?.flashFailure)
    }

    func testAnImageThatIsGoneIsNoticedBeforeTheStickIsUnmounted() async throws {
        let (store, drive) = await makeStore()
        let io = FakeFlashDeviceIO(description: device())
        let engine = makeEngine(store: store, io: io)
        try FileManager.default.removeItem(at: isoURL)
        await run(engine, request(drive: drive))

        XCTAssertEqual(io.unmountCount, 0)
        try assertFailedWithNothingWritten(store, io, drive)
    }

    func testAnImageThatIsEmptiedBeforeTheFirstByteLeavesTheStickAsItWas() async throws {
        let (store, drive) = await makeStore()
        let io = FakeFlashDeviceIO(description: device())
        let url = isoURL!
        io.set(beforeOpen: {
            let handle = try? FileHandle(forWritingTo: url)
            try? handle?.truncate(atOffset: 0)
            try? handle?.close()
        })
        await run(makeEngine(store: store, io: io), request(drive: drive))

        XCTAssertTrue(io.aborted)
        XCTAssertEqual(io.remountCount, 1)
        try assertFailedWithNothingWritten(store, io, drive)
    }

    func testADeviceThatCannotBeOpenedIsNotSaidToBeRuined() async throws {
        let (store, drive) = await makeStore()
        let io = FakeFlashDeviceIO(description: device())
        io.set(writeOpenError: FlashIOError.io("Resource busy"))
        await run(makeEngine(store: store, io: io), request(drive: drive))

        XCTAssertEqual(io.remountCount, 1)
        try assertFailedWithNothingWritten(store, io, drive)
    }

    private func assertFailedWithNothingWritten(_ store: AppStore, _ io: FakeFlashDeviceIO, _ drive: ManagedDrive,
                                                line: UInt = #line) throws {
        XCTAssertTrue(io.written.isEmpty, line: line)
        XCTAssertNil(store.drive(id: drive.id)?.flashFailure, line: line)
        let message = try XCTUnwrap(store.operations.first?.errorMessage, line: line)
        XCTAssertTrue(message.contains("Nothing was written"), message, line: line)
        XCTAssertFalse(message.contains("undefined"), message, line: line)
    }

    // MARK: - Authorisation

    func testCancelledAuthorisationLeavesTheDeviceUntouched() async throws {
        let (store, drive) = await makeStore()
        let io = FakeFlashDeviceIO(description: device())
        io.set(openBehaviour: .authorizationCancelled)
        let engine = makeEngine(store: store, io: io)

        await run(engine, request(drive: drive))

        XCTAssertTrue(io.written.isEmpty)
        XCTAssertEqual(io.unmountCount, 1)            // unmount happens first, harmlessly
        XCTAssertTrue(store.operations.first?.errorMessage?.contains("not authorised") == true)
        // Nothing was written: the device is still whatever it was.
        XCTAssertNil(store.drive(id: drive.id)?.flashFailure)
    }


    // MARK: - In-flight flag and Unregister (PRD F5/F23, TASK-2026-00641)

    func testInFlightFlagClearsAfterAFlashSucceedsFailsOrIsCancelled() async throws {
        // Success.
        var (store, drive) = await makeStore()
        await run(makeEngine(store: store, io: FakeFlashDeviceIO(description: device())), request(drive: drive))
        XCTAssertEqual(store.operations.first?.phase, .completed)
        XCTAssertFalse(store.hasOperationsInFlight(drive))
        XCTAssertNil(store.unregisterBlocker(for: drive))

        // A flash that throws midway (the stick vanishes).
        (store, drive) = await makeStore()
        let vanishing = FakeFlashDeviceIO(description: device())
        vanishing.vanish(afterBytes: Int64(isoSize) / 2)
        await run(makeEngine(store: store, io: vanishing), request(drive: drive))
        XCTAssertNotNil(store.operations.first?.errorMessage)
        XCTAssertFalse(store.hasOperationsInFlight(drive))

        // A flash cancelled from Activity while it downloads.
        (store, drive) = await makeStore()
        let gated = GatedISOProvider(file: isoURL)
        let engine = FlashEngine(store: store, downloads: gated,
                                 io: FakeFlashDeviceIO(description: device()), hashing: store.hashing)
        store.flashEngine = engine
        let flash = request(drive: drive)
        await engine.enqueue(flash)
        await waitUntil { gated.started.count == 1 }
        XCTAssertTrue(store.hasOperationsInFlight(drive))
        // A flashed drive's reason names the flash, not "updates".
        let reason = try XCTUnwrap(store.unregisterBlocker(for: drive))
        XCTAssertTrue(reason.contains("flash"), reason)
        XCTAssertFalse(store.unregisterDrive(id: drive.id))
        store.cancelOperation(id: flash.id)
        await engine.drain()
        XCTAssertEqual(store.operations.first?.phase, .cancelled)
        XCTAssertFalse(store.hasOperationsInFlight(drive))
        XCTAssertTrue(store.unregisterDrive(id: drive.id))
        XCTAssertNil(store.drive(id: drive.id))
    }
}
