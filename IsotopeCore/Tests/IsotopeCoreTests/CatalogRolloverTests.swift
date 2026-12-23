import XCTest
@testable import IsotopeCore

/// December 2026 catalog drift: TrueNAS 27 dropped "SCALE" from the ISO name,
/// NixOS 26.05 reaches end of life, and Pop!_OS 26.04 renamed its Intel/AMD
/// build "generic" and its volume label to use underscores. These tests run the
/// real catalog entries against fixtures shaped like the live endpoints.
final class CatalogRolloverTests: XCTestCase {
    private func bundledCatalog() throws -> [CatalogEntry] {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // IsotopeCoreTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // IsotopeCore
            .deletingLastPathComponent()   // repo root
            .appendingPathComponent("Isotope/Resources/catalog.json")
        return try JSONStore.loadJSON([CatalogEntry].self, from: try Data(contentsOf: url))
    }

    private func entry(_ id: String) throws -> CatalogEntry {
        try XCTUnwrap(try bundledCatalog().first { $0.id == id }, "catalog has no \(id)")
    }

    private func provider(_ entryID: String, _ channelID: String) throws -> ProviderConfig {
        let channel = try XCTUnwrap(try entry(entryID).channels.first { $0.id == channelID },
                                    "\(entryID) has no channel \(channelID)")
        return channel.provider
    }

    private func version(_ text: String) throws -> VersionToken {
        try XCTUnwrap(VersionToken.parse(text), text)
    }

    // MARK: - TrueNAS (TASK-2026-00525)

    func testTrueNASResolvesTheNewestStableUnderEitherNamingScheme() async throws {
        let config = try provider("truenas-scale", "default")
        guard case .pageScrape(let url, _, _, _) = config else { return XCTFail("not a pageScrape entry") }
        let sha = String(repeating: "a", count: 64)
        let http = MockHTTPClient()
        http.stub(url.absoluteString, fixture: "truenas-index.html")
        http.stub(url.absoluteString + "TrueNAS-27/27.0.1/TrueNAS-27.0.1.iso.sha256",
                  text: "\(sha)  TrueNAS-27.0.1.iso\n")

        let release = try await PageScrapeProvider(http: http).fetchLatest(config: config)

        // 27.0.1, not the 27.0.0-RC.1, the 26 beta, a nightly or 25.10.9.
        XCTAssertEqual(release.version, try version("27.0.1"))
        XCTAssertEqual(release.fileName, "TrueNAS-27.0.1.iso")
        XCTAssertEqual(release.isoURL?.absoluteString,
                       url.absoluteString + "TrueNAS-27/27.0.1/TrueNAS-27.0.1.iso")
        XCTAssertEqual(release.sha256, sha)
    }

    func testTrueNASFallsBackToSCALENamesWhenNoNewNameExists() async throws {
        let config = try provider("truenas-scale", "default")
        guard case .pageScrape(let url, _, _, _) = config else { return XCTFail("not a pageScrape entry") }
        let scaleOnly = Fixtures.text("truenas-index.html")
            .split(separator: "\n").filter { !$0.contains("TrueNAS-27") }.joined(separator: "\n")
        let http = MockHTTPClient()
        http.stub(url.absoluteString, text: scaleOnly)

        let release = try await PageScrapeProvider(http: http).fetchLatest(config: config)

        XCTAssertEqual(release.version, try version("25.10.9"))
        XCTAssertEqual(release.fileName, "TrueNAS-SCALE-25.10.9.iso")
    }

