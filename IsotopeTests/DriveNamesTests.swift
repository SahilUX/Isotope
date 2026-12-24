import IsotopeCore
import XCTest
@testable import Isotope

/// PRD F87/F88 in the store. Fake devices and volumes; nothing is opened.
@MainActor
final class DriveNamesTests: XCTestCase {
    private var root: URL!
    private let volume = URL(fileURLWithPath: "/nonexistent/Ventoy", isDirectory: true)
    private let size: Int64 = 64_000_000_000

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("IsotopeNames-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// A store in which `volume` is mounted with this UUID, on this stick.
    private func makeStore(uuid: String = "UUID-NEW", serial: String? = "S") async -> AppStore {
        let store = AppStore(locations: StoreLocations(root: root), catalogResourceURL: nil)
        store.driveProbe = DriveProbe(
            info: { url in
                VolumeInfo(url: url, volumeUUID: uuid, name: "Ventoy", capacityBytes: 63_900_000_000,
                           availableBytes: 1 << 30, isReadOnly: false, isRemovable: true)
            },
            bookmark: { _ in Data("new bookmark".utf8) },
            listISOs: { _, _ in [] })
        await store.loadAtLaunch()
        store.attachedDevices = [device(uuid: uuid, serial: serial)]
        return store
    }

    private func device(uuid: String, serial: String? = "S") -> FlashDevice {
        FlashDevice(bsdName: "disk4", displayName: "Stick", sizeBytes: size, isWholeDisk: true, isExternal: true,
                    isRemovableOrEjectable: true, isUSB: true, isBootDisk: false,
                    hardwareID: HardwareID(vendorID: 1, productID: 2, serialNumber: serial),
                    volumeNames: ["Ventoy"], volumeUUIDs: [uuid])
    }

    private func earlier(serial: String = "S") -> ManagedDrive {
        ManagedDrive(volumeUUID: "UUID-OLD", displayName: "Ventoy", bookmark: Data("old".utf8), isoFolder: "ISOs",
                     keepOldVersions: true,
                     assignments: [Assignment(entryID: "arch", channelID: "default",
                                              installed: InstalledISO(fileName: "arch.iso", version: nil,
                                                                      placedByApp: true))],
                     lastSeenAt: Date(timeIntervalSince1970: 1), capacityBytes: 63_900_000_000, customName: "Work",
                     stick: StickIdentity(hardwareID: HardwareID(vendorID: 1, productID: 2, serialNumber: serial),
                                          sizeBytes: size))
    }

    func testACustomNameSurvivesAReconnectAndARelaunch() async throws {
        let store = await makeStore()
        let drive = try store.registerDrive(at: volume)
        store.setCustomName(" Work ", for: drive.id)
        let info = try store.driveProbe.info(volume)
        store.markConnected(try XCTUnwrap(store.drive(id: drive.id)), info: info)
        XCTAssertEqual(store.drives.first?.displayName, "Work")
        XCTAssertEqual(store.drives.first?.volumeName, "Ventoy")

        let reloaded = AppStore(locations: StoreLocations(root: root), catalogResourceURL: nil)
        await reloaded.loadAtLaunch()
        XCTAssertEqual(reloaded.drives.first?.displayName, "Work")
        reloaded.setCustomName("", for: drive.id)
        XCTAssertEqual(reloaded.drives.first?.displayName, "Ventoy")
    }

    func testDrivesOfOneNameAreToldApart() async throws {
        let store = await makeStore()
        let mine = try store.registerDrive(at: volume)
        XCTAssertNil(store.distinction(of: mine))

        var other = ManagedDrive(volumeUUID: "UUID-2", displayName: "Ventoy", bookmark: Data(),
                                 capacityBytes: 32_000_000_000)
        store.addDrive(other)
        XCTAssertEqual(store.distinction(of: mine), AppStore.sizeText(63_900_000_000))
        XCTAssertEqual(store.distinction(of: other), AppStore.sizeText(32_000_000_000))

        other.capacityBytes = mine.capacityBytes
        store.updateDrive(other)
        XCTAssertEqual(store.distinction(of: mine), "\(AppStore.sizeText(63_900_000_000)) · connected")
        XCTAssertEqual(store.distinction(of: other), "\(AppStore.sizeText(63_900_000_000)) · never seen")
        XCTAssertTrue(store.unregisterMessage(for: other).contains("never seen"))
    }

    /// The hardware ID the flash code matches on stays empty for a Ventoy drive.
    func testTheStickIsRecordedWithoutMakingItAFlashTarget() async throws {
        let store = await makeStore()
        store.attachedDevices = []
        let drive = try store.registerDrive(at: volume)
        XCTAssertNil(drive.stick)
        DriveMonitor(store: store).applyDevices([device(uuid: "uuid-new")])
        let seen = try XCTUnwrap(store.drives.first)
        XCTAssertEqual(seen.stick?.sizeBytes, size)
        XCTAssertNil(seen.hardwareID)
        XCTAssertNil(DeviceEnumerator.device(matching: seen, in: store.attachedDevices))
    }

    func testAReinstalledStickContinuesItsEarlierEntry() async throws {
        let store = await makeStore()
        let old = earlier()
        store.addDrive(old)
        XCTAssertEqual(store.earlierRegistration(forVolumeUUID: "UUID-NEW")?.id, old.id)

        let kept = try store.registerDrive(at: volume, carryingOver: old.id)
        XCTAssertEqual(store.drives.map(\.id), [old.id])
        XCTAssertEqual(kept.volumeUUID, "UUID-NEW")
        XCTAssertEqual(kept.bookmark, Data("new bookmark".utf8))
        XCTAssertEqual(kept.displayName, "Work")
        XCTAssertEqual(kept.isoFolder, "ISOs")
        XCTAssertTrue(kept.keepOldVersions)
        XCTAssertEqual(kept.assignments.map(\.entryID), ["arch"])
        XCTAssertTrue(store.isConnected(kept))

        // The new volume is empty, so the scan drops the record of the old file.
        store.scanAndReconcile(driveID: kept.id)
        XCTAssertNil(store.drives.first?.assignments.first?.installed)
    }

    func testAnotherStickOrAConnectedDriveIsNeverCarriedOver() async throws {
        let store = await makeStore()
        let other = earlier(serial: "OTHER")
        store.addDrive(other)
        XCTAssertNil(store.earlierRegistration(forVolumeUUID: "UUID-NEW"))
        XCTAssertThrowsError(try store.registerDrive(at: volume, carryingOver: other.id))
        XCTAssertEqual(store.drives, [other])

        let connected = earlier()
        store.addDrive(connected)
        store.connectedVolumes["UUID-OLD"] = try store.driveProbe.info(volume)
        XCTAssertNil(store.earlierRegistration(forVolumeUUID: "UUID-NEW"))
        XCTAssertThrowsError(try store.registerDrive(at: volume, carryingOver: connected.id))
    }

    func testAStickWithoutASerialIsNotOffered() async throws {
        let store = await makeStore(serial: nil)
        store.addDrive(earlier())
        XCTAssertNil(store.earlierRegistration(forVolumeUUID: "UUID-NEW"))
    }

    /// The normal order on plugging in: the device is listed, then its volume mounts.
    func testTheStickIsRecordedWhenItsVolumeMountsAfterTheSweep() async throws {
        let store = await makeStore()
        let drive = ManagedDrive(volumeUUID: "UUID-NEW", displayName: "Ventoy", bookmark: Data("b".utf8))
        store.addDrive(drive)
        store.attachedDevices = [device(uuid: "")]
        let monitor = DriveMonitor(store: store)
        monitor.deviceSource = { [self.device(uuid: "UUID-NEW")] }
        monitor.connect(drive: drive, info: try store.driveProbe.info(volume))
        XCTAssertNotNil(store.drives.first?.stick)
    }

    func testAReadingWithoutASerialKeepsTheOneRecorded() async throws {
        let store = await makeStore()
        let drive = try store.registerDrive(at: volume)
        let monitor = DriveMonitor(store: store)
        monitor.applyDevices([device(uuid: "UUID-NEW")])
        monitor.applyDevices([device(uuid: "UUID-NEW", serial: nil)])
        store.markConnected(try XCTUnwrap(store.drive(id: drive.id)), info: try store.driveProbe.info(volume))
        XCTAssertEqual(store.drives.first?.stick?.hardwareID.isStrongIdentity, true)
    }

    func testTwoConnectedDrivesOfOneNameAndSizeAreToldApart() async throws {
        let store = await makeStore()
        let a = ManagedDrive(volumeUUID: "A", displayName: "Ventoy", bookmark: Data(), capacityBytes: size)
        let b = ManagedDrive(volumeUUID: "B", displayName: "Ventoy", bookmark: Data(), capacityBytes: size)
        store.addDrive(a)
        store.addDrive(b)
        let info = try store.driveProbe.info(volume)
        store.connectedVolumes = ["A": info, "B": info]
        XCTAssertNotEqual(store.distinction(of: a), store.distinction(of: b))
        XCTAssertNotEqual(store.unregisterMessage(for: a), store.unregisterMessage(for: b))
    }
}
