import IsotopeCore
import SwiftUI

/// PRD F5: the one confirmation for Unregister, shown from the drive's settings
/// sheet and from the sidebar row's context menu. Unregistering only forgets
/// the drive; nothing on it is deleted, erased or changed.
struct UnregisterDriveConfirm: View {
    @Environment(AppStore.self) private var store
    let drive: ManagedDrive
    let onConfirm: () -> Void

    var body: some View {
        ConfirmSheet(title: "Stop managing “\(drive.displayName)”?",
                     message: Self.message(for: drive, distinction: store.distinction(of: drive)),
                     confirmTitle: "Unregister",
                     onConfirm: onConfirm)
    }

    static func message(for drive: ManagedDrive, distinction: String? = nil) -> String {
        // PRD F87: the title's name fits another drive as well, so say which.
        let which = distinction.map { "Another drive has the same name. This is the one with: \($0). " } ?? ""
        return which + (drive.isFlashed
            ? "Isotope forgets this device. Nothing on it is erased or changed."
            : "Isotope forgets this drive and its assignments. Nothing on the drive is deleted or changed.")
    }
}

/// The Unregister button at the bottom of both settings sheets: disabled while
/// the drive has work in flight (PRD F23), and then it says why underneath
/// instead of just going grey.
struct UnregisterDriveButton: View {
    @Environment(AppStore.self) private var store
    let drive: ManagedDrive
    let action: () -> Void

    var body: some View {
        let blocker = store.unregisterBlocker(for: drive)
        VStack(alignment: .leading, spacing: Space.xs) {
            Button("Unregister Drive…", action: action)
                .buttonStyle(.destructive)
                .disabled(blocker != nil)
                .help(blocker ?? "Stop managing this drive. Nothing on it is deleted or changed.")
            if let blocker {
                HelpText(blocker)
            }
        }
        .padding(.top, Space.l)
    }
}
