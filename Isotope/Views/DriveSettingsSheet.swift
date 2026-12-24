import AppKit
import IsotopeCore
import SwiftUI

/// A Ventoy drive's settings: volume UUID, ISO folder (PRD F6), keep old
/// versions, last scan, and Unregister alone at the bottom.
struct DriveSettingsSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let driveID: UUID
    /// The drive page owns the draft so it survives the sheet closing.
    @Binding var isoFolderDraft: String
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
    @State private var error: String?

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
            if let error {
                Callout(kind: .failure, title: "Action failed", message: error)
            }
            VStack(alignment: .leading, spacing: Space.l) {
                DriveNameField(drive: drive)
                DetailLine(label: "Volume UUID", value: drive.volumeUUID, monospaced: true)
                folderRow(for: drive)
                Toggle("Keep old versions after an update", isOn: Binding(
                    get: { drive.keepOldVersions },
                    set: { store.setKeepOldVersions($0, for: drive.id) }))
                    .toggleStyle(.brand)
                if let scanned = store.lastScanAt[drive.id] {
                    DetailLine(label: "Last scan",
                               value: scanned.formatted(date: .abbreviated, time: .shortened))
                }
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

    private func folderRow(for drive: ManagedDrive) -> some View {
        HStack(alignment: .top, spacing: Space.l) {
            Text("ISO folder")
                .font(.meta)
                .foregroundStyle(Brand.muted)
                .frame(width: 120, alignment: .leading)
                .padding(.top, 8)
            VStack(alignment: .leading, spacing: Space.xs) {
                HStack(spacing: Space.m) {
                    TextField("Volume root", text: $isoFolderDraft)
                        .textFieldStyle(.brand)
                        .onSubmit { store.setISOFolder(normalizedFolder, for: drive.id) }
                    // PRD F6: pick the folder rather than type a path — the
                    // panel is rooted at the drive so it cannot wander off it.
                    Button("Choose…") { chooseISOFolder(for: drive) }
                        .buttonStyle(.plainAction)
                        .disabled(!store.isConnected(drive))
                        .help(store.isConnected(drive)
                              ? "Browse the drive for the folder Isotope should write to"
                              : "Connect the drive to browse it")
                    if !isoFolderDraft.isEmpty {
                        Button("Use Root") {
                            isoFolderDraft = ""
                            store.setISOFolder("", for: drive.id)
                        }
                        .buttonStyle(.plainAction)
                    }
                }
                HelpText("Press Return to save a typed path. Empty means the root of the drive.")
            }
        }
    }

    /// PRD F6 / F22: a standard open panel rooted at the drive, so the stored
    /// folder is always a path *inside* the volume Isotope manages.
    private func chooseISOFolder(for drive: ManagedDrive) {
        guard let volume = store.volumeInfo(for: drive)?.url else {
            error = "Connect “\(drive.displayName)” to choose a folder on it."
            return
        }
        let panel = NSOpenPanel()
        panel.title = "ISO Folder"
        panel.message = "Choose the folder on “\(drive.displayName)” where Isotope keeps ISOs."
        panel.prompt = "Use Folder"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.directoryURL = volume
        guard panel.runModal() == .OK, let chosen = panel.url else { return }
        guard let relative = DriveDetailView.relativePath(of: chosen, inside: volume) else {
            error = "That folder is not on “\(drive.displayName)”. Choose a folder on the drive itself."
            return
        }
        isoFolderDraft = relative
        store.setISOFolder(relative, for: drive.id)
    }

    /// Trim the hand-typed folder so "/ISOs/" and "ISOs" behave the same.
    private var normalizedFolder: String {
        isoFolderDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
}
