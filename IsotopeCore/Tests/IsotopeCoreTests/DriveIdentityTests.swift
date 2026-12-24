import XCTest
@testable import IsotopeCore

/// PRD F87/F88: a name of the user's own, telling same-named drives apart, and
/// recognising a stick after Ventoy was installed again.
final class DriveIdentityTests: XCTestCase {
    private func stick(serial: String? = "S1", product: Int = 2, size: Int64 = 64_000_000_000) -> StickIdentity {
        StickIdentity(hardwareID: HardwareID(vendorID: 1, productID: product, serialNumber: serial), sizeBytes: size)
    }

    private func drive(_ name: String = "Ventoy", size: Int64? = 64_000_000_000, custom: String? = nil,
                       seen: TimeInterval = 0, kind: DriveKind = .ventoy, stick: StickIdentity? = nil) -> ManagedDrive {
        ManagedDrive(volumeUUID: UUID().uuidString, displayName: name, bookmark: Data(),
                     lastSeenAt: Date(timeIntervalSince1970: seen), capacityBytes: size, kind: kind,
                     customName: custom, stick: stick)
    }

    // MARK: On disk

    /// What 0.2.27 writes: neither `customName` nor `stick`.
    func testADrivesFileFromBeforeLoadsAndKeepsItsKeys() throws {
        let json = """
        [{
          "id": "6B4B2B7C-1E2F-4C41-9F6A-6D9F8E0B1A22", "volumeUUID": "UUID-A", "displayName": "Ventoy",
          "bookmark": "AQID", "isoFolder": "ISOs", "keepOldVersions": true, "assignments": [],
          "capacityBytes": 64000000000, "kind": "ventoy", "announcedReleases": ["a"]
        }]
        """
        let drives = try JSONStore.loadJSON([ManagedDrive].self, from: Data(json.utf8))
        let old = try XCTUnwrap(drives.first)
        XCTAssertEqual(old.displayName, "Ventoy")
        XCTAssertEqual(old.volumeName, "Ventoy")
        XCTAssertNil(old.customName)
        XCTAssertNil(old.stick)
        XCTAssertTrue(old.keepOldVersions)
        XCTAssertEqual(old.announcedReleases, ["a"])

        let written = try JSONSerialization.jsonObject(with: JSONStore.makeEncoder().encode(old)) as? [String: Any]
        XCTAssertEqual(written?["displayName"] as? String, "Ventoy")
        XCTAssertNil(written?["volumeName"])
    }

    /// An older Isotope reads `displayName`, so the volume's name stays there.
    func testACustomNameIsStoredBesideTheVolumesName() throws {
        let named = drive(custom: "Work", stick: stick())
        let data = try JSONStore.makeEncoder().encode(named)
        XCTAssertEqual(try JSONStore.loadJSON(ManagedDrive.self, from: data), named)
        let written = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(written?["displayName"] as? String, "Ventoy")
        XCTAssertEqual(written?["customName"] as? String, "Work")
        XCTAssertNil(written?["hardwareID"])
        XCTAssertEqual(named.displayName, "Work")
    }

    // MARK: Names

    func testATypedNameIsTrimmedAndTheVolumesOwnIsNotACustomOne() {
        XCTAssertEqual(DriveIdentity.customName(from: "  Work \n stick ", volumeName: "Ventoy"), "Work stick")
        XCTAssertNil(DriveIdentity.customName(from: "   ", volumeName: "Ventoy"))
        XCTAssertNil(DriveIdentity.customName(from: "Ventoy", volumeName: "Ventoy"))
    }

    func testOnlyDrivesShownWithTheSameNameNeedTellingApart() {
        let a = drive(), b = drive("VENTOY", size: 32_000_000_000), c = drive(custom: "Work")
        XCTAssertTrue(DriveIdentity.sharesItsName(a, among: [a, b, c]))
        XCTAssertFalse(DriveIdentity.sharesItsName(c, among: [a, b, c]))
        XCTAssertFalse(DriveIdentity.sharesItsName(a, among: [a, c]))
    }

    func testTheSizeTellsDrivesApartOnlyIfItReadsDifferently() {
        let gigabytes: (Int64) -> String = { "\($0 / 1_000_000_000) GB" }
        let a = drive(), small = drive(size: 32_000_000_000)
        XCTAssertFalse(DriveIdentity.sharesItsNameAndSize(a, among: [a, small], size: gigabytes))
        XCTAssertTrue(DriveIdentity.sharesItsNameAndSize(a, among: [a, drive(size: 64_010_000_000)], size: gigabytes))
        XCTAssertTrue(DriveIdentity.sharesItsNameAndSize(drive(size: nil), among: [small], size: gigabytes))
    }

    // MARK: The same stick again

    func testTheSameStickNeedsASerialAndTheSameSize() {
        XCTAssertTrue(stick().isSameStick(as: stick(serial: "s1")))
        XCTAssertFalse(stick().isSameStick(as: stick(serial: "S2")))
        XCTAssertFalse(stick().isSameStick(as: stick(product: 3)))
        XCTAssertFalse(stick().isSameStick(as: stick(size: 32_000_000_000)))
        XCTAssertFalse(stick(serial: nil).isSameStick(as: stick(serial: nil)))
    }

    func testTheEntrySeenLastOnThisStickIsTheOneToCarryOver() {
        let first = drive(seen: 10, stick: stick()), last = drive(seen: 20, stick: stick())
        let others = [drive(seen: 30), drive(seen: 40, stick: stick(serial: "S2")),
                      drive(seen: 50, kind: .flashed, stick: stick())]
        XCTAssertEqual(DriveIdentity.earlierRegistration(of: stick(), among: others + [last, first])?.id, last.id)
        XCTAssertNil(DriveIdentity.earlierRegistration(of: stick(), among: others))
    }
}
