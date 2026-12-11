import AppKit
import SwiftUI
import IsotopeCore
import XCTest
@testable import Isotope

/// Opt in with TEST_RUNNER_ISOTOPE_SNAPSHOT_DIR when invoking xcodebuild.
/// No pipeline, monitor, transfer or button action is started by these fixtures.
@MainActor
final class ScreenSnapshotTests: XCTestCase {
    private var roots: [URL] = []
    private var suites: [String] = []
    let date = Date(timeIntervalSince1970: 1_797_000_000)

    override func tearDownWithError() throws {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        for suite in suites { UserDefaults.standard.removePersistentDomain(forName: suite) }
        roots = []
        suites = []
    }

    struct Fixture {
        let store: AppStore
        let monitor: DriveMonitor
        let field: ManagedDrive
        let archive: ManagedDrive
        let rescue: ManagedDrive
    }

    func outputDirectory() throws -> URL {
        guard let path = ProcessInfo.processInfo.environment["ISOTOPE_SNAPSHOT_DIR"], !path.isEmpty else {
            throw XCTSkip("Set ISOTOPE_SNAPSHOT_DIR to render fixture screenshots")
        }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func fixture(empty: Bool = false) async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("IsotopeSnapshots-\(UUID())")
        roots.append(root)
        let suite = "isotope-snapshots-\(UUID())"
        suites.append(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let catalog = try XCTUnwrap(Bundle(for: AppStore.self).url(forResource: "catalog", withExtension: "json"))
        let store = AppStore(locations: StoreLocations(root: root), catalogResourceURL: catalog,
                             settings: AppSettings(defaults: defaults))
        store.driveProbe = DriveProbe(
            info: { url in VolumeInfo(url: url, volumeUUID: "FIXTURE-FIELD", name: "Field kit",
                                     capacityBytes: 64 << 30, availableBytes: 38 << 30,
                                     isReadOnly: false, isRemovable: true) },
            bookmark: { Data($0.path.utf8) }, listISOs: { _, _ in [] },
            isoSizes: { _, _ in [:] }, deleteISO: { _, _, _ in
                XCTFail("Snapshot fixtures must never delete an ISO")
            }, windowsBuild: { _, _, _ in nil })
        await store.loadAtLaunch()
        func assignment(_ entry: String, _ channel: String, _ version: String,
                        pinned: Bool = false) -> Assignment {
            Assignment(entryID: entry, channelID: channel,
                       installed: InstalledISO(fileName: "\(entry)-\(version).iso",
                                               version: VersionToken.parse(version), placedByApp: true,
                                               updatedAt: date),
                       updatePolicy: pinned ? .keepAsIs : .trackLatest)
        }
        let field = ManagedDrive(volumeUUID: "FIXTURE-FIELD", displayName: "Field kit", bookmark: Data(),
                                 isoFolder: "ISO", assignments: [
                                    assignment("ubuntu-desktop", "lts", "24.04.3"),
                                    assignment("ubuntu-server", "lts", "24.04.4"),
                                    assignment("kubuntu", "lts", "24.04.2", pinned: true),
                                    assignment("windows-11", "default", "24H2")],
                                 lastSeenAt: date, capacityBytes: 64 << 30)
        let archive = ManagedDrive(volumeUUID: "FIXTURE-ARCHIVE", displayName: "Archive", bookmark: Data(),
                                   assignments: [assignment("ubuntu-desktop", "lts", "24.04.3")],
                                   lastSeenAt: date, capacityBytes: 64 << 30)
        let hardware = HardwareID(vendorID: 0x1234, productID: 0x5678, serialNumber: "FIXTURE-RESCUE")
        let rescue = ManagedDrive(volumeUUID: "FIXTURE-RESCUE", displayName: "Rescue stick", bookmark: Data(),
                                  assignments: [assignment("ubuntu-desktop", "lts", "24.04.3")],
                                  lastSeenAt: date, capacityBytes: 32 << 30, kind: .flashed,
                                  hardwareID: hardware, lastBSDName: "disk8")
        if !empty {
            for drive in [field, rescue, archive] { store.addDrive(drive) }
            store.connectedVolumes[field.volumeUUID] = VolumeInfo(
                url: root.appendingPathComponent("Field kit"), volumeUUID: field.volumeUUID,
                name: field.displayName, capacityBytes: 64 << 30, availableBytes: 38 << 30,
                isReadOnly: false, isRemovable: true)
            store.attachedDevices = [FlashDevice(bsdName: "disk8", displayName: "Rescue stick",
                sizeBytes: 32 << 30, isWholeDisk: true, isExternal: true,
                isRemovableOrEjectable: true, isUSB: true, isBootDisk: false,
                hardwareID: hardware, volumeNames: ["Ubuntu 24.04 amd64"], volumeUUIDs: ["FIXTURE-RESCUE"])]
            for drive in [field, rescue, archive] {
                for assignment in drive.assignments {
                    let windows = assignment.entryID == "windows-11"
                    store.setRelease(Release(version: try XCTUnwrap(VersionToken.parse(windows ? "25H2" : "24.04.4")),
                        isoURL: windows ? nil : URL(string: "https://example.invalid/ubuntu.iso"),
                        fileName: windows ? "Win11_25H2_English_x64.iso" : "\(assignment.entryID)-24.04.4.iso",
                        sha256: windows ? nil : String(repeating: "a", count: 64), sizeBytes: 4 << 30,
                        checkedAt: date), for: assignment.releaseKey)
                }
            }
            store.unknownISOFiles[field.id] = ["xubuntu-24.04.4-desktop-amd64.iso", "mystery.iso"]
            store.detectedISOsByDrive[field.id] = [DetectedISO(fileName: "xubuntu-24.04.4-desktop-amd64.iso",
                entryID: "xubuntu", channelID: "lts", version: VersionToken.parse("24.04.4"))]
            store.lastScanAt[field.id] = date
            store.isoSizes[field.id] = Dictionary(uniqueKeysWithValues: field.assignments.compactMap {
                $0.installed.map { ($0.fileName, Int64(4 << 30)) }
            })
        }
        return Fixture(store: store, monitor: DriveMonitor(store: store), field: field, archive: archive, rescue: rescue)
    }

    func capture<V: View>(_ name: String, fixture: Fixture, size: NSSize = NSSize(width: 1040, height: 660),
                                  @ViewBuilder view: () -> V) throws {
        let directory = try outputDirectory()
        for (suffix, appearance, scheme) in [("light", NSAppearance.Name.aqua, ColorScheme.light),
                                               ("dark", NSAppearance.Name.darkAqua, ColorScheme.dark)] {
            // A sheet (narrower than a window) takes the height its content
            // asks for, so a redesigned sheet is never clipped or padded out.
            let isSheet = size.width < 800
            var size = size
            if isSheet {
                let probe = NSHostingView(rootView: view().environment(fixture.store)
                    .environment(fixture.monitor).environment(\.colorScheme, scheme)
                    .frame(width: size.width))
                size.height = min(max(probe.fittingSize.height, 160), 820)
            }
            let hosting = NSHostingView(rootView: view().environment(fixture.store)
                .environment(fixture.monitor).environment(\.colorScheme, scheme)
                .frame(width: size.width, height: size.height))
            hosting.sizingOptions = []
            let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: 80, y: 80), size: size),
                                  styleMask: isSheet ? [.borderless] : [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.title = "Isotope"
            window.titlebarAppearsTransparent = true
            window.appearance = NSAppearance(named: appearance)
            window.contentView = hosting
            window.setContentSize(size)
            NSApplication.shared.setActivationPolicy(.regular)
            NSApplication.shared.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
            defer { window.orderOut(nil); window.close() }
            RunLoop.main.run(until: Date().addingTimeInterval(0.5))
            hosting.layoutSubtreeIfNeeded()
            let png = try XCTUnwrap(windowServerPNG(window) ?? offscreenPNG(window, appearance: appearance))
            try png.write(to: directory.appendingPathComponent("\(name)-\(suffix).png"))
        }
    }

