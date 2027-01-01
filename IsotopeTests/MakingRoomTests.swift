import IsotopeCore
import XCTest
@testable import Isotope

/// On a drive without room for both ISOs, a Cancel either comes before the old
/// one is deleted, and then nothing is, or the copy finishes.
@MainActor
final class MakingRoomTests: XCTestCase {
    private var fixture: MidUpdateDrive!

    override func setUp() async throws { fixture = try await MidUpdateDrive() }

    override func tearDown() async throws { fixture.tearDown() }

    private func track(tight: Bool) throws -> UUID {
        if tight { fixture.writer.volumeCapacity = Int64(MidUpdateDrive.isoSize + 16 * 1024) }
        return try fixture.track("a", old: "a-1.iso", size: MidUpdateDrive.isoSize)
    }

    /// By path, because a URL remembers the size it was asked for before.
    private nonisolated static func size(_ path: String) -> Int64 { TestFiles.size(URL(fileURLWithPath: path)) }

    private func finish() async {
        await fixture.finish()
        XCTAssertEqual(fixture.provider.unbalancedHolds, [:])
        XCTAssertEqual(fixture.writer.accessBalance, 0)
    }

    /// The free space was read, and the old ISO is about to go.
    func testACancelRightBeforeTheDeletionDeletesNothing() async throws {
        let a = try track(tight: true)
        let fixture = fixture!
        await fixture.confirm(a)
        await waitUntil { fixture.provider.hasStarted("a-2.iso") }
        let id = try XCTUnwrap(fixture.operation(a)).id
        let looks = LockedBox(0)
        fixture.writer.onVolumeInfo = {
            looks.mutate { $0 += 1 }
            guard looks.value == 2 else { return }
            DispatchQueue.main.sync { MainActor.assumeIsolated { fixture.store.cancelOperation(id: id) } }
        }
        fixture.provider.download("a-2.iso").open()
        await finish()
        XCTAssertEqual(fixture.operation(a)?.phase, .cancelled)
        XCTAssertEqual(try fixture.files(), ["a-1.iso"])
        XCTAssertEqual(fixture.assignment(a)?.installed?.fileName, "a-1.iso")
    }

    func testACancelDuringTheCopyCountsOnlyWhileTheOldISOIsThere() async throws {
        for tight in [true, false] {
            fixture.tearDown()
            fixture = try await MidUpdateDrive()
            let fixture = fixture!
            let a = try track(tight: tight)
            if !tight {
                // Takes long enough to copy for the cancel to arrive meanwhile.
                try TestFiles.write(fixture.root.appendingPathComponent("cache/a-2.iso"), size: 32 << 20)
                await fixture.engine.setCopyChunkSize(4096)
            }
            await fixture.confirm(a)
            fixture.provider.download("a-2.iso").open()
            try await fixture.whileCopying(a) {
                let id = try XCTUnwrap(fixture.operation(a)).id
                fixture.store.cancelOperation(id: id)
                XCTAssertEqual(fixture.operation(a)?.isCancelling, !tight)
                // The engine refuses it too, whoever asks.
                Task { await fixture.engine.cancel(operationID: id) }
            }
            await finish()
            XCTAssertEqual(fixture.operation(a)?.phase, tight ? .completed : .cancelled)
            XCTAssertEqual(try fixture.files(), [tight ? "a-2.iso" : "a-1.iso"])
        }
    }

    /// The copy is complete and waits for the main actor to go on.
    func testACancelDuringTheLastFlushKeepsTheOldISO() async throws {
        let a = try track(tight: false)
        let fixture = fixture!
        let part = fixture.volume.appendingPathComponent(DownloadArtifact.partFileName(for: "a-2.iso")).path
        await fixture.confirm(a)
        fixture.provider.download("a-2.iso").open()
        try await fixture.whileCopying(a) {
            let deadline = Date().addingTimeInterval(5)
            while Self.size(part) < Int64(MidUpdateDrive.isoSize), Date() < deadline {
                Thread.sleep(forTimeInterval: 0.001)
            }
            XCTAssertEqual(Self.size(part), Int64(MidUpdateDrive.isoSize))
            Thread.sleep(forTimeInterval: 0.1)
            fixture.store.cancelOperation(id: try XCTUnwrap(fixture.operation(a)).id)
            XCTAssertEqual(fixture.operation(a)?.isCancelling, true)
        }
        await finish()
        XCTAssertEqual(fixture.operation(a)?.phase, .cancelled)
        XCTAssertEqual(try fixture.files(), ["a-1.iso"])
        XCTAssertEqual(fixture.assignment(a)?.installed?.fileName, "a-1.iso")
    }

