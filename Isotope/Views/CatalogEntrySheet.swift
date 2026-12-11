import IsotopeCore
import SwiftUI

struct CatalogEntrySheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let entry: CatalogEntry
    @State private var editingEntry: CatalogEntry?
    @State private var deletionCandidate: CatalogEntry?

    private var currentEntry: CatalogEntry { store.allEntries.first { $0.id == entry.id } ?? entry }

    var body: some View {
        BrandSheet(currentEntry.name, width: 560) {
            if !currentEntry.isBuiltIn {
                HStack {
                    Text("Custom source").font(.meta).foregroundStyle(Brand.muted)
                    Button { editingEntry = currentEntry } label: { Label("Edit", systemImage: "pencil") }
                        .buttonStyle(.icon)
                }
            }
            if let homepage = currentEntry.homepage {
                Link("Project page", destination: homepage).buttonStyle(.plainAction)
            }
            ForEach(currentEntry.channels) { channel in
                channelDetails(channel)
            }
            if !currentEntry.isBuiltIn {
                Button { deletionCandidate = currentEntry } label: { Label("Delete Source…", systemImage: "trash") }
                    .buttonStyle(.destructive).padding(.top, Space.xl)
            }
        } footer: {
            Button("Done") { dismiss() }.buttonStyle(.plainAction)
        }
        .sheet(item: $editingEntry) { CustomSourceSheet(existing: $0) }
        .sheet(item: $deletionCandidate) { candidate in
            ConfirmSheet(title: "Delete “\(candidate.name)”?", message: deletionMessage(for: candidate),
                         confirmTitle: "Delete Source", confirmIcon: "trash") {
                store.removeCustomEntry(id: candidate.id)
                dismiss()
            }
        }
    }

    private func channelDetails(_ channel: Channel) -> some View {
        let key = ReleaseKey(entryID: entry.id, channelID: channel.id)
        let status = store.status(for: key)
        let release = store.release(for: key)
        return VStack(alignment: .leading, spacing: Space.m) {
            GroupHeading(channel.name)
            HelpText(MechanismCopy.summary(channel.provider))
            DetailLine(label: "Version", value: release?.displayVersion ?? "Not checked")
            if let size = release?.sizeBytes {
                DetailLine(label: "Size", value: ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
            }
            if let checkedAt = status.checkedAt ?? release?.checkedAt {
                DetailLine(label: "Last checked", value: checkedAt.formatted(date: .abbreviated, time: .shortened))
            }
            if case .checking = status { StatusLabel(.checking, "Checking…") }
            if let release, !release.isVerifiable { StatusLabel(.warning, "Unverified") }
            if let error = status.errorMessage {
                Callout(kind: .failure, title: "Check failed", message: error)
            }
        }.padding(.vertical, Space.s)
    }

    // PRD F11: removing a source never removes drive files.
    private func deletionMessage(for entry: CatalogEntry) -> String {
        let drives = store.drivesUsing(entryID: entry.id)
        guard !drives.isEmpty else {
            return "This removes the source from the catalog. No files are deleted."
        }
        let names = drives.map(\.displayName).joined(separator: ", ")
        return "This source is assigned to \(names). Those assignments will stop updating. "
            + "No files on the drive are deleted."
    }
}
