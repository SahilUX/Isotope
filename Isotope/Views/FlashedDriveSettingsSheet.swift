import IsotopeCore
import SwiftUI

/// A flashed drive's settings: device read-back after flashing, and
/// Unregister alone at the bottom.
struct FlashedDriveSettingsSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let driveID: UUID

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
        .sheet(isPresented: $confirmingUnregister, onDismiss: { if unregistered { dismiss() } }) {
            ConfirmSheet(title: "Stop managing “\(store.drive(id: driveID)?.displayName ?? "")”?",
                         message: "Isotope forgets this device. Nothing on it is erased or changed.",
                         confirmTitle: "Unregister") {
                store.unregisterDrive(id: driveID)
                unregistered = true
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
            Button("Unregister Drive…") { confirmingUnregister = true }
                .buttonStyle(.destructive)
                .disabled(store.hasOperationsInFlight(drive))
                .padding(.top, Space.l)
        } footer: {
            Spacer()
            Button("Done") { dismiss() }
                .buttonStyle(.plainAction)
                .keyboardShortcut(.defaultAction)
        }
    }
}
