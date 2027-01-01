import IsotopeCore
import SwiftUI

/// DESIGN §9 UI: the single image as the hero, installed → latest, and the
/// Flash button pinned at the bottom that goes through the confirmation dialog
/// (PRD F29/F30). Device metadata sits lower and muted; the read-back setting
/// and Unregister live in the settings sheet. No ISO folder, no
/// keep-old-versions, no bookmark: none of them mean anything when the device
/// *is* the image.
struct FlashedDriveDetailView: View {
    @Environment(AppStore.self) private var store
    @Environment(DriveMonitor.self) private var monitor
    let driveID: UUID

    @State private var pendingPlan: FlashPlan?
    @State private var showingSettings = false
    /// Set by the settings sheet's Unregister confirmation; acted on once the
    /// settings sheet has closed.
    @State private var unregisterConfirmed: UUID?
    @State private var actionError: String?

    var body: some View {
        Group {
            if let drive = store.drive(id: driveID) {
                content(for: drive)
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
        // PRD F29/F30/F31: nothing is written until this dialog is confirmed,
        // and macOS's own administrator prompt follows it.
        .sheet(item: $pendingPlan) { plan in
            FlashConfirmationSheet(plan: plan,
                                   verifyByDefault: store.settings.flashVerification) { verify in
                store.startFlash(plan, verify: verify)
            }
        }
        // PRD F5: Unregister runs only after the settings sheet (and the
        // confirmation it presented) has closed, because it leaves this page.
        .sheet(isPresented: $showingSettings, onDismiss: unregisterIfConfirmed) {
            FlashedDriveSettingsSheet(driveID: driveID) { unregisterConfirmed = $0 }
                .environment(store)
        }
    }

    /// PRD F5 / F23: refused if a flash started while the sheets were open.
    private func unregisterIfConfirmed() {
        guard let confirmedID = unregisterConfirmed else { return }
        unregisterConfirmed = nil
        // The drive the confirmation named, never whatever this page shows now.
        guard !store.unregisterDrive(id: confirmedID) else { return }
        actionError = store.drive(id: confirmedID).flatMap { store.unregisterBlocker(for: $0) }
            ?? "The drive could not be unregistered."
    }

    private var showingError: Binding<Bool> {
        Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })
    }

    @ViewBuilder
    private func content(for drive: ManagedDrive) -> some View {
        let device = store.attachedDevice(for: drive)
        BrandPage(drive.displayName,
                  titleAccessory: AnyView(SettingsGearButton { showingSettings = true })) {
            VStack(alignment: .leading, spacing: Space.xs) {
                Text(connectionSummary(drive: drive, device: device))
                    .font(.meta)
                    .foregroundStyle(Brand.muted)
                if let note = store.awayNote(for: drive) { HelpText("Update available. " + note) }
            }
        } trailing: {
            Button("Eject") { store.ejectFlashedDrive(driveID: drive.id) }
                .buttonStyle(.plainAction)
                .disabled(device == nil || store.hasOperationsInFlight(drive)
                          || store.ejectingDrives.contains(drive.id))
                .help(store.hasOperationsInFlight(drive) ? store.busyReason(for: drive) : "")
            Button("Rescan") {
                monitor.refreshDevices()
            }
            .buttonStyle(.plainAction)
            .help("Re-read the attached USB devices")
        } footer: {
            if let assignment = drive.singleAssignment, activeOperation(assignment) == nil {
                HStack {
                    Spacer()
                    Button(flashButtonTitle(assignment: assignment)) {
                        requestFlash()
                    }
                    .buttonStyle(.primary)
                    .disabled(!canFlash(drive: drive, assignment: assignment))
                    .help(flashHelp(drive: drive, assignment: assignment))
                }
            }
        } content: {
            VStack(alignment: .leading, spacing: Space.xl) {
                callouts(for: drive)
                imageSection(for: drive)
                deviceSection(for: drive)
            }
        }
    }

    // MARK: - Banners

    @ViewBuilder
    private func callouts(for drive: ManagedDrive) -> some View {
        let failure = drive.flashFailure
        let issue = store.visibleIssue(for: drive)
        let offersEject = store.flashEjectOffers.contains(drive.id)
        let ejectFailure = store.flashEjectFailures[drive.id]
        if failure != nil || issue != nil || offersEject || ejectFailure != nil {
            VStack(alignment: .leading, spacing: Space.m) {
                if let failure {
                    Callout(kind: .failure, title: "The last flash did not finish", message: failure.message)
                }
                // PRD F40: the stick's volume label stopped looking like the image
                // it is registered as holding — someone re-flashed it elsewhere.
                // Hidden while a flash is replacing those contents anyway.
                if let issue {
                    DriveIssueBanner(issue: issue)
                }
                if let ejectFailure {
                    Callout(kind: .failure, title: "The device was not ejected", message: ejectFailure)
                }
                if offersEject {
                    EjectOfferBlock(onEject: { store.ejectFlashedDrive(driveID: drive.id) },
                                    onDismiss: { store.clearFlashEjectOffer(driveID: drive.id) })
                }
            }
        }
    }

