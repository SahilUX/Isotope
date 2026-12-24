import IsotopeCore
import XCTest
@testable import Isotope

/// Without a checksum, one address can serve another release later. What was
/// downloaded from it counts only for the version it was downloaded for (PRD F20).
final class CacheVersionTests: XCTestCase {
    private let mb: Int64 = 1 << 20
    private let name = "latest.iso"
    /// The checksum of what `ScriptedTransport` delivers.
    private let sha = "e0e4548df88a35d5854d052281c5deedad16f286f82cb2c23f2f9dea494834ac"
    private var root: URL!
    private var locations: CacheLocations!
    private var transport: ScriptedTransport!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("IsotopeCacheVersionTests-\(UUID().uuidString)")
        locations = CacheLocations(root: root)
        try locations.ensureDirectoriesExist()
        transport = ScriptedTransport(folder: root)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeManager() -> DownloadManager {
        DownloadManager(cache: ISOCache(locations: locations), locations: locations,
                        hashing: CryptoKitHashing(), transport: transport,
                        reconnectWait: { _ in }, probesMirrors: false)
    }

    private func request(version: String, sha256: String? = nil) -> ISORequest {
        ISORequest(sourceURL: URL(string: "https://origin.test/\(name)")!, fileName: name, sha256: sha256,
                   context: DownloadContext(driveID: UUID(), driveName: "VENTOY", entryID: "a",
                                            channelID: "main", assignmentID: UUID(), version: version))
    }

    private func files(in folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }

    /// Downloads `iso` and leaves it cached, as an update does whose copy failed.
    @discardableResult
    private func download(_ iso: ISORequest, with manager: DownloadManager) async throws -> LocalISO {
        let local = try await manager.ensureLocalISO(iso) { _, _ in }
        await manager.endUse(cacheKey: local.cacheKey, discard: false)
        return local
    }

    // MARK: - In the cache

    func testANewReleaseAtTheSameAddressIsNotServedTheOldOnesFile() async throws {
        transport.script(name, [.deliver, .deliver])
        let manager = makeManager()
        try await download(request(version: "1"), with: manager)

        try await download(request(version: "2"), with: manager)

        XCTAssertEqual(transport.starts(name).count, 2, "version 2 was never downloaded")
    }

    func testTheSameReleaseStillComesFromTheCacheAfterARelaunch() async throws {
        transport.script(name, [.deliver])
        try await download(request(version: "1"), with: makeManager())
        try await download(request(version: "1"), with: makeManager())
        XCTAssertEqual(transport.starts(name).count, 1)
    }

    func testWithAChecksumTheVersionDoesNotMatter() async throws {
        transport.script(name, [.deliver])
        let manager = makeManager()
        let first = try await download(request(version: "1", sha256: sha), with: manager)
        let second = try await download(request(version: "2", sha256: sha), with: manager)
        XCTAssertEqual(first.cacheKey, "sha256-\(sha)")
        XCTAssertEqual(second.cacheKey, first.cacheKey)
        XCTAssertEqual(transport.starts(name).count, 1)
    }

    /// The bytes were never checked, so a checksum published since must be.
    func testAnUncheckedFileIsNotUsedOnceAChecksumIsPublished() async throws {
        transport.script(name, [.deliver, .deliver])
        let manager = makeManager()
        try await download(request(version: "1"), with: manager)
        try await download(request(version: "1", sha256: sha), with: manager)
        XCTAssertEqual(transport.starts(name).count, 2)
    }

    // MARK: - While downloading

    func testANewReleaseDoesNotJoinTheOldOnesRunningDownload() async throws {
        transport.script(name, [.hold(at: mb), .deliver])
        let manager = makeManager()
        let old = request(version: "1"), new = request(version: "2")
        let oldRun = Task { try await manager.ensureLocalISO(old) { _, _ in } }
        await waitUntil { self.transport.starts(self.name).count == 1 }

        let newRun = Task { try await manager.ensureLocalISO(new) { _, _ in } }
        await waitUntil { self.transport.starts(self.name).count == 2 }

        // Cancelling one leaves the other's file alone.
        await manager.cancel(cacheKey: old.cacheKey)
        _ = await oldRun.result
        let local = try await newRun.value
        XCTAssertTrue(FileManager.default.fileExists(atPath: local.url.path))
        await manager.endUse(cacheKey: local.cacheKey)
    }

    func testTwoReleasesOfOneAddressPauseApart() async throws {
        transport.script(name, [.hold(at: mb), .hold(at: 2 * mb)])
        let manager = makeManager()
        let old = request(version: "1"), new = request(version: "2")
        let oldRun = Task { try await manager.ensureLocalISO(old) { _, _ in } }
        await waitUntil { self.transport.starts(self.name).count == 1 }
        let oldPaused = await manager.pause(cacheKey: old.cacheKey)
        XCTAssertTrue(oldPaused)
        let newRun = Task { try await manager.ensureLocalISO(new) { _, _ in } }
        await waitUntil { self.transport.starts(self.name).count == 2 }
        let newPaused = await manager.pause(cacheKey: new.cacheKey)
        XCTAssertTrue(newPaused)

        await waitUntil { (try? self.files(in: self.locations.resume))?.filter { $0.hasSuffix(".resume") }.count == 2 }

        await manager.cancel(cacheKey: new.cacheKey)
        _ = await newRun.result
        XCTAssertEqual(try files(in: locations.resume).filter { $0.hasSuffix(".resume") }, ["\(old.cacheKey).resume"])
        await manager.cancel(cacheKey: old.cacheKey)
        _ = await oldRun.result
    }

