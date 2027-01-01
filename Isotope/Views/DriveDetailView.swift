import AppKit
import IsotopeCore
import SwiftUI

/// DESIGN §5: a drive page. Large title with a settings gear, the status as the
/// hero with the capacity bar, Eject · Rescan · + at the top right, one row per
/// assignment (tap for its sheet), Files on drive, and Update All pinned at the
/// bottom when more than one ISO is stale. Drive settings and Unregister live
/// in the settings sheet; recognised and unrecognised files in the files sheet.
struct DriveDetailView: View {
    @Environment(AppStore.self) private var store
    @Environment(DriveMonitor.self) private var monitor
    let driveID: UUID

    @State private var isoFolderDraft: String = ""
    @State private var actionError: String?
    /// PRD F17: nothing is downloaded until this plan is confirmed.
    @State private var pendingPlan: UpdatePlan?
    /// PRD §5.4: the Windows hand-off sheet.
    @State private var manualItem: UpdatePlanItem?
    /// D3: the assignment whose sheet is open.
    @State private var openAssignment: IdentifiedID?
    /// PRD F71: the row context menu's Remove… shortcut.
    @State private var removingAssignment: AssignmentRemoval?
    @State private var showingSettings = false
    @State private var showingFiles = false
    /// Work that has to wait until a sheet has gone: macOS shows one sheet at
    /// a time, so the update confirmation opens after the assignment sheet closes.
    @State private var afterSheet: (() -> Void)?

    var body: some View {
        Group {
            if store.drive(id: driveID)?.isFlashed == true {
                // PRD §8: a flashed drive has no ISO folder, no bookmark and one
                // image, so it gets its own detail view rather than a pile of
                // disabled controls.
                FlashedDriveDetailView(driveID: driveID)
            } else if let drive = store.drive(id: driveID) {
                content(for: drive)
                    .onAppear { isoFolderDraft = drive.isoFolder }
                    .onChange(of: driveID) { isoFolderDraft = store.drive(id: driveID)?.isoFolder ?? "" }
            } else {
                BrandPage("Drive not found") {
                    EmptyStateView(symbol: "externaldrive.badge.questionmark", title: "Nothing here",
                                   message: "This drive is no longer registered.")
                }
            }
        }
        .sheet(isPresented: showingError) {
            ConfirmSheet(title: "Action failed", message: actionError ?? "", confirmTitle: "OK",
                         isDestructive: false, showsCancel: false) { actionError = nil }
        }
        .sheet(item: $pendingPlan) { plan in
            UpdateConfirmationSheet(plan: plan) { confirmed in
                store.startUpdates(confirmed)
            }
            .environment(store)
        }
        .sheet(item: $manualItem) { item in
            WindowsManualSheet(item: item,
                               downloadPage: store.manualDownloadPage(entryID: item.entryID,
                                                                      channelID: item.channelID))
                .environment(store)
        }
        .sheet(item: $openAssignment, onDismiss: runAfterSheet) { ref in
            AssignmentSheet(assignmentID: ref.id, driveID: driveID) {
                afterSheet = { requestUpdate(assignmentID: ref.id) }
            }
            .environment(store)
        }
        .sheet(item: $removingAssignment, onDismiss: runAfterSheet) { removal in
            AssignmentRemovalConfirm(removal: removal, driveID: driveID) { error in
                if let error { afterSheet = { actionError = error } }
            }
            .environment(store)
        }
        // PRD F5: Unregister runs only after the settings sheet (and the
        // confirmation it presented) has closed, because it leaves this page.
        .sheet(isPresented: $showingSettings, onDismiss: runAfterSheet) {
            DriveSettingsSheet(driveID: driveID, isoFolderDraft: $isoFolderDraft) { confirmedID in
                afterSheet = { unregister(confirmedID) }
            }
            .environment(store)
        }
        .sheet(isPresented: $showingFiles) {
            DriveFilesSheet(driveID: driveID)
                .environment(store)
        }
    }

    private func runAfterSheet() {
        let work = afterSheet
        afterSheet = nil
        work?()
    }

