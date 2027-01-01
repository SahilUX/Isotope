import IsotopeCore
import SwiftUI

/// Navigation shell (DESIGN §5): a brand sidebar with Drives, each drive,
/// Catalog, Activity and Settings, and the selected page in the detail column.
struct RootView: View {
    @Environment(AppStore.self) private var store
    @State private var ejectError: String?
    /// PRD F5: the drive whose sidebar Unregister… is being confirmed.
    @State private var unregistering: ManagedDrive?
    /// Set by the confirmation; acted on once it has closed, so a refusal's
    /// error sheet is not presented while the confirmation is still up.
    @State private var unregisterConfirmed: ManagedDrive?
    @State private var unregisterError: String?

    var body: some View {
        @Bindable var store = store
        NavigationSplitView {
            Sidebar()
                .toolbar(removing: .sidebarToggle)
                .frame(minWidth: 210, idealWidth: 230)
                .navigationSplitViewColumnWidth(min: 210, ideal: 230, max: 300)
        } detail: {
            // The detail column carries its own minimum; together with the
            // sidebar's it gives the window a sane floor without ever making the
            // split view wider than the window (see `IsotopeApp`).
            detail
                .frame(minWidth: 560, minHeight: 420)
                .background(Brand.ground)
        }
        .navigationTitle("")
        .toolbarBackground(Brand.ground, for: .windowToolbar)
        .tint(Brand.ink)
        .sheet(isPresented: $store.presentingAbout) {
            AboutSheet()
        }
        .environment(\.ejectFromSidebar, eject)
        .environment(\.unregisterFromSidebar) { unregistering = $0 }
        // PRD F5: the same confirmation as the drive's settings sheet, and the
        // same store call, which refuses while the drive has work in flight.
        .sheet(item: $unregistering, onDismiss: unregisterIfConfirmed) { drive in
            UnregisterDriveConfirm(drive: drive) { unregisterConfirmed = drive }
        }
        .sheet(isPresented: Binding(get: { unregisterError != nil },
                                    set: { if !$0 { unregisterError = nil } })) {
            ConfirmSheet(title: "Unregister failed", message: unregisterError ?? "", confirmTitle: "OK",
                         isDestructive: false, showsCancel: false) { unregisterError = nil }
        }
        .sheet(isPresented: Binding(get: { ejectError != nil }, set: { if !$0 { ejectError = nil } })) {
            ConfirmSheet(title: "Eject failed", message: ejectError ?? "", confirmTitle: "OK",
                         isDestructive: false, showsCancel: false) { ejectError = nil }
        }
    }

    private func unregisterIfConfirmed() {
        guard let drive = unregisterConfirmed else { return }
        unregisterConfirmed = nil
        guard !store.unregisterDrive(id: drive.id) else { return }
        unregisterError = store.drive(id: drive.id).flatMap { store.unregisterBlocker(for: $0) }
            ?? "The drive could not be unregistered."
    }

    /// PRD F72 (amended): the sidebar row keeps Eject as a context-menu shortcut.
    private func eject(_ drive: ManagedDrive) {
        do {
            try store.ejectAnyDrive(driveID: drive.id)
        } catch {
            ejectError = error.localizedDescription
        }
    }

    @ViewBuilder
    private var detail: some View {
        switch store.selection {
        case .drives, .none:
            DrivesView()
        case .drive(let id):
            // A new identity per drive: switching drives (another window, a
            // notification) tears down the page and any sheet it had open
            // rather than retargeting them to the newly selected drive.
            DriveDetailView(driveID: id)
                .id(id)
        case .catalog:
            CatalogView()
        case .activity:
            ActivityView()
        case .settings:
            SettingsView()
        }
    }
}

// MARK: - Sidebar

