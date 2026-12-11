import IsotopeCore
import SwiftUI

/// Navigation shell (DESIGN §5): the native macOS sidebar and toolbar, tinted
/// with the brand accent, and the selected page in the detail column. The
/// chrome is the platform's own; pages, rows, sheets and dialogs are the brand's.
struct RootView: View {
    @Environment(AppStore.self) private var store
    @State private var ejectError: String?

    var body: some View {
        NavigationSplitView {
            Sidebar()
                .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 300)
        } detail: {
            // The detail column carries its own minimum; together with the
            // sidebar's it gives the window a sane floor without ever making the
            // split view wider than the window (see `IsotopeApp`).
            detail
                .frame(minWidth: 560, minHeight: 420)
                .background(Brand.ground)
        }
        .navigationTitle("Isotope")
        .sheet(isPresented: Binding(get: { store.presentingAbout }, set: { store.presentingAbout = $0 })) {
            AboutSheet()
        }
        .environment(\.ejectFromSidebar, eject)
        .sheet(isPresented: Binding(get: { ejectError != nil }, set: { if !$0 { ejectError = nil } })) {
            ConfirmSheet(title: "Eject failed", message: ejectError ?? "", confirmTitle: "OK",
                         isDestructive: false, showsCancel: false) { ejectError = nil }
        }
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
            DriveDetailView(driveID: id)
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

/// The native source list. Rows are tagged values rather than
/// `NavigationLink(value:)`: the detail column switches on `store.selection`.
/// The selection highlight takes the brand accent through `.tint`.
private struct Sidebar: View {
    @Environment(AppStore.self) private var store
    @Environment(\.ejectFromSidebar) private var ejectFromSidebar

    var body: some View {
        @Bindable var store = store
        List(selection: $store.selection) {
            Section("Drives") {
                Label("All Drives", systemImage: "externaldrive")
                    .tag(SidebarSelection.drives)
                ForEach(store.drives) { drive in
                    driveRow(drive)
                }
            }
            Section {
                Label("Catalog", systemImage: "square.grid.2x2")
                    .tag(SidebarSelection.catalog)
                Label("Activity", systemImage: "arrow.down.circle")
                    .badge(activeCount)
                    .tag(SidebarSelection.activity)
                Label("Settings", systemImage: "gearshape")
                    .tag(SidebarSelection.settings)
            }
        }
        .listStyle(.sidebar)
        .tint(Brand.lime)
        .safeAreaInset(edge: .bottom, spacing: 0) { footer }
    }

    private func driveRow(_ drive: ManagedDrive) -> some View {
        let status = store.status(of: drive)
        return Label {
            HStack(spacing: Space.xs) {
                Text(drive.displayName)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: Space.xs)
                DriveStatusDot(status: status)
            }
        } icon: {
            Image(systemName: drive.isFlashed ? "memorychip" : "externaldrive.fill")
        }
        .tag(SidebarSelection.drive(drive.id))
        .accessibilityLabel("\(drive.displayName), \(status.summary)")
        .contextMenu {
            // PRD F72 (amended): Eject lives on the drive page; this is a shortcut.
            if store.isConnected(drive) {
                Button("Eject “\(drive.displayName)”") { ejectFromSidebar(drive) }
                    .disabled(!store.canEject(drive))
            }
        }
    }

    private var activeCount: Int {
        store.operations.filter(\.isActive).count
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
        .padding(.horizontal, Space.l)
        .padding(.vertical, Space.m)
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

private struct EjectFromSidebarKey: EnvironmentKey {
    static let defaultValue: (ManagedDrive) -> Void = { _ in }
}

extension EnvironmentValues {
    /// RootView owns the eject and its error; the sidebar only asks for it.
    fileprivate var ejectFromSidebar: (ManagedDrive) -> Void {
        get { self[EjectFromSidebarKey.self] }
        set { self[EjectFromSidebarKey.self] = newValue }
    }
}