    /// PRD F5 / F23: unregisters the drive the confirmation named (never
    /// whatever this page shows by now); refused if an update started while
    /// the sheets were open.
    private func unregister(_ confirmedID: UUID) {
        guard !store.unregisterDrive(id: confirmedID) else { return }
        actionError = store.drive(id: confirmedID).flatMap { store.unregisterBlocker(for: $0) }
            ?? "The drive could not be unregistered."
    }

    /// PRD F17: one row's Update button. A manual entry has nothing to confirm
    /// — it goes straight to the hand-off sheet (PRD §5.4).
    private func requestUpdate(assignmentID: UUID) {
        let plan = store.updatePlan(driveID: driveID, assignmentIDs: [assignmentID])
        guard !plan.isEmpty else { return }
        if plan.items.count == 1, let manual = plan.manualItems.first {
            manualItem = manual
        } else {
            pendingPlan = plan
        }
    }

    private func requestUpdateAll() {
        let plan = store.updatePlanForAllStale(driveID: driveID)
        guard !plan.isEmpty else { return }
        pendingPlan = plan
    }

    private var showingError: Binding<Bool> {
        Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })
    }

    @ViewBuilder
    private func content(for drive: ManagedDrive) -> some View {
        let info = store.volumeInfo(for: drive)
        BrandPage(drive.displayName,
                  titleAccessory: AnyView(SettingsGearButton { showingSettings = true })) {
            DriveHero(drive: drive)
        } trailing: {
            Button("Eject") { eject() }
                .buttonStyle(.plainAction)
                .disabled(info == nil || store.hasOperationsInFlight(drive))
                .help(store.hasOperationsInFlight(drive) ? store.busyReason(for: drive) : "")
            Button("Rescan") {
                monitor.rescan(driveID: drive.id)
            }
            .buttonStyle(.plainAction)
            .disabled(!store.isConnected(drive))
            .help(store.isConnected(drive) ? "Re-read the drive's ISO folder" : "Connect the drive to rescan")
            AddAssignmentMenu(drive: drive)
        } footer: {
            // PRD F17 batch confirmation.
            let work = store.pendingWork(on: drive)
            if work.total > 1 {
                HStack {
                    Spacer()
                    let isAllUnderWay = store.updatePlanForAllStale(driveID: drive.id).isEmpty
                    Button("\(work.verb) All") { requestUpdateAll() }
                        .buttonStyle(.primary)
                        .disabled(!store.isConnected(drive) || isAllUnderWay)
                        .help(isAllUnderWay ? "Every one of them is already under way" : "")
                }
            }
        } content: {
            VStack(alignment: .leading, spacing: Space.l) {
                callouts(for: drive)
                assignmentList(for: drive)
                filesAndFolder(for: drive)
            }
        }
    }

    // MARK: - Warnings

    @ViewBuilder
    private func callouts(for drive: ManagedDrive) -> some View {
        if let issue = store.driveIssues[drive.id] {
            DriveIssueBanner(issue: issue)
        }
        // DESIGN §6: a read-only mount is surfaced before the user starts an
        // update, not only when the pre-flight rejects it.
        if store.volumeInfo(for: drive)?.isReadOnly == true {
            Callout(kind: .warning, title: "Mounted read-only",
                    message: "“\(drive.displayName)” is mounted read-only, so Isotope cannot write to it. Check the drive's write-protect switch, or remount it.")
        }
        // PRD F76: only once the version was checked, and never for an unknown one.
        if let notice = store.ventoyVersion(for: drive)?
            .notice(trackedEntryIDs: Set(drive.assignments.map(\.entryID))) {
            Callout(kind: notice.kind == .warning ? .warning : .info, title: notice.title, message: notice.message)
        }
    }

    // MARK: - Assignments

    @ViewBuilder
    private func assignmentList(for drive: ManagedDrive) -> some View {
        if drive.assignments.isEmpty {
            Text("No ISOs assigned yet. Use + to track one.")
                .font(.body)
                .foregroundStyle(Brand.muted)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(drive.assignments) { assignment in
                    AssignmentRow(assignment: assignment, driveID: drive.id,
                                  onOpen: { openAssignment = IdentifiedID(id: assignment.id) },
                                  onUpdate: { requestUpdate(assignmentID: assignment.id) },
                                  onRemove: { removingAssignment = AssignmentRemoval(assignment, on: drive) })
                }
            }
        }
    }

    // MARK: - Files on drive (PRD F41, F71) and the folder line

    @ViewBuilder
    private func filesAndFolder(for drive: ManagedDrive) -> some View {
        let fileCount = store.detectedISOs(on: drive).count + store.unrecognizedISOFiles(on: drive).count
        VStack(alignment: .leading, spacing: Space.xs) {
            if fileCount > 0 {
                Button("Files on drive (\(fileCount))") { showingFiles = true }
                    .buttonStyle(.plainAction)
                    .help("ISOs on this drive that Isotope does not track")
            }
            Text(folderSummary(drive))
                .font(.meta)
                .foregroundStyle(Brand.muted)
        }
        .padding(.top, Space.s)
    }

    private func folderSummary(_ drive: ManagedDrive) -> String {
        let folder = drive.isoFolder.isEmpty ? "the drive's root" : "/" + drive.isoFolder
        let old = drive.keepOldVersions ? "kept" : "removed"
        return "ISOs go in \(folder) · Old versions are \(old) after an update"
    }

    private func eject() {
        do {
            try store.eject(driveID: driveID)
        } catch {
            actionError = error.localizedDescription
        }
    }

    /// "" for the volume root, "ISOs/linux" for a subfolder, nil when the
    /// chosen folder is not on the volume at all.
    static func relativePath(of folder: URL, inside volume: URL) -> String? {
        let root = volume.standardizedFileURL.resolvingSymlinksInPath().path
        let target = folder.standardizedFileURL.resolvingSymlinksInPath().path
        if target == root { return "" }
        let prefix = root.hasSuffix("/") ? root : root + "/"
        guard target.hasPrefix(prefix) else { return nil }
        return String(target.dropFirst(prefix.count))
    }
}

