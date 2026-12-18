import IsotopeCore
import SwiftUI

/// A flashed drive's settings: device read-back after flashing, and
/// Unregister alone at the bottom.
struct FlashedDriveSettingsSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let driveID: UUID
    /// Called once the user has confirmed Unregister and the confirmation has
    /// closed; the drive page unregisters after this sheet closes as well.
    let onUnregister: () -> Void

    @State private var confirmingUnregister = false
    @State private var unregistered = false

    var body: some View {
        Group {
            if let drive = store.drive(id: driveID) {
                sheet(for: drive)
            } else {
                Color.clear.frame(width: 520, height: 200)
            }
        }
        // The confirmation only records the decision. The unregister itself
        // runs in the drive page once this sheet has closed too, so the page
        // presenting both sheets is not torn down while they are still up.
        .sheet(isPresented: $confirmingUnregister, onDismiss: {
            if unregistered {
                onUnregister()
                dismiss()
            }
        }) {
            if let drive = store.drive(id: driveID) {
                UnregisterDriveConfirm(drive: drive) { unregistered = true }
            }
        }
    }

    private func sheet(for drive: ManagedDrive) -> some View {
        BrandSheet("Drive settings", subtitle: drive.displayName) {
            VStack(alignment: .leading, spacing: Space.xs) {
                Toggle("Verify the device after flashing", isOn: Binding(
                    get: { store.settings.flashVerification },
                    set: { store.settings.flashVerification = $0 }))
                    .toggleStyle(.brand)
                HelpText("Reads the whole device back and compares SHA-256 with the ISO. Roughly doubles the time a flash takes.")
            }
            .padding(.top, Space.xs)
            UnregisterDriveButton(drive: drive) { confirmingUnregister = true }
        } footer: {
            Spacer()
            Button("Done") { dismiss() }
                .buttonStyle(.plainAction)
                .keyboardShortcut(.defaultAction)
        }
    }
}
