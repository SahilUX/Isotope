import AppKit
import SwiftUI
import IsotopeCore
import XCTest
@testable import Isotope

/// The drive pages' sheets (2026 redesign, D3). Fixture data only; every
/// action closure fails the test if it fires.
extension ScreenSnapshotTests {
    func testScreensDrives() async throws {
        _ = try outputDirectory() // Skip before constructing any fixture or window.
        let f = try await fixture()
        let field = f.field

        try captureSheet("20-assignment-stale", fixture: f, width: 520) {
            AssignmentSheet(assignmentID: field.assignments[0].id, driveID: field.id) {
                XCTFail("Snapshot must not update")
            }
        }
        try captureSheet("21-assignment-pinned", fixture: f, width: 520) {
            AssignmentSheet(assignmentID: field.assignments[2].id, driveID: field.id) {
                XCTFail("Snapshot must not update")
            }
        }
        try captureSheet("22-assignment-windows", fixture: f, width: 520) {
            AssignmentSheet(assignmentID: field.assignments[3].id, driveID: field.id) {
                XCTFail("Snapshot must not update")
            }
        }
        try captureSheet("23-drive-settings", fixture: f, width: 520) {
            DriveSettingsSheet(driveID: field.id, isoFolderDraft: .constant(field.isoFolder)) { _ in
                XCTFail("Snapshot must not unregister")
            }
        }
        try captureSheet("24-files-on-drive", fixture: f, width: 520) {
            DriveFilesSheet(driveID: field.id)
        }
        let detected = try XCTUnwrap(f.store.detectedISOs(on: field).first)
        try captureSheet("25-file-recognised", fixture: f, width: 520) {
            DriveFileSheet(driveID: field.id, item: .detected(detected))
        }
        try captureSheet("26-file-unrecognised", fixture: f, width: 520) {
            DriveFileSheet(driveID: field.id, item: .unrecognised("mystery.iso"))
        }
        try captureSheet("27-remove-confirm", fixture: f, width: 460) {
            AssignmentRemovalConfirm(removal: AssignmentRemoval(field.assignments[0], on: field), driveID: field.id) { _ in
                XCTFail("Snapshot must not remove")
            }
        }
        try captureSheet("28-unregister-confirm", fixture: f, width: 460) {
            UnregisterDriveConfirm(drive: field) { XCTFail("Snapshot must not unregister") }
        }
        try captureSheet("29-delete-file-confirm", fixture: f, width: 460) {
            ConfirmSheet(title: "Delete “mystery.iso” from the drive?",
                         message: "The file is deleted permanently, not moved to the Trash.",
                         confirmTitle: "Delete", confirmIcon: "trash") { XCTFail("Snapshot must not delete") }
        }
        try captureSheet("30-flashed-settings", fixture: f, width: 520) {
            FlashedDriveSettingsSheet(driveID: f.rescue.id) { _ in XCTFail("Snapshot must not unregister") }
        }
        try captureSheet("31-local-copy-confirm", fixture: f, width: 460) {
            LocalCopyConfirmSheet(fileName: "debian-13.2.0-amd64-netinst.iso", drive: field) {
                XCTFail("Snapshot must not copy")
            }
        }
        // Inline progress on a row and in its sheet.
        seedActivity(f)
        f.store.selection = .drive(field.id)
        try capture("32-ventoy-busy", fixture: f) { RootView() }
        try captureSheet("33-assignment-busy", fixture: f, width: 520) {
            AssignmentSheet(assignmentID: field.assignments[0].id, driveID: field.id) {
                XCTFail("Snapshot must not update")
            }
        }
        // The old ISO had to go first, so this copy can't be cancelled.
        let busy = try XCTUnwrap(f.store.operations.firstIndex {
            $0.assignmentID == field.assignments[0].id && $0.isActive
        })
        f.store.operations[busy].phase = .copying
        f.store.operations[busy].isMakingRoom = true
        try captureSheet("34-assignment-making-room", fixture: f, width: 520) {
            AssignmentSheet(assignmentID: field.assignments[0].id, driveID: field.id) {
                XCTFail("Snapshot must not update")
            }
        }
    }

    /// Sheets at a given width; `capture` sizes them to their content and
    /// renders offscreen.
    func captureSheet<V: View>(_ name: String, fixture: Fixture, width: CGFloat,
                               @ViewBuilder view: () -> V) throws {
        try capture(name, fixture: fixture, size: NSSize(width: width, height: 400), view: view)
    }
}