    private func connectionSummary(drive: ManagedDrive, device: FlashDevice?) -> String {
        guard let device else {
            guard let seen = drive.lastSeenAt else { return "Flashed drive · Not connected" }
            return "Flashed drive · Not connected · Last seen \(seen.formatted(date: .abbreviated, time: .shortened))"
        }
        let size = ByteCountFormatter.string(fromByteCount: device.sizeBytes, countStyle: .file)
        return "Flashed drive · Connected at \(device.bsdName) · \(size)"
    }

    // MARK: - The one image (PRD F26)

    @ViewBuilder
    private func imageSection(for drive: ManagedDrive) -> some View {
        if let assignment = drive.singleAssignment {
            let staleness = store.staleness(of: assignment, on: drive)
            // PRD F74: contents that no longer fit the record, or a Ventoy
            // layout, withhold the update instead of offering to erase them.
            let hold = store.flashOfferHold(for: drive)
            VStack(alignment: .leading, spacing: Space.s) {
                HStack(alignment: .center, spacing: Space.xs) {
                    Text(store.title(for: assignment))
                        .font(.brand(24, weight: .bold))
                        .foregroundStyle(Brand.ink)
                        .lineLimit(2)
                    ChangeImageMenu(drive: drive, style: .icon)
                }
                Text(hold == nil ? versionSummary(assignment) : heldSummary(assignment))
                    .font(.brand(16, weight: .semibold))
                    .foregroundStyle(Brand.ink)
                    .padding(.top, -Space.xs)
                if let operation = activeOperation(assignment) {
                    OperationProgressView(operation: operation, barWidth: nil, showsServer: true)
                        .frame(maxWidth: 520)
                } else if let hold {
                    StatusLabel(.warning, hold.isVentoyLayout ? "Ventoy drive" : "Contents changed")
                } else {
                    // A failed first flash reads as stale, but nothing is on the
                    // device to update.
                    statusLabel(assignment.installed == nil && staleness == .stale ? .notInstalled : staleness)
                }
                if let hold, activeOperation(assignment) == nil {
                    VStack(alignment: .leading, spacing: Space.xs) {
                        HelpText(hold.reason)
                        HelpText(hold.guidance)
                    }
                    .frame(maxWidth: 560, alignment: .leading)
                }
                // PRD F37: the policy applies here too — a pinned image is never
                // reported stale and never triggers a reflash notification. The
                // single-assignment invariant is untouched.
                Toggle("Keep this image as is (never prompt to reflash)", isOn: Binding(
                    get: { assignment.isPinned },
                    set: { store.setUpdatePolicy($0 ? .keepAsIs : .trackLatest,
                                                 forAssignment: assignment.id, on: drive.id) }))
                    .toggleStyle(.brand)
                    .frame(maxWidth: 520)
                    .padding(.top, Space.s)
            }
        } else {
            VStack(alignment: .leading, spacing: Space.s) {
                Text("No image assigned yet.")
                    .font(.brand(18, weight: .semibold))
                    .foregroundStyle(Brand.ink)
                Text("Choose the image this device should hold. Nothing is written until you flash it.")
                    .font(.body)
                    .foregroundStyle(Brand.muted)
                ChangeImageMenu(drive: drive, style: .plain)
            }
        }
    }

    private func activeOperation(_ assignment: Assignment) -> UpdateOperationState? {
        store.operations.first { $0.assignmentID == assignment.id && $0.isActive }
    }

    private func versionSummary(_ assignment: Assignment) -> String {
        let installed = assignment.installed?.displayVersion ?? "Never flashed"
        guard !assignment.isPinned else { return "\(installed) · kept as is" }
        let latest = store.release(for: assignment)?.displayVersion ?? "unknown"
        return "\(installed) → \(latest)"
    }

    /// What the record says when the device no longer fits it (PRD F74): the
    /// release it would be compared with is beside the point.
    private func heldSummary(_ assignment: Assignment) -> String {
        guard let installed = assignment.installed?.displayVersion else { return "Never flashed" }
        return "Recorded as \(installed) · no longer matches the device"
    }

    private func flashButtonTitle(assignment: Assignment) -> String {
        assignment.installed == nil ? "Flash Now…" : "Flash Update…"
    }

    private func canFlash(drive: ManagedDrive, assignment: Assignment) -> Bool {
        store.isConnected(drive) && store.release(for: assignment) != nil
            && !store.hasOperationsInFlight(drive)
            && store.flashOfferHold(for: drive) == nil
    }

