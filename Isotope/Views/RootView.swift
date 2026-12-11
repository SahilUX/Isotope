import IsotopeCore
import SwiftUI

/// Navigation shell (DESIGN §5): a brand sidebar with Drives, each drive,
/// Catalog, Activity and Settings, and the selected page in the detail column.
struct RootView: View {
    @Environment(AppStore.self) private var store
    @State private var ejectError: String?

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

/// Drawn by hand rather than as a `List`: the selected row is lime with ink
/// text (white on lime is never used), and the rows sit on the brand grey.
private struct Sidebar: View {
    @Environment(AppStore.self) private var store
    @Environment(\.ejectFromSidebar) private var ejectFromSidebar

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
                                    icon: drive.isFlashed ? "memorychip" : "externaldrive.fill",
                                    selection: .drive(drive.id),
                                    status: store.status(of: drive),
                                    indent: true)
                            .contextMenu {
                                if store.isConnected(drive) {
                                    Button("Eject “\(drive.displayName)”") { ejectFromSidebar(drive) }
                                        .disabled(!store.canEject(drive))
                                }
                            }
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

    private var brandHeader: some View {
        HStack(spacing: Space.s) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .frame(width: 34, height: 34)
                .accessibilityHidden(true)
            Text("Isotope")
                .font(.display(24))
                .foregroundStyle(Brand.ink)
        }
        .padding(.horizontal, Space.xs)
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
    let icon: String
    let selection: SidebarSelection
    var status: DriveStatus?
    var badge: Int?
    var indent = false
    @State private var hovering = false

    private var isSelected: Bool { (store.selection ?? .drives) == selection }

    var body: some View {
        Button {
            store.selection = selection
        } label: {
            HStack(spacing: Space.s) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 18)
                Text(title)
                    .font(.brand(14, weight: isSelected ? .semibold : .regular))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: Space.xs)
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
            .frame(height: 32)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? Brand.lime : hovering ? Brand.hairline : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel(status.map { "\(title), \($0.summary)" } ?? title)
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
}
