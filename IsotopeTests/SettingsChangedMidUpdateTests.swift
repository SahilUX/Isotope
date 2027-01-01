import IsotopeCore
import XCTest
@testable import Isotope

/// What the user changes on a drive after confirming an update counts, whenever
/// it is changed. The one exception: once the old ISO had to be deleted to make
/// room, the new one is placed, so that the drive is not left with neither.
@MainActor
final class SettingsChangedMidUpdateTests: XCTestCase {
    private enum Moment: CaseIterable { case download, waiting, copying }

    private var fixture: MidUpdateDrive!

    override func setUp() async throws { fixture = try await MidUpdateDrive() }

    override func tearDown() async throws { fixture.tearDown() }

    private var old: Int { MidUpdateDrive.isoSize }

    /// Updates `a` to `a-2.iso` and calls `change` at `moment`. `z` is added
    /// first where `a` has to wait for its turn. `tight` leaves no room for the
    /// new ISO beside the old one.
    private func update(old name: String = "a-1.iso", changedDuring moment: Moment, tight: Bool = false,
                        keepingOldAsPinned: Bool = false,
                        _ change: @escaping (MidUpdateDrive, UUID) throws -> Void) async throws -> UUID {
        fixture.tearDown()
        fixture = try await MidUpdateDrive()
        let a = try fixture.track("a", old: name, size: old)
        let provider = fixture.provider
        if tight {
            let others = moment == .waiting ? MidUpdateDrive.isoSize : 0
            fixture.writer.volumeCapacity = Int64(old + others + 16 * 1024)
        }
        switch moment {
        case .download:
            await fixture.confirm(a, keepingOldAsPinned: keepingOldAsPinned)
            await waitUntil { provider.hasStarted("a-2.iso") }
            try change(fixture, a)
            provider.download("a-2.iso").open()
        case .waiting:
            let z = try fixture.track("z")
            let gate = provider.holdDrive(after: "z-2.iso")
            provider.download("z-2.iso").open()
            await fixture.confirm(z)
            await waitUntil { gate.waiting == 1 }
            provider.download("a-2.iso").open()
            await fixture.confirm(a, keepingOldAsPinned: keepingOldAsPinned)
            await waitUntil { self.fixture.operation(a)?.phase == .waitingForDrive }
            try change(fixture, a)
            gate.open()
        case .copying:
            await fixture.confirm(a, keepingOldAsPinned: keepingOldAsPinned)
            let fixture = fixture!
            provider.download("a-2.iso").open()
            try await fixture.whileCopying(a) { try change(fixture, a) }
        }
        await fixture.finish()
        XCTAssertEqual(provider.unbalancedHolds, [:])
        XCTAssertEqual(fixture.writer.accessBalance, 0)
        return a
    }

    /// The files of `a`, without those of the update that went first.
    private func files(in folder: String = "") throws -> [String] {
        try fixture.files(in: folder).filter { !$0.hasPrefix("z") }
    }

    private func assertFailed(_ assignmentID: UUID, saying text: String, _ label: String,
                              file: StaticString = #filePath, line: UInt = #line) {
        let message = fixture.operation(assignmentID)?.errorMessage ?? "no error"
        XCTAssertTrue(message.contains(text), "\(label): \(message)", file: file, line: line)
    }

    private func assertCompleted(_ assignmentID: UUID, _ label: String,
                                 file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(fixture.operation(assignmentID)?.phase, .completed, label, file: file, line: line)
    }

    /// Runs `body` at every moment, with and without room for both ISOs. The
    /// old ISO is already gone where the drive was short of room and the copy runs.
    private func everyCase(_ body: (_ moment: Moment, _ tight: Bool, _ oldIsGone: Bool, _ label: String)
        async throws -> Void) async throws {
        for moment in Moment.allCases {
            for tight in [false, true] {
                try await body(moment, tight, tight && moment == .copying, "\(moment)\(tight ? ", tight" : "")")
            }
        }
    }

    // MARK: - Keep as is

    func testAnISOSetToKeepAsIsIsKept() async throws {
        try await everyCase { moment, tight, oldIsGone, label in
            let a = try await update(changedDuring: moment, tight: tight) { fixture, a in
                XCTAssertTrue(fixture.store.setUpdatePolicy(.keepAsIs, forAssignment: a, on: fixture.driveID))
            }
            let expected = oldIsGone ? "a-2.iso" : "a-1.iso"
            if oldIsGone { assertCompleted(a, label) } else { assertFailed(a, saying: "kept as it is", label) }
            XCTAssertEqual(try files(), [expected], label)
            XCTAssertEqual(fixture.assignment(a)?.installed?.fileName, expected, label)
            XCTAssertEqual(fixture.assignment(a)?.updatePolicy, .keepAsIs, label)
        }
    }

