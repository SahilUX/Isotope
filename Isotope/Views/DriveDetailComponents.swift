import IsotopeCore
import SwiftUI

// Small pieces shared by the Ventoy and flashed drive pages and their sheets.
// Presentation only: nothing here calls the store.

/// PRD F60: " · 8.47 GB" for a file on a drive, and nothing at all when the
/// size is unknown — a scan that could not read the folder must leave the row
/// exactly as it was rather than showing "0 bytes".
func isoSizeText(_ bytes: Int64?) -> String {
    guard let bytes, bytes > 0 else { return "" }
    return " · " + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

/// Lets a sheet be presented for a plain UUID without making `UUID` itself
/// `Identifiable` app-wide.
struct IdentifiedID: Identifiable, Equatable {
    let id: UUID
}

/// The large status line under a drive page's title.
struct DriveHeroLine: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.brand(18, weight: .semibold))
            .foregroundStyle(Brand.ink)
    }
}

/// "Pinned": the version is kept as is. A word beside a symbol, never colour alone.
struct PinnedStatusLabel: View {
    var text = "Pinned"

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "pin.fill")
                .font(.system(size: 10, weight: .semibold))
            Text(text).font(.metaStrong).lineLimit(1)
        }
        .foregroundStyle(Brand.muted)
        .accessibilityElement(children: .combine)
    }
}

/// Inline progress for an assignment or a flash: a lime bar, the phase and
/// percentage, and (PRD F63) how fast and how long.
struct OperationProgressView: View {
    let operation: UpdateOperationState
    /// Rows keep the bar short; sheets let it run the width.
    var barWidth: CGFloat? = 90
    /// PRD F82: the host is only worth its width in a sheet.
    var showsServer = false

    var body: some View {
        let phase = operation.isCancelling ? "Cancelling…"
            : operation.isPaused ? "Paused" : operation.phase.label
        HStack(spacing: Space.s) {
            BrandProgressBar(fraction: operation.isPaused ? (operation.fractionCompleted ?? 0) : operation.fractionCompleted,
                             height: 5)
                .frame(width: barWidth)
                .frame(maxWidth: barWidth == nil ? .infinity : nil)
            VStack(alignment: .trailing, spacing: 1) {
                // The percentage is spelled out because a row's bar is short and
                // Activity's is the width of the window: the same 10% looks like
                // two different amounts of progress otherwise.
                Text(TransferSummary.phaseAndPercent(phase, fraction: operation.fractionCompleted))
                    .font(.metaStrong)
                    .foregroundStyle(Brand.ink)
                if !operation.isPaused,
                   let detail = TransferSummary.rateAndRemaining(bytesPerSecond: operation.bytesPerSecond,
                                                                 eta: operation.eta) {
                    Text(detail)
                        .font(.meta)
                        .foregroundStyle(Brand.muted)
                        .monospacedDigit()
                }
                if showsServer, let host = operation.downloadServer {
                    Text("from \(host)")
                        .font(.meta)
                        .foregroundStyle(Brand.muted)
                }
            }
            .lineLimit(1)
            .fixedSize()
        }
        .help(operation.isPaused
              ? "Paused · \(TransferSummary.bytes(completed: operation.completedBytes, total: operation.totalBytes))"
              : TransferSummary.bytes(completed: operation.completedBytes, total: operation.totalBytes))
    }
}

/// A gear beside a page title that opens that drive's settings sheet.
struct SettingsGearButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("Drive Settings", systemImage: "gearshape")
        }
        .buttonStyle(.icon)
        .help("Drive settings")
    }
}

/// A `Menu` drawn as a bare icon (the + on a list page, the edit pen). The
/// menu itself stays the system's.
struct IconMenuLabel: View {
    let title: String
    let systemImage: String
    var size: CGFloat = 15

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(Brand.ink)
            .frame(width: 30, height: 30)
            .contentShape(Circle())
            .accessibilityLabel(title)
    }
}

/// A `Menu` drawn as the sheet's one filled primary, for a primary that has
/// to ask which channel first.
struct PrimaryMenuLabel: View {
    let title: String

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
            Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold))
        }
        .font(.brand(14, weight: .semibold))
        .lineLimit(1)
        .foregroundStyle(Brand.onPrimary)
        .padding(.horizontal, 20)
        .frame(minWidth: 120, minHeight: 36)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Brand.primaryFill))
        .contentShape(Rectangle())
    }
}

/// The same, as plain neutral text with a chevron.
struct PlainMenuLabel: View {
    let title: String

    var body: some View {
        HStack(spacing: 4) {
            Text(title)
            Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold))
        }
        .font(.brand(13, weight: .semibold))
        .lineLimit(1)
        .foregroundStyle(Brand.ink)
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}

extension View {
    /// The system menu with a custom label drawn as given and no indicator.
    /// (`.borderlessButton` would flatten the label to plain text.)
    func bareMenu() -> some View {
        self.menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
    }
}
