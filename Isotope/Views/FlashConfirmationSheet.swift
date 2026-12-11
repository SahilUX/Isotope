import IsotopeCore
import SwiftUI

/// PRD F29/F30/F31: the dialog that has to be dismissed before a single byte is
/// written. It names the device, its size, and says in as many words that
/// everything on it is erased. macOS's own administrator prompt follows it.
struct FlashConfirmationSheet: View {
    @Environment(\.dismiss) private var dismiss
    let plan: FlashPlan
    let onConfirm: (Bool) -> Void

    /// Starts at the Settings default (`AppSettings.flashVerification`); the
    /// toggle here changes this one flash, not the setting.
    @State private var verify: Bool

    init(plan: FlashPlan, verifyByDefault: Bool, onConfirm: @escaping (Bool) -> Void) {
        self.plan = plan
        self.onConfirm = onConfirm
        _verify = State(initialValue: verifyByDefault)
    }

    var body: some View {
        BrandSheet("Erase and flash “\(plan.device.displayName)”?") {
            // The warning comes before anything else (redesign D4).
            Callout(kind: .warning,
                    title: "Everything on this device will be erased.",
                    message: "Isotope writes the whole device. There is no undo, and any files or volumes on it are gone.")

            VStack(alignment: .leading, spacing: Space.s) {
                DetailLine(label: "Device", value: plan.device.displayName)
                DetailLine(label: "Size", value: ByteCountFormatter.string(
                    fromByteCount: plan.deviceSizeBytes, countStyle: .file))
                DetailLine(label: "Device node", value: plan.device.blockDevicePath, monospaced: true)
                if !plan.device.allVolumeLabels.isEmpty {
                    DetailLine(label: "Currently holds", value: plan.device.allVolumeLabels.joined(separator: ", "))
                }
            }
            .padding(.top, Space.xs)

            VStack(alignment: .leading, spacing: Space.s) {
                DetailLine(label: "Image", value: "\(plan.title) \(plan.toVersion)")
                DetailLine(label: "File", value: plan.fileName)
                if let size = plan.isoSizeBytes {
                    DetailLine(label: plan.localFile == nil ? "Download" : "Image size",
                               value: ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                }
                if let from = plan.fromVersion {
                    DetailLine(label: "Replaces", value: from)
                }
            }

            // PRD F21: an unverifiable download is labelled at confirmation time.
            if !plan.isVerifiable {
                Callout(kind: .warning,
                        title: "Unverified",
                        message: plan.localFile == nil
                            ? "This source publishes no checksum, so the downloaded image cannot be verified before it is written."
                            : "This is your local image. Isotope has no published checksum for it. Raw flashing requires a bootable disk image; Windows installer ISOs need a different layout.")
            }

            if let failure = plan.gateFailure {
                Callout(kind: .failure, title: failure.reason)
            } else if let hold = plan.hold {
                Callout(kind: .failure, title: hold.reason)
            }

            VStack(alignment: .leading, spacing: Space.s) {
                Toggle("Verify the device after writing", isOn: $verify)
                    .toggleStyle(.brandCheckbox)
                HelpText(plan.localFile == nil
                         ? "macOS will ask for an administrator password once the download finishes. That is when the write begins."
                         : "macOS will ask for an administrator password before writing your image.")
            }
            .padding(.top, Space.xs)
        } footer: {
            Button("Cancel", role: .cancel) { dismiss() }
                .buttonStyle(.plainAction)
                .keyboardShortcut(.cancelAction)
            Spacer()
            Button("Erase and Flash") {
                onConfirm(verify)
                dismiss()
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.destructive)
            .disabled(!plan.canFlash)
        }
    }
}
