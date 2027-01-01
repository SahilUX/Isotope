import XCTest
@testable import IsotopeCore

/// PRD F20: the download cache is size-capped with LRU eviction and hit-tested
/// by (URL, sha256). All policy lives in `CacheIndex`, so all of it is testable
/// without touching a filesystem.
final class CacheIndexTests: XCTestCase {
    private let epoch = Date(timeIntervalSince1970: 1_700_000_000)

    private func artifact(_ key: String, size: Int64, used: TimeInterval,
                          sha: String? = nil, url: String? = nil,
                          parent: String? = nil, version: String? = nil) -> CachedArtifact {
        CachedArtifact(key: key, fileName: "\(key).iso", sizeBytes: size, sha256: sha,
                       sourceURL: url.flatMap(URL.init(string:)), derivedFromKey: parent, version: version,
                       addedAt: epoch, lastUsedAt: epoch.addingTimeInterval(used))
    }

    // MARK: - Basics

    func testTotalBytesAndInsertReplacesSameKey() {
        var index = CacheIndex(capacityBytes: 0)
        index.insert(artifact("a", size: 100, used: 0))
        index.insert(artifact("b", size: 250, used: 1))
        XCTAssertEqual(index.totalBytes, 350)

        index.insert(artifact("a", size: 500, used: 2))
        XCTAssertEqual(index.artifacts.count, 2)
        XCTAssertEqual(index.totalBytes, 750)
    }

    func testTouchMovesArtifactToTheBackOfTheEvictionQueue() {
        var index = CacheIndex(capacityBytes: 0)
        index.insert(artifact("old", size: 200, used: 0))
        index.insert(artifact("new", size: 200, used: 10))
        index.touch(key: "old", at: epoch.addingTimeInterval(100))

        // "old" is now the more recently used of the two, so the cap takes "new".
        index.capacityBytes = 200
        XCTAssertEqual(index.evictBeyondCapacity().map(\.key), ["new"])
        XCTAssertNotNil(index.artifact(key: "old"))
    }

    func testTouchIgnoresUnknownKeys() {
        var index = CacheIndex()
        index.touch(key: "nope", at: epoch)
        XCTAssertTrue(index.isEmpty)
    }

    // MARK: - Eviction (LRU + cap)

    func testEvictsLeastRecentlyUsedUntilUnderCap() {
        var index = CacheIndex(capacityBytes: 0)
        index.insert(artifact("a", size: 400, used: 0))
        index.insert(artifact("b", size: 400, used: 10))
        index.insert(artifact("c", size: 400, used: 20))
        index.capacityBytes = 1000
        let evicted = index.insert(artifact("d", size: 400, used: 30))

        // 1600 > 1000 → drop the two oldest.
        XCTAssertEqual(evicted.map(\.key), ["a", "b"])
        XCTAssertEqual(index.artifacts.map(\.key).sorted(), ["c", "d"])
        XCTAssertLessThanOrEqual(index.totalBytes, index.capacityBytes)
    }

    func testFreshlyInsertedArtifactSurvivesEvenWhenItAloneExceedsTheCap() {
        var index = CacheIndex(capacityBytes: 0)
        index.insert(artifact("small", size: 100, used: 0))
        index.capacityBytes = 1000
        let evicted = index.insert(artifact("huge", size: 5000, used: 10))

        XCTAssertEqual(evicted.map(\.key), ["small"])
        XCTAssertEqual(index.artifacts.map(\.key), ["huge"])
    }

    func testProtectedArtifactsAreNeverEvicted() {
        var index = CacheIndex(capacityBytes: 0)
        index.insert(artifact("inuse", size: 400, used: 0))
        index.insert(artifact("idle", size: 400, used: 5))
        index.capacityBytes = 500
        let evicted = index.insert(artifact("new", size: 400, used: 10), protecting: ["inuse"])

        XCTAssertEqual(evicted.map(\.key), ["idle"])
        XCTAssertEqual(index.artifacts.map(\.key).sorted(), ["inuse", "new"])
        // Still over cap, because refusing to evict an in-flight copy is correct.
        XCTAssertGreaterThan(index.totalBytes, index.capacityBytes)
    }

    func testNonPositiveCapacityMeansUnlimited() {
        var index = CacheIndex(capacityBytes: 0)
        for i in 0..<5 { index.insert(artifact("k\(i)", size: 1_000_000, used: Double(i))) }
        XCTAssertEqual(index.artifacts.count, 5)
        XCTAssertTrue(index.evictBeyondCapacity().isEmpty)
    }

