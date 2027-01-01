import IsotopeCore
import SwiftUI

/// One file on a drive that no assignment tracks.
enum DriveFileItem: Identifiable, Equatable {
    /// PRD F41: recognised, offered for adoption.
    case detected(DetectedISO)
    /// Not recognised: Isotope never changes it on its own.
    case unrecognised(String)

    var id: String { fileName }

    var fileName: String {
        switch self {
        case .detected(let detected): return detected.fileName
        case .unrecognised(let name): return name
        }
    }
}

/// PRD F41 / F71: the ISOs on a drive that Isotope does not track. One row per
/// file; each opens its own sheet with the ways to track it and Delete from
/// Drive… at the bottom.
struct DriveFilesSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let driveID: UUID

    @State private var openFile: DriveFileItem?

    var body: some View {
        let drive = store.drive(id: driveID)
        let detected = drive.map { store.detectedISOs(on: $0) } ?? []
        let unknown = drive.map { store.unrecognizedISOFiles(on: $0) } ?? []
        BrandSheet("Files on drive", subtitle: drive?.displayName) {
            if detected.isEmpty && unknown.isEmpty {
                HelpText("Every ISO on this drive is tracked.")
            }
            if !detected.isEmpty {
                GroupHeading("Recognised",
                             detail: "Isotope recognised these ISOs but does not track them yet. Track the latest release, or keep the file exactly as it is. Either way nothing on the drive is changed.")
                    .padding(.top, Space.xs)
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(detected) { item in
                        BrandRow(icon: "sparkle.magnifyingglass",
                                 title: DriveFileSheet.title(of: item, store: store),
                                 detail: item.fileName + isoSizeText(store.isoSize(fileName: item.fileName, on: driveID)),
                                 status: { StatusLabel(.idle, "Not tracked") },
                                 action: { openFile = .detected(item) })
                    }
                }
            }
            if !unknown.isEmpty {
                GroupHeading("Unrecognised",
                             detail: "Isotope found these files but does not recognise them. It never changes them on its own.")
                    .padding(.top, Space.s)
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(unknown, id: \.self) { name in
                        let size = isoSizeText(store.isoSize(fileName: name, on: driveID))
                        BrandRow(icon: "doc.questionmark", iconTint: Brand.muted,
                                 title: name,
                                 detail: size.isEmpty ? "Size unknown" : String(size.dropFirst(3)),
                                 action: { openFile = .unrecognised(name) })
                    }
                }
            }
        } footer: {
            Spacer()
            Button("Done") { dismiss() }
                .buttonStyle(.plainAction)
                .keyboardShortcut(.defaultAction)
        }
        .sheet(item: $openFile) { item in
            DriveFileSheet(driveID: driveID, item: item)
                .environment(store)
        }
    }
}

