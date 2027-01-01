import IsotopeCore
import SwiftUI

/// PRD F17: updates always require explicit confirmation, and the dialog spells
/// out exactly what will happen — including the F21 **unverified** warning when
/// a source publishes no checksum.
struct UpdateConfirmationSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    private let openedPlan: UpdatePlan
    /// Called with the automatable half of the plan once the user confirms.
    private let onConfirm: (UpdatePlan) -> Void

    /// PRD F35: items whose replaced ISO the user chose to keep as a pinned
    /// copy. Off by default — the F6 default is still "replace".
    @State private var pinnedItemIDs: Set<UUID>

    init(plan: UpdatePlan, onConfirm: @escaping (UpdatePlan) -> Void) {
        openedPlan = plan
        _pinnedItemIDs = State(initialValue: Set(plan.items.filter(\.keepReplacedAsPinned).map(\.id)))
        self.onConfirm = onConfirm
    }

    var body: some View {
        BrandSheet(title, subtitle: subtitle, width: 460) {
            if let id = plan.items.first?.driveID, let drive = store.drive(id: id),
               let which = store.distinction(of: drive) {
                HelpText("Another drive is called “\(plan.driveName)” too. This is the one with: \(which).")
            }
            VStack(alignment: .leading, spacing: Space.l) {
                ForEach(plan.items) { item in
                    PlanRow(item: item, isSkippedForItsName: plan.isSkippedForItsName(item),
                            keepAsPinnedCopy: keepBinding(for: item))
                }
            }
            .padding(.top, Space.s)
            if let message = plan.keptNameSummary {
                KeptNameCallout(message: message, isPlural: plan.keptNameMessages.count > 1)
            }
            ForEach(plan.nameHolders, id: \.self) { holder in
                NameHolderCallout(holder: holder)
            }
            ForEach(plan.nameRivals, id: \.self) { rival in
                Callout(kind: .warning, title: "Two ISOs with one file name", message: rival.message)
            }
            if plan.hasUnverified { unverifiedWarning }
            if !plan.manualItems.isEmpty { manualNotice }
        } footer: {
            footer
        }
    }

    private var title: String {
        if startsNothing {
            return "Can’t update \(plan.items.count == 1 ? plan.items[0].title : "these ISOs") yet"
        }
        let running = plan.automatableItems.isEmpty ? plan.items : plan.automatableItems
        let work = UpdatePlan.work(of: running)
        guard plan.items.count > 1 else {
            let name = plan.items.first?.title ?? ""
            return work.additions > 0 ? "Add \(name) to “\(plan.driveName)”?" : "Update \(name)?"
        }
        let verb = work.additions > 0 && work.updates > 0 ? "Add and update" : work.verb
        let count = running.count < plan.items.count ? "\(running.count) of \(plan.items.count)" : "\(plan.items.count)"
        return "\(verb) \(count) ISOs on “\(plan.driveName)”?"
    }

    /// Every item is held up by an ISO of the same name that stays.
    private var startsNothing: Bool { plan.automatableItems.isEmpty && plan.items.contains(where: plan.isSkippedForItsName) }

    private var subtitle: String? {
        if startsNothing { return nil }
        var parts = ["Isotope downloads each ISO, verifies it where a checksum exists, and copies it to the drive."]
        if let total = plan.totalBytes {
            parts.append("About \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file)) to download.")
        }
        return parts.joined(separator: " ")
    }

    private var unverifiedWarning: some View {
        Callout(kind: .warning,
                title: "Unverified download",
                message: "One or more of these sources publishes no SHA-256 checksum, so Isotope cannot verify the download. It will be copied as-is.")
    }

    private var manualNotice: some View {
        Callout(kind: .info,
                title: "Skipped: manual download",
                message: "\(plan.manualItems.map(\.title).joined(separator: ", ")) must be downloaded from the vendor by hand, so \(plan.manualItems.count == 1 ? "it is" : "they are") skipped here. \(automatableSummary) will be \(pastParticiple) now. Use “Get ISO…” on the row afterwards.")
    }

    private var confirmButtonTitle: String {
        let count = plan.automatableItems.count
        let verb = UpdatePlan.work(of: plan.automatableItems.isEmpty ? plan.items : plan.automatableItems).verb
        guard count < plan.items.count, count > 0 else {
            return count > 1 ? "\(verb) All" : verb
        }
        // Mixed batch: name the number that will actually run.
        return "\(verb) \(count)"
    }

    private var pastParticiple: String {
        let work = UpdatePlan.work(of: plan.automatableItems.isEmpty ? plan.items : plan.automatableItems)
        if work.additions > 0 { return work.updates > 0 ? "added or updated" : "added" }
        return "updated"
    }

    private var automatableSummary: String {
        let items = plan.automatableItems
        guard let first = items.first else { return "Nothing else" }
        return items.count == 1 ? first.title : "\(items.count) ISOs"
    }

    /// PRD F35: the checkbox is per item, so the plan carries the choice item by
    /// item rather than as one drive-wide flag. Everything shown is taken from
    /// it, because keeping an ISO can hold up another item.
    private var plan: UpdatePlan {
        var confirmed = openedPlan
        for index in confirmed.items.indices {
            confirmed.items[index].keepReplacedAsPinned = pinnedItemIDs.contains(confirmed.items[index].id)
        }
        return confirmed
    }

    private func keepBinding(for item: UpdatePlanItem) -> Binding<Bool> {
        Binding(get: { pinnedItemIDs.contains(item.id) },
                set: { keep in
                    if keep { pinnedItemIDs.insert(item.id) } else { pinnedItemIDs.remove(item.id) }
                })
    }

    @ViewBuilder
    private var footer: some View {
        Button(startsNothing ? "Close" : "Cancel", role: .cancel) { dismiss() }
            .buttonStyle(.plainAction)
            .keyboardShortcut(.cancelAction)
        Spacer()
        if !startsNothing {
            Button(confirmButtonTitle) {
                onConfirm(plan)
                dismiss()
            }
            .buttonStyle(.primary)
            .keyboardShortcut(.defaultAction)
            .disabled(plan.automatableItems.isEmpty)
        }
    }
}

