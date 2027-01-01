import IsotopeCore
import SwiftUI

/// D3: one assignment's details over the drive page. What is installed and
/// what is current, the update policy (PRD F33/F34), the Update or Get ISO…
/// action as the one primary when the row would offer it (PRD F17, F46), and
/// Remove… alone at the bottom (PRD F71).
struct AssignmentSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let assignmentID: UUID
    let driveID: UUID
    /// The drive page asks for the update once this sheet has closed.
    let onUpdate: () -> Void

    /// Held while the removal confirmation is open, so this sheet can still
    /// draw the assignment for the moment after it is removed.
    @State private var removal: AssignmentRemoval?
    @State private var removed = false
    @State private var error: String?

    var body: some View {
        let live = store.drive(id: driveID)?.assignments.first { $0.id == assignmentID }
        Group {
            if let assignment = live ?? removal?.assignment {
                sheet(AssignmentFacts(store: store, assignment: assignment, driveID: driveID))
            } else {
                Color.clear.frame(width: 520, height: 200)
            }
        }
        .sheet(item: $removal, onDismiss: { if removed { dismiss() } }) { removal in
            AssignmentRemovalConfirm(removal: removal, driveID: driveID) { failure in
                if let failure { error = failure } else { removed = true }
            }
            .environment(store)
        }
    }

    private func sheet(_ facts: AssignmentFacts) -> some View {
        let assignment = facts.assignment
        let driveName = store.drive(id: driveID)?.displayName ?? ""
        let showsPrimary = !assignment.isPinned && facts.showsUpdateButton && facts.activeOperation == nil
        return BrandSheet(facts.title, subtitle: driveName.isEmpty ? nil : "On \(driveName)") {
            if let error {
                Callout(kind: .failure, title: "Action failed", message: error)
            }
            VStack(alignment: .leading, spacing: Space.s) {
                Text(headline(facts))
                    .font(.brand(20, weight: .semibold))
                    .foregroundStyle(Brand.ink)
                if let operation = facts.activeOperation {
                    OperationProgressView(operation: operation, barWidth: nil, showsServer: true)
                    HStack(spacing: Space.s) {
                        OperationActions(operation: operation)
                    }
                    .buttonStyle(.plainAction)
                } else {
                    facts.statusLabel
                }
                if let explanation = explanation(facts) {
                    HelpText(explanation)
                }
            }
            details(facts)
                .padding(.top, Space.xs)
            policy(facts)
                .padding(.top, Space.s)
            Button("Remove…") { removal = AssignmentRemoval(assignment, on: store.drive(id: driveID)) }
                .buttonStyle(.destructive)
                .help("Stop tracking this ISO, and optionally delete it from the drive")
                .padding(.top, Space.l)
        } footer: {
            if showsPrimary {
                Button("Close") { dismiss() }
                    .buttonStyle(.plainAction)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button(facts.actionTitle) {
                    onUpdate()
                    dismiss()
                }
                .buttonStyle(.primary)
                .keyboardShortcut(.defaultAction)
                .disabled(!facts.isUpdatable)
                .help(facts.updateHelp)
            } else {
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.plainAction)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    /// "24.04.3 → 24.04.4", the release alone when there is nothing to replace,
    /// or the held version alone when pinned.
    private func headline(_ facts: AssignmentFacts) -> String {
        if facts.assignment.installed == nil, !facts.assignment.isPinned {
            return store.release(for: facts.assignment)?.displayVersion ?? "Not installed"
        }
        let installed = facts.assignment.installed?.displayVersion ?? "Not installed"
        guard !facts.assignment.isPinned else { return installed }
        let latest = store.release(for: facts.assignment)?.displayVersion ?? "unknown"
        return "\(installed) → \(latest)"
    }

    /// The tooltips the row carries, spelled out where there is room.
    private func explanation(_ facts: AssignmentFacts) -> String? {
        if facts.activeOperation != nil { return nil }
        switch store.staleness(of: facts.assignment) {
        case .buildBehind: return AssignmentFacts.buildBehindHelp
        case .upToDate:
            let help = facts.upToDateHelp
            return help == "This is the latest release" ? nil : help
        default: return nil
        }
    }

    @ViewBuilder
    private func details(_ facts: AssignmentFacts) -> some View {
        let assignment = facts.assignment
        VStack(alignment: .leading, spacing: Space.s) {
            if let installed = assignment.installed {
                DetailLine(label: "File", value: installed.fileName, monospaced: true)
                if !facts.sizeText.isEmpty {
                    DetailLine(label: "Size", value: String(facts.sizeText.dropFirst(3)))
                }
                DetailLine(label: "Placed", value: installed.updatedAt.formatted(date: .abbreviated, time: .shortened))
            }
            // The headline already says it unless the version is pinned.
            if assignment.isPinned, let release = store.release(for: assignment) {
                DetailLine(label: "Latest release", value: release.displayVersion)
            }
        }
    }

    /// PRD F33/F34: Track Latest or Keep as Is, with the same rules as the
    /// row's context menu.
    @ViewBuilder
    private func policy(_ facts: AssignmentFacts) -> some View {
        let pinned = facts.assignment.isPinned
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.l) {
                Text("Updates").font(.body).foregroundStyle(Brand.ink)
                Spacer(minLength: Space.m)
                Menu {
                    Button {
                        facts.setPolicy(.trackLatest)
                    } label: {
                        if pinned { Text("Track Latest") } else { Label("Track Latest", systemImage: "checkmark") }
                    }
                    .disabled(!facts.canTrackLatest)
                    Button {
                        facts.setPolicy(.keepAsIs)
                    } label: {
                        if pinned { Label("Keep as Is (Pin)", systemImage: "checkmark") } else { Text("Keep as Is (Pin)") }
                    }
                    .disabled(pinned)
                } label: {
                    BrandMenuLabel(text: pinned ? "Keep as is" : "Track latest")
                }
                .bareMenu()
                .help(facts.pinHelp)
                .accessibilityLabel("Update policy")
            }
            HelpText(policyHelp(facts))
        }
    }

    private func policyHelp(_ facts: AssignmentFacts) -> String {
        guard facts.assignment.isPinned else {
            return "Isotope offers each new release. Keep as is stops updates and never touches the file."
        }
        return facts.canTrackLatest
            ? "Pinned: Isotope never updates or touches this file."
            : "Pinned. Another assignment already tracks the latest release of this channel."
    }
}

