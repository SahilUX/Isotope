import IsotopeCore
import SwiftUI

/// All Drives: a list page (design.md §1e.2). Large title, one hero line that
/// says what needs doing, one roomy row per drive, + at the top right.
struct DrivesView: View {
    @Environment(AppStore.self) private var store
    @Environment(DriveMonitor.self) private var monitor
    /// PRD F26: registration starts with the drive kind (Ventoy or flashed).
    @State private var registering = false

    var body: some View {
        Group {
            if store.hasAnyDrives {
                BrandPage("Drives") {
                    hero
                } trailing: {
                    addButton
                } content: {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(store.drives) { drive in
                            DriveRow(drive: drive) { store.selection = .drive(drive.id) }
                        }
                    }
                }
            } else {
                firstRunEmptyState
            }
        }
        .sheet(isPresented: $registering) {
            RegisterDriveSheet()
                .environment(store)
                .environment(monitor)
        }
    }

    private var addButton: some View {
        Button {
            registering = true
        } label: {
            Label("Register Drive…", systemImage: "plus")
        }
        .buttonStyle(.icon)
        .help("Register a Ventoy volume or a flashed USB device")
    }

    /// The one thing this page is about: how many updates are waiting, across
    /// connected drives.
    private var hero: some View {
        let waiting = store.drives.reduce(into: PendingWork()) { total, drive in
            if case .pending(let work) = store.status(of: drive) { total.add(work) }
        }
        let connected = store.drives.filter { store.isConnected($0) }.count
        let away = store.drives.reduce(0) { $0 + store.knownUpdatesWhileAway(on: $1).count }
        let awayText = "\(away) update\(away == 1 ? "" : "s") for unplugged drives"
        let headline = !waiting.isEmpty ? waiting.summary : away > 0 ? awayText : "Everything is current"
        let extra = !waiting.isEmpty && away > 0 ? " · \(awayText)" : ""
        return VStack(alignment: .leading, spacing: 2) {
            Text(headline)
                .font(.brand(18, weight: .semibold))
                .foregroundStyle(Brand.ink)
            Text("\(store.drives.count) drive\(store.drives.count == 1 ? "" : "s") · \(connected) connected\(extra)")
                .font(.meta)
                .foregroundStyle(Brand.muted)
        }
    }

    /// PRD §7 step 1: a fresh launch explains: register a drive, assign ISOs.
    /// The register action is this page's one primary, pinned at the bottom.
    private var firstRunEmptyState: some View {
        BrandPage("No drives yet") {
            Text("Register a plugged-in Ventoy USB drive, or a stick you flash whole with one image, then assign the ISOs you want kept current. Isotope checks for new releases and updates them after you confirm.")
                .font(.body)
                .foregroundStyle(Brand.muted)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 520, alignment: .leading)
        } footer: {
            HStack {
                Spacer()
                Button("Register Drive…") { registering = true }
                    .buttonStyle(.primary)
                    .keyboardShortcut(.defaultAction)
            }
        } content: {
            VStack(alignment: .leading, spacing: Space.l) {
                // PRD F90: the list can be empty because it could not be read.
                if let error = store.lastLoadError {
                    Callout(kind: .failure, title: "Isotope could not read or save all of its files", message: error)
                }
                StepLabel(number: 1, text: "Plug in a drive and register it as Ventoy or flashed.")
                StepLabel(number: 2, text: "Assign catalog entries such as Ubuntu LTS or SystemRescue.")
                StepLabel(number: 3, text: "Confirm updates when a newer ISO is released.")
            }
            .frame(maxWidth: 520, alignment: .leading)
        }
    }
}

private struct StepLabel: View {
    let number: Int
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.m) {
            Text("\(number)")
                .font(.display(22))
                .foregroundStyle(Brand.ink)
                .frame(width: 22, alignment: .leading)
            Text(text)
                .font(.body)
                .foregroundStyle(Brand.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Drive status as a mark: lime for updates, green-check for up to date, red
/// for attention, hollow grey for not connected (DESIGN §5, PRD F2/F42).
///
/// PRD F42: grey is *only* "not connected". A connected drive whose
/// assignments could not all be compared yet is drawn hollow in the "good"
/// colour, never grey.
struct DriveStatusDot: View {
    let status: DriveStatus
    /// On the lime selection, colours that would vanish switch to ink.
    var onLime = false

    var body: some View {
        Circle()
            .fill(isHollow ? AnyShapeStyle(Color.clear) : AnyShapeStyle(color))
            .overlay {
                if isHollow { Circle().strokeBorder(color, lineWidth: 1.5) }
            }
            .frame(width: 8, height: 8)
            .accessibilityLabel(status.summary)
    }

    private var isHollow: Bool { status == .unknown || status == .disconnected }

    private var color: Color {
        if onLime { return status == .needsAttention ? Brand.red : Brand.onAccent }
        switch status {
        case .disconnected: return Brand.muted
        case .needsAttention: return Brand.red
        case .upToDate, .unknown: return Brand.good
        case .pending: return Brand.ink
        }
    }
}

extension DriveStatus {
    /// The status word and its kind, for a `StatusLabel`.
    var label: StatusLabel {
        switch self {
        case .disconnected: return StatusLabel(.idle, summary)
        case .needsAttention: return StatusLabel(.failure, summary)
        case .upToDate: return StatusLabel(.good, summary)
        case .pending: return StatusLabel(.update, summary)
        case .unknown: return StatusLabel(.checking, summary)
        }
    }
}

private struct DriveRow: View {
    @Environment(AppStore.self) private var store
    let drive: ManagedDrive
    let open: () -> Void

    var body: some View {
        let connected = store.isConnected(drive)
        BrandRow(icon: drive.isFlashed ? "memorychip" : (connected ? "externaldrive.fill" : "externaldrive"),
                 iconTint: connected ? Brand.ink : Brand.muted,
                 title: drive.displayName,
                 detail: subtitle,
                 status: {
                     if store.knownUpdatesWhileAway(on: drive).isEmpty {
                         store.status(of: drive).label
                     } else {
                         StatusLabel(.idle, store.statusSummary(of: drive))
                     }
                 },
                 action: open)
    }

    private var subtitle: String {
        let kind = drive.isFlashed ? "Flashed" : "Ventoy"
        let count = drive.assignments.count
        var assignments = drive.isFlashed ? kind : "\(kind) · \(count) ISO\(count == 1 ? "" : "s")"
        // PRD F87: the date is on every row; a name used twice needs the size as well.
        if store.distinction(of: drive) != nil, let bytes = drive.capacityBytes {
            assignments = "\(AppStore.sizeText(bytes)) · \(assignments)"
        }
        if store.isConnected(drive) { return "\(assignments) · Connected" }
        guard let seen = drive.lastSeenAt else { return "\(assignments) · Never seen" }
        return "\(assignments) · Last seen \(seen.formatted(date: .abbreviated, time: .shortened))"
    }
}
