import AppKit
import IsotopeCore
import SwiftUI

/// PRD F26/F28: registration starts with the *kind* of drive. A Ventoy drive
/// still goes through the open panel (the volume and its bookmark); a flashed
/// drive is picked from the attached USB devices and gets its one image here,
/// because a flashed drive without an assignment has nothing to do.
struct RegisterDriveSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(DriveMonitor.self) private var monitor
    @Environment(\.dismiss) private var dismiss

    @State private var kind: DriveKind
    @State private var selectedDevice: FlashDevice.ID?
    @State private var selectedEntryID: String?
    @State private var selectedChannelID: String?
    @State private var selectedLocalFile: LocalFile?
    @State private var flashPlan: FlashPlan?
    /// PRD F40: what the selected stick's volume label says it already holds.
    @State private var detectedMatch: VolumeLabelMatch?
    @State private var error: String?
    /// PRD F81: the chosen volume Isotope did not find Ventoy on, or could not
    /// check, waiting for "Register Anyway" or "Cancel".
    @State private var doubtfulVolume: DoubtfulVolume?

    /// PRD F88: the chosen volume is on a stick that is already in the list
    /// under its volume from before, waiting for the user's choice.
    @State private var reinstalled: ReinstalledVolume?

    private struct ReinstalledVolume: Equatable {
        var url: URL
        var volumeUUID: String
        var volumeName: String
        var earlier: ManagedDrive

        var message: String {
            let count = earlier.assignments.count
            let seen = earlier.lastSeenAt.map { ", last seen \($0.formatted(date: .abbreviated, time: .shortened))" } ?? ""
            return "“\(volumeName)” has the same model, serial number and size as the stick of “\(earlier.displayName)” (\(count) ISO\(count == 1 ? "" : "s")\(seen)). If you set that stick up again, keep its entry: the list of ISOs and the settings move to this volume, and ISOs already on it may be tracked and replaced by later updates. If this is another stick, add it as new: some sticks share a serial number. Nothing on the drive is changed now."
        }
    }

    private struct DoubtfulVolume: Equatable {
        var url: URL
        var volumeUUID: String
        var name: String
        var presence: VentoyPresence

        var title: String {
            presence == .notFound ? "Isotope didn't find Ventoy on “\(name)”"
                                  : "Isotope couldn't check “\(name)” for Ventoy"
        }

        var message: String {
            presence == .notFound
                ? "Without Ventoy, ISOs copied to this drive won't boot. Install Ventoy on it first, or register it as a flashed drive to write one image to the whole stick."
                : "ISOs copied to this drive only boot if Ventoy is installed on it. Install Ventoy first if it is not, or register it as a flashed drive."
        }
    }

    /// `initialKind` only picks which half of the choice is showing first
    /// (the snapshot harness renders the flashed half); the default is Ventoy.
    init(initialKind: DriveKind = .ventoy) {
        _kind = State(initialValue: initialKind)
    }

    var body: some View {
        BrandSheet("Register Drive") {
            VStack(alignment: .leading, spacing: Space.s) {
                SheetSegmentedChoice(selection: $kind,
                                     options: [("Ventoy drive", .ventoy), ("Flashed drive", .flashed)],
                                     accessibilityTitle: "Drive type")
                Text(LocalizedStringKey(kindExplanation))
                    .font(.body)
                    .foregroundStyle(Brand.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if kind == .flashed { flashedBody }

            if kind == .ventoy, let doubtfulVolume {
                Callout(kind: .warning, title: doubtfulVolume.title, message: doubtfulVolume.message)
            }

            if kind == .ventoy, let reinstalled {
                Callout(kind: .warning, title: "This may be a stick you registered before", message: reinstalled.message)
            }

            if let error {
                Callout(kind: .failure, title: error)
            }
        } footer: {
            Button("Cancel", role: .cancel) { dismiss() }
                .buttonStyle(.plainAction)
                .keyboardShortcut(.cancelAction)
            Spacer()
            if kind == .ventoy, let reinstalled {
                Button("Add as New") {
                    checkAndRegister(reinstalled.url, warnedAbout: reinstalled.volumeUUID,
                                     addingAsNew: reinstalled.volumeUUID)
                }
                    .buttonStyle(.plainAction)
                // No default shortcut: Return must not move an entry to a stick
                // that only looks the same.
                Button("Keep Entry") {
                    registerVentoyVolume(at: reinstalled.url, carryingOver: reinstalled.earlier.id)
                }
                    .buttonStyle(.primary)
            } else if kind == .ventoy, let doubtfulVolume {
                // No default shortcut: Return must not register past a warning.
                Button("Register Anyway") {
                    checkAndRegister(doubtfulVolume.url, warnedAbout: doubtfulVolume.volumeUUID)
                }
                    .buttonStyle(.primary)
            } else {
                Button(kind == .ventoy ? "Choose Volume…" : selectedEntryID == "local-file" ? "Continue…" : "Register") { register() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.primary)
                    .disabled(kind == .flashed && !canRegisterFlashed)
            }
        }
        .onAppear { monitor.refreshDevices() }
        .onChange(of: kind) { _, _ in
            doubtfulVolume = nil
            reinstalled = nil
            error = nil
        }
        .onChange(of: selectedDevice) { _, deviceID in preselectDetectedImage(deviceID: deviceID) }
        .onChange(of: selectedEntryID) { _, entryID in
            if entryID == "local-file" { chooseLocalFile() }
        }
        .sheet(item: $flashPlan) { plan in
            FlashConfirmationSheet(plan: plan, verifyByDefault: store.settings.flashVerification) { verify in
                do {
                    try store.startLocalFlash(plan, verify: verify)
                    requestNotificationPermission()
                    if let drive = store.drives.first(where: {
                        $0.isFlashed && DeviceEnumerator.device(matching: $0, in: [plan.device]) != nil
                    }) {
                        store.selection = .drive(drive.id)
                    }
                    dismiss()
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }
        }
    }

    /// PRD F40: picking a stick that already carries a recognisable image
    /// preselects that entry (and channel) rather than making the user find it.
    /// A preselection, never a decision — the pickers stay editable.
    private func preselectDetectedImage(deviceID: FlashDevice.ID?) {
        detectedMatch = nil
        guard selectedEntryID != "local-file" else { return }
        guard let deviceID,
              let device = store.registrableDevices().first(where: { $0.id == deviceID }),
              let match = store.detectedContents(for: device),
              // PRD F32: a match on a non-flashable entry is not offerable.
              let entry = store.flashableEntries.first(where: { $0.id == match.entryID })
        else { return }
        detectedMatch = match
        selectedEntryID = entry.id
        selectedChannelID = match.channelID.flatMap { channelID in
            entry.flashableChannels.first { $0.id == channelID }?.id
        }
    }

    private var kindExplanation: String {
        switch kind {
        case .ventoy:
            return "A Ventoy stick holds ISO files on a normal volume. Isotope copies new ISOs into a folder on it and leaves everything else alone."
        case .flashed:
            return "A flashed stick *is* one image, written to the whole device (balenaEtcher-style). Updating it rewrites the entire device, erasing everything on it. Isotope always asks first."
        }
    }

    // MARK: - Flashed drive

    @ViewBuilder
    private var flashedBody: some View {
        let devices = store.registrableDevices()
        VStack(alignment: .leading, spacing: Space.s) {
            SheetFieldLabel("Device")
            if devices.isEmpty {
                Text("No eligible USB device is attached. Isotope only lists external, removable USB devices that are not the disk macOS runs from.")
                    .font(.body)
                    .foregroundStyle(Brand.muted)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(devices) { device in
                        deviceChoice(device)
                    }
                }
            }
        }
        .padding(.top, Space.xs)

        VStack(alignment: .leading, spacing: Space.s) {
            SheetFieldLabel("Image")
            // PRD F32: entries with no direct ISO (Windows) are not offered.
            // PRD F38: grouped by organization, so flavours sit under Ubuntu.
            Menu {
                imageMenuItem("Local file…", tag: "local-file")
                imageMenuItem("Choose…", tag: nil)
                ForEach(store.flashableEntries.groupedByOrganization(), id: \.organization) { group in
                    Section(group.organization) {
                        ForEach(group.entries) { entry in
                            imageMenuItem(entry.name, tag: entry.id)
                        }
                    }
                }
            } label: {
                BrandMenuLabel(text: imageMenuTitle)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Entry")
            if selectedEntryID == "local-file", let file = selectedLocalFile {
                HStack(spacing: Space.m) {
                    Text(file.name)
                        .font(.body)
                        .foregroundStyle(Brand.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(file.url.path)
                    Button("Choose another…") { chooseLocalFile() }
                        .buttonStyle(.plainAction)
                }
            }
            if let channels = selectedEntry?.flashableChannels, channels.count > 1 {
                BrandPicker(title: "Channel",
                            selection: Binding(get: { resolvedChannelID }, set: { selectedChannelID = $0 }),
                            options: channels.map { (label: $0.name, value: String?.some($0.id)) })
            }
            HelpText("A flashed drive holds exactly one image. You can change which one later.")
        }
    }

    /// One eligible device: a lime mark when chosen, no container (design.md §1e.2).
    private func deviceChoice(_ device: FlashDevice) -> some View {
        let isSelected = selectedDevice == device.id
        return Button {
            selectedDevice = device.id
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: Space.m) {
                SheetChoiceMark(isSelected: isSelected)
                VStack(alignment: .leading, spacing: 3) {
                    Text(device.displayName)
                        .font(.rowTitle)
                        .foregroundStyle(Brand.ink)
                    Text(device.subtitle)
                        .font(.meta)
                        .foregroundStyle(Brand.muted)
                    // PRD F40: a dd-flashed stick keeps its ISO's volume
                    // label, so say what it looks like before anything is
                    // written. Read from DiskArbitration — no admin, no
                    // raw reads, and never presented as certain.
                    if let detected = store.detectedContentsSummary(for: device) {
                        Label("Appears to contain: \(detected)", systemImage: "opticaldisc")
                            .font(.meta)
                            .foregroundStyle(Brand.muted)
                    }
                    if device.hardwareID?.isStrongIdentity == false {
                        // PRD F27: no serial → vendor+product+capacity only.
                        Label {
                            Text("This device reports no serial number, so Isotope identifies it by model and capacity.")
                                .foregroundStyle(Brand.ink)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Brand.amber)
                        }
                        .font(.meta)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, Space.s)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    private func imageMenuItem(_ title: String, tag: String?) -> some View {
        Button {
            selectedEntryID = tag
        } label: {
            if selectedEntryID == tag {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }

    private var imageMenuTitle: String {
        switch selectedEntryID {
        case "local-file": return "Local file…"
        case nil: return "Choose…"
        case let id?: return store.entry(id: id)?.name ?? "Choose…"
        }
    }

    private var selectedEntry: CatalogEntry? {
        selectedEntryID.flatMap { store.entry(id: $0) }
    }

    private var resolvedChannelID: String? {
        guard let entry = selectedEntry else { return nil }
        if let selectedChannelID, entry.flashableChannels.contains(where: { $0.id == selectedChannelID }) {
            return selectedChannelID
        }
        return entry.flashableChannels.first?.id
    }

    private var canRegisterFlashed: Bool {
        selectedDevice != nil && (selectedEntryID == "local-file"
            ? selectedLocalFile != nil : resolvedChannelID != nil)
    }

    // MARK: - Actions

    private func register() {
        error = nil
        switch kind {
        case .ventoy: registerVentoy()
        case .flashed: registerFlashed()
        }
    }

    /// PRD F1, unchanged: the open panel is still what picks a Ventoy volume
    /// (and, outside the sandbox, still what makes the bookmark meaningful).
    private func registerVentoy() {
        let panel = NSOpenPanel()
        panel.title = "Register Drive"
        panel.message = "Choose the mounted volume Isotope should manage."
        panel.prompt = "Register"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Volumes", isDirectory: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        checkAndRegister(url)
    }

    /// `warnedAbout` and `addingAsNew` name the volume the user answered for;
    /// another one mounted there since is checked from the start.
    private func checkAndRegister(_ url: URL, warnedAbout: String? = nil, addingAsNew: String? = nil) {
        error = nil
        reinstalled = nil
        do {
            // A fresh device list: the stick may have been plugged in since the
            // sheet opened.
            monitor.refreshDevices()
            let check = try store.ventoyCheck(forVolumeAt: url)
            guard check.mayRegister(warnedAbout: warnedAbout) else {
                let doubtful = DoubtfulVolume(url: url, volumeUUID: check.volumeUUID,
                                              name: check.volumeName, presence: check.presence)
                doubtfulVolume = doubtful
                AccessibilityNotification.Announcement("\(doubtful.title). \(doubtful.message)").post()
                return
            }
            doubtfulVolume = nil
            if addingAsNew != check.volumeUUID,
               let earlier = store.earlierRegistration(forVolumeUUID: check.volumeUUID) {
                let found = ReinstalledVolume(url: url, volumeUUID: check.volumeUUID, volumeName: check.volumeName, earlier: earlier)
                reinstalled = found
                AccessibilityNotification.Announcement(found.message).post()
                return
            }
            registerVentoyVolume(at: url)
        } catch {
            doubtfulVolume = nil
            self.error = error.localizedDescription
        }
    }

    private func registerVentoyVolume(at url: URL, carryingOver earlierID: UUID? = nil) {
        error = nil
        do {
            let drive = try store.registerDrive(at: url, carryingOver: earlierID)
            requestNotificationPermission()
            monitor.rescan(driveID: drive.id)
            store.selection = .drive(drive.id)
            dismiss()
        } catch {
            reinstalled = nil
            self.error = error.localizedDescription
        }
    }

    private func registerFlashed() {
        guard let deviceID = selectedDevice,
              let device = store.registrableDevices().first(where: { $0.id == deviceID }) else { return }
        if selectedEntryID == "local-file", let file = selectedLocalFile {
            do { flashPlan = try store.localFlashPlan(file, device: device) }
            catch { self.error = error.localizedDescription }
            return
        }
        guard let entryID = selectedEntryID, let channelID = resolvedChannelID else { return }
        do {
            // PRD F40: the detected version only counts when the user kept the
            // entry it was detected for.
            let detected = detectedMatch?.entryID == entryID ? detectedMatch : nil
            let drive = try store.registerFlashedDrive(device: device, entryID: entryID,
                                                       channelID: channelID, detected: detected)
            requestNotificationPermission()
            monitor.refreshDevices()
            store.selection = .drive(drive.id)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func chooseLocalFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose Image"
        guard panel.runModal() == .OK, let url = panel.url else {
            if selectedLocalFile == nil { selectedEntryID = nil }
            return
        }
        do {
            let file = try LocalFile(url: url)
            guard file.canFlash else { throw LocalFileError.unreadable }
            selectedLocalFile = file
            error = nil
        } catch {
            self.error = error.localizedDescription
            if selectedLocalFile == nil { selectedEntryID = nil }
        }
    }

    /// In-context permission prompt on first registration (PRD N2).
    private func requestNotificationPermission() {
        let notifications = store.notifications
        Task { await notifications.requestAuthorization() }
    }
}

// MARK: - Sheet controls

/// A small form label above a field or choice.
struct SheetFieldLabel: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.metaStrong)
            .foregroundStyle(Brand.muted)
            .accessibilityAddTraits(.isHeader)
    }
}

/// The mark beside one choice in a list of choices: a lime disc with a check
/// when chosen, an empty ring otherwise. Never colour alone: the check is the signal.
struct SheetChoiceMark: View {
    let isSelected: Bool

    var body: some View {
        ZStack {
            Circle()
                .fill(isSelected ? Brand.lime : .clear)
                .overlay(Circle().strokeBorder(isSelected ? Brand.lime : Brand.muted, lineWidth: 1.5))
                .frame(width: 18, height: 18)
            if isSelected {
                Image(systemName: "checkmark")
                    .font(.system(size: 9, weight: .heavy))
                    .foregroundStyle(Brand.onAccent)
            }
        }
        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5 }
        .accessibilityHidden(true)
    }
}

/// A brand segmented control: a surface capsule, the chosen segment lime with
/// #111 text. For a handful of short, mutually exclusive options.
struct SheetSegmentedChoice<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [(label: String, value: Value)]
    let accessibilityTitle: String

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options.indices, id: \.self) { index in
                let option = options[index]
                let isSelected = option.value == selection
                Button {
                    selection = option.value
                } label: {
                    Text(option.label)
                        .font(.brand(13, weight: .semibold))
                        .foregroundStyle(isSelected ? Brand.onAccent : Brand.ink)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .padding(.horizontal, 8)
                        .frame(maxWidth: .infinity, minHeight: 28)
                        .background(Capsule().fill(isSelected ? Brand.lime : .clear))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            }
        }
        .padding(3)
        .background(Capsule().fill(Brand.surface))
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityTitle)
    }
}
