import XCTest
@testable import IsotopeCore

/// PRD F83: when a second ISO for a drive may download before the first is on it.
final class DownloadAheadTests: XCTestCase {
    private let gb: Int64 = 1024 * 1024 * 1024
    private let driveA = UUID()
    private let driveB = UUID()

    private func plan(_ drive: UUID, _ key: String?, gigabytes: Int64?, onDisk: Bool = false) -> DownloadAhead.Plan {
        DownloadAhead.Plan(driveID: drive, cacheKey: key,
                           footprintBytes: gigabytes.map { $0 * gb }, isOnDisk: onDisk)
    }

    private func room(cache: Int64 = 20, free: Int64 = 100) -> DownloadAhead.Room {
        DownloadAhead.Room(cacheCapacityBytes: cache * gb, freeBytes: free * gb)
    }

    func testTheFirstDownloadOnADriveAlwaysStarts() {
        // Larger than the cache and the disk, of unknown size, without a link,
        // and with the room unknown: all of these ran before F83.
        XCTAssertTrue(DownloadAhead.mayStart(plan(driveA, "a", gigabytes: 500), alongside: [],
                                             room: room(cache: 5, free: 1)))
        XCTAssertTrue(DownloadAhead.mayStart(plan(driveA, "a", gigabytes: nil), alongside: [], room: nil))
        XCTAssertTrue(DownloadAhead.mayStart(plan(driveA, nil, gigabytes: nil), alongside: [], room: nil))
        // Another drive's work does not hold it back.
        XCTAssertTrue(DownloadAhead.mayStart(plan(driveA, "a", gigabytes: 5),
                                             alongside: [plan(driveB, "b", gigabytes: 19)],
                                             room: room(free: 1)))
    }

    func testASecondDownloadStartsWhenBothFit() {
        let first = plan(driveA, "a", gigabytes: 5)
        XCTAssertTrue(DownloadAhead.mayStart(plan(driveA, "b", gigabytes: 5), alongside: [first], room: room()))
        XCTAssertFalse(DownloadAhead.mayStart(plan(driveA, "b", gigabytes: 5), alongside: [first], room: nil))
    }

    func testTheCacheLimitCountsEveryAdmittedISO() {
        let admitted = [plan(driveA, "a", gigabytes: 8), plan(driveB, "b", gigabytes: 8, onDisk: true)]
        XCTAssertTrue(DownloadAhead.mayStart(plan(driveA, "c", gigabytes: 4), alongside: admitted, room: room()))
        XCTAssertFalse(DownloadAhead.mayStart(plan(driveA, "c", gigabytes: 5), alongside: admitted, room: room()))
        // Zero is "No limit" in Settings.
        XCTAssertTrue(DownloadAhead.mayStart(plan(driveA, "c", gigabytes: 5), alongside: admitted,
                                             room: room(cache: 0)))
    }

    func testFreeSpaceKeepsItsMarginAndSkipsFinishedDownloads() {
        let candidate = plan(driveA, "b", gigabytes: 5)
        // 5 + 5 to write, and 2 GB that are never used.
        XCTAssertTrue(DownloadAhead.mayStart(candidate, alongside: [plan(driveA, "a", gigabytes: 5)],
                                             room: room(free: 12)))
        XCTAssertFalse(DownloadAhead.mayStart(candidate, alongside: [plan(driveA, "a", gigabytes: 5)],
                                              room: room(free: 11)))
        // The first is finished, so the free space already lacks its bytes.
        XCTAssertTrue(DownloadAhead.mayStart(candidate, alongside: [plan(driveA, "a", gigabytes: 5, onDisk: true)],
                                             room: room(free: 7)))
        XCTAssertFalse(DownloadAhead.mayStart(candidate, alongside: [plan(driveA, "a", gigabytes: 5, onDisk: true)],
                                              room: room(free: 0)))
    }

    func testAnUnknownSizeNeverGoesAhead() {
        XCTAssertFalse(DownloadAhead.mayStart(plan(driveA, "b", gigabytes: nil),
                                              alongside: [plan(driveA, "a", gigabytes: 1)], room: room()))
        // Nor does anything go ahead while an unknown one is being downloaded.
        XCTAssertFalse(DownloadAhead.mayStart(plan(driveA, "b", gigabytes: 1),
                                              alongside: [plan(driveA, "a", gigabytes: nil)], room: room()))
        XCTAssertFalse(DownloadAhead.mayStart(plan(driveA, "c", gigabytes: 1),
                                              alongside: [plan(driveA, "a", gigabytes: 1),
                                                          plan(driveB, nil, gigabytes: nil)], room: room()))
    }

    func testOneDriveNeverDownloadsTheSameFileTwiceAtOnce() {
        XCTAssertFalse(DownloadAhead.mayStart(plan(driveA, "a", gigabytes: 1),
                                              alongside: [plan(driveA, "a", gigabytes: 1)], room: room()))
    }

    func testAnISOSharedByTwoDrivesIsCountedOnce() {
        let admitted = [plan(driveA, "a", gigabytes: 6), plan(driveB, "shared", gigabytes: 6)]
        // 6 + 6, not 6 + 6 + 6.
        XCTAssertTrue(DownloadAhead.mayStart(plan(driveA, "shared", gigabytes: 6), alongside: admitted,
                                             room: room(cache: 12, free: 14)))
        // The copy that finished knows the size and needs no more disk.
        let finished = [plan(driveA, "a", gigabytes: 6), plan(driveB, "shared", gigabytes: 6, onDisk: true)]
        XCTAssertTrue(DownloadAhead.mayStart(plan(driveA, "shared", gigabytes: nil), alongside: finished,
                                             room: room(cache: 12, free: 8)))
    }

    func testAnArchiveNeedsRoomForItselfAndTheISOInside() {
        XCTAssertEqual(DownloadAhead.footprint(fileName: "a.iso", publishedBytes: 100), 100)
        XCTAssertEqual(DownloadAhead.footprint(fileName: "a.iso.zip", publishedBytes: 100), 1_100)
        XCTAssertNil(DownloadAhead.footprint(fileName: "a.iso", publishedBytes: nil))
        XCTAssertNil(DownloadAhead.footprint(fileName: "a.iso", publishedBytes: 0))
        XCTAssertNil(DownloadAhead.footprint(fileName: "a.iso.zip", publishedBytes: .max))
    }

    func testAbsurdSizesWaitInsteadOfOverflowing() {
        let huge = DownloadAhead.Plan(driveID: driveA, cacheKey: "a", footprintBytes: .max)
        let another = DownloadAhead.Plan(driveID: driveA, cacheKey: "b", footprintBytes: .max)
        XCTAssertFalse(DownloadAhead.mayStart(another, alongside: [huge],
                                              room: DownloadAhead.Room(cacheCapacityBytes: 0, freeBytes: .max)))
    }
}