    /// The new ISO is about to get its name.
    func testACancelOnceTheNewISOIsBeingPlacedIsNotAccepted() async throws {
        let a = try track(tight: false)
        let fixture = fixture!
        let part = fixture.volume.appendingPathComponent(DownloadArtifact.partFileName(for: "a-2.iso")).path
        await fixture.confirm(a)
        let id = try XCTUnwrap(fixture.operation(a)).id
        let accepted = LockedBox<[Bool]>([])
        let looks = LockedBox(0)
        let (delegate, _) = makeDelegate { _ in XCTFail("nothing to ask"); return .cancel }
        fixture.writer.onIsVolume = { _ in
            guard Self.size(part) == Int64(MidUpdateDrive.isoSize) else { return true }
            looks.mutate { $0 += 1 }
            // The first look is before the size of the copy is checked.
            guard looks.value == 2 else { return true }
            DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    fixture.store.cancelOperation(id: id)
                    accepted.mutate { $0.append(fixture.operation(a)?.isCancelling ?? true) }
                    // Nor does a quit stop it, or ask.
                    XCTAssertEqual(delegate.applicationShouldTerminate(NSApplication.shared), .terminateNow)
                }
            }
            return true
        }
        fixture.provider.download("a-2.iso").open()
        await finish()
        XCTAssertEqual(accepted.value, [false])
        XCTAssertEqual(fixture.operation(a)?.phase, .completed)
        XCTAssertEqual(try fixture.files(), ["a-2.iso"])
    }

    func testPullingTheStickStillEndsTheCopy() async throws {
        let a = try track(tight: true)
        let fixture = fixture!
        await fixture.confirm(a)
        fixture.provider.download("a-2.iso").open()
        try await fixture.whileCopying(a) { try FileManager.default.removeItem(at: fixture.volume) }
        await finish()
        let message = fixture.operation(a)?.errorMessage ?? "no error"
        XCTAssertTrue(message.contains("neither ISO is on the drive"), message)
    }

    /// Between the deletion and the first byte of the copy.
    func testARescanRightAfterTheDeletionDoesNotReportTheOldISOAsLost() async throws {
        let a = try track(tight: true)
        let fixture = fixture!
        await fixture.confirm(a)
        fixture.provider.download("a-2.iso").open()
        await onceTheOldISOIsGone {
            XCTAssertNotEqual(fixture.operation(a)?.phase, .copying)
            fixture.rescan()
        }
        await finish()
        XCTAssertEqual(fixture.operation(a)?.phase, .completed)
        XCTAssertEqual(try fixture.files(), ["a-2.iso"])
        XCTAssertEqual(fixture.store.history.map(\.outcome), [.succeeded])
    }

    // MARK: - The largest file the drive can hold

    func testAnISOTooLargeForTheFormatIsRefusedBeforeAnythingIsDeleted() async throws {
        for (tight, isSizeKnown) in [(true, true), (true, false), (false, true), (false, false)] {
            fixture.tearDown()
            fixture = try await MidUpdateDrive()
            let fixture = fixture!
            fixture.writer.maximumFileBytes = Int64(MidUpdateDrive.isoSize - 1)
            fixture.writer.isFAT32 = tight
            let a = try track(tight: tight)
            if !isSizeKnown {
                var release = try XCTUnwrap(fixture.store.release(for: XCTUnwrap(fixture.assignment(a))))
                release.sizeBytes = nil
                fixture.store.setRelease(release, for: ReleaseKey(entryID: "a", channelID: "main"))
            }
            await fixture.confirm(a)
            fixture.provider.download("a-2.iso").open()
            await finish()
            let message = fixture.operation(a)?.errorMessage ?? "no error"
            XCTAssertTrue(message.contains("“a-2.iso” is larger than a file can be on “VENTOY”"), message)
            XCTAssertEqual(message.contains("FAT32"), tight, message)
            XCTAssertEqual(try fixture.files(), ["a-1.iso"])
            XCTAssertEqual(fixture.assignment(a)?.installed?.fileName, "a-1.iso")
            XCTAssertEqual(fixture.provider.hasStarted("a-2.iso"), !isSizeKnown)
        }
    }

    func testAnISOOfExactlyTheLargestSizeOrWithoutAKnownLimitIsCopied() async throws {
        for limit in [Int64(MidUpdateDrive.isoSize), 0, -1] {
            fixture.tearDown()
            fixture = try await MidUpdateDrive()
            fixture.writer.maximumFileBytes = limit
            let a = try track(tight: true)
            fixture.provider.download("a-2.iso").open()
            await fixture.confirm(a)
            await finish()
            XCTAssertEqual(fixture.operation(a)?.phase, .completed)
            XCTAssertEqual(try fixture.files(), ["a-2.iso"])
        }
    }

    func testTheLimitIsReadFromTheVolume() throws {
        let limit = try XCTUnwrap(LiveDriveWriter().volumeInfo(at: fixture.volume).maximumFileBytes)
        XCTAssertGreaterThan(limit, 4 << 30)
    }

    // MARK: - A copy that can't be given its name

    /// An old ISO that has the name of the new one.
    private func trackFixedName() throws -> UUID {
        let a = try fixture.track("a", old: "a-1.iso", fileName: "a-1.iso")
        var drive = fixture.drive
        let index = try XCTUnwrap(drive.assignments.firstIndex { $0.id == a })
        drive.assignments[index].installed?.version = .parse("1")
        fixture.store.updateDrive(drive)
        return a
    }

    /// On FAT the old file's entry goes first, and the next step can fail.
    func testAFailedRenameThatTookTheOldISOKeepsTheCopy() async throws {
        let fixture = fixture!
        let a = try trackFixedName()
        let old = fixture.volume.appendingPathComponent("a-1.iso")
        fixture.writer.onMove = {
            try FileManager.default.removeItem(at: old)
            throw POSIXError(.EIO)
        }
        fixture.provider.download("a-1.iso").open()
        await fixture.confirm(a)
        await finish()
        XCTAssertEqual(try fixture.files(), [".a-1.iso.part"])
        XCTAssertEqual(fixture.size(".a-1.iso.part"), Int64(MidUpdateDrive.isoSize))
        XCTAssertNil(fixture.assignment(a)?.installed)
        for message in [fixture.operation(a)?.errorMessage, fixture.store.history.first?.message] {
            let message = message ?? "no message"
            XCTAssertTrue(message.contains("complete") && message.contains("“.a-1.iso.part”"), message)
            XCTAssertTrue(message.hasSuffix("The old “a-1.iso” is gone."), message)
            XCTAssertFalse(message.contains("was replaced"), message)
        }
    }

    func testAFailedRenameLeavesTheOldISOOfTheSameName() async throws {
        let fixture = fixture!
        let a = try trackFixedName()
        fixture.writer.onMove = { throw POSIXError(.EIO) }
        fixture.provider.download("a-1.iso").open()
        await fixture.confirm(a)
        await finish()
        XCTAssertNotNil(fixture.operation(a)?.errorMessage)
        XCTAssertEqual(try fixture.files(), ["a-1.iso"])
        XCTAssertEqual(fixture.size("a-1.iso"), 16)
        XCTAssertEqual(fixture.assignment(a)?.installed?.version, .parse("1"))
    }

    func testAFailedRenameKeepsTheCopyOnceTheOldISOIsGone() async throws {
        let a = try track(tight: true)
        let fixture = fixture!
        fixture.writer.onMove = { throw POSIXError(.EIO) }
        fixture.provider.download("a-2.iso").open()
        await fixture.confirm(a)
        await finish()
        XCTAssertEqual(try fixture.files(), [".a-2.iso.part"])
        XCTAssertEqual(fixture.size(".a-2.iso.part"), Int64(MidUpdateDrive.isoSize))
        XCTAssertNil(fixture.assignment(a)?.installed)
        for message in [fixture.operation(a)?.errorMessage, fixture.store.history.first?.message] {
            let message = message ?? "no message"
            XCTAssertTrue(message.contains("complete") && message.contains("“.a-2.iso.part”"), message)
            XCTAssertTrue(message.contains("“a-1.iso” had already been deleted to make room"), message)
            XCTAssertFalse(message.contains("neither ISO"), message)
        }
        // What the message says to do.
        fixture.writer.onMove = nil
        fixture.rescan()
        await waitUntil { (try? fixture.files()) == [] }
        fixture.store.clearFinishedOperations()
        await fixture.confirm(a)
        await finish()
        XCTAssertEqual(try fixture.files(), ["a-2.iso"])
    }

    /// Nothing is known about a copy on a stick that was pulled out.
    func testAStickPulledRightBeforeTheRenameIsNotSaidToHoldTheNewISO() async throws {
        let a = try track(tight: true)
        let fixture = fixture!
        let volume = fixture.volume
        fixture.writer.onMove = { try FileManager.default.removeItem(at: volume) }
        fixture.provider.download("a-2.iso").open()
        await fixture.confirm(a)
        await finish()
        let message = fixture.operation(a)?.errorMessage ?? "no error"
        XCTAssertTrue(message.contains("was disconnected") && message.contains("neither ISO is on the drive"), message)
    }

    // MARK: - File names

    /// A checksum file can list `./a-2.iso`.
    func testAReleaseListedWithAPathIsCopiedInsideTheISOFolder() async throws {
        for tight in [true, false] {
            fixture.tearDown()
            fixture = try await MidUpdateDrive()
            let fixture = fixture!
            if tight { fixture.writer.volumeCapacity = Int64(MidUpdateDrive.isoSize + 16 * 1024) }
            let a = try fixture.track("a", old: "a-1.iso", size: MidUpdateDrive.isoSize, fileName: "./a-2.iso")
            let beside = try FileManager.default.contentsOfDirectory(atPath: fixture.root.path).sorted()
            await fixture.confirm(a)
            fixture.provider.download("./a-2.iso").open()
            try await fixture.whileCopying(a) {
                XCTAssertEqual(try fixture.files(), tight ? [".a-2.iso.part"] : [".a-2.iso.part", "a-1.iso"])
                let now = try FileManager.default.contentsOfDirectory(atPath: fixture.root.path)
                XCTAssertEqual(now.filter { $0 != "cache" }.sorted(), beside)
            }
            await finish()
            XCTAssertEqual(fixture.operation(a)?.phase, .completed)
            XCTAssertEqual(try fixture.files(), ["a-2.iso"])
            XCTAssertEqual(fixture.assignment(a)?.installed?.fileName, "a-2.iso")
        }
    }

    func testANameThatIsNoFileNameIsRefusedBeforeAnythingIsDeleted() async throws {
        let a = try track(tight: true)
        let fixture = fixture!
        let item = try XCTUnwrap(fixture.store.updatePlan(driveID: fixture.driveID, assignmentIDs: [a]).items.first)
        let source = try TestFiles.write(fixture.root.appendingPathComponent("x.iso"), size: MidUpdateDrive.isoSize)
        for name in ["../x.iso", "./x.iso", "..", ".", ""] {
            let found = FoundISO(url: source, fileName: name, sizeBytes: Int64(MidUpdateDrive.isoSize), modifiedAt: Date())
            XCTAssertTrue(fixture.store.placeManualISO(found, for: item))
            await waitUntil { fixture.store.operations.last?.isActive == false }
            let message = fixture.operation(a)?.errorMessage ?? "no error"
            XCTAssertTrue(message.contains("“\(name)” can’t be used as a file name. Nothing on “VENTOY” was changed."), message)
            XCTAssertEqual(try fixture.files(), ["a-1.iso"])
            fixture.store.clearFinishedOperations()
        }
    }

    /// The partial file's name is six characters longer, and a name has at most 255.
    func testANameThatIsTooLongIsRefusedBeforeAnythingIsDeleted() async throws {
        let a = try track(tight: true)
        let fixture = fixture!
        let item = try XCTUnwrap(fixture.store.updatePlan(driveID: fixture.driveID, assignmentIDs: [a]).items.first)
        let source = try TestFiles.write(fixture.root.appendingPathComponent("x.iso"), size: MidUpdateDrive.isoSize)
        for (length, isRefused) in [(251, true), (250, true), (249, false)] {
            let name = String(repeating: "a", count: length - 4) + ".iso"
            let found = FoundISO(url: source, fileName: name, sizeBytes: Int64(MidUpdateDrive.isoSize), modifiedAt: Date())
            XCTAssertTrue(fixture.store.placeManualISO(found, for: item))
            await waitUntil { fixture.store.operations.last?.isActive == false }
            let message = fixture.operation(a)?.errorMessage ?? "no error"
            XCTAssertEqual(message.contains("“\(name)” is too long a file name. Nothing on “VENTOY” was changed."), isRefused, message)
            XCTAssertEqual(try fixture.files(), [isRefused ? "a-1.iso" : name])
            fixture.store.clearFinishedOperations()
        }
    }

    // MARK: - Long paths

    /// A folder in which the path of `name` is the first that is too long.
    private func folder(whereTooLong name: String) -> String {
        let base = Array(repeating: String(repeating: "d", count: 100), count: 7).joined(separator: "/")
        for count in 1...255 {
            let folder = base + "/" + String(repeating: "e", count: count)
            let path = DriveAccess.isoFolderURL(volume: fixture.volume, isoFolder: folder).path + "/" + name
            var status = stat()
            if lstat(path, &status) != 0, errno == ENAMETOOLONG { return folder }
        }
        XCTFail("every path fits")
        return ""
    }

    /// The new ISO's own path would fit.
    func testAPathThatIsTooLongIsRefusedBeforeAnythingIsDeleted() async throws {
        for isTooLong in [true, false] {
            fixture.tearDown()
            fixture = try await MidUpdateDrive()
            let fixture = fixture!
            let a = try track(tight: true)
            try FileManager.default.removeItem(at: fixture.volume.appendingPathComponent("a-1.iso"))
            var folder = folder(whereTooLong: DownloadArtifact.partFileName(for: "a-2.iso"))
            if !isTooLong { folder.removeLast() }
            let url = DriveAccess.isoFolderURL(volume: fixture.volume, isoFolder: folder)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try TestFiles.write(url.appendingPathComponent("a-1.iso"), size: MidUpdateDrive.isoSize)
            fixture.store.setISOFolder(folder, for: fixture.driveID)
            XCTAssertEqual(fixture.assignment(a)?.installed?.fileName, "a-1.iso")
            // The free space counts only the files at the top.
            fixture.writer.volumeCapacity = nil
            fixture.writer.availableBytes = 16 * 1024
            await fixture.confirm(a)
            fixture.provider.download("a-2.iso").open()
            await finish()
            let message = fixture.operation(a)?.errorMessage ?? "no error"
            XCTAssertEqual(message.contains("path is too long") && message.contains("Nothing on “VENTOY” was changed."), isTooLong, message)
            XCTAssertEqual(fixture.operation(a)?.phase == .completed, !isTooLong, message)
            XCTAssertEqual(try fixture.files(in: folder), [isTooLong ? "a-1.iso" : "a-2.iso"])
        }
    }

    func testAFolderChosenDuringTheCopyWithTooLongAPathIsNotUsed() async throws {
        for tight in [true, false] {
            fixture.tearDown()
            fixture = try await MidUpdateDrive()
            let fixture = fixture!
            let a = try track(tight: tight)
            let folder = folder(whereTooLong: "a-2.iso")
            await fixture.confirm(a)
            fixture.provider.download("a-2.iso").open()
            try await fixture.whileCopying(a) { fixture.store.setISOFolder(folder, for: fixture.driveID) }
            await finish()
            XCTAssertEqual(fixture.operation(a)?.phase, .completed)
            XCTAssertTrue(try fixture.files().contains("a-2.iso"))
            XCTAssertEqual(fixture.size("a-2.iso"), Int64(MidUpdateDrive.isoSize))
        }
    }

    // MARK: - Quitting

    /// An app delegate that is asked to quit, without the app behind it.
    /// AppKit ignores the first `ignored` quits, as it does while a sheet is open.
    private func makeDelegate(ignored: Int = 0, _ answer: @escaping ([UpdateOperationState]) -> AppDelegate.QuitAnswer)
        -> (delegate: AppDelegate, quits: LockedBox<Int>) {
        let delegate = AppDelegate()
        let quits = LockedBox(0)
        delegate.store = fixture.store
        delegate.askBeforeQuitting = answer
        delegate.quit = { [unowned delegate] in
            quits.mutate { $0 += 1 }
            if quits.value > ignored { _ = delegate.applicationShouldTerminate(NSApplication.shared) }
        }
        return (delegate, quits)
    }

    private func askToQuit(_ delegate: AppDelegate) -> NSApplication.TerminateReply {
        delegate.applicationShouldTerminate(NSApplication.shared)
    }

    func testQuitWhenDoneQuitsOnceTheCopyHasFinished() async throws {
        let a = try track(tight: true)
        let fixture = fixture!
        var asked: [[String]] = []
        let (delegate, quits) = makeDelegate { asked.append($0.map(\.title)); return .whenDone }
        await fixture.confirm(a)
        fixture.provider.download("a-2.iso").open()
        try await fixture.whileCopying(a) {
            XCTAssertEqual(self.askToQuit(delegate), .terminateCancel)
            XCTAssertTrue(fixture.store.isQuitting)
            XCTAssertEqual(quits.value, 0)
        }
        await finish()
        XCTAssertEqual(asked, [[try XCTUnwrap(fixture.operation(a)).title]])
        await waitUntil { quits.value == 1 }
        try await Task.sleep(nanoseconds: 1_200_000_000)
        XCTAssertEqual(quits.value, 1)
        XCTAssertEqual(try fixture.files(), ["a-2.iso"])
        // The quit asks again, and nothing is in its way.
        XCTAssertEqual(askToQuit(delegate), .terminateNow)
        XCTAssertEqual(asked.count, 1)
    }

    /// A sheet opened right before `terminate` ran.
    func testAQuitThatAppKitIgnoredIsTriedAgain() async throws {
        let a = try track(tight: true)
        let fixture = fixture!
        let (delegate, quits) = makeDelegate(ignored: 1) { _ in .whenDone }
        await fixture.confirm(a)
        fixture.provider.download("a-2.iso").open()
        try await fixture.whileCopying(a) { XCTAssertEqual(self.askToQuit(delegate), .terminateCancel) }
        await finish()
        await waitUntil { quits.value == 2 }
        try await Task.sleep(nanoseconds: 1_200_000_000)
        XCTAssertEqual(quits.value, 2)
    }

    func testCancellingTheQuitLeavesEverythingAsItWas() async throws {
        let a = try track(tight: true)
        let fixture = fixture!
        var answers: [AppDelegate.QuitAnswer] = [.whenDone, .cancel]
        let (delegate, quits) = makeDelegate { _ in answers.removeFirst() }
        await fixture.confirm(a)
        fixture.provider.download("a-2.iso").open()
        try await fixture.whileCopying(a) {
            XCTAssertEqual(self.askToQuit(delegate), .terminateCancel)
            XCTAssertEqual(self.askToQuit(delegate), .terminateCancel)
            XCTAssertFalse(fixture.store.isQuitting)
        }
        await finish()
        XCTAssertEqual(answers, [])
        XCTAssertEqual(fixture.operation(a)?.phase, .completed)

        fixture.store.setRelease(Release(version: .parse("3")!, isoURL: URL(string: "https://example.test/a-3.iso"),
                                         fileName: "a-3.iso", sha256: nil, sizeBytes: Int64(MidUpdateDrive.isoSize)),
                                 for: ReleaseKey(entryID: "a", channelID: "main"))
        fixture.store.clearFinishedOperations()
        fixture.provider.download("a-3.iso").open()
        await fixture.confirm(a)
        await finish()
        XCTAssertEqual(try fixture.files(), ["a-3.iso"])
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertEqual(quits.value, 0)
    }

    func testQuitAnywayGoesOn() async throws {
        let a = try track(tight: true)
        let fixture = fixture!
        let (delegate, quits) = makeDelegate { _ in .anyway }
        await fixture.confirm(a)
        fixture.provider.download("a-2.iso").open()
        try await fixture.whileCopying(a) {
            XCTAssertEqual(self.askToQuit(delegate), .terminateNow)
            XCTAssertTrue(fixture.store.isQuitting)
        }
        await finish()
        XCTAssertEqual(quits.value, 0)
    }

    func testASecondQuitWhileTheQuestionIsOpenAsksNothing() async throws {
        let a = try track(tight: true)
        let fixture = fixture!
        var questions = 0
        let asked = AppDelegate()
        asked.store = fixture.store
        asked.askBeforeQuitting = { [unowned asked] _ in
            questions += 1
            XCTAssertEqual(asked.applicationShouldTerminate(NSApplication.shared), .terminateCancel)
            return .cancel
        }
        await fixture.confirm(a)
        fixture.provider.download("a-2.iso").open()
        try await fixture.whileCopying(a) { XCTAssertEqual(self.askToQuit(asked), .terminateCancel) }
        await finish()
        XCTAssertEqual(questions, 1)
    }

    /// The quit began, and the old ISO is about to go.
    func testNoOldISOIsDeletedOnceTheAppIsQuitting() async throws {
        let a = try track(tight: true)
        let fixture = fixture!
        await fixture.confirm(a)
        await waitUntil { fixture.provider.hasStarted("a-2.iso") }
        let looks = LockedBox(0)
        fixture.writer.onVolumeInfo = {
            looks.mutate { $0 += 1 }
            guard looks.value == 2 else { return }
            DispatchQueue.main.sync { MainActor.assumeIsolated { fixture.store.isQuitting = true } }
        }
        fixture.provider.download("a-2.iso").open()
        await finish()
        XCTAssertEqual(fixture.operation(a)?.phase, .cancelled)
        XCTAssertEqual(try fixture.files(), ["a-1.iso"])
        let message = fixture.store.history.first?.message ?? "no message"
        XCTAssertTrue(message.contains("about to quit") && message.contains("Nothing on “VENTOY” was deleted"), message)
    }

    func testACopyBesideTheOldISOIsNotAskedAbout() async throws {
        let a = try track(tight: false)
        let fixture = fixture!
        let (delegate, quits) = makeDelegate { _ in XCTFail("nothing to ask"); return .cancel }
        await fixture.confirm(a)
        fixture.provider.download("a-2.iso").open()
        try await fixture.whileCopying(a) {
            XCTAssertEqual(fixture.store.copiesThatMustFinish.map(\.id), [])
            XCTAssertEqual(self.askToQuit(delegate), .terminateNow)
            XCTAssertTrue(fixture.store.isQuitting)
        }
        await finish()
        XCTAssertEqual(quits.value, 0)
    }

    func testAFailedCopyCallsTheQuitOff() async throws {
        let a = try track(tight: true)
        let fixture = fixture!
        let (delegate, quits) = makeDelegate { _ in .whenDone }
        await fixture.confirm(a)
        fixture.provider.download("a-2.iso").open()
        try await fixture.whileCopying(a) {
            XCTAssertEqual(self.askToQuit(delegate), .terminateCancel)
            try FileManager.default.removeItem(at: fixture.volume)
        }
        await finish()
        await waitUntil { !fixture.store.isQuitting }
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertEqual(quits.value, 0)
        XCTAssertFalse(fixture.store.isQuitting)
        let message = fixture.operation(a)?.errorMessage ?? "no error"
        XCTAssertTrue(message.contains("neither ISO is on the drive"), message)
    }

    /// "Clear finished", before the wait has looked again.
    func testAFailedCopyWhoseRowWasClearedCallsTheQuitOff() async throws {
        let a = try track(tight: true)
        let fixture = fixture!
        let (delegate, quits) = makeDelegate { _ in .whenDone }
        await fixture.confirm(a)
        fixture.provider.download("a-2.iso").open()
        let probe = fixture.store.driveProbe
        let failures = LockedBox(0)
        try await fixture.whileCopying(a) {
            XCTAssertEqual(self.askToQuit(delegate), .terminateCancel)
            // Read in the same step that reports the failure, so no look comes in between.
            fixture.store.driveProbe.info = { url in
                MainActor.assumeIsolated {
                    guard fixture.operation(a)?.errorMessage != nil else { return }
                    failures.mutate { $0 += 1 }
                    fixture.store.clearFinishedOperations()
                }
                return try probe.info(url)
            }
            try FileManager.default.removeItem(at: fixture.volume)
        }
        await finish()
        XCTAssertEqual(failures.value, 1)
        try await Task.sleep(nanoseconds: 1_200_000_000)
        XCTAssertEqual(quits.value, 0)
        XCTAssertFalse(fixture.store.isQuitting)
    }

    /// An update that the user starts during the wait is not cut short either.
    func testAQuitWaitsForACopyThatBeganMeanwhile() async throws {
        let a = try track(tight: true)
        let b = try fixture.track("b")
        let fixture = fixture!
        let (delegate, quits) = makeDelegate { _ in .whenDone }
        let gate = fixture.provider.holdDrive(after: "b-2.iso")
        await fixture.confirm(a)
        fixture.provider.download("a-2.iso").open()
        try await fixture.whileCopying(a) {
            XCTAssertEqual(self.askToQuit(delegate), .terminateCancel)
            fixture.writer.volumeCapacity = nil
        }
        fixture.provider.download("b-2.iso").open()
        await fixture.confirm(b)
        await waitUntil { gate.waiting == 1 }
        XCTAssertEqual(fixture.operation(a)?.phase, .completed)
        try await Task.sleep(nanoseconds: 1_200_000_000)
        XCTAssertEqual(quits.value, 0)
        gate.open()
        await finish()
        await waitUntil { quits.value == 1 }
        XCTAssertEqual(try fixture.files(), ["a-2.iso", "b-2.iso"])
    }

    func testTheQuestionNamesEveryCopy() {
        func copy(_ title: String, _ drive: String) -> UpdateOperationState {
            UpdateOperationState(id: UUID(), driveID: UUID(), driveName: drive, assignmentID: UUID(),
                                 entryID: "", channelID: "", title: title, fileName: "", version: "")
        }
        let one = AppDelegate.question(about: [copy("Ubuntu", "VENTOY")])
        XCTAssertEqual(one.title, "“Ubuntu” is still being copied to “VENTOY”")
        XCTAssertEqual(one.text, "The old ISO was deleted to make room. If Isotope quits now, neither the old nor the new ISO is on the drive.")
        let two = AppDelegate.question(about: [copy("Ubuntu", "VENTOY"), copy("Debian", "SPARE")])
        XCTAssertEqual(two.title, "2 ISOs are still being copied")
        XCTAssertTrue(two.text.hasPrefix("“Ubuntu” to “VENTOY”\n“Debian” to “SPARE”\n"), two.text)
    }

    /// Holds the main actor for a moment each time it comes round. The engine
    /// deletes the file without it and needs it for its next step.
    private func onceTheOldISOIsGone(_ body: @escaping () -> Void) async {
        let old = fixture.volume.appendingPathComponent("a-1.iso").path
        await withCheckedContinuation { continuation in
            look(for: old, until: Date().addingTimeInterval(10), body, continuation)
        }
    }

    private func look(for old: String, until deadline: Date, _ body: @escaping () -> Void,
                      _ continuation: CheckedContinuation<Void, Never>) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let pause = Date().addingTimeInterval(0.05)
                while FileManager.default.fileExists(atPath: old), Date() < pause { Thread.sleep(forTimeInterval: 0.001) }
                if !FileManager.default.fileExists(atPath: old) {
                    body()
                    continuation.resume()
                } else if Date() > deadline {
                    XCTFail("the old ISO was never deleted")
                    continuation.resume()
                } else {
                    self.look(for: old, until: deadline, body, continuation)
                }
            }
        }
    }
}
