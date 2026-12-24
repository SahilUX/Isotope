import IsotopeCore
import SwiftUI

/// A flashed drive's settings: device read-back after flashing, and
/// Unregister alone at the bottom.
struct FlashedDriveSettingsSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let driveID: UUID
    /// Called with the id of the drive the confirmation named, once the user
    /// has confirmed Unregister and the confirmation has closed; the drive
    /// page unregisters exactly that drive after this sheet closes as well.
    let onUnregister: (UUID) -> Void

    /// The drive as it was when Unregister… was pressed, so the confirmation
    /// always renders (with Cancel) and names that drive, even if the store
    /// changes underneath it.
    @State private var confirmingUnregister: ManagedDrive?
    /// Set by the confirmation: the drive the user agreed to unregister.
    @State private var confirmedDriveID: UUID?

    var body: some View {
        Group {
            if let drive = store.drive(id: driveID) {
                sheet(for: drive)
            } else {
                // The drive was unregistered elsewhere (another window, the
                // sidebar): never leave an empty sheet with no way out.
                BrandSheet("Drive settings", subtitle: "This drive is no longer registered.") {
                    EmptyView()
                } footer: {
                    Spacer()
                    Button("Done") { dismiss() }
                        .buttonStyle(.plainAction)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        // The confirmation only records the decision. The unregister itself
        // runs in the drive page once this sheet has closed too, so the page
        // presenting both sheets is not torn down while they are still up.
        .sheet(item: $confirmingUnregister, onDismiss: {
            guard let id = confirmedDriveID else { return }
            confirmedDriveID = nil
            onUnregister(id)
            dismiss()
        }) { drive in
            UnregisterDriveConfirm(drive: drive) { confirmedDriveID = drive.id }
        }
    }

    private func sheet(for drive: ManagedDrive) -> some View {
        BrandSheet("Drive settings", subtitle: drive.displayName) {
            DriveNameField(drive: drive)
                .padding(.top, Space.xs)
            VStack(alignment: .leading, spacing: Space.xs) {
                Toggle("Verify the device after flashing", isOn: Binding(
                    get: { store.settings.flashVerification },
                    set: { store.settings.flashVerification = $0 }))
                    .toggleStyle(.brand)
                HelpText("Reads the whole device back and compares SHA-256 with the ISO. Roughly doubles the time a flash takes.")
            }
            .padding(.top, Space.xs)
            UnregisterDriveButton(drive: drive) { confirmingUnregister = drive }
        } footer: {
            Spacer()
            Button("Done") { dismiss() }
                .buttonStyle(.plainAction)
                .keyboardShortcut(.defaultAction)
        }
    }
}