    func testEvictingAnArchiveAlsoEvictsItsExtractedISO() {
        var index = CacheIndex(capacityBytes: 0)
        index.insert(artifact("zip", size: 300, used: 0))
        index.insert(artifact("zip-iso", size: 300, used: 0, parent: "zip"))
        index.capacityBytes = 1000
        let evicted = index.insert(artifact("other", size: 900, used: 10))

        XCTAssertEqual(Set(evicted.map(\.key)), ["zip", "zip-iso"])
        XCTAssertEqual(index.artifacts.map(\.key), ["other"])
    }

    // MARK: - Lookup (PRD F20 cache hit)

    func testLookupMatchesByChecksumAcrossMirrors() {
        var index = CacheIndex()
        index.insert(artifact("a", size: 10, used: 0, sha: "ABCDEF", url: "https://mirror1/x.iso"))

        let hit = index.lookup(sourceURL: URL(string: "https://mirror2/x.iso"), sha256: "abcdef", version: "1")
        XCTAssertEqual(hit?.key, "a")
    }

    func testWithoutAChecksumTheAddressAndTheVersionMustMatch() {
        var index = CacheIndex()
        index.insert(artifact("a", size: 10, used: 0, url: "https://host/x.iso", version: "1"))
        index.insert(artifact("b", size: 10, used: 0, url: "https://host/x.iso", version: "2"))
        let url = URL(string: "https://host/x.iso")

        XCTAssertEqual(index.lookup(sourceURL: url, sha256: nil, version: "1")?.key, "a")
        XCTAssertEqual(index.lookup(sourceURL: url, sha256: nil, version: "2")?.key, "b")
        XCTAssertNil(index.lookup(sourceURL: url, sha256: nil, version: "3"))
        XCTAssertNil(index.lookup(sourceURL: url, sha256: nil, version: nil))
        XCTAssertNil(index.lookup(sourceURL: URL(string: "https://host/y.iso"), sha256: nil, version: "1"))
    }

    func testAnUncheckedFileNeverAnswersForAChecksum() {
        var index = CacheIndex()
        index.insert(artifact("a", size: 10, used: 0, url: "https://host/x.iso", version: "1"))
        XCTAssertNil(index.lookup(sourceURL: URL(string: "https://host/x.iso"), sha256: "aa", version: "1"))
    }

    func testACheckedFileAnswersForItsVersionWhenTheChecksumIsMissing() {
        var index = CacheIndex()
        index.insert(artifact("a", size: 10, used: 0, sha: "aa", url: "https://host/x.iso", version: "1"))
        let url = URL(string: "https://host/x.iso")
        XCTAssertEqual(index.lookup(sourceURL: url, sha256: nil, version: "1")?.key, "a")
        XCTAssertNil(index.lookup(sourceURL: url, sha256: nil, version: "2"))
    }

    func testLookupRejectsSameURLWithADifferentPublishedChecksum() {
        var index = CacheIndex()
        index.insert(artifact("stale", size: 10, used: 0, sha: "aaa", url: "https://host/latest.iso"))

        // The source republished the file: same URL, new hash — that is a miss.
        XCTAssertNil(index.lookup(sourceURL: URL(string: "https://host/latest.iso"), sha256: "bbb", version: "1"))
    }

    // MARK: - Removal

    func testRemoveDropsTheExtractedChildToo() {
        var index = CacheIndex(capacityBytes: 0)
        index.insert(artifact("zip", size: 10, used: 0))
        index.insert(artifact("zip-iso", size: 10, used: 0, parent: "zip"))

        XCTAssertEqual(index.remove(key: "zip").map(\.key), ["zip", "zip-iso"])
        XCTAssertTrue(index.isEmpty)
        XCTAssertEqual(index.remove(key: "zip"), [])
    }

    func testRemovingAnArchiveLeavesItsISOWhileACopyReadsIt() {
        var index = CacheIndex(capacityBytes: 0)
        index.insert(artifact("zip", size: 10, used: 0))
        index.insert(artifact("zip-iso", size: 10, used: 0, parent: "zip"))
        XCTAssertEqual(index.remove(key: "zip", protecting: ["zip-iso"]).map(\.key), ["zip"])
        XCTAssertEqual(index.artifacts.map(\.key), ["zip-iso"])
    }