// MARK: - Hero

/// The status as a big line, the lime capacity bar, and free space muted.
private struct DriveHero: View {
    @Environment(AppStore.self) private var store
    let drive: ManagedDrive

    var body: some View {
        let info = store.volumeInfo(for: drive)
        VStack(alignment: .leading, spacing: Space.s) {
            DriveHeroLine(text: store.isConnected(drive) ? store.status(of: drive).summary
                          : store.knownUpdatesWhileAway(on: drive).isEmpty ? "Not connected"
                          : store.statusSummary(of: drive))
            if let note = store.awayNote(for: drive) { HelpText(note) }
            if let capacity = info?.capacityBytes ?? drive.capacityBytes, capacity > 0,
               let free = info?.availableBytes {
                let used = max(0, capacity - free)
                BrandProgressBar(fraction: Double(used) / Double(capacity))
                    .frame(maxWidth: 420)
                    .padding(.top, Space.xs)
            }
            Text(detailLine(info: info))
                .font(.meta)
                .foregroundStyle(Brand.muted)
            if info != nil { VentoyVersionRow(drive: drive) }
        }
    }

    private func detailLine(info: VolumeInfo?) -> String {
        var parts: [String] = []
        if let capacity = info?.capacityBytes ?? drive.capacityBytes, capacity > 0 {
            parts.append(capacitySummary(capacity: capacity, free: info?.availableBytes))
        }
        if store.isConnected(drive) {
            parts.append("Connected")
            if info?.isReadOnly == true { parts.append("Read-only") }
        } else if let seen = drive.lastSeenAt {
            parts.append("Last seen \(seen.formatted(date: .abbreviated, time: .shortened))")
        }
        return parts.joined(separator: " · ")
    }

    private func capacitySummary(capacity: Int64, free: Int64?) -> String {
        let total = ByteCountFormatter.string(fromByteCount: capacity, countStyle: .file)
        guard let free else { return "\(total) capacity" }
        return "\(ByteCountFormatter.string(fromByteCount: free, countStyle: .file)) free of \(total)"
    }
}

