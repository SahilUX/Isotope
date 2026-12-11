import IsotopeCore
import SwiftUI

/// DESIGN §5: in-flight operations with progress / speed / ETA / pause / cancel,
/// then the persistent history log (PRD F24).
struct ActivityView: View {
    @Environment(AppStore.self) private var store

    private var isEmpty: Bool {
        store.operations.isEmpty && store.history.isEmpty && store.interruptedDownloads.isEmpty
    }

    private var currentOperation: UpdateOperationState? { store.operations.first(where: \.isActive) }

    var body: some View {
        BrandPage("Activity", hero: {
            if let operation = currentOperation { OperationRow(operation: operation, prominent: true) }
        }) {
            VStack(alignment: .leading, spacing: Space.xl) {
                if isEmpty {
                    // DESIGN §5: say what starts an operation.
                    EmptyStateView(symbol: "arrow.down.circle", title: "Nothing yet",
                        message: "Downloads, copies and finished updates show up here. Assign an ISO to a drive and confirm an update to get started.")
                } else {
                    if !store.interruptedDownloads.isEmpty {
                        VStack(alignment: .leading, spacing: Space.m) {
                            GroupHeading("Interrupted downloads")
                            ForEach(store.interruptedDownloads) { InterruptedDownloadRow(download: $0) }
                        }
                    }
                    if store.operations.isEmpty || store.operations.contains(where: { $0.id != currentOperation?.id }) {
                        VStack(alignment: .leading, spacing: Space.l) {
                            HStack {
                                Text("Operations").font(.metaStrong).foregroundStyle(Brand.muted)
                                Spacer()
                                if store.operations.contains(where: { !$0.isActive }) {
                                    Button("Clear finished") { store.clearFinishedOperations() }.buttonStyle(.plainAction)
                                }
                            }
                            if store.operations.isEmpty { HelpText("Nothing downloading or copying.") }
                            ForEach(store.operations.filter { $0.id != currentOperation?.id }) { OperationRow(operation: $0) }
                        }
                    }
                    VStack(alignment: .leading, spacing: Space.m) {
                        Text("History").font(.metaStrong).foregroundStyle(Brand.muted)
                        if store.history.isEmpty { HelpText("No updates yet.") }
                        ForEach(store.history) { HistoryRow(event: $0) }
                    }
                }
            }
        }
    }
}

// MARK: - In-flight operation

private struct OperationRow: View {
    @Environment(AppStore.self) private var store
    let operation: UpdateOperationState
    var prominent = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(operation.title).font(prominent ? .display(28) : .rowTitle).foregroundStyle(Brand.ink)
                Text(operation.version).font(.meta).foregroundStyle(Brand.muted)
                Spacer()
                Text(operation.driveName).font(.meta).foregroundStyle(Brand.muted)
            }
            if operation.isActive {
                Text(operation.isCancelling ? "Cancelling…" : operation.isPaused ? "Paused" : operation.phase.label)
                    .font(.bodyStrong).foregroundStyle(Brand.ink)
                progressBar
                HStack {
                    Text(statusLine).font(.meta).foregroundStyle(Brand.muted)
                    Spacer()
                    controls
                }
            } else {
                StatusLabel(terminalKind, terminalSummary)
            }
        }
        .padding(.vertical, 3)
    }

    private var progressBar: some View {
        BrandProgressBar(fraction: operation.phase == .verifying || operation.phase == .verifyingDevice ? nil : operation.fractionCompleted)
    }

    @ViewBuilder
    private var controls: some View {
        HStack(spacing: 8) {
            if operation.canPause, !operation.isCancelling {
                Button(operation.isPaused ? "Resume" : "Pause") {
                    if operation.isPaused {
                        store.resumeOperation(id: operation.id)
                    } else {
                        store.pauseOperation(id: operation.id)
                    }
                }
                .buttonStyle(.plainAction)
            }
            Button("Cancel") { store.cancelOperation(id: operation.id) }
                .buttonStyle(.plainAction)
                .disabled(operation.isCancelling)
        }
        .font(.caption)
    }

    private var statusLine: String {
        if operation.isCancelling { return "Cancelling…" }
        if operation.isPaused { return byteSummary }
        var parts: [String] = []
        if !byteSummary.isEmpty { parts.append(byteSummary) }
        if let detail = TransferSummary.rateAndRemaining(bytesPerSecond: operation.bytesPerSecond,
                                                         eta: operation.eta) {
            parts.append(detail)
        }
        return parts.joined(separator: " · ")
    }

    private var byteSummary: String {
        TransferSummary.bytes(completed: operation.completedBytes, total: operation.totalBytes)
    }

    private var terminalSummary: String {
        switch operation.phase {
        case .completed: return "Copied \(operation.fileName) to “\(operation.driveName)”"
        case .cancelled: return "Cancelled"
        case .failed(let message): return message
        default: return operation.phase.label
        }
    }

    private var terminalKind: StatusKind {
        switch operation.phase {
        case .completed: return .good
        case .cancelled: return .idle
        default: return .failure
        }
    }
}

// MARK: - Resume offer (PRD F19)

private struct InterruptedDownloadRow: View {
    @Environment(AppStore.self) private var store
    let download: InterruptedDownload

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(download.fileName).font(.bodyStrong).foregroundStyle(Brand.ink)
                Text(summary).font(.meta).foregroundStyle(Brand.muted)
            }
            Spacer()
            Button("Resume") { store.resumeInterruptedDownload(download) }
                .buttonStyle(.plainAction)
                .disabled(!store.canResumeInterruptedDownload(download))
            Button("Discard") { store.discardInterruptedDownload(download) }
                .buttonStyle(PlainActionStyle(tint: Brand.red))
        }
        .padding(.vertical, 2)
    }

    private var summary: String {
        let done = ByteCountFormatter.string(fromByteCount: download.bytesDownloaded, countStyle: .file)
        let reason = download.wasPaused ? "Paused" : "Interrupted"
        let target = download.driveName.map { " · for “\($0)”" } ?? ""
        return "\(reason) at \(done)\(target) · \(download.interruptedAt.formatted(date: .abbreviated, time: .shortened))"
    }
}

// MARK: - History

private struct HistoryRow: View {
    let event: HistoryEvent

    var body: some View {
        HStack(alignment: .top, spacing: Space.l) {
            VStack(alignment: .leading, spacing: Space.xs) {
                Text(event.message ?? "\(event.fileName) → \(event.driveName)")
                    .font(.meta).foregroundStyle(Brand.muted)
                Text("\(event.driveName) · \(event.date.formatted(date: .abbreviated, time: .shortened))")
                    .font(.meta).foregroundStyle(Brand.muted)
            }
            Spacer()
            switch event.outcome {
            case .succeeded: StatusLabel(.good, "Succeeded")
            case .failed: StatusLabel(.failure, "Failed")
            case .cancelled: StatusLabel(.idle, "Cancelled")
            }
        }.padding(.vertical, Space.s)
    }
}