    /// The part of the old release can't be used any more.
    func testStartingANewReleaseDropsWhatWasKeptOfTheOldOne() async throws {
        transport.script(name, [.lose(at: 40 * mb, code: NSURLErrorCannotWriteToFile), .deliver])
        let manager = makeManager()
        _ = try? await manager.ensureLocalISO(request(version: "1")) { _, _ in }
        let offers = await manager.resumableDownloads()
        XCTAssertEqual(offers.map(\.confirmedVersion), ["1"])

        try await download(request(version: "2"), with: manager)

        let left = await makeManager().resumableDownloads()
        XCTAssertTrue(left.isEmpty)
        XCTAssertEqual(try files(in: locations.resume), ["interrupted.json"])
        XCTAssertEqual(transport.starts(name), ["origin.test", "origin.test"])
    }

    // MARK: - From an earlier build

    /// As 0.2.27 wrote it: no versions, and keys made from the address alone.
    private func writeEarlierIndex() throws {
        try Data("unchecked".utf8).write(to: locations.isos.appendingPathComponent("url-1-latest.iso"))
        try Data("zip".utf8).write(to: locations.isos.appendingPathComponent("url-2-mt.iso.zip"))
        try Data("unpacked".utf8).write(to: locations.isos.appendingPathComponent("url-2-iso-mt.iso"))
        try Data("iso".utf8).write(to: locations.isos.appendingPathComponent("sha256-\(sha)-latest.iso"))
        try Data("""
        {"artifacts":[
          {"addedAt":"2026-12-01T10:00:00Z","fileName":"url-1-latest.iso","key":"url-1",
           "lastUsedAt":"2026-12-01T10:00:00Z","sizeBytes":9,"sourceURL":"https://origin.test/latest.iso"},
          {"addedAt":"2026-12-01T10:00:00Z","fileName":"url-2-mt.iso.zip","key":"url-2",
           "lastUsedAt":"2026-12-01T10:00:00Z","sizeBytes":3,"sourceURL":"https://origin.test/mt.iso.zip"},
          {"addedAt":"2026-12-01T10:00:00Z","derivedFromKey":"url-2","fileName":"url-2-iso-mt.iso",
           "key":"url-2-iso","lastUsedAt":"2026-12-01T10:00:00Z","sizeBytes":8},
          {"addedAt":"2026-12-01T10:00:00Z","fileName":"sha256-\(sha)-latest.iso","key":"sha256-\(sha)",
           "lastUsedAt":"2026-12-01T10:00:00Z","sha256":"\(sha)","sizeBytes":3,
           "sourceURL":"https://origin.test/latest.iso"}
        ],"capacityBytes":21474836480}
        """.utf8).write(to: locations.index)
    }

    func testAnEarlierBuildsUncheckedFilesAreReclaimedAndItsCheckedOnesUsed() async throws {
        try writeEarlierIndex()
        transport.script(name, [.deliver])
        let manager = makeManager()

        XCTAssertEqual(try files(in: locations.isos), ["sha256-\(sha)-latest.iso"])
        try await download(request(version: "1", sha256: sha), with: manager)
        XCTAssertEqual(transport.starts(name).count, 0, "a checked file stays valid")
        try await download(request(version: "1"), with: manager)
        XCTAssertEqual(transport.starts(name).count, 1, "nothing says which version was cached")
    }

    /// Its key was made from the address alone, but it says which version it is.
    func testAnEarlierBuildsUnfinishedDownloadGoesOnForItsVersion() async throws {
        let url = URL(string: "https://origin.test/\(name)")!
        let earlierKey = DownloadArtifact.cacheKey(sha256: nil, sourceURL: url, fileName: name)
        try JSONStore.save([InterruptedDownload(id: earlierKey, sourceURL: url, fileName: name,
                                                bytesDownloaded: 40 * mb, confirmedVersion: "1")],
                           to: locations.resumeManifest)
        try Data("\(name)|\(40 * mb)".utf8)
            .write(to: locations.resume.appendingPathComponent("\(earlierKey).resume"))
        transport.script(name, [.deliver])

        let manager = makeManager()
        let offers = await manager.resumableDownloads()
        XCTAssertEqual(offers.map(\.id), [request(version: "1").cacheKey])
        // A second launch finds the same offer.
        let again = await makeManager().resumableDownloads()
        XCTAssertEqual(again, offers)

        try await download(request(version: "1"), with: manager)
        XCTAssertEqual(transport.starts(name), ["resume \(40 * mb)"])
        XCTAssertEqual(try files(in: locations.resume), ["interrupted.json"])
    }

    // MARK: - One key everywhere

    func testTheEnginesKeyIsTheDownloadsKey() throws {
        for (version, checksum) in [("1", nil), ("2", nil), ("2", sha)] {
            let release = Release(version: try XCTUnwrap(.parse(version)),
                                  isoURL: URL(string: "https://origin.test/\(name)"), fileName: name,
                                  sha256: checksum)
            XCTAssertEqual(UpdateEngine.cacheKey(for: release),
                           request(version: version, sha256: checksum).cacheKey)
        }
    }
}
