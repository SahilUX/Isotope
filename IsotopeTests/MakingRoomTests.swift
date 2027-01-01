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
