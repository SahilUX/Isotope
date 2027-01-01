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

    private func windows(installed: String, announced: [String]) -> ManagedDrive {
        var drive = drive(announced: announced)
        drive.assignments[0].installed = InstalledISO(
            fileName: installed, version: ["23H2", "24H2", "25H2"].first { installed.contains($0) }.flatMap(VersionToken.parse),
            placedByApp: true)
        return drive
    }

    func testARevisionAppearingAfterABareIdIsQuietUnlessTheDriveHoldsAnOlderIssue() {
        let told = ["ubuntu#lts@25H2"]
        let older = windows(installed: "Win11_24H2_English_x64.iso", announced: told)
        XCTAssertTrue(UpdateAnnouncement.unannounced(on: older, releases: releases("25H2", revision: 2)).isEmpty)
        let held = windows(installed: "Win11_25H2_English_x64.iso", announced: told)
        XCTAssertEqual(UpdateAnnouncement.unannounced(on: held, releases: releases("25H2", revision: 2)).map(\.id),
                       ["ubuntu#lts@25H2#2"])
    }

    func testARevisionGoingMissingSaysNothingAgain() {
        let drive = windows(installed: "Win11_24H2_English_x64.iso", announced: ["ubuntu#lts@25H2#2"])
        XCTAssertTrue(UpdateAnnouncement.unannounced(on: drive, releases: releases("25H2")).isEmpty)
    }

    func testARealReissueIsAnnouncedAgain() {
        let drive = windows(installed: "Win11_24H2_English_x64.iso", announced: ["ubuntu#lts@25H2#1"])
        XCTAssertEqual(UpdateAnnouncement.unannounced(on: drive, releases: releases("25H2", revision: 2)).map(\.id),
                       ["ubuntu#lts@25H2#2"])
        let later = windows(installed: "Win11_24H2_English_x64.iso", announced: ["ubuntu#lts@25H2#2"])
        XCTAssertTrue(UpdateAnnouncement.unannounced(on: later, releases: releases("25H2", revision: 1)).isEmpty)
    }

    func testARevisionKeptQuietBecomesTheBaselineForAReissue() {
        var drive = windows(installed: "Win11_24H2_English_x64.iso", announced: [])
        func see(_ revision: Int?) -> [String] {
            let latest = releases("25H2", revision: revision)
            let quiet = UpdateAnnouncement.quietBaselines(on: drive, releases: latest).map(\.id)
            let news = UpdateAnnouncement.unannounced(on: drive, releases: latest).map(\.id)
            drive.announcedReleases = (drive.announcedReleases ?? []) + quiet + news
            return news
        }
        XCTAssertEqual(see(nil), ["ubuntu#lts@25H2"])
        XCTAssertEqual(see(1), [])
        XCTAssertEqual(see(2), ["ubuntu#lts@25H2#2"])
        XCTAssertEqual(see(2), [])
    }

    func testAnOlderReleaseThanOneAlreadyToldIsQuiet() {
        let drive = windows(installed: "Win11_23H2_English_x64.iso", announced: ["ubuntu#lts@25H2#2"])
        XCTAssertTrue(UpdateAnnouncement.unannounced(on: drive, releases: releases("24H2")).isEmpty)
        XCTAssertTrue(UpdateAnnouncement.unannounced(on: self.drive(announced: ["ubuntu#lts@24.10"]),
                                                     releases: releases("24.04")).isEmpty)
        // A version of another kind says nothing about order.
        XCTAssertEqual(UpdateAnnouncement.unannounced(on: self.drive(announced: ["ubuntu#lts@2026.08.01"]),
                                                      releases: releases("24.04")).count, 1)
    }

    func testARespelledReleaseIsNotAnnouncedAgain() {
        XCTAssertTrue(UpdateAnnouncement.unannounced(on: drive(announced: ["ubuntu#lts@24.04"]),
                                                     releases: releases("24.04.0")).isEmpty)
        let windows = windows(installed: "Win11_24H2_English_x64.iso", announced: ["ubuntu#lts@25H2#1"])
        XCTAssertTrue(UpdateAnnouncement.unannounced(on: windows, releases: releases("25h2", revision: 1)).isEmpty)
        XCTAssertTrue(UpdateAnnouncement.unannounced(on: windows, releases: releases("25h2")).isEmpty)
        XCTAssertEqual(UpdateAnnouncement.unannounced(on: windows, releases: releases("25h2", revision: 2)).map(\.id),
                       ["ubuntu#lts@25h2#2"])
    }

    /// The version of a source that only says when its file changed.
    func testAChangeDateWithATimeIsAnnouncedOnce() {
        var drive = drive(announced: ["ubuntu#lts@2026-08-01"])
        drive.assignments[0].installed?.version = VersionToken.parse("2026-07-01")
        let midnight = Date(timeIntervalSince1970: 1_785_542_400)
        let latest = [key.description: Release(version: .date(midnight.addingTimeInterval(36_000), raw: "2026-08-01"),
                                               fileName: "u.iso")]
        XCTAssertTrue(UpdateAnnouncement.unannounced(on: drive, releases: latest).isEmpty)
        drive.announcedReleases = nil
        XCTAssertEqual(UpdateAnnouncement.unannounced(on: drive, releases: latest).count, 1)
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