// MARK: - Ventoy version (PRD F76)

/// "Ventoy 1.1.18" or "Ventoy version unknown" and the button that makes it so.
/// Nothing reads the stick until the button is pressed.
private struct VentoyVersionRow: View {
    @Environment(AppStore.self) private var store
    let drive: ManagedDrive

    var body: some View {
        let blocker = store.ventoyCheckBlocker(for: drive)
        let reading = store.ventoyVersion(for: drive)
        HStack(spacing: Space.s) {
            if store.isCheckingVentoyVersion(drive) {
                ProgressView().controlSize(.small)
                Text("Checking Ventoy version…")
                    .font(.meta)
                    .foregroundStyle(Brand.muted)
            } else if let reading {
                Text(summary(reading))
                    .font(.meta)
                    .foregroundStyle(Brand.muted)
                    .help(help(reading))
            }
            Button("Check Ventoy version") { store.checkVentoyVersion(driveID: drive.id) }
                .buttonStyle(PlainActionStyle(size: 12))
                .disabled(blocker != nil)
                .help(blocker ?? "Reads the drive's small VTOYEFI partition, read-only. macOS asks for an administrator password.")
        }
    }

    private func summary(_ reading: VentoyVersionReading) -> String {
        reading.version.map { "Ventoy \($0)" } ?? "Ventoy version unknown"
    }

    private func help(_ reading: VentoyVersionReading) -> String {
        switch reading {
        case .known: return "Read from the drive's VTOYEFI partition"
        case .unknown(let reason): return reason
        }
    }
}

// MARK: - Warning banner (PRD F4, and PRD F40's "contents changed")

struct DriveIssueBanner: View {
    let issue: DriveIssue

    var body: some View {
        Callout(kind: .warning, title: title, message: issue.message)
    }

    private var title: String {
        switch issue {
        case .changed: return "This is not the registered drive"
        case .unreadable: return "Isotope cannot read this drive"
        case .contentsChanged: return "The contents changed"
        case .ventoyLayout: return "This is now a Ventoy drive"
        }
    }
}

// MARK: - What the row and the sheet both say about an assignment

/// The facts about one assignment that its row, its sheet and its removal
/// confirmation all show, computed in one place so they never disagree.
@MainActor
struct AssignmentFacts {
    let store: AppStore
    let assignment: Assignment
    let driveID: UUID

    var entry: CatalogEntry? { store.entry(id: assignment.entryID) }
    var channel: Channel? { entry?.channel(id: assignment.channelID) }

    var title: String {
        let name = entry?.name ?? assignment.entryID
        guard let channel, entry.map({ $0.channels.count > 1 }) == true else { return name }
        return "\(name) · \(channel.name)"
    }

    var icon: String {
        switch entry?.kind {
        case .linux: return "shippingbox"
        case .tool: return "wrench.and.screwdriver"
        case .windows: return "window.casement"
        case .custom: return "person.crop.square"
        case nil: return "questionmark.square.dashed"
        }
    }

    var activeOperation: UpdateOperationState? {
        store.operations.first { $0.assignmentID == assignment.id && $0.isActive }
    }

    var sizeText: String {
        isoSizeText(store.isoSize(fileName: assignment.installed?.fileName, on: driveID))
    }

    var versionSummary: String {
        // PRD F78: with nothing installed there is no "from", only what would be added.
        if assignment.installed == nil, !assignment.isPinned {
            return store.release(for: assignment)?.displayVersion ?? "Not installed"
        }
        let installed = assignment.installed?.displayVersion ?? "Not installed"
        // PRD F60: what this ISO takes up on the stick, where the last scan
        // could read it. Appended rather than inserted, so the version
        // comparison still reads as one phrase.
        let size = sizeText
        // PRD F33: a pinned row is about the version it holds, not the one it
        // is missing.
        guard !assignment.isPinned else { return "\(installed) · kept as is\(size)" }
        let latest = store.release(for: assignment)?.displayVersion ?? "unknown"
        return "\(installed) → \(latest)\(size)"
    }

