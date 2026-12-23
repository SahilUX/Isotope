import XCTest
@testable import IsotopeCore

/// PRD F86.
final class ResumeCheckTests: XCTestCase {
    private let confirmed = ConfirmedUpdate(cacheKey: "key", hasChecksum: true, version: "2",
                                            installedFileName: "old.iso", keepsOldVersions: false,
                                            isoFolder: "ISOs")

    private func outcome(_ confirmed: ConfirmedUpdate?, now change: (inout ConfirmedUpdate) -> Void = { _ in })
        -> ResumeCheck.Outcome {
        var update = self.confirmed
        change(&update)
        return ResumeCheck.outcome(confirmed: confirmed, current: .init(update: update))
    }

    func testTheSameUpdateGoesAhead() {
        XCTAssertEqual(outcome(confirmed), .goAhead)
        XCTAssertEqual(outcome(confirmed) { $0.installedFileName = "OLD.iso" }, .goAhead)
    }

    /// The choice belongs to the confirmation; nothing on the drive repeats it.
    func testTheKeepAsPinnedChoiceIsNotAChange() {
        var keeping = confirmed
        keeping.keepsReplacedAsPinned = true
        XCTAssertEqual(outcome(keeping), .goAhead)
        XCTAssertNil(keeping.replacesFileName)
        XCTAssertEqual(confirmed.replacesFileName, "old.iso")
    }

    func testEachChangeHasToBeConfirmed() {
        XCTAssertEqual(outcome(nil), .confirm(.notRecorded))
        XCTAssertEqual(outcome(confirmed) { $0.cacheKey = "newer" }, .confirm(.release))
        XCTAssertEqual(outcome(confirmed) { $0.installedFileName = "other.iso" }, .confirm(.installedISO))
        XCTAssertEqual(outcome(confirmed) { $0.installedFileName = nil }, .confirm(.installedISO))
        XCTAssertEqual(outcome(confirmed) { $0.keepsOldVersions = true }, .confirm(.driveSettings))
        XCTAssertEqual(outcome(confirmed) { $0.isoFolder = "" }, .confirm(.driveSettings))
    }

    func testWithoutAChecksumTheVersionHasToMatchToo() {
        XCTAssertEqual(outcome(confirmed) { $0.version = "3" }, .goAhead, "the checksum is the file")
        var unverified = confirmed
        unverified.hasChecksum = false
        XCTAssertEqual(outcome(unverified), .goAhead)
        XCTAssertEqual(outcome(unverified) { $0.version = "3" }, .confirm(.release))
    }

    func testAFileThatWasNotConfirmedHasToBe() {
        XCTAssertEqual(ResumeCheck.outcome(confirmed: confirmed,
                                           current: .init(newNameHolder: .tracked, update: confirmed)),
                       .confirm(.newNameTaken))
    }

    func testWhatAConfirmationCannotSolveIsUnavailable() {
        func outcome(_ change: (inout ResumeCheck.Current) -> Void) -> ResumeCheck.Outcome {
            var current = ResumeCheck.Current(update: confirmed)
            change(&current)
            return ResumeCheck.outcome(confirmed: confirmed, current: current)
        }
        XCTAssertEqual(ResumeCheck.outcome(confirmed: confirmed, current: nil), .unavailable(.notRegistered))
        XCTAssertEqual(outcome { $0.isFlashed = true }, .unavailable(.flashedDrive))
        XCTAssertEqual(outcome { $0.isPinned = true }, .unavailable(.pinned))
        XCTAssertEqual(outcome { $0.needsManualDownload = true }, .unavailable(.manualDownload))
        XCTAssertEqual(outcome { $0.update = nil }, .unavailable(.noRelease))
        XCTAssertEqual(outcome { $0.isConnected = false }, .unavailable(.disconnected))
        XCTAssertEqual(outcome { $0.isReadOnly = true }, .unavailable(.readOnly))
        XCTAssertEqual(outcome { $0.newNameHolder = .keptAsIs }, .unavailable(.newNameKeptAsIs))
    }
}