    func testTrueNASPatternAcceptsBothNamesAndOrdersThem() throws {
        guard case .pageScrape(_, let pattern, _, _) = try provider("truenas-scale", "default") else {
            return XCTFail("not a pageScrape entry")
        }
        let matcher = try PatternMatcher(pattern)
        let captured = { (name: String) in matcher.capturedVersion(in: name) }

        XCTAssertEqual(captured("TrueNAS-SCALE-25.10.8.iso"), "25.10.8")
        XCTAssertEqual(captured("TrueNAS-27.0.0.iso"), "27.0.0")
        XCTAssertEqual(captured("TrueNAS-SCALE-24.10.2.4.iso"), "24.10.2.4")
        XCTAssertLessThan(try version("25.10.8"), try version("27.0.0"))
        XCTAssertLessThan(try version("27.0.0"), try version("27.0.1"))
        XCTAssertLessThan(try version("25.10.9"), try version("27.0.0"))

        // Pre-releases, nightlies and sidecar files are not releases.
        for name in ["TrueNAS-27.0.0-RC.1.iso", "TrueNAS-26.0.0-BETA.3.iso",
                     "TrueNAS-SCALE-25.10-RC.1.iso", "TrueNAS-26.0.0-MASTER+20260930-020149.iso",
                     "TrueNAS-27.0.1.iso.sha256", "TrueNAS-27.0.1.iso.gpg", "rootfs.mtree",
                     "TrueNAS-CORE-13.0.iso"] {
            XCTAssertNil(captured(name), name)
        }
    }

    /// Saved drives refer to the entry and channel by id.
    func testTrueNASKeepsItsEntryAndChannelIDs() throws {
        let truenas = try entry("truenas-scale")
        XCTAssertEqual(truenas.channels.map(\.id), ["default"])
        XCTAssertEqual(truenas.volumeLabelPattern, "^(?:TRUENAS|ISOIMAGE$)")
    }

    /// TASK-2026-00720: a flashed TrueNAS ISO is a hybrid image. Its ISO 9660
    /// volume id and its HFS+ volume are both "ISOIMAGE" and its EFI FAT
    /// partition is "NO NAME", so on macOS a flashed stick shows those two
    /// volumes and never one that starts with "TRUENAS".
    func testTrueNASRecognisesTheISOIMAGEVolumeOfAFlashedStick() throws {
        let truenas = try entry("truenas-scale")
        for labels in [["ISOIMAGE", "NO NAME"], ["NO NAME", "ISOIMAGE"], ["ISOIMAGE"]] {
            let match = try XCTUnwrap(VolumeLabelMatcher.match(labels: labels, entry: truenas,
                                                               channelID: "default"), "\(labels)")
            XCTAssertEqual(match.entryID, "truenas-scale")
            XCTAssertNil(match.version, "the label names no version")
        }
        let best = try XCTUnwrap(VolumeLabelMatcher.bestMatch(labels: ["ISOIMAGE", "NO NAME"],
                                                              in: try bundledCatalog()))
        XCTAssertEqual(best.entryID, "truenas-scale")
        // The old prefix still matches, so a label that did carry it keeps working.
        XCTAssertNotNil(VolumeLabelMatcher.match(label: "TRUENAS-27", entry: truenas))
    }

    /// The pattern claims "ISOIMAGE" exactly: a reformatted stick, an empty
    /// FAT volume and look-alikes stay unrecognised.
    func testTrueNASLabelPatternIsNotLooserThanISOIMAGE() throws {
        let truenas = try entry("truenas-scale")
        for label in ["UNTITLED", "NO NAME", "ISOIMAGE2", "MYISOIMAGE", "isoimage", "DT50"] {
            XCTAssertNil(VolumeLabelMatcher.match(label: label, entry: truenas), label)
        }
        XCTAssertNil(VolumeLabelMatcher.match(labels: ["UNTITLED", "NO NAME"], entry: truenas,
                                              channelID: "default"))
    }

    /// No other entry (or channel) claims "ISOIMAGE" or "NO NAME", so the
    /// matcher finds one entry and does not report ambiguity.
    func testNoOtherCatalogEntryClaimsISOIMAGEOrNoName() throws {
        let catalog = try bundledCatalog()
        for label in ["ISOIMAGE", "NO NAME"] {
            let claimants = VolumeLabelMatcher.matches(label: label, in: catalog).map(\.entryID)
            XCTAssertEqual(claimants, label == "ISOIMAGE" ? ["truenas-scale"] : [], label)
        }
    }