/// Drawn by hand rather than as a `List`: the selected row is lime with ink
/// text (white on lime is never used), and the rows sit on the brand grey.
private struct Sidebar: View {
    @Environment(AppStore.self) private var store
    @Environment(\.ejectFromSidebar) private var ejectFromSidebar
    @Environment(\.unregisterFromSidebar) private var unregisterFromSidebar

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    brandHeader
                        .padding(.bottom, Space.l)
                    SidebarItem(title: "All Drives", icon: "externaldrive",
                                selection: .drives)
                    ForEach(store.drives) { drive in
                        SidebarItem(title: drive.displayName,
                                    detail: store.distinction(of: drive),
                                    icon: drive.isFlashed ? "memorychip" : "externaldrive.fill",
                                    selection: .drive(drive.id),
                                    status: store.status(of: drive),
                                    awayUpdates: store.knownUpdatesWhileAway(on: drive).count,
                                    indent: true)
                            .contextMenu { contextMenu(for: drive) }
                    }
                    Spacer().frame(height: Space.l)
                    SidebarItem(title: "Catalog", icon: "square.grid.2x2", selection: .catalog)
                    SidebarItem(title: "Activity", icon: "arrow.down.circle", selection: .activity,
                                badge: activeCount)
                    SidebarItem(title: "Settings", icon: "gearshape", selection: .settings)
                }
                .padding(.horizontal, Space.m)
                .padding(.top, Space.s)
            }
            footer
        }
        .background(Brand.sidebar)
    }

    /// PRD F72 / F5: Eject for a connected drive, and Unregister for every
    /// drive, connected or not. The line underneath says why either is disabled:
    /// whatever holds back Eject holds back Unregister too.
    @ViewBuilder
    private func contextMenu(for drive: ManagedDrive) -> some View {
        if store.isConnected(drive) {
            Button("Eject “\(drive.displayName)”") { ejectFromSidebar(drive) }
                .disabled(!store.canEject(drive))
                .help(store.canEject(drive) ? "" : store.busyReason(for: drive))
            Divider()
        }
        let blocker = store.unregisterBlocker(for: drive)
        Button("Unregister “\(drive.displayName)”…") { unregisterFromSidebar(drive) }
            .disabled(blocker != nil)
        if let blocker {
            Text(blocker)
        }
    }

    /// The wordmark only: the app icon already sits in the Dock and the
    /// About sheet, so it is not repeated inside the window (Sahil, 2026-12-12).
    private var brandHeader: some View {
        Text("Isotope")
            .font(.display(24))
            .foregroundStyle(Brand.ink)
            .padding(.horizontal, Space.xs)
            .accessibilityAddTraits(.isHeader)
    }

    private var activeCount: Int? {
        let count = store.operations.filter(\.isActive).count
        return count > 0 ? count : nil
    }

    /// Secondary information: small, muted, at the bottom.
    private var footer: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text(checkSummary)
                .font(.meta)
                .foregroundStyle(Brand.muted)
                .fixedSize(horizontal: false, vertical: true)
            Button(store.isCheckingCatalog ? "Checking…" : "Check now") {
                Task { await store.refreshCatalog() }
            }
            .buttonStyle(PlainActionStyle(size: 12))
            .disabled(store.isCheckingCatalog)
            .help("Check every source for new releases now (⌘R)")
        }
        .padding(.horizontal, Space.l + Space.xs)
        .padding(.vertical, Space.l)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var checkSummary: String {
        let interval = store.refreshInterval
        let every: String
        switch interval {
        case 3600: every = "every hour"
        case 24 * 3600: every = "once a day"
        default: every = "every \(Int(interval / 3600)) hours"
        }
        guard let last = store.lastCheckStartedAt else { return "Checks \(every)" }
        return "Checks \(every) · last \(last.formatted(.relative(presentation: .named)))"
    }
}

private struct SidebarItem: View {
    @Environment(AppStore.self) private var store
    let title: String
    /// PRD F87: what tells this drive from another of the same name.
    var detail: String?
    let icon: String
    let selection: SidebarSelection
    var status: DriveStatus?
    var badge: Int?
    /// Updates known for an unplugged drive: a muted number beside its grey dot.
    var awayUpdates = 0
    var indent = false
    @State private var hovering = false

    private var isSelected: Bool { (store.selection ?? .drives) == selection }

    private var spokenLabel: String {
        var parts = [title]
        if let detail { parts.append(detail) }
        if let status { parts.append(status.summary) }
        if awayUpdates > 0 { parts.append("\(PendingWork(updates: awayUpdates).summary), as of the last scan") }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        Button {
            store.selection = selection
        } label: {
            HStack(spacing: Space.s) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.brand(14, weight: isSelected ? .semibold : .regular))
                        .lineLimit(1)
                    if let detail {
                        // Wraps: what differs is at the end.
                        Text(detail)
                            .font(.meta)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .foregroundStyle(isSelected ? Brand.onAccent : Brand.muted)
                    }
                }
                .truncationMode(.tail)
                .help(detail.map { "\(title) · \($0)" } ?? "")
                Spacer(minLength: Space.xs)
                if awayUpdates > 0 {
                    Text("\(awayUpdates)")
                        .font(.metaStrong)
                        .monospacedDigit()
                        .foregroundStyle(isSelected ? Brand.onAccent : Brand.muted)
                        .help("\(PendingWork(updates: awayUpdates).summary), as of the last scan")
                }
                if let status {
                    DriveStatusDot(status: status, onLime: isSelected)
                }
                if let badge {
                    Text("\(badge)")
                        .font(.metaStrong)
                        .monospacedDigit()
                        .foregroundStyle(Brand.onAccent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(isSelected ? Color.white.opacity(0.6) : Brand.lime))
                }
            }
            .foregroundStyle(isSelected ? Brand.onAccent : Brand.ink)
            .padding(.leading, indent ? Space.l : Space.s)
            .padding(.trailing, Space.s)
            .padding(.vertical, detail == nil ? 0 : 6)
            .frame(minHeight: detail == nil ? 32 : 46)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? Brand.lime : hovering ? Brand.hairline : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel(spokenLabel)
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
    }
}

private struct EjectFromSidebarKey: EnvironmentKey {
    static let defaultValue: (ManagedDrive) -> Void = { _ in }
}

extension EnvironmentValues {
    /// RootView owns the eject and its error; the sidebar only asks for it.
    fileprivate var ejectFromSidebar: (ManagedDrive) -> Void {
        get { self[EjectFromSidebarKey.self] }
        set { self[EjectFromSidebarKey.self] = newValue }
    }

    /// RootView owns the Unregister confirmation; the sidebar only asks for it.
    fileprivate var unregisterFromSidebar: (ManagedDrive) -> Void {
        get { self[UnregisterFromSidebarKey.self] }
        set { self[UnregisterFromSidebarKey.self] = newValue }
    }
}

private struct UnregisterFromSidebarKey: EnvironmentKey {
    static let defaultValue: (ManagedDrive) -> Void = { _ in }
}