    /// The window as the window server composites it: the only way the native
    /// sidebar (a vibrant source list) is drawn faithfully. Nil when the display
    /// is locked or asleep, which hands back a blank frame.
    private func windowServerPNG(_ window: NSWindow) -> Data? {
        guard let image = CGWindowListCreateImage(.null, .optionIncludingWindow,
                                                  CGWindowID(window.windowNumber),
                                                  [.boundsIgnoreFraming, .bestResolution]),
              !isBlank(image) else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }

    /// Offscreen fallback for a locked display. The frame view includes the
    /// title bar; vibrancy and the source list may draw blank.
    private func offscreenPNG(_ window: NSWindow, appearance: NSAppearance.Name) -> Data? {
        guard let target = window.contentView?.superview ?? window.contentView else { return nil }
        target.layoutSubtreeIfNeeded()
        guard let bitmap = target.bitmapImageRepForCachingDisplay(in: target.bounds) else { return nil }
        NSAppearance(named: appearance)?.performAsCurrentDrawingAppearance {
            target.cacheDisplay(in: target.bounds, to: bitmap)
        }
        return bitmap.representation(using: .png, properties: [:])
    }

    /// A frame with one colour everywhere along its diagonal came from a locked
    /// or sleeping display.
    private func isBlank(_ image: CGImage) -> Bool {
        let rep = NSBitmapImageRep(cgImage: image)
        guard rep.pixelsWide > 4, rep.pixelsHigh > 4 else { return true }
        let first = rep.colorAt(x: 1, y: 1)
        for step in 1...40 {
            let x = rep.pixelsWide * step / 41, y = rep.pixelsHigh * step / 41
            if rep.colorAt(x: x, y: y) != first { return false }
        }
        return true
    }

