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
            DriveSettingsSheet(driveID: field.id, isoFolderDraft: .constant(field.isoFolder))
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
            AssignmentRemovalConfirm(assignment: field.assignments[0], driveID: field.id) { _ in
                XCTFail("Snapshot must not remove")
            }
        }
        try captureSheet("28-unregister-confirm", fixture: f, width: 460) {
            ConfirmSheet(title: "Stop managing “\(field.displayName)”?",
                         message: "Isotope forgets this drive and its assignments. Nothing on the drive is deleted or changed.",
                         confirmTitle: "Unregister") { XCTFail("Snapshot must not unregister") }
        }
        try captureSheet("29-delete-file-confirm", fixture: f, width: 460) {
            ConfirmSheet(title: "Delete “mystery.iso” from the drive?",
                         message: "The file is deleted permanently, not moved to the Trash.",
                         confirmTitle: "Delete", confirmIcon: "trash") { XCTFail("Snapshot must not delete") }
        }
        try captureSheet("30-flashed-settings", fixture: f, width: 520) {
            FlashedDriveSettingsSheet(driveID: f.rescue.id)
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
    }

    /// `capture(_:fixture:size:view:)` measures a sheet before `BrandSheet`
    /// has reported its content height, so every sheet came out at the 160pt
    /// minimum. This lets the layout settle first, then sizes the window to it.
    func captureSheet<V: View>(_ name: String, fixture: Fixture, width: CGFloat,
                               @ViewBuilder view: () -> V) throws {
        let directory = try outputDirectory()
        for (suffix, appearance, scheme) in [("light", NSAppearance.Name.aqua, ColorScheme.light),
                                               ("dark", NSAppearance.Name.darkAqua, ColorScheme.dark)] {
            let hosting = NSHostingView(rootView: view().environment(fixture.store)
                .environment(fixture.monitor).environment(\.colorScheme, scheme)
                .frame(width: width))
            let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: width, height: 400),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: appearance)
            window.contentView = hosting
            NSApplication.shared.setActivationPolicy(.regular)
            NSApplication.shared.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
            defer { window.orderOut(nil); window.close() }
            for _ in 0..<6 {
                RunLoop.main.run(until: Date().addingTimeInterval(0.1))
                hosting.layoutSubtreeIfNeeded()
                let height = min(max(hosting.fittingSize.height, 160), 820)
                window.setContentSize(NSSize(width: width, height: height))
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            hosting.layoutSubtreeIfNeeded()
            typealias WindowImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
            let library = try XCTUnwrap(dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY))
            defer { dlclose(library) }
            let symbol = try XCTUnwrap(dlsym(library, "CGWindowListCreateImage"))
            let windowImage = unsafeBitCast(symbol, to: WindowImage.self)
            let image = try XCTUnwrap(windowImage(.null, 1 << 3, UInt32(window.windowNumber), 1 << 0)?.takeRetainedValue())
            let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
            try png.write(to: directory.appendingPathComponent("\(name)-\(suffix).png"))
        }
    }
}
