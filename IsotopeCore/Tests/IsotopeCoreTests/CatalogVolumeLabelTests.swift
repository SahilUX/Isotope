import XCTest
@testable import IsotopeCore

/// The names in `current` were read from each image's ISO 9660 primary volume
/// descriptor on 2026-12-23. A flashed stick whose name fits no pattern of its
/// entry reads as "Contents changed", and its update is held (PRD F40, F74).
final class CatalogVolumeLabelTests: XCTestCase {
    private func bundledCatalog() throws -> [CatalogEntry] {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // IsotopeCoreTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // IsotopeCore
            .deletingLastPathComponent()   // repo root
            .appendingPathComponent("Isotope/Resources/catalog.json")
        return try JSONStore.loadJSON([CatalogEntry].self, from: try Data(contentsOf: url))
    }

    /// (volume name, entry, channel, version the name carries)
    private let current: [(String, String, String, String?)] = [
        ("alpine-std 3.25.1 x86_64", "alpine", "standard", "3.25.1"),
        ("alpine-ext 3.25.1 x86_64", "alpine", "extended", "3.25.1"),
        ("alpine-virt 3.25.1 x86_64", "alpine", "virt", "3.25.1"),
        ("COS_202611", "cachyos", "desktop", nil),
        ("COS_202606", "cachyos", "handheld", nil),
        ("Fedora-KDE-Live-45", "fedora-kde", "default", "45"),
        ("15_2_RELEASE_AMD64_DVD", "freebsd", "dvd1", "15.2"),
        ("15_2_RELEASE_AMD64_CD", "freebsd", "disc1", "15.2"),
        ("Gentoo-amd64-20261220", "gentoo", "minimal", nil),
        ("gentoo-amd64-livegui", "gentoo", "livegui", nil),
        ("GHOSTBSD", "ghostbsd", "default", nil),
        ("Linux Mint 27 MATE 64-bit", "linux-mint-mate", "default", "27"),
        ("QUBES-R4-3-2-X86-64", "qubes-os", "default", "4.3.2"),
        ("Ubuntu-Cinnamon 26.04.1 LTS x64", "ubuntu-cinnamon", "lts", "26.04.1"),
        ("MT86PLUS_64", "memtest86plus", "default", nil),
        ("Fedora-Xfce-Live-45", "fedora-spins", "xfce", "45"),
        ("Fedora-Cinn-Live-45", "fedora-spins", "cinnamon", "45"),
        ("Fedora-MATE-Live-45", "fedora-spins", "mate", "45"),
        ("Fedora-LXQt-Live-45", "fedora-spins", "lxqt", "45"),
        ("Fedora-LXDE-Live-45", "fedora-spins", "lxde", "45"),
        ("Fedora-Sway-Live-45", "fedora-spins", "sway", "45"),
        ("Fedora-Budgie-Live-45", "fedora-spins", "budgie", "45"),
        ("Fedora-i3-Live-45", "fedora-spins", "i3", "45"),
        ("Fedora-CSMC-Live-45", "fedora-spins", "cosmic", "45"),
        // Fedora 43 added the compose to the name.
        ("Fedora-Cinn-Live-43-1-6", "fedora-spins", "cinnamon", "43"),
    ]

    func testCurrentVolumeNamesAreRecognised() throws {
        let catalog = try bundledCatalog()
        for (label, entryID, channelID, version) in current {
            let entry = try XCTUnwrap(catalog.first { $0.id == entryID }, entryID)
            XCTAssertNotNil(entry.channel(id: channelID), "\(entryID) has no channel \(channelID)")
            let match = try XCTUnwrap(VolumeLabelMatcher.match(labels: [label], entry: entry,
                                                               channelID: channelID), label)
            XCTAssertEqual(match.version, version.flatMap(VersionToken.parse), label)
            XCTAssertEqual(VolumeLabelMatcher.matches(label: label, in: catalog).map(\.entryID),
                           [entryID], label)
        }
    }

    /// Names the patterns accepted before 2026-12-23, not names read from images.
    func testNamesAcceptedBeforeStillMatch() throws {
        let catalog = try bundledCatalog()
        let earlier = [("alpine-standard-3.22.1 x86_64", "alpine"), ("CACHY_202608", "cachyos"),
                       ("Fedora-KDE-Desktop-Live-44", "fedora-kde"), ("FreeBSD_Install", "freebsd"),
                       ("Gentoo amd64 20260801", "gentoo"), ("GhostBSD", "ghostbsd"),
                       ("Linux Mint 22.3 Mate 64-bit", "linux-mint-mate"),
                       ("Qubes-R4.2.4-x86_64", "qubes-os"),
                       ("Ubuntu-Cinnamon 25.10 amd64", "ubuntu-cinnamon")]
        for (label, entryID) in earlier {
            XCTAssertEqual(VolumeLabelMatcher.matches(label: label, in: catalog).map(\.entryID),
                           [entryID], label)
        }
    }

    /// A stick reused for something else must not pass for the image.
    func testUnrelatedNamesStayUnrecognised() throws {
        let catalog = try bundledCatalog()
        for label in ["COS", "COS_2026", "COS_202611_BACKUP", "MyCOS_202611", "15_2_RELEASE_AMD64",
                      "15_2_RELEASE_AMD64_DVD2", "gentoo", "ghostbsd", "MT86", "QUBES",
                      "GHOSTBSD_BK", "gentoo-amd64-backup", "MT86PLUS_64_OLD",
                      "Fedora-KDEM-Live-45", "Fedora-SoaS-Live-45", "UNTITLED", "NO NAME", "BACKUP"] {
            XCTAssertEqual(VolumeLabelMatcher.matches(label: label, in: catalog).map(\.entryID), [], label)
        }
    }

    func testOneSpinIsNotAnother() throws {
        let spins = try XCTUnwrap(bundledCatalog().first { $0.id == "fedora-spins" })
        XCTAssertNil(VolumeLabelMatcher.match(labels: ["Fedora-Cinn-Live-45"], entry: spins, channelID: "xfce"))
    }

    /// The compose date is only in the file name. A version read from the
    /// volume name would record "10" and make every CentOS stick look stale.
    func testCentOSStreamVolumeNameCarriesNoVersion() throws {
        let entry = try XCTUnwrap(bundledCatalog().first { $0.id == "centos-stream" })
        for channel in entry.channels {
            let match = try XCTUnwrap(VolumeLabelMatcher.match(labels: ["CentOS-Stream-10-BaseOS-x86_64"],
                                                               entry: entry, channelID: channel.id))
            XCTAssertNil(match.version, channel.id)
        }
    }

    /// Without a pattern or a probe, a stick that was reused is still offered a flash.
    func testEveryFlashableChannelCanBeRecognised() throws {
        for entry in try bundledCatalog() {
            for channel in entry.flashableChannels {
                XCTAssertTrue(entry.volumeLabelPattern(forChannel: channel.id) != nil
                              || !entry.contentProbes(forChannel: channel.id).isEmpty,
                              "\(entry.id)/\(channel.id) has neither a volume name pattern nor a content probe")
            }
        }
    }
}