struct KeptNameCallout: View {
    let message: String
    var isPlural = false

    var body: some View {
        Callout(kind: .warning, title: "Can’t keep the old version\(isPlural ? "s" : "")", message: message)
    }
}

struct NameHolderCallout: View {
    let holder: UpdatePlanItem.NameHolder

    var body: some View {
        Callout(kind: .warning,
                title: holder.isKeptAsIs || holder.isBeingKept ? "File name already taken" : "Replaces another ISO",
                message: holder.message)
    }
}

private struct PlanRow: View {
    let item: UpdatePlanItem
    let isSkippedForItsName: Bool
    @Binding var keepAsPinnedCopy: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(alignment: .firstTextBaseline, spacing: Space.m) {
                Text(item.title)
                    .font(.rowTitle)
                    .foregroundStyle(Brand.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: Space.s)
                if item.needsManualDownload {
                    // PRD §5.4: spelled out on the row itself, so a mixed
                    // "Update All" cannot look like it covers this one.
                    StatusLabel(.idle, "Skipped: manual download")
                } else if isSkippedForItsName {
                    StatusLabel(.warning, "Skipped: same file name")
                } else if !item.isVerifiable {
                    // PRD F21: label it, clearly, at confirmation time.
                    StatusLabel(.warning, "Unverified")
                }
            }
            Text(versionArrow)
                .font(.bodyStrong)
                .foregroundStyle(item.needsManualDownload || isSkippedForItsName ? Brand.muted : Brand.ink)
            Text(detail)
                .font(.meta)
                .foregroundStyle(Brand.muted)
                .fixedSize(horizontal: false, vertical: true)
            if let shared = item.sharedOldISO, !item.needsManualDownload, !isSkippedForItsName, !keepAsPinnedCopy,
               !DriveUpdateSnapshot.sameFile(shared.fileName, item.fileName) {
                HelpText(shared.message)
            }
            // PRD F35: the one place several versions of an OS start living
            // side by side on purpose.
            if item.canKeepReplacedAsPinned, !isSkippedForItsName {
                Toggle("Keep current version on the drive as a pinned copy",
                       isOn: $keepAsPinnedCopy)
                    .toggleStyle(.brandCheckbox)
                    .padding(.top, Space.xs)
                if keepAsPinnedCopy, let old = item.installedFileName {
                    HelpText("“\(old)” stays on the drive and is tracked as a pinned assignment. Isotope never updates or deletes it.")
                        .padding(.leading, 24)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var versionArrow: String {
        guard let from = item.fromVersion else { return item.toVersion }
        return "\(from) → \(item.toVersion)"
    }

    private var detail: String {
        if item.needsManualDownload {
            return "Isotope cannot fetch this one automatically. Use “Get ISO…” on its row afterwards."
        }
        if isSkippedForItsName { return item.fileName }
        var parts: [String] = [item.fileName]
        if let size = item.sizeBytes {
            parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
        }
        if keepAsPinnedCopy {
            parts.append("old version pinned")
        } else if let replaced = item.replacesFileName, replaced != item.fileName {
            // The sentence below the line says why it stays.
            if item.sharedOldISO == nil { parts.append("replaces \(replaced)") }
        } else if item.replacesFileName == nil, item.fromVersion != nil {
            parts.append("old version kept")
        }
        return parts.joined(separator: " · ")
    }
}
