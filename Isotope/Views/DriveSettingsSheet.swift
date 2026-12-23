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

    @State private var confirmingUnregister = false
    @State private var unregistered = false
    @State private var error: String?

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
                         message: "Isotope forgets this drive and its assignments. Nothing on the drive is deleted or changed.",
                         confirmTitle: "Unregister") {
                store.unregisterDrive(id: driveID)
                unregistered = true
            }
        }
    }

    private func sheet(for drive: ManagedDrive) -> some View {
        BrandSheet("Drive settings", subtitle: drive.displayName) {
            if let error {
                Callout(kind: .failure, title: "Action failed", message: error)
            }
            VStack(alignment: .leading, spacing: Space.l) {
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