    private func flashHelp(drive: ManagedDrive, assignment: Assignment) -> String {
        if !store.isConnected(drive) { return "Attach the device to flash it" }
        if store.release(for: assignment) == nil { return "No release resolved yet. Check the catalog" }
        if let hold = store.flashOfferHold(for: drive) { return hold.reason }
        if store.hasOperationsInFlight(drive) { return store.busyReason(for: drive) }
        return "Erase the device and write this image to it"
    }

    @ViewBuilder
    private func statusLabel(_ staleness: Staleness) -> some View {
        switch staleness {
        case .pinned:
            PinnedStatusLabel()
        case .upToDate:
            StatusLabel(.good, "Up to date")
        case .buildBehind:
            StatusLabel(.idle, "Newer build shipped")
                .help("This is the current release, but Microsoft has shipped a newer build of it.")
        case .stale:
            StatusLabel(.update, "Update available")
        case .notInstalled:
            StatusLabel(.idle, "Never flashed")
        case .unknown:
            StatusLabel(.checking, "Unknown")
        }
    }

    private func requestFlash() {
        guard let plan = store.flashPlan(driveID: driveID) else {
            actionError = "Isotope could not prepare this flash. Make sure the device is attached and a release has been resolved for its image."
            return
        }
        pendingPlan = plan
    }

    // MARK: - Device (PRD F27)

    @ViewBuilder
    private func deviceSection(for drive: ManagedDrive) -> some View {
        VStack(alignment: .leading, spacing: Space.s) {
            GroupHeading("Device")
            if let hardware = drive.hardwareID {
                DetailLine(label: "USB identity", value: hardware.displayText, monospaced: true)
                if !hardware.isStrongIdentity {
                    HelpText("This device reports no serial number, so Isotope recognises it by model and capacity. Two identical sticks would look the same.")
                }
            }
            if let device = store.attachedDevice(for: drive) {
                DetailLine(label: "Device node", value: device.blockDevicePath)
                DetailLine(label: "Capacity",
                           value: ByteCountFormatter.string(fromByteCount: device.sizeBytes, countStyle: .file))
                if !device.allVolumeLabels.isEmpty {
                    DetailLine(label: "Volumes", value: device.allVolumeLabels.joined(separator: ", "))
                }
            } else if let capacity = drive.capacityBytes {
                DetailLine(label: "Capacity",
                           value: ByteCountFormatter.string(fromByteCount: capacity, countStyle: .file))
            }
            if !drive.volumeUUID.isEmpty {
                DetailLine(label: "Volume UUID", value: drive.volumeUUID, monospaced: true)
            }
        }
    }
}

/// "Flash complete": a filled block with the two follow-ups as plain text.
private struct EjectOfferBlock: View {
    let onEject: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: Space.m) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Brand.good)
            Text("Flash complete. It is safe to remove this device.")
                .font(.bodyStrong)
                .foregroundStyle(Brand.ink)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: Space.m)
            Button("Dismiss") { onDismiss() }
                .buttonStyle(PlainActionStyle(tint: Brand.muted))
            Button("Eject") { onEject() }
                .buttonStyle(.plainAction)
        }
        .padding(Space.l)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Brand.surface))
    }
}

/// PRD F26: one image per flashed drive, so this replaces rather than adds.
private struct ChangeImageMenu: View {
    enum Style { case icon, plain }

    @Environment(AppStore.self) private var store
    let drive: ManagedDrive
    var style: Style
    @State private var choosingLocalFile = false

    var body: some View {
        let title = drive.singleAssignment == nil ? "Choose Image" : "Change Image"
        Menu {
            Button("Local file…", systemImage: "doc") { choosingLocalFile = true }
            Divider()
            // PRD F32: `windowsManual` entries never appear here.
            // PRD F38: grouped by organization, as everywhere else.
            ForEach(store.flashableEntries.groupedByOrganization(), id: \.organization) { group in
                Section(group.organization) {
                    ForEach(group.entries) { entry in
                        if entry.flashableChannels.count == 1,
                           let channel = entry.flashableChannels.first {
                            Button(entry.name) { select(entry.id, channel.id) }
                        } else {
                            Menu(entry.name) {
                                ForEach(entry.flashableChannels) { channel in
                                    Button(channel.name) { select(entry.id, channel.id) }
                                }
                            }
                        }
                    }
                }
            }
        } label: {
            switch style {
            case .icon: IconMenuLabel(title: title, systemImage: "pencil", size: 14)
            case .plain: PlainMenuLabel(title: title + "…")
            }
        }
        .bareMenu()
        .help(title)
        .modifier(LocalFileActionModifier(drive: drive, choosingFile: $choosingLocalFile))
        .disabled(store.hasOperationsInFlight(drive))
    }

    private func select(_ entryID: String, _ channelID: String) {
        store.setFlashedAssignment(entryID: entryID, channelID: channelID, on: drive.id)
    }
}
