import XCTest
@testable import IsotopeCore

final class UpdateAnnouncementTests: XCTestCase {
    private let key = ReleaseKey(entryID: "ubuntu", channelID: "lts")

    private func drive(installed: String? = "22.04", pinned: Bool = false,
                       announced: [String]? = nil, failed: Bool = false) -> ManagedDrive {
        let iso = installed.map {
            InstalledISO(fileName: "ubuntu-\($0).iso", version: VersionToken.parse($0), placedByApp: true)
        }
        var drive = ManagedDrive(volumeUUID: "A", displayName: "Stick", bookmark: Data(),
                                 assignments: [Assignment(entryID: "ubuntu", channelID: "lts", installed: iso,
                                                          updatePolicy: pinned ? .keepAsIs : .trackLatest)])
        drive.announcedReleases = announced
        if failed { drive.flashFailure = FlashFailure(reason: "unplugged") }
        return drive
    }

    private func releases(_ version: String, revision: Int? = nil) -> [String: Release] {
        [key.description: Release(version: VersionToken.parse(version)!, fileName: "u.iso",
                                  mediaRevision: revision)]
    }

    func testANewerReleaseIsAnnouncedOnce() {
        let found = UpdateAnnouncement.unannounced(on: drive(), releases: releases("24.04"))
        XCTAssertEqual(found.map(\.id), ["ubuntu#lts@24.04"])
        XCTAssertTrue(UpdateAnnouncement.unannounced(on: drive(announced: found.map(\.id)),
                                                     releases: releases("24.04")).isEmpty)
    }

    func testTheNextReleaseIsAnnouncedAndTheOldOneStaysRemembered() {
        let told = ["ubuntu#lts@24.04"]
        XCTAssertEqual(UpdateAnnouncement.unannounced(on: drive(announced: told), releases: releases("24.10")).count, 1)
        // A source that briefly goes back to the older release says nothing again.
        XCTAssertTrue(UpdateAnnouncement.unannounced(on: drive(announced: told + ["ubuntu#lts@24.10"]),
                                                     releases: releases("24.04")).isEmpty)
    }

    func testAMediaReissueIsItsOwnAnnouncement() {
        XCTAssertNotEqual(UpdateAnnouncement.id(for: key, release: releases("24.04")[key.description]!),
                          UpdateAnnouncement.id(for: key, release: releases("24.04", revision: 2)[key.description]!))
    }

    func testQuietCases() {
        XCTAssertTrue(UpdateAnnouncement.unannounced(on: drive(installed: nil), releases: releases("24.04")).isEmpty)
        XCTAssertTrue(UpdateAnnouncement.unannounced(on: drive(pinned: true), releases: releases("24.04")).isEmpty)
        XCTAssertTrue(UpdateAnnouncement.unannounced(on: drive(installed: "24.04"), releases: releases("24.04")).isEmpty)
        XCTAssertTrue(UpdateAnnouncement.unannounced(on: drive(failed: true), releases: releases("24.04")).isEmpty)
        XCTAssertTrue(UpdateAnnouncement.unannounced(on: drive(), releases: [:]).isEmpty)
    }

    // MARK: - drives.json compatibility

    private let oldFormat = """
    [{"id":"11111111-1111-1111-1111-111111111111","volumeUUID":"A","displayName":"Stick","bookmark":"",
      "isoFolder":"","keepOldVersions":false,"kind":"ventoy",
      "assignments":[{"id":"22222222-2222-2222-2222-222222222222","entryID":"ubuntu","channelID":"lts",
                      "updatePolicy":"trackLatest"}]}]
    """

    func testADrivesFileWithoutTheFieldLoads() throws {
        let drives = try JSONStore.loadJSON([ManagedDrive].self, from: Data(oldFormat.utf8))
        XCTAssertNil(drives.first?.announcedReleases)
    }

    func testAnUnknownFieldIsToleratedAndTheFieldRoundTrips() throws {
        let extended = oldFormat.replacingOccurrences(
            of: "\"kind\":\"ventoy\",",
            with: "\"kind\":\"ventoy\",\"somethingLater\":1,\"announcedReleases\":[\"ubuntu#lts@24.04\"],")
        let drives = try JSONStore.loadJSON([ManagedDrive].self, from: Data(extended.utf8))
        XCTAssertEqual(drives.first?.announcedReleases, ["ubuntu#lts@24.04"])
        let saved = try JSONStore.makeEncoder().encode(drives)
        XCTAssertEqual(try JSONStore.loadJSON([ManagedDrive].self, from: saved), drives)
    }
}