    // MARK: - NixOS (TASK-2026-00526)

    func testNixOSChannelsTrack26_11() throws {
        let nixos = try entry("nixos")
        XCTAssertEqual(nixos.channels.map(\.id), ["graphical", "minimal"])
        for channel in nixos.channels {
            guard case .staticURL(let url, let checksumURL, _) = channel.provider else {
                return XCTFail("\(channel.id) is not a staticURL entry")
            }
            let iso = "https://channels.nixos.org/nixos-26.11/latest-nixos-\(channel.id)-x86_64-linux.iso"
            XCTAssertEqual(url.absoluteString, iso, channel.id)
            XCTAssertEqual(checksumURL?.absoluteString, iso + ".sha256", channel.id)
        }
    }

    func testNixOSResolvesFrom26_11WithItsChecksum() async throws {
        let config = try provider("nixos", "graphical")
        guard case .staticURL(let url, let checksumURL, _) = config else { return XCTFail("not staticURL") }
        let sha = String(repeating: "b", count: 64)
        let http = MockHTTPClient()
        http.stubHead(url.absoluteString,
                      headers: ["Last-Modified": "Fri, 18 Dec 2026 01:20:00 GMT",
                                "Content-Length": "4010803200"])
        http.stub(try XCTUnwrap(checksumURL).absoluteString,
                  text: "\(sha)  nixos-graphical-26.11.2936.d33083e70a19-x86_64-linux.iso\n")

        let release = try await StaticURLProvider(http: http).fetchLatest(config: config)

        XCTAssertEqual(release.isoURL, url)
        XCTAssertEqual(release.sha256, sha)
        XCTAssertEqual(release.fileName, "latest-nixos-graphical-x86_64-linux.iso")
    }

    /// The channel move changes only URLs, so a stick holding a 26.05 file is
    /// still matched to its channel by name, and the app's own placement (which
    /// records the channel file's change date) is behind the 26.11 file.
    func testNixOS26_05FilesAreStillMatchedAndOffered26_11() throws {
        let catalog = try bundledCatalog()
        let nixos = try entry("nixos")
        for (fileName, channelID) in [
            ("latest-nixos-graphical-x86_64-linux.iso", "graphical"),
            ("nixos-graphical-26.05.7813.0dd31db7e6db-x86_64-linux.iso", "graphical"),
            ("latest-nixos-minimal-x86_64-linux.iso", "minimal"),
            ("nixos-minimal-26.05.7813.0dd31db7e6db-x86_64-linux.iso", "minimal"),
            ("nixos-graphical-26.11.2936.d33083e70a19-x86_64-linux.iso", "graphical"),
        ] {
            let detected = ISOContentMatcher.match(fileName: fileName, in: catalog)
            XCTAssertEqual(detected?.entryID, "nixos", fileName)
            XCTAssertEqual(detected?.channelID, channelID, fileName)
            XCTAssertEqual(ISOContentMatcher.matchingChannelIDs(fileName: fileName, entry: nixos),
                           [channelID], fileName)
        }

        // Reconcile: the drive keeps its 26.05 file against the 26.11 release.
        let graphical = try XCTUnwrap(nixos.channels.first { $0.id == "graphical" })
        let latestFile = "latest-nixos-graphical-x86_64-linux.iso"
        let oldDate = Date(timeIntervalSince1970: 1_797_500_000)   // 2026-12-17
        let newDate = Date(timeIntervalSince1970: 1_797_556_800)   // 2026-12-18
        let release = Release(version: .date(newDate, raw: "2026-12-18"), isoURL: nil,
                              fileName: latestFile, sha256: nil)
        let placed = InstalledISO(fileName: latestFile, version: .date(oldDate, raw: "2026-12-17"),
                                  placedByApp: true)
        let handPlaced = InstalledISO(fileName: "nixos-graphical-26.05.7813.0dd31db7e6db-x86_64-linux.iso",
                                      placedByApp: false)
        for installed in [placed, handPlaced] {
            let input = ReconcileInput(assignmentID: UUID(),
                                       fileNamePattern: graphical.provider.fileNamePattern,
                                       releaseFileName: release.fileName,
                                       releaseVersion: release.version, installed: installed)
            let result = DriveReconciler.reconcile(fileNames: [installed.fileName], assignments: [input])
            let outcome = try XCTUnwrap(result.outcome(for: input.assignmentID))
            XCTAssertEqual(outcome.change, .unchanged, installed.fileName)
            XCTAssertEqual(outcome.installed?.fileName, installed.fileName)
            XCTAssertTrue(result.unknownFiles.isEmpty, installed.fileName)
        }
        XCTAssertEqual(Staleness.evaluate(installed: placed, latest: release), .stale)
        // A hand-placed file carries no version (staticURL names hold none), as before.
        XCTAssertEqual(Staleness.evaluate(installed: handPlaced, latest: release), .unknown)
    }