/// One untracked file. A recognised ISO offers Track Latest (the primary) and
/// Pin as Is; nothing happens until one is pressed. Every file can be deleted,
/// alone at the bottom and always confirmed (PRD F71).
struct DriveFileSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let driveID: UUID
    let item: DriveFileItem

    /// PRD F71: "Delete from Drive" always asks first.
    @State private var pendingDeletion = false
    @State private var deleted = false
    @State private var error: String?
    /// The drive's ISO folder when this sheet opened. By the time Delete is
    /// pressed, the file name alone could mean one in another folder.
    @State private var isoFolder: String?

    var body: some View {
        BrandSheet(sheetTitle, subtitle: subtitle) {
            if let error {
                Callout(kind: .failure, title: "Action failed", message: error)
            }
            switch item {
            case .detected:
                HelpText("Isotope recognised this ISO but does not track it yet. Track the latest release, or keep the file exactly as it is. Either way nothing on the drive is changed.")
            case .unrecognised:
                HelpText("Isotope found this file but does not recognise it. It never changes it on its own.")
            }
            deleteButton
                .padding(.top, Space.l)
        } footer: {
            switch item {
            case .detected(let detected):
                Button("Close") { dismiss() }
                    .buttonStyle(.plainAction)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                // PRD F34: a second *tracker* for an entry+channel is refused, so
                // that button simply is not offered — pinning always is.
                adoptButton(detected, title: "Pin as Is", policy: .keepAsIs, primary: false,
                            help: "Track this exact file and never replace it")
                adoptButton(detected, title: "Track Latest", policy: .trackLatest, primary: true,
                            help: "Create an assignment that keeps this ISO at the latest release")
            case .unrecognised:
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.plainAction)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .onAppear { if isoFolder == nil { isoFolder = store.drive(id: driveID)?.isoFolder } }
        .sheet(isPresented: $pendingDeletion, onDismiss: { if deleted { dismiss() } }) {
            ConfirmSheet(title: "Delete “\(item.fileName)” from the drive?",
                         message: deletionMessage,
                         confirmTitle: "Delete",
                         confirmIcon: "trash") {
                delete(fileName: item.fileName)
            }
        }
    }

    private var sheetTitle: String {
        switch item {
        case .detected(let detected): return Self.title(of: detected, store: store)
        case .unrecognised(let name): return name
        }
    }

    private var subtitle: String? {
        let size = isoSizeText(store.isoSize(fileName: item.fileName, on: driveID))
        switch item {
        case .detected: return item.fileName + size
        case .unrecognised: return size.isEmpty ? nil : String(size.dropFirst(3))
        }
    }

    // MARK: Delete (PRD F71)

    @ViewBuilder
    private var deleteButton: some View {
        let blocker = store.drive(id: driveID).map { store.deleteBlocker(fileName: item.fileName, on: $0) } ?? ""
        VStack(alignment: .leading, spacing: Space.xs) {
            Button("Delete from Drive…") { pendingDeletion = true }
                .buttonStyle(.destructive)
                .disabled(blocker != nil)
                .help(blocker ?? "Delete this file from the drive")
            if let blocker, !blocker.isEmpty {
                HelpText(blocker)
            }
        }
    }

    private var deletionMessage: String {
        let size = isoSizeText(store.isoSize(fileName: item.fileName, on: driveID))
        let freed = size.isEmpty ? "" : " This frees\(size.dropFirst(2)) on the drive."
        return "The file is deleted permanently, not moved to the Trash.\(freed)"
    }

    private func delete(fileName: String) {
        do {
            try store.deleteISO(fileName: fileName, confirmedFolder: isoFolder, on: driveID)
            deleted = true
        } catch {
            self.error = error.localizedDescription
        }
    }

    // MARK: Adopt (PRD F41)

    @ViewBuilder
    private func adoptButton(_ detected: DetectedISO, title: String, policy: UpdatePolicy,
                             primary: Bool, help: String) -> some View {
        let choices = adoptableChannels(detected, policy: policy)
        if choices.count == 1, let channel = choices.first {
            if primary {
                Button(title) { adopt(detected, channelID: channel.id, policy: policy) }
                    .buttonStyle(.primary)
                    .keyboardShortcut(.defaultAction)
                    .help(help)
            } else {
                Button(title) { adopt(detected, channelID: channel.id, policy: policy) }
                    .buttonStyle(.plainAction)
                    .help(help)
            }
        } else if choices.count > 1 {
            // Ubuntu's LTS and Latest channels share one filename pattern: the
            // file says which image it is, not which channel should track it.
            Menu {
                ForEach(choices) { channel in
                    Button(channel.name) { adopt(detected, channelID: channel.id, policy: policy) }
                }
            } label: {
                if primary { PrimaryMenuLabel(title: title) } else { PlainMenuLabel(title: title) }
            }
            .bareMenu()
            .help("\(help). Choose which channel it belongs to")
        }
    }

    private func adoptableChannels(_ detected: DetectedISO, policy: UpdatePolicy) -> [Channel] {
        guard let drive = store.drive(id: driveID) else { return [] }
        return store.channels(for: detected).filter {
            store.canAdopt(detected, channelID: $0.id, policy: policy, on: drive)
        }
    }

    /// Once adopted the file is an assignment, so this sheet has nothing left to show.
    private func adopt(_ detected: DetectedISO, channelID: String, policy: UpdatePolicy) {
        store.adoptDetectedISO(detected, channelID: channelID, policy: policy, on: driveID)
        dismiss()
    }

    /// "Xubuntu — LTS 24.04.4": what Isotope thinks the file is.
    static func title(of detected: DetectedISO, store: AppStore) -> String {
        let entry = store.entry(id: detected.entryID)
        let name = entry?.name ?? detected.entryID
        let channels = store.channels(for: detected)
        // The channel is only worth naming when the entry has more than one, and
        // the file pins it down to a single one (AssignmentRow does the same).
        let channelName = channels.count == 1 && (entry?.channels.count ?? 0) > 1
            ? channels.first?.name : nil
        let base = [name, channelName].compactMap { $0 }.joined(separator: " · ")
        guard let version = detected.version?.raw else { return base }
        return "\(base) \(version)"
    }
}