    /// PRD F34: only one assignment of an entry+channel may track the latest.
    var canTrackLatest: Bool {
        guard let drive = store.drive(id: driveID) else { return false }
        return store.canTrackLatest(assignmentID: assignment.id, on: drive)
    }

    var pinHelp: String {
        guard assignment.isPinned else {
            return "Pin this version: Isotope stops updating it and never touches its file"
        }
        return canTrackLatest
            ? "Track the latest release again"
            : "Another assignment already tracks the latest release of this channel"
    }

    var isManual: Bool {
        channel?.provider.mechanism == .windowsManual
    }

    /// PRD F70: an up-to-date Windows row whose media build trails the current
    /// serviced build is still up to date — it holds what Microsoft serves. The
    /// gap is worth explaining, in a tooltip, rather than worth a status of its
    /// own that would never clear.
    var upToDateHelp: String {
        guard let installed = assignment.installed?.build,
              let latest = store.release(for: assignment)?.build,
              installed != latest else { return "This is the latest release" }
        return "This is the media the publisher is serving (build \(installed)). The current serviced build is \(latest), which ships through Windows Update rather than in the ISO."
    }

    static let buildBehindHelp = "This is the current release, but Microsoft has shipped a newer build of it. The download page may still offer the media you already have."

    /// PRD F46 amendment: `buildBehind` is not counted as an update — nothing
    /// downloadable is known to be newer — but it must still be *actionable*.
    /// Showing the state and then withholding the button left the user looking
    /// at "Newer build shipped" with no way to do anything about it.
    var showsUpdateButton: Bool {
        let staleness = store.staleness(of: assignment)
        return staleness.needsUpdate || staleness == .buildBehind
    }

    /// PRD F78: nothing installed, so the action is "Add".
    var isAddition: Bool { assignment.installed == nil }

    var actionTitle: String {
        if isManual { return "Get ISO…" }
        return isAddition ? "Add" : "Update"
    }

    var isUpdatable: Bool {
        guard let drive = store.drive(id: driveID), store.isConnected(drive) else { return false }
        return store.release(for: assignment) != nil
    }

    var updateHelp: String {
        guard let drive = store.drive(id: driveID) else { return "" }
        if !store.isConnected(drive) { return "Connect the drive to \(isAddition ? "add it" : "update it")" }
        if store.release(for: assignment) == nil { return "No release resolved yet. Check the catalog" }
        return isManual ? "Download this ISO from the vendor, then place it" : "Download and copy to this drive"
    }

    var deleteBlocker: String? {
        guard let drive = store.drive(id: driveID) else { return "" }
        return store.deleteBlocker(fileName: assignment.installed?.fileName, on: drive,
                                   assignmentID: assignment.id)
    }

    var removalMessage: String {
        guard let fileName = assignment.installed?.fileName else {
            return "Nothing is installed for this assignment, so only the tracking is removed."
        }
        if let blocker = deleteBlocker {
            return "“\(fileName)” stays on the drive: \(ISODeletionError.midSentence(blocker))."
        }
        let size = isoSizeText(store.isoSize(fileName: fileName, on: driveID))
        let freed = size.isEmpty ? "" : ", freeing\(size.dropFirst(2))"
        return "Delete ISO removes “\(fileName)” from the drive permanently\(freed). Stop Tracking leaves it there, listed under Files on drive."
    }

    func setPolicy(_ policy: UpdatePolicy) {
        store.setUpdatePolicy(policy, forAssignment: assignment.id, on: driveID)
    }

    /// The status word beside its symbol (never colour alone).
    @ViewBuilder
    var statusLabel: some View {
        switch store.staleness(of: assignment) {
        case .pinned:
            PinnedStatusLabel()
        case .upToDate:
            StatusLabel(.good, "Up to date")
                .help(upToDateHelp)
        case .buildBehind:
            // Not an update: Microsoft services Windows monthly but reissues
            // the ISO rarely, so a newer build may not be downloadable at all.
            StatusLabel(.idle, "Newer build shipped")
                .help(Self.buildBehindHelp)
        case .stale:
            StatusLabel(.update, "Update available")
        case .notInstalled:
            StatusLabel(.update, "To add")
        case .unknown:
            StatusLabel(.checking, "Unknown")
        }
    }
}