    func testNixOS26_11VolumeLabelsMatchTheirChannels() throws {
        let nixos = try entry("nixos")
        let graphical = VolumeLabelMatcher.match(label: "nixos-graphical-26.11-x86_64", entry: nixos)
        XCTAssertEqual(graphical?.channelID, "graphical")
        let minimal = VolumeLabelMatcher.match(label: "nixos-minimal-26.11-x86_64", entry: nixos)
        XCTAssertEqual(minimal?.channelID, "minimal")
        // The 26.05 labels keep matching.
        XCTAssertEqual(VolumeLabelMatcher.match(label: "nixos-graphical-26.05-x86_64", entry: nixos)?.channelID,
                       "graphical")
    }

    // MARK: - Pop!_OS (TASK-2026-00527)

    private let popGenericFeed = """
    {"version":"26.04","url":"https://iso.example/26.04/amd64/generic/9/pop-os_26.04_amd64_generic_9.iso",
     "urgent":"false","size":3087007744,
     "sha_sum":"6be1bc1aec9a623d3c2ef766ef6a985eca24915b2f62f3cf4aff5c1032450e11",
     "channel":"generic","build":"9"}
    """

    private let popNvidiaFeed = """
    {"version":"26.04","url":"https://iso.example/26.04/amd64/nvidia/9/pop-os_26.04_amd64_nvidia_9.iso",
     "urgent":"false","size":3767500800,
     "sha_sum":"2c528d7ba2fdad3b1836b90fefc737a0299f814c1d3dc566937264973cf8f292",
     "channel":"nvidia","build":"9"}
    """

    func testPopOSFeedsPointAt26_04AndKeepTheirChannelIDs() throws {
        let pop = try entry("pop-os")
        XCTAssertEqual(pop.channels.map(\.id), ["intel", "nvidia"])
        XCTAssertEqual(pop.channels.map(\.name), ["Intel/AMD", "NVIDIA"])
        let urls = try pop.channels.map { channel -> String in
            guard case .jsonFeed(let url, _, _) = channel.provider else {
                throw XCTSkip("\(channel.id) is not a jsonFeed entry")
            }
            return url.absoluteString
        }
        XCTAssertEqual(urls, ["https://api.pop-os.org/builds/26.04/generic",
                              "https://api.pop-os.org/builds/26.04/nvidia"])
    }

    func testPopOSFeedsResolve26_04WithTheirChecksums() async throws {
        for (channelID, feed, fileName, sha) in [
            ("intel", popGenericFeed, "pop-os_26.04_amd64_generic_9.iso",
             "6be1bc1aec9a623d3c2ef766ef6a985eca24915b2f62f3cf4aff5c1032450e11"),
            ("nvidia", popNvidiaFeed, "pop-os_26.04_amd64_nvidia_9.iso",
             "2c528d7ba2fdad3b1836b90fefc737a0299f814c1d3dc566937264973cf8f292"),
        ] {
            let config = try provider("pop-os", channelID)
            guard case .jsonFeed(let url, _, _) = config else { return XCTFail("not jsonFeed") }
            let http = MockHTTPClient()
            http.stub(url.absoluteString, text: feed)

            let release = try await JSONFeedProvider(http: http).fetchLatest(config: config)

            XCTAssertEqual(release.version.numericComponents, [26, 4, 9], channelID)
            XCTAssertEqual(release.fileName, fileName, channelID)
            XCTAssertEqual(release.sha256, sha, channelID)
            XCTAssertTrue(release.isVerifiable, channelID)
        }
    }

