import AppKit
import SwiftUI
import IsotopeCore
import XCTest
@testable import Isotope

extension ScreenSnapshotTests {
    func testScreensPages() async throws {
        _ = try outputDirectory()
        let f = try await fixture()
        let builtIn = try XCTUnwrap(f.store.builtInEntries.first { $0.id == "ubuntu-desktop" })
        try capture("60-catalog-entry", fixture: f, size: NSSize(width: 560, height: 600)) {
            CatalogEntrySheet(entry: builtIn)
        }
        var custom = builtIn
        custom.id = "custom-fixture"
        custom.name = "Field tools"
        custom.kind = .custom
        custom.isBuiltIn = false
        custom.channels = Array(custom.channels.prefix(1))
        f.store.addCustomEntry(custom)
        try capture("61-custom-entry", fixture: f, size: NSSize(width: 560, height: 600)) {
            CatalogEntrySheet(entry: custom)
        }
        try capture("62-clear-history", fixture: f, size: NSSize(width: 460, height: 300)) {
            ConfirmSheet(title: "Clear the update history?",
                         message: "Only the log is discarded. Nothing on any drive changes.",
                         confirmTitle: "Clear History", confirmIcon: "trash") {
                XCTFail("Snapshot must never clear history")
            }
        }
        seedActivity(f)
        f.store.operations[0].phase = .verifying
        try capture("63-activity-verifying", fixture: f) { ActivityView() }
    }
}