/// What the removal confirmation shows, as it was when it opened.
struct AssignmentRemoval: Identifiable {
    let assignment: Assignment
    /// The ISO that Delete ISO may delete.
    let iso: ConfirmedISODeletion?

    var id: UUID { assignment.id }

    init(_ assignment: Assignment, on drive: ManagedDrive?) {
        self.assignment = assignment
        iso = assignment.installed.flatMap { installed in
            drive.map { ConfirmedISODeletion(installed: installed, isoFolder: $0.isoFolder) }
        }
    }
}

/// PRD F71: one entry point, two outcomes. Untracking and deleting are the
/// same decision — "I don't want this here" — made at different strengths, so
/// they are offered side by side rather than as two menu items the user has to
/// tell apart.
struct AssignmentRemovalConfirm: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let removal: AssignmentRemoval
    let driveID: UUID
    /// The error text when the removal failed, nil when it worked.
    let onFinished: (String?) -> Void

    // Built on BrandSheet rather than ConfirmSheet so the two outcomes keep
    // their full labels beside Cancel at this width.
    var body: some View {
        let facts = AssignmentFacts(store: store, assignment: removal.assignment, driveID: driveID)
        BrandSheet("Remove \(facts.title)?", width: 460) {
            Text(facts.removalMessage)
                .font(.body)
                .foregroundStyle(Brand.ink)
                .fixedSize(horizontal: false, vertical: true)
        } footer: {
            Button("Cancel") { dismiss() }
                .buttonStyle(.plainAction)
                .keyboardShortcut(.cancelAction)
            Spacer()
            if facts.deleteBlocker == nil, let iso = removal.iso {
                // The message names both outcomes in these words.
                Button("Stop Tracking") {
                    remove(deleting: nil)
                    dismiss()
                }
                .buttonStyle(.plainAction)
                .fixedSize()
                Button {
                    remove(deleting: iso)
                    dismiss()
                } label: {
                    Label("Delete ISO", systemImage: "trash")
                }
                .buttonStyle(.destructive)
                .fixedSize()
            } else {
                Button("Stop Tracking, Keep File") {
                    remove(deleting: nil)
                    dismiss()
                }
                .buttonStyle(.destructive)
                .fixedSize()
            }
        }
    }

    private func remove(deleting iso: ConfirmedISODeletion?) {
        do {
            try store.removeAssignment(id: removal.assignment.id, from: driveID, deleting: iso)
            onFinished(nil)
        } catch {
            onFinished(error.localizedDescription)
        }
    }
}
