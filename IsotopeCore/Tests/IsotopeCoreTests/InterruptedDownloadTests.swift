import XCTest
@testable import IsotopeCore

final class InterruptedDownloadTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("IsotopeCoreTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func record(startedFrom: URL?) -> InterruptedDownload {
        InterruptedDownload(id: "abc", sourceURL: URL(string: "https://origin.test/a.iso")!,
                            fileName: "a.iso", bytesDownloaded: 10,
                            interruptedAt: Date(timeIntervalSince1970: 1_700_000_000),
                            wasPaused: true, startedFromURL: startedFrom,
                            installedFileName: "old.iso", replacesFileName: "old.iso", confirmedVersion: "2",
                            keepsOldVersions: false, keepsReplacedAsPinned: false, isoFolder: "")
    }

    func testStartedFromURLRoundTrips() throws {
        let original = record(startedFrom: URL(string: "https://fast.test/pub/a.iso")!)
        let url = directory.appendingPathComponent("resume.json")
        try JSONStore.save([original], to: url)
        XCTAssertEqual(try JSONStore.load([InterruptedDownload].self, from: url), [original])
        XCTAssertEqual(original.confirmed,
                       ConfirmedUpdate(cacheKey: "abc", hasChecksum: false, version: "2",
                                       installedFileName: "old.iso", keepsOldVersions: false, isoFolder: ""))
    }

    /// A manifest as an earlier build wrote it: such a record can't prove what
    /// was confirmed.
    func testARecordFromAnEarlierBuildLoadsWithoutAConfirmation() throws {
        let url = directory.appendingPathComponent("resume.json")
        try JSONStore.save([record(startedFrom: nil)], to: url)
        var objects = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url))
                                    as? [[String: Any]])
        for key in ["installedFileName", "replacesFileName", "confirmedVersion", "keepsOldVersions",
                    "keepsReplacedAsPinned", "isoFolder"] {
            XCTAssertNotNil(objects[0].removeValue(forKey: key), key)
        }
        try JSONSerialization.data(withJSONObject: objects).write(to: url)

        let loaded = try XCTUnwrap(JSONStore.load([InterruptedDownload].self, from: url))
        XCTAssertEqual(loaded.map(\.bytesDownloaded), [10])
        XCTAssertNil(loaded[0].confirmed)
    }

    /// What builds without the confirmed file names wrote.
    func testManifestWithoutTheConfirmedNamesLoadsAndNamesNothingToDelete() throws {
        let url = directory.appendingPathComponent("resume.json")
        try JSONStore.save([record(startedFrom: nil)], to: url)
        var objects = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url))
                                    as? [[String: Any]])
        XCTAssertNotNil(objects[0].removeValue(forKey: "installedFileName"))
        XCTAssertNotNil(objects[0].removeValue(forKey: "replacesFileName"))
        try JSONSerialization.data(withJSONObject: objects).write(to: url)

        let loaded = try XCTUnwrap(JSONStore.load([InterruptedDownload].self, from: url))
        XCTAssertEqual(loaded.map(\.id), ["abc"])
        XCTAssertNil(loaded[0].installedFileName)
        XCTAssertNil(loaded[0].replacesFileName)
    }

    func testManifestWrittenBeforeTheFieldExistedStillLoads() throws {
        let url = directory.appendingPathComponent("resume.json")
        try JSONStore.save([record(startedFrom: URL(string: "https://fast.test/pub/a.iso")!)], to: url)
        // Strip the key to get what 0.2.14 and earlier wrote.
        var objects = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url))
                                    as? [[String: Any]])
        objects[0].removeValue(forKey: "startedFromURL")
        XCTAssertNil(objects[0]["startedFromURL"])
        try JSONSerialization.data(withJSONObject: objects).write(to: url)

        let loaded = try XCTUnwrap(JSONStore.load([InterruptedDownload].self, from: url))
        XCTAssertEqual(loaded.count, 1)
        XCTAssertNil(loaded[0].startedFromURL)
        XCTAssertEqual(loaded[0].id, "abc")
    }

    // MARK: - Keys

    func testOnlyARecordWithAVersionAndNoChecksumGetsANewKey() {
        var download = record(startedFrom: nil)
        let earlierKey = DownloadArtifact.cacheKey(sha256: nil, sourceURL: download.sourceURL, fileName: "a.iso")
        download.id = earlierKey
        XCTAssertEqual(download.currentID, DownloadArtifact.cacheKey(
            sha256: nil, sourceURL: download.sourceURL, fileName: "a.iso", version: "2"))
        XCTAssertNotEqual(download.currentID, earlierKey)

        download.confirmedVersion = nil
        XCTAssertEqual(download.currentID, earlierKey)
        download.confirmedVersion = "2"
        download.sha256 = "aa"
        download.id = "sha256-aa"
        XCTAssertEqual(download.currentID, "sha256-aa")
    }

    func testAnotherVersionAtTheSameAddressSupersedesADownloadWithoutAChecksum() {
        var download = record(startedFrom: nil)
        func isSuperseded(by version: String, at address: String = "https://origin.test/a.iso") -> Bool {
            download.isSuperseded(bySourceURL: URL(string: address)!, fileName: "a.iso", version: version)
        }
        XCTAssertFalse(isSuperseded(by: "2"))
        XCTAssertTrue(isSuperseded(by: "3"))
        XCTAssertFalse(isSuperseded(by: "3", at: "https://origin.test/b.iso"))
        download.confirmedVersion = nil
        XCTAssertTrue(isSuperseded(by: "2"))
        download.sha256 = "aa"
        XCTAssertFalse(isSuperseded(by: "3"))
    }
}
