import AppKit
import IsotopeCore
import SwiftUI

/// The local-file action stays with the drive's image menu.
struct LocalFileActionModifier: ViewModifier {
    @Environment(AppStore.self) private var store
    let drive: ManagedDrive
    @Binding var choosingFile: Bool
    @State private var flashPlan: FlashPlan?
    @State private var copyFile: LocalFile?
    @State private var error: String?
    /// macOS shows one sheet at a time: a refusal raised while a confirmation
    /// sheet is closing is held here and shown once that sheet has gone.
    @State private var pendingError: String?

    func body(content: Content) -> some View {
        content
            .onChange(of: choosingFile) { _, choosing in
                guard choosing else { return }
                choosingFile = false
                let panel = NSOpenPanel()
                panel.canChooseDirectories = false
                panel.allowsMultipleSelection = false
                panel.prompt = "Choose File"
                guard panel.runModal() == .OK, let url = panel.url else { return }
                perform {
                    let file = try LocalFile(url: url)
                    if drive.isFlashed {
                        guard let device = store.attachedDevice(for: drive) else {
                            throw LocalFileError.unavailableDrive
                        }
                        flashPlan = try store.localFlashPlan(file, device: device)
                    } else {
                        copyFile = file
                    }
                }
            }
            .sheet(item: $flashPlan) { plan in
                FlashConfirmationSheet(plan: plan, verifyByDefault: store.settings.flashVerification) { verify in
                    do {
                        try store.startLocalFlash(plan, verify: verify)
                        return nil
                    } catch {
                        return error.localizedDescription
                    }
                }
            }
            .sheet(item: $copyFile, onDismiss: showPendingError) { file in
                LocalCopyConfirmSheet(fileName: file.name, drive: drive) {
                    performAfterSheet { try store.copyLocalFile(file, to: drive.id) }
                }
            }
            .sheet(isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                ConfirmSheet(title: "File action failed", message: error ?? "", confirmTitle: "OK",
                             isDestructive: false, showsCancel: false) { error = nil }
            }
    }

    private func perform(_ action: () throws -> Void) {
        do { try action() } catch { self.error = error.localizedDescription }
    }

    private func performAfterSheet(_ action: () throws -> Void) {
        do { try action() } catch { pendingError = error.localizedDescription }
    }

    private func showPendingError() {
        guard let message = pendingError else { return }
        pendingError = nil
        error = message
    }
}

/// Copying a file from the Mac onto a Ventoy drive: nothing is erased or
/// replaced, so the confirmation is a primary, not a destructive one.
struct LocalCopyConfirmSheet: View {
    let fileName: String
    let drive: ManagedDrive
    let onCopy: () -> Void

    var body: some View {
        ConfirmSheet(title: "Copy “\(fileName)” to “\(drive.displayName)”?",
                     message: "The file will be copied into this drive's configured folder: \(drive.isoFolder.isEmpty ? "/" : drive.isoFolder). Your original is kept. An existing file with the same name will not be replaced.",
                     confirmTitle: "Copy",
                     isDestructive: false,
                     onConfirm: onCopy)
    }
}
