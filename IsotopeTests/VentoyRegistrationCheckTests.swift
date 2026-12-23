import IsotopeCore
import XCTest
@testable import Isotope

/// PRD F81: registering a volume as Ventoy looks for Ventoy on its device,
/// from the device list alone. Fake devices; nothing is opened.
@MainActor
final class VentoyRegistrationCheckTests: XCTestCase {
    private var root: URL!
    private let volume = URL(fileURLWithPath: "/nonexistent/STICK", isDirectory: true)
    private let size: Int64 = 32 << 30

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("IsotopeRegisterCheck-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeStore() async -> AppStore {
        let store = AppStore(locations: StoreLocations(root: root), catalogResourceURL: nil)
        store.driveProbe = DriveProbe(
            info: { url in
                VolumeInfo(url: url, volumeUUID: "UUID-A", name: "STICK", capacityBytes: 32 << 30,
                           availableBytes: 16 << 30, isReadOnly: false, isRemovable: true)
            },
            bookmark: { _ in Data("bookmark".utf8) },
            listISOs: { _, _ in [] })
        await store.loadAtLaunch()
        return store
    }

    private func device(ventoyShaped: Bool, uuid: String = "uuid-a", complete: Bool = true) -> FlashDevice {
        var stick = FlashDevice(bsdName: "disk4", displayName: "Stick", sizeBytes: size,
                                isWholeDisk: true, isExternal: true, isRemovableOrEjectable: true,
                                isUSB: true, isBootDisk: false,
                                hardwareID: HardwareID(vendorID: 1, productID: 2, serialNumber: "S"),
                                volumeNames: ["STICK"], volumeUUIDs: [uuid])
        stick.partitions = ventoyShaped
            ? [PartitionInfo(index: 1, sizeBytes: size - (33 << 20), contentType: "Windows_NTFS", startBytes: 1 << 20),
               PartitionInfo(index: 2, sizeBytes: 32 << 20, contentType: "0xEF", startBytes: size - (32 << 20))]
            : [PartitionInfo(index: 1, sizeBytes: size - (1 << 20), contentType: "Windows_FAT_32", startBytes: 1 << 20)]
        stick.partitionsReadable = complete
        stick.partitionsScanned = true
        return stick
    }

    private func presence(with devices: [FlashDevice]) async throws -> VentoyPresence {
        let store = await makeStore()
        store.attachedDevices = devices
        return try store.ventoyCheck(forVolumeAt: volume).presence
    }

    func testTheDeviceIsFoundByVolumeUUIDAndJudged() async throws {
        let found = try await presence(with: [device(ventoyShaped: true)])
        XCTAssertEqual(found, .found)
        let missing = try await presence(with: [device(ventoyShaped: false)])
        XCTAssertEqual(missing, .notFound)
    }

    func testAnUnlistedDeviceOrAPartialScanCannotBeJudged() async throws {
        let none = try await presence(with: [])
        XCTAssertEqual(none, .unknown)
        let other = try await presence(with: [device(ventoyShaped: true, uuid: "OTHER")])
        XCTAssertEqual(other, .unknown)
        let partial = try await presence(with: [device(ventoyShaped: false, complete: false)])
        XCTAssertEqual(partial, .unknown)
    }

    func testCheckingRegistersNothingAndRegisterAnywayStillWorks() async throws {
        let store = await makeStore()
        _ = try store.ventoyCheck(forVolumeAt: volume)
        XCTAssertTrue(store.drives.isEmpty)

        try store.registerDrive(at: volume)
        XCTAssertEqual(store.drives.map(\.displayName), ["STICK"])
        XCTAssertThrowsError(try store.ventoyCheck(forVolumeAt: volume)) { error in
            XCTAssertEqual(error as? DriveRegistrationError, .alreadyRegistered("STICK"))
        }
    }

    func testDevicesSharingAVolumeUUIDMustAgree() async throws {
        let cloned = try await presence(with: [device(ventoyShaped: true), device(ventoyShaped: false)])
        XCTAssertEqual(cloned, .unknown)
        let same = try await presence(with: [device(ventoyShaped: true), device(ventoyShaped: true)])
        XCTAssertEqual(same, .found)
    }

    func testPassingAWarningCoversOnlyTheVolumeItWasAbout() async throws {
        let store = await makeStore()
        let check = try store.ventoyCheck(forVolumeAt: volume)
        XCTAssertFalse(check.mayRegister(warnedAbout: nil))
        XCTAssertTrue(check.mayRegister(warnedAbout: "UUID-A"))
        XCTAssertFalse(check.mayRegister(warnedAbout: "UUID-OF-THE-VOLUME-BEFORE"))
    }
}
