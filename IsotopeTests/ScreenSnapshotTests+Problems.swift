import AppKit
import SwiftUI
import IsotopeCore
import XCTest
@testable import Isotope

/// What the pages show when something is wrong or ambiguous (70–79).
extension ScreenSnapshotTests {
    func testScreensProblems() async throws {
        _ = try outputDirectory() // Skip before constructing any fixture or window.

        // The Drives page names an unreadable file while its list is empty.
        let empty = try await fixture(empty: true, unreadable: ["drives.json"])
        XCTAssertNotNil(empty.store.lastLoadError)
        try capture("70-unreadable-drives", fixture: empty) { RootView() }

        // drives.json has been saved again, the other one has not.
        let damaged = try await fixture(unreadable: ["drives.json", "custom-sources.json"])
        XCTAssertEqual(damaged.store.lastLoadError?.contains("drives.unreadable.json"), true)
        damaged.store.selection = .catalog
        try capture("71-unreadable-catalog", fixture: damaged) { RootView() }
        // Tall enough for the message, which is under the history.
        damaged.store.selection = .settings
        try capture("72-unreadable-settings", fixture: damaged, size: NSSize(width: 1040, height: 1500)) { RootView() }

        let f = try await fixture()
        f.store.flashEjectFailures[f.rescue.id] = "The disk is in use by another program. Don’t unplug it yet: close what is using it and try again."
        f.store.selection = .drive(f.rescue.id)
        try capture("73-not-ejected", fixture: f) { RootView() }

        // Told apart by size, then by when they were last seen, then by volume.
        let twins = try await fixture(empty: true)
        for (index, size) in [Int64(64), 64, 32, 32].enumerated() {
            twins.store.addDrive(ManagedDrive(volumeUUID: "FIXTURE-TWIN-\(index)", displayName: "Ventoy", bookmark: Data(),
                                              lastSeenAt: date.addingTimeInterval(Double(-min(index, 2)) * 3600),
                                              capacityBytes: size << 30))
        }
        twins.store.selection = .drive(twins.store.drives[0].id)
        try capture("74-same-name", fixture: twins) { RootView() }
    }
}