    func testScreens() async throws {
        _ = try outputDirectory() // Skip before constructing any fixture or window.
        let f = try await fixture()
        try capture("01-drives", fixture: f) { RootView() }
        let empty = try await fixture(empty: true)
        try capture("02-drives-empty", fixture: empty) { RootView() }
        f.store.selection = .drive(f.field.id)
        try capture("03-ventoy", fixture: f) { RootView() }
        f.store.selection = .drive(f.archive.id)
        try capture("04-disconnected", fixture: f) { RootView() }
        f.store.selection = .drive(f.rescue.id)
        try capture("05-flashed", fixture: f) { RootView() }
        try capture("06-register", fixture: f, size: NSSize(width: 520, height: 230)) { RegisterDriveSheet() }
        let plan = f.store.updatePlan(driveID: f.field.id, assignmentIDs: [f.field.assignments[0].id, f.field.assignments[1].id])
        XCTAssertEqual(plan.items.count, 2)
        try capture("07-update-confirm", fixture: f, size: NSSize(width: 460, height: 400)) {
            UpdateConfirmationSheet(plan: plan) { _ in XCTFail("Snapshot must not update") }
        }
        let flash = try XCTUnwrap(f.store.flashPlan(driveID: f.rescue.id))
        XCTAssertTrue(flash.canFlash)
        try capture("08-flash-confirm", fixture: f, size: NSSize(width: 520, height: 490)) {
            FlashConfirmationSheet(plan: flash, verifyByDefault: true) { _ in XCTFail("Snapshot must not flash") }
        }
        var blocked = flash
        blocked.gateFailure = .notAttached(deviceName: "Rescue stick")
        try capture("09-flash-blocked", fixture: f, size: NSSize(width: 520, height: 540)) {
            FlashConfirmationSheet(plan: blocked, verifyByDefault: true) { _ in XCTFail("Snapshot must not flash") }
        }
        seedActivity(f)
        try capture("10-activity", fixture: f) { ActivityView() }
        try capture("11-activity-empty", fixture: empty) { ActivityView() }
        try capture("12-catalog", fixture: f) { CatalogView() }
        try capture("13-custom-source", fixture: f, size: NSSize(width: 560, height: 620)) { CustomSourceSheet(existing: nil) }
        let manual = f.store.updatePlan(driveID: f.field.id, assignmentIDs: [f.field.assignments[3].id])
        try capture("14-windows-manual", fixture: f, size: NSSize(width: 500, height: 560)) {
            WindowsManualSheet(item: manual.items[0], downloadPage: URL(string: "https://example.invalid/windows"))
        }
        f.store.selection = .settings
        try capture("15-settings", fixture: f) { RootView() }
        // Added by the 2026 redesign: no "before" exists for these.
        try capture("16-about", fixture: f, size: NSSize(width: 400, height: 500)) { AboutSheet() }
    }

    func seedActivity(_ f: Fixture) {
        let a = f.field.assignments[0]
        f.store.operations = [UpdateOperationState(id: UUID(), driveID: f.field.id, driveName: "Field kit",
            assignmentID: a.id, entryID: a.entryID, channelID: a.channelID, title: "Ubuntu Desktop · LTS",
            fileName: "ubuntu-24.04.4-desktop-amd64.iso", version: "24.04.4", phase: .downloading,
            completedBytes: 1 << 30, totalBytes: 4 << 30, bytesPerSecond: 24_000_000, eta: 134, cacheKey: "fixture")]
        f.store.interruptedDownloads = [InterruptedDownload(id: "fixture-paused",
            sourceURL: URL(string: "https://example.invalid/server.iso")!, fileName: "ubuntu-server.iso",
            expectedSizeBytes: 3 << 30, bytesDownloaded: 512 << 20, driveID: f.field.id, driveName: "Field kit",
            entryID: "ubuntu-server", channelID: "lts", interruptedAt: date, wasPaused: true)]
        for (index, outcome) in [HistoryEvent.Outcome.succeeded, .failed, .cancelled].enumerated() {
            f.store.appendHistory(HistoryEvent(date: date.addingTimeInterval(Double(-index * 3600)),
                driveName: index == 0 ? "Rescue stick" : "Field kit", entryID: a.entryID, channelID: a.channelID,
                fileName: "ubuntu-desktop.iso", version: VersionToken.parse("24.04.4"), outcome: outcome,
                message: outcome == .failed ? "The download was interrupted." : nil))
        }
    }
}