// MARK: - Assignment row

/// One roomy row: name, one version line, status. Tapping opens the
/// assignment's sheet; the context menu keeps the old shortcuts.
private struct AssignmentRow: View {
    @Environment(AppStore.self) private var store
    let assignment: Assignment
    let driveID: UUID
    let onOpen: () -> Void
    let onUpdate: () -> Void
    let onRemove: () -> Void

    var body: some View {
        let facts = AssignmentFacts(store: store, assignment: assignment, driveID: driveID)
        BrandRow(icon: facts.icon, title: facts.title, detail: facts.versionSummary,
                 status: {
                     // An operation in flight is this row's status: the user does
                     // not have to switch to Activity to see it moving.
                     if let operation = facts.activeOperation {
                         OperationProgressView(operation: operation, barWidth: 70)
                     } else {
                         facts.statusLabel
                     }
                 },
                 action: onOpen)
            .contextMenu {
                // The escape hatch: every row Isotope *could* update can be updated
                // on demand, whatever the comparison concluded. A row that is up to
                // date, or whose installed file could not be recognised, is not a
                // row the user should have to argue with.
                Button(facts.isManual ? "Get ISO…" : facts.isAddition ? "Add Now" : "Update Now") { onUpdate() }
                    .disabled(assignment.isPinned || !facts.isUpdatable || facts.activeOperation != nil)
                if let operation = facts.activeOperation {
                    Divider()
                    OperationActions(operation: operation)
                }
                Divider()
                Button("Track Latest") { facts.setPolicy(.trackLatest) }
                    .disabled(!facts.canTrackLatest)
                Button("Keep as Is (Pin)") { facts.setPolicy(.keepAsIs) }
                    .disabled(assignment.isPinned)
                Divider()
                Button("Remove…", role: .destructive) { onRemove() }
            }
    }
}

// MARK: - Add assignment

private struct AddAssignmentMenu: View {
    @Environment(AppStore.self) private var store
    let drive: ManagedDrive
    @State private var choosingLocalFile = false

    var body: some View {
        Menu {
            Button("Local file…", systemImage: "doc") { choosingLocalFile = true }
            Divider()
            if store.allEntries.isEmpty {
                Text("The catalog is empty")
            } else {
                // PRD F38: the same organization grouping the Catalog view uses.
                ForEach(store.allEntries.groupedByOrganization(), id: \.organization) { group in
                    Section(group.organization) {
                        ForEach(group.entries) { entry in
                            entryMenu(entry)
                        }
                    }
                }
            }
        } label: {
            IconMenuLabel(title: "Add Assignment", systemImage: "plus")
        }
        .bareMenu()
        .help("Add an ISO to this drive")
        .modifier(LocalFileActionModifier(drive: drive, choosingFile: $choosingLocalFile))
    }

    @ViewBuilder
    private func entryMenu(_ entry: CatalogEntry) -> some View {
        if entry.channels.count == 1, let channel = entry.channels.first {
            Button(entry.name) { add(entry: entry.id, channel: channel.id) }
                // PRD F34: a second *tracking* assignment of one entry+channel
                // is refused; adding one beside a pinned copy is fine.
                .disabled(!store.canAssign(entryID: entry.id, channelID: channel.id, to: drive))
        } else {
            Menu(entry.name) {
                ForEach(entry.channels) { channel in
                    Button(channel.name) { add(entry: entry.id, channel: channel.id) }
                        .disabled(!store.canAssign(entryID: entry.id, channelID: channel.id, to: drive))
                }
            }
        }
    }

    private func add(entry: String, channel: String) {
        store.addAssignment(entryID: entry, channelID: channel, to: drive.id)
    }
}