    func testPopOSIntelPatternAcceptsIntelAndGenericNames() throws {
        let catalog = try bundledCatalog()
        let pop = try entry("pop-os")
        for (fileName, channelID) in [
            ("pop-os_22.04_amd64_intel_35.iso", "intel"),
            ("pop-os_24.04_amd64_intel_20.iso", "intel"),
            ("pop-os_26.04_amd64_generic_9.iso", "intel"),
            ("pop-os_24.04_amd64_nvidia_27.iso", "nvidia"),
            ("pop-os_26.04_amd64_nvidia_9.iso", "nvidia"),
        ] {
            let detected = ISOContentMatcher.match(fileName: fileName, in: catalog)
            XCTAssertEqual(detected?.entryID, "pop-os", fileName)
            XCTAssertEqual(detected?.channelID, channelID, fileName)
            XCTAssertEqual(ISOContentMatcher.matchingChannelIDs(fileName: fileName, entry: pop),
                           [channelID], fileName)
        }
        for fileName in ["pop-os_26.04_amd64_generic.iso", "pop-os_26.04_amd64_arm_9.iso"] {
            XCTAssertNil(ISOContentMatcher.match(fileName: fileName, in: catalog), fileName)
        }
    }

    /// A stick holding a 24.04 Intel ISO is still recognised and is behind 26.04.
    func testPopOS24_04IntelFileIsOfferedThe26_04GenericBuild() throws {
        let intel = try XCTUnwrap(try entry("pop-os").channels.first { $0.id == "intel" })
        let release = Release(version: try version("26.04.9"), isoURL: nil,
                              fileName: "pop-os_26.04_amd64_generic_9.iso", sha256: nil)
        let installed = InstalledISO(fileName: "pop-os_24.04_amd64_intel_20.iso",
                                     version: try version("24.04.20"), placedByApp: true)
        let input = ReconcileInput(assignmentID: UUID(),
                                   fileNamePattern: intel.provider.fileNamePattern,
                                   releaseFileName: release.fileName,
                                   releaseVersion: release.version, installed: installed)

        let result = DriveReconciler.reconcile(fileNames: [installed.fileName], assignments: [input])

        let outcome = try XCTUnwrap(result.outcome(for: input.assignmentID))
        XCTAssertEqual(outcome.change, .unchanged)
        XCTAssertEqual(outcome.installed?.fileName, "pop-os_24.04_amd64_intel_20.iso")
        XCTAssertTrue(result.unknownFiles.isEmpty)
        XCTAssertEqual(Staleness.evaluate(installed: outcome.installed, latest: release), .stale)
    }

    /// 26.04's primary and Joliet volume descriptors say `Pop_OS_26.04_amd64`
    /// (underscores); 22.04 and 24.04 said `Pop_OS 24.04 amd64` (spaces).
    func testPopOSVolumeLabelsMatchBeforeAndAfterTheRename() throws {
        let pop = try entry("pop-os")
        for label in ["Pop_OS_26.04_amd64", "Pop_OS_26.04_amd64_NVIDIA",
                      "Pop_OS 24.04 amd64", "Pop_OS 24.04 amd64 NVIDIA", "Pop_OS 22.04 amd64 Intel"] {
            XCTAssertEqual(VolumeLabelMatcher.match(label: label, entry: pop)?.entryID, "pop-os", label)
        }
        for label in ["Pop_OS 24.04 arm64", "Pop-OS_26.04_amd64", "Ubuntu 26.04 amd64"] {
            XCTAssertNil(VolumeLabelMatcher.match(label: label, entry: pop), label)
        }
    }
}