    func testOnlyFilesNothingIdentifiesAreRemovedAsUnidentified() {
        var index = CacheIndex(capacityBytes: 0)
        index.insert(artifact("unknown", size: 1, used: 0, url: "https://host/x.iso"))
        index.insert(artifact("zip", size: 1, used: 0, url: "https://host/x.zip"))
        index.insert(artifact("zip-iso", size: 1, used: 0, parent: "zip"))
        index.insert(artifact("versioned", size: 1, used: 0, url: "https://host/x.zip", version: "1"))
        index.insert(artifact("versioned-iso", size: 1, used: 0, parent: "versioned"))
        index.insert(artifact("checked", size: 1, used: 0, sha: "aa"))
        index.insert(artifact("checked-iso", size: 1, used: 0, parent: "checked"))

        XCTAssertEqual(index.removeUnidentified().map(\.key), ["unknown", "zip", "zip-iso"])
        XCTAssertEqual(index.artifacts.map(\.key), ["versioned", "versioned-iso", "checked", "checked-iso"])
        XCTAssertEqual(index.removeUnidentified(), [])
    }

    // MARK: - Other builds' indexes

    /// As 0.2.27 wrote it.
    func testAnIndexFromBeforeTheVersionLoads() throws {
        let earlier = Data("""
        {"artifacts":[{"addedAt":"2026-12-01T10:00:00Z","fileName":"url-1-x.iso","key":"url-1",
          "lastUsedAt":"2026-12-02T10:00:00Z","sizeBytes":9,"sourceURL":"https://host/x.iso"},
         {"addedAt":"2026-12-01T10:00:00Z","fileName":"sha256-aa-y.iso","key":"sha256-aa",
          "lastUsedAt":"2026-12-02T10:00:00Z","sha256":"aa","sizeBytes":7,"sourceURL":"https://host/y.iso"}],
         "capacityBytes":4096}
        """.utf8)
        let index = try JSONStore.loadJSON(CacheIndex.self, from: earlier)
        XCTAssertEqual(index.artifacts.map(\.version), [nil, nil])
        XCTAssertEqual(index.lookup(sourceURL: nil, sha256: "AA", version: "1")?.key, "sha256-aa")
        XCTAssertNil(index.lookup(sourceURL: URL(string: "https://host/x.iso"), sha256: nil, version: "1"))
    }

    func testAnIndexWithVersionsLoadsInTheBuildBeforeThem() throws {
        /// The fields of 0.2.27.
        struct EarlierIndex: Decodable {
            struct Artifact: Decodable {
                var key: String, fileName: String, sizeBytes: Int64
                var sha256: String?, sourceURL: URL?, derivedFromKey: String?
                var addedAt: Date, lastUsedAt: Date
            }
            var capacityBytes: Int64
            var artifacts: [Artifact]
        }
        var index = CacheIndex(capacityBytes: 4096)
        index.insert(artifact("url-1", size: 9, used: 0, url: "https://host/x.iso", version: "1"))
        let data = try JSONStore.makeEncoder().encode(index)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains(#""version" : "1""#))

        let earlier = try JSONStore.loadJSON(EarlierIndex.self, from: data)
        XCTAssertEqual(earlier.artifacts.map(\.key), ["url-1"])
        XCTAssertEqual(earlier.artifacts.first?.sourceURL, URL(string: "https://host/x.iso"))
    }

    func testClearReturnsEverythingButKeepsProtectedEntries() {
        var index = CacheIndex(capacityBytes: 0)
        index.insert(artifact("a", size: 10, used: 0))
        index.insert(artifact("b", size: 10, used: 0))

        let cleared = index.clear(protecting: ["b"])
        XCTAssertEqual(cleared.map(\.key), ["a"])
        XCTAssertEqual(index.artifacts.map(\.key), ["b"])
    }

    func testRoundTripsThroughJSON() throws {
        var index = CacheIndex(capacityBytes: 4096)
        index.insert(artifact("a", size: 10, used: 0, sha: "abc", url: "https://host/a.iso", version: "1"))
        let data = try JSONStore.makeEncoder().encode(index)
        let decoded = try JSONStore.makeDecoder().decode(CacheIndex.self, from: data)
        XCTAssertEqual(decoded, index)
    }
}
