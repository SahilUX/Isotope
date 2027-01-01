import AppKit
import SwiftUI
import IsotopeCore
import XCTest
@testable import Isotope

/// Sheet states added by the 2026 redesign (40–59). Fixture data only: no
/// network, no device, and every confirm closure fails the test if it fires.
extension ScreenSnapshotTests {
    func testScreensSheets() async throws {
        _ = try outputDirectory() // Skip before constructing any fixture or window.
        let f = try await fixture()

        // A second, unregistered stick with no serial number, so the flashed
        // half of registration lists a device, its detected image and the
        // weak-identity note. Fixture only: nothing enumerates real devices
        // under test.
        f.store.attachedDevices.append(FlashDevice(bsdName: "disk9", displayName: "Spare stick",
            sizeBytes: 16 << 30, isWholeDisk: true, isExternal: true,
            isRemovableOrEjectable: true, isUSB: true, isBootDisk: false,
            hardwareID: HardwareID(vendorID: 0x1234, productID: 0x9999, serialNumber: nil),
            volumeNames: ["Ubuntu 24.04.3 LTS amd64"], volumeUUIDs: ["FIXTURE-SPARE"]))
        try capture("40-register-flashed", fixture: f, size: NSSize(width: 520, height: 520)) {
            RegisterDriveSheet(initialKind: .flashed)
        }

        let custom = CatalogEntry(id: "custom-fixture", name: "SystemRescue", kind: .custom,
            homepage: URL(string: "https://example.invalid/systemrescue"),
            channels: [Channel(id: "default", name: "Default",
                               provider: .gitHubReleases(repo: "example/systemrescue", assetPattern: #"\.iso$"#))],
            isBuiltIn: false)
        try capture("41-custom-source-edit", fixture: f, size: NSSize(width: 560, height: 620)) {
            CustomSourceSheet(existing: custom)
        }

        // A mixed plan: one unverified download (no published checksum), one
        // verified, and the Windows entry that is excluded as a manual download.
        let unverified = f.field.assignments[0]
        f.store.setRelease(Release(version: try XCTUnwrap(VersionToken.parse("24.04.4")),
            isoURL: URL(string: "https://example.invalid/ubuntu.iso"),
            fileName: "ubuntu-desktop-24.04.4.iso", sha256: nil, sizeBytes: 4 << 30,
            checkedAt: date), for: unverified.releaseKey)
        let mixed = f.store.updatePlan(driveID: f.field.id, assignmentIDs: [
            f.field.assignments[0].id, f.field.assignments[1].id, f.field.assignments[3].id])
        XCTAssertEqual(mixed.items.count, 3)
        XCTAssertTrue(mixed.hasUnverified)
        XCTAssertFalse(mixed.manualItems.isEmpty)
        try capture("42-update-confirm-mixed", fixture: f, size: NSSize(width: 460, height: 600)) {
            UpdateConfirmationSheet(plan: mixed) { _ in XCTFail("Snapshot must not update") }
        }

        // The drive keeps old versions, and one of them has the new ISO's name.
        var kept = mixed
        kept.items[0].installedFileName = kept.items[0].fileName
        kept.items[0].driveKeepsOldVersions = true
        var second = kept.items[1]
        second.installedFileName = second.fileName
        second.driveKeepsOldVersions = true
        for (name, items) in [("44-update-confirm-kept-name", Array(kept.items.prefix(1))),
                              ("48-update-confirm-kept-names", [kept.items[0], second]),
                              ("45-update-confirm-kept-name-mixed", kept.items)] {
            kept.items = items
            try capture(name, fixture: f, size: NSSize(width: 460, height: 600)) {
                UpdateConfirmationSheet(plan: kept) { _ in XCTFail("Snapshot must not update") }
            }
        }

        // One ISO is kept as a pinned copy, and another update needs its name.
        var keeping = mixed
        keeping.items.removeLast()
        keeping.items[0].title = "Ubuntu Desktop · LTS"
        keeping.items[0].fromVersion = "24.04.3"
        keeping.items[0].installedFileName = "ubuntu-24.04.3-desktop-amd64.iso"
        keeping.items[0].toVersion = "24.04.4"
        keeping.items[0].fileName = "ubuntu-24.04.4-desktop-amd64.iso"
        keeping.items[1].title = "Ubuntu Desktop · Latest"
        keeping.items[1].fromVersion = "24.04.4"
        keeping.items[1].installedFileName = keeping.items[0].fileName
        keeping.items[1].toVersion = "25.10"
        keeping.items[1].fileName = "ubuntu-25.10-desktop-amd64.iso"
        for index in keeping.items.indices {
            keeping.items[index].isVerifiable = true
            keeping.items[index].replacesFileName = keeping.items[index].installedFileName
            keeping.items[index].sharedOldISO = nil
        }
        let held = HeldISO(assignmentID: keeping.items[1].id,
                           installed: InstalledISO(fileName: keeping.items[0].fileName, version: .parse("24.04.4"), placedByApp: true))
        keeping.items[0].nameHolder = .init(held: [held], fileName: keeping.items[0].fileName,
                                            title: keeping.items[1].title, isKeptAsIs: false)
        try capture("49-update-confirm-kept-not-ticked", fixture: f, size: NSSize(width: 460, height: 600)) {
            UpdateConfirmationSheet(plan: keeping) { _ in XCTFail("Snapshot must not update") }
        }
        keeping.items[1].keepReplacedAsPinned = true
        try capture("50-update-confirm-being-kept", fixture: f, size: NSSize(width: 460, height: 600)) {
            UpdateConfirmationSheet(plan: keeping) { _ in XCTFail("Snapshot must not update") }
        }
        // The one that keeps it is under way already.
        keeping.items.removeLast()
        keeping.items[0].nameHolder?.isBeingKept = true
        try capture("51-update-confirm-being-kept-alone", fixture: f, size: NSSize(width: 460, height: 600)) {
            UpdateConfirmationSheet(plan: keeping) { _ in XCTFail("Snapshot must not update") }
        }

        // The same for a Windows ISO: the file chosen by hand, and the one Microsoft offered.
        var windows = try XCTUnwrap(mixed.manualItems.first)
        windows.installedFileName = "Win11_25H2_English_x64.iso"
        windows.driveKeepsOldVersions = true
        let chosen = FoundISO(url: URL(fileURLWithPath: "/nonexistent/fixture/Win11_25H2_English_x64.iso"),
                              fileName: "Win11_25H2_English_x64.iso", sizeBytes: 7 << 30, modifiedAt: date)
        let offered = WindowsAutoDownloadFlow()
        await offered.run { .resolved(WindowsResolvedDownload(url: URL(string: "https://example.invalid/windows.iso")!,
                                                              fileName: chosen.fileName, sha256: nil)) }
        for (name, selected, flow) in [("46-windows-kept-name-chosen", chosen, WindowsAutoDownloadFlow()),
                                       ("47-windows-kept-name-offered", nil, offered)] {
            try capture(name, fixture: f, size: NSSize(width: 500, height: 900)) {
                WindowsManualSheet(item: windows, downloadPage: URL(string: "https://example.invalid/windows"),
                                   selected: selected, flow: flow)
            }
        }

        // A local image: unverified, with the raw-flash bootability warning.
        var local = try XCTUnwrap(f.store.flashPlan(driveID: f.rescue.id))
        local.isVerifiable = false
        local.localFile = URL(fileURLWithPath: "/nonexistent/fixture/rescue.img")
        try capture("43-flash-local", fixture: f, size: NSSize(width: 520, height: 600)) {
            FlashConfirmationSheet(plan: local, verifyByDefault: false) { _ in XCTFail("Snapshot must not flash"); return nil }
        }
    }
}