    /// Just before the old ISO goes, while the drive's free space is read.
    func testAnISOKeptAtTheLastMomentIsNotDeletedToMakeRoom() async throws {
        let a = try fixture.track("a", old: "a-1.iso", size: old)
        fixture.writer.volumeCapacity = Int64(old + 16 * 1024)
        let fixture = fixture!
        await fixture.confirm(a)
        await waitUntil { fixture.provider.hasStarted("a-2.iso") }
        let looks = LockedBox(0)
        fixture.writer.onVolumeInfo = {
            // The turn's first look at the volume is for its write protection.
            looks.mutate { $0 += 1 }
            guard looks.value == 2 else { return }
            DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    _ = fixture.store.setUpdatePolicy(.keepAsIs, forAssignment: a, on: fixture.driveID)
                }
            }
        }
        fixture.provider.download("a-2.iso").open()
        await fixture.finish()
        assertFailed(a, saying: "kept as it is", "last moment")
        XCTAssertEqual(try files(), ["a-1.iso"])
    }

    // MARK: - Keep old versions

    func testKeepOldVersionsTurnedOnKeepsTheOldISO() async throws {
        try await everyCase { moment, tight, oldIsGone, label in
            let a = try await update(changedDuring: moment, tight: tight) { fixture, _ in
                fixture.store.setKeepOldVersions(true, for: fixture.driveID)
            }
            if tight, !oldIsGone {
                assertFailed(a, saying: "nothing was deleted", label)
                XCTAssertEqual(try files(), ["a-1.iso"], label)
            } else {
                assertCompleted(a, label)
                XCTAssertEqual(try files(), oldIsGone ? ["a-2.iso"] : ["a-1.iso", "a-2.iso"], label)
            }
        }
    }

    /// Both can't stay under one name, so the update does not go on.
    func testKeepOldVersionsTurnedOnKeepsAnOldISOOfTheNewName() async throws {
        for moment in Moment.allCases {
            let a = try await update(old: "a-2.iso", changedDuring: moment) { fixture, _ in
                try TestFiles.write(fixture.volume.appendingPathComponent("a-2.iso"), size: 16)
                fixture.store.setKeepOldVersions(true, for: fixture.driveID)
            }
            assertFailed(a, saying: "nothing was replaced", "\(moment)")
            XCTAssertEqual(try files(), ["a-2.iso"], "\(moment)")
            XCTAssertEqual(fixture.size("a-2.iso"), 16, "\(moment)")
        }
    }

    /// The confirmation's "Keep current version" is still followed.
    func testKeepOldVersionsTurnedOnStillPinsTheISOConfirmedAsKept() async throws {
        for moment in Moment.allCases {
            let a = try await update(changedDuring: moment, keepingOldAsPinned: true) { fixture, _ in
                fixture.store.setKeepOldVersions(true, for: fixture.driveID)
            }
            assertCompleted(a, "\(moment)")
            XCTAssertEqual(try files(), ["a-1.iso", "a-2.iso"], "\(moment)")
            XCTAssertTrue(fixture.drive.assignments.contains {
                $0.isPinned && $0.installed?.fileName == "a-1.iso"
            }, "\(moment)")
        }
    }

    // MARK: - The assignment

    func testNothingIsCopiedForARemovedAssignment() async throws {
        try await everyCase { moment, tight, oldIsGone, label in
            let a = try await update(changedDuring: moment, tight: tight) { fixture, a in
                try fixture.store.removeAssignment(id: a, from: fixture.driveID, deleting: nil)
            }
            let expected = oldIsGone ? "a-2.iso" : "a-1.iso"
            if oldIsGone { assertCompleted(a, label) } else { assertFailed(a, saying: "was removed from", label) }
            XCTAssertEqual(try files(), [expected], label)
            XCTAssertNil(fixture.assignment(a), label)
            // It is offered on the drive's page as a file nobody tracks.
            XCTAssertEqual(fixture.store.unknownISOFiles[fixture.driveID], [expected], label)
        }
    }

    func testAnOldISOThatAnotherAssignmentHoldsNowIsKept() async throws {
        try await everyCase { moment, tight, oldIsGone, label in
            let a = try await update(changedDuring: moment, tight: tight) { fixture, a in
                var drive = fixture.drive
                drive.assignments.append(Assignment(entryID: "a", channelID: "main",
                                                    installed: fixture.assignment(a)?.installed))
                fixture.store.updateDrive(drive)
            }
            if tight, !oldIsGone {
                assertFailed(a, saying: "nothing was deleted", label)
                XCTAssertEqual(try files(), ["a-1.iso"], label)
            } else {
                assertCompleted(a, label)
                XCTAssertEqual(try files(), oldIsGone ? ["a-2.iso"] : ["a-1.iso", "a-2.iso"], label)
            }
        }
    }

    /// Removed and added again: the old ISO belongs to the new assignment.
    func testAnAssignmentAddedAgainKeepsItsISO() async throws {
        for moment in Moment.allCases {
            var added: UUID?
            let a = try await update(changedDuring: moment) { fixture, a in
                try fixture.store.removeAssignment(id: a, from: fixture.driveID, deleting: nil)
                added = fixture.store.addAssignment(entryID: "a", channelID: "main", to: fixture.driveID)?.id
            }
            assertFailed(a, saying: "was removed from", "\(moment)")
            XCTAssertEqual(try files(), ["a-1.iso"], "\(moment)")
            XCTAssertEqual(fixture.assignment(try XCTUnwrap(added))?.installed?.fileName, "a-1.iso", "\(moment)")
        }
    }

    /// The confirmation did not say that this file would be replaced.
    func testAFileThatAnotherAssignmentClaimedMeanwhileIsNotOverwritten() async throws {
        for moment in Moment.allCases {
            let a = try await update(changedDuring: moment) { fixture, _ in
                try TestFiles.write(fixture.volume.appendingPathComponent("a-2.iso"), size: 16)
                var drive = fixture.drive
                drive.assignments.append(Assignment(entryID: "other", channelID: "main", installed: InstalledISO(
                    fileName: "a-2.iso", version: .parse("2"), placedByApp: false)))
                fixture.store.updateDrive(drive)
            }
            assertFailed(a, saying: "nothing was replaced", "\(moment)")
            XCTAssertEqual(try files(), ["a-1.iso", "a-2.iso"], "\(moment)")
            XCTAssertEqual(fixture.size("a-2.iso"), 16, "\(moment)")
        }
    }

    // MARK: - The ISO folder

    /// The new folder holds an ISO with the confirmed one's name. It is another
    /// file, and nobody confirmed replacing it.
    func testTheISOGoesToTheNewFolderAndNothingIsDeleted() async throws {
        try await everyCase { moment, tight, oldIsGone, label in
            let a = try await update(changedDuring: moment, tight: tight) { fixture, _ in
                try TestFiles.write(fixture.volume.appendingPathComponent("ISOs/a-1.iso"), size: 16)
                fixture.store.setISOFolder("ISOs", for: fixture.driveID)
            }
            if tight, !oldIsGone {
                assertFailed(a, saying: "nothing was deleted", label)
                XCTAssertEqual(try files(), ["a-1.iso"], label)
                XCTAssertEqual(try files(in: "ISOs"), ["a-1.iso"], label)
            } else {
                assertCompleted(a, label)
                XCTAssertEqual(try files(), oldIsGone ? [] : ["a-1.iso"], label)
                XCTAssertEqual(try files(in: "ISOs"), ["a-1.iso", "a-2.iso"], label)
                XCTAssertEqual(fixture.assignment(a)?.installed?.fileName, "a-2.iso", label)
            }
        }
    }

    func testAFileInTheNewFolderIsNotOverwritten() async throws {
        for moment in Moment.allCases {
            let a = try await update(old: "a-2.iso", changedDuring: moment) { fixture, _ in
                try TestFiles.write(fixture.volume.appendingPathComponent("ISOs/a-2.iso"), size: 16)
                fixture.store.setISOFolder("ISOs", for: fixture.driveID)
            }
            assertFailed(a, saying: "nothing was replaced", "\(moment)")
            XCTAssertEqual(try files(), ["a-2.iso"], "\(moment)")
            XCTAssertEqual(fixture.size("ISOs/a-2.iso"), 16, "\(moment)")
        }
    }

    /// The old ISO is gone, so the new one is placed beside the file that has its name.
    func testTheOnlyCopyIsKeptWhenTheNewFolderHasItsName() async throws {
        let a = try await update(changedDuring: .copying, tight: true) { fixture, _ in
            try TestFiles.write(fixture.volume.appendingPathComponent("ISOs/a-2.iso"), size: 16)
            fixture.store.setISOFolder("ISOs", for: fixture.driveID)
        }
        assertCompleted(a, "copying, tight")
        XCTAssertEqual(try files(), [])
        XCTAssertEqual(fixture.size("ISOs/a-2.iso"), 16)
        XCTAssertEqual(fixture.size("ISOs/a-2 (2).iso"), Int64(MidUpdateDrive.isoSize))
    }

    // MARK: - The drive

    func testADriveCannotBeUnregisteredDuringAnUpdate() async throws {
        try await everyCase { moment, tight, _, label in
            let a = try await update(changedDuring: moment, tight: tight) { fixture, _ in
                XCTAssertFalse(fixture.store.unregisterDrive(id: fixture.driveID))
            }
            assertCompleted(a, label)
            XCTAssertEqual(try files(), ["a-2.iso"], label)
        }
    }
}
