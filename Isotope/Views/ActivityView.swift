import IsotopeCore
import SwiftUI

/// DESIGN §5: in-flight operations with progress / speed / ETA / pause / cancel,
/// then the persistent history log (PRD F24).
struct ActivityView: View {
    @Environment(AppStore.self) private var store

    private var isEmpty: Bool {
        store.operations.isEmpty && store.history.isEmpty && store.listedInterruptedDownloads.isEmpty
    }

    private var currentOperation: UpdateOperationState? { store.operations.first(where: \.isActive) }
    /// A row's details and controls open one level deeper (design.md §1e.2).
    @State private var openOperationID: UUID?
    @State private var openDownload: InterruptedDownload?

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
                    if !store.listedInterruptedDownloads.isEmpty {
                        VStack(alignment: .leading, spacing: Space.m) {
                            GroupHeading("Interrupted downloads")
                            ForEach(store.listedInterruptedDownloads) { download in
                                InterruptedDownloadRow(download: download) { openDownload = download }
                            }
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
                            ForEach(store.operations.filter { $0.id != currentOperation?.id }) { operation in
                                OperationListRow(operation: operation) { openOperationID = operation.id }
                            }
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
        .sheet(item: Binding(get: { openOperationID.flatMap { id in store.operations.first { $0.id == id } } },
                             set: { if $0 == nil { openOperationID = nil } })) { operation in
            OperationSheet(operationID: operation.id).environment(store)
        }
        .sheet(item: $openDownload) { download in
            InterruptedDownloadSheet(download: download).environment(store)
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
            OperationActions(operation: operation)
        }
        .buttonStyle(.plainAction)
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
        if let host = operation.downloadServer { parts.append("from \(host)") }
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
    let download: InterruptedDownload
    let open: () -> Void

    var body: some View {
        BrandRow(icon: "arrow.down.circle.dotted", title: download.fileName,
                 detail: interruptedSummary(download),
                 status: { StatusLabel(.idle, download.wasPaused ? "Paused" : "Interrupted") },
                 action: open)
    }
}

func interruptedSummary(_ download: InterruptedDownload) -> String {
    let reason = download.wasPaused ? "Paused" : "Interrupted"
    let progress = download.bytesDownloaded > 0
        ? " at \(ByteCountFormatter.string(fromByteCount: download.bytesDownloaded, countStyle: .file))"
        : ", starts from the beginning"
    let target = download.driveName.map { " · for “\($0)”" } ?? ""
    return "\(reason)\(progress)\(target) · \(download.interruptedAt.formatted(date: .abbreviated, time: .shortened))"
}

/// PRD F19: resume is the one primary; discarding the partial download is
/// destructive, alone at the bottom, and confirmed.
private struct InterruptedDownloadSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let download: InterruptedDownload
    @State private var confirmingDiscard = false
    private var answer: AppStore.ResumeAnswer { store.resumeAnswer(for: download) }

    var body: some View {
        BrandSheet(download.wasPaused ? "Paused download" : "Interrupted download",
                   subtitle: download.fileName) {
            Text(interruptedSummary(download)).font(.body).foregroundStyle(Brand.muted)
                .fixedSize(horizontal: false, vertical: true)
            if let note = answer.reason ?? store.resumeBlocker(download).map({ $0 + "." }) { HelpText(note) }
            Button(role: .destructive) { confirmingDiscard = true } label: {
                Label("Discard Download…", systemImage: "trash")
            }
            .buttonStyle(.destructive)
            .padding(.top, Space.l)
        } footer: {
            Button("Close") { dismiss() }
                .buttonStyle(.plainAction)
                .keyboardShortcut(.cancelAction)
            if case .unavailable = answer, let drive = download.driveID.flatMap({ store.drive(id: $0) }) {
                ShowDriveButton(drive: drive) { dismiss() }
            }
            Spacer()
            ResumeButton(title: "Resume", answer: answer, blocker: store.resumeBlocker(download),
                         goAhead: { store.resumeInterruptedDownload(download) }, done: { dismiss() })
                .buttonStyle(.primary)
                .keyboardShortcut(.defaultAction)
        }
        .sheet(isPresented: $confirmingDiscard) {
            ConfirmSheet(title: "Discard this download?",
                         message: "The partly downloaded “\(download.fileName)” is deleted. Nothing on any drive changes.",
                         confirmTitle: "Discard", confirmIcon: "trash") {
                store.discardInterruptedDownload(download)
                dismiss()
            }
        }
    }
}

/// Goes on with a download that stopped early, or opens the update confirmation
/// when it is no longer the update the user confirmed (PRD F86).
private struct ResumeButton: View {
    @Environment(AppStore.self) private var store
    let title: String
    let answer: AppStore.ResumeAnswer
    let blocker: String?
    let goAhead: () -> Bool
    var done: () -> Void = {}
    @State private var plan: UpdatePlan?

    private var isUnavailable: Bool {
        if case .unavailable = answer { return true }
        return blocker != nil
    }

    var body: some View {
        Button(label) {
            switch answer {
            case .goAhead: if goAhead() { done() }
            case .confirm(let plan, _): self.plan = plan
            case .unavailable: break
            }
        }
        .disabled(isUnavailable)
        .help(blocker ?? answer.reason ?? "Go on with the update you confirmed")
        .sheet(item: $plan) { plan in
            UpdateConfirmationSheet(plan: plan) { confirmed in
                store.startUpdates(confirmed)
                done()
            }
            .environment(store)
        }
    }

    private var label: String {
        if case .confirm = answer { return title + "…" }
        return title
    }
}

private struct ShowDriveButton: View {
    @Environment(AppStore.self) private var store
    let drive: ManagedDrive
    let done: () -> Void

    var body: some View {
        Button("Show Drive") {
            store.selection = .drive(drive.id)
            done()
        }
        .buttonStyle(.plainAction)
        .help("Open the page of “\(drive.displayName)”")
    }
}

/// Resume for a failed download, "Start Over" when nothing of it was kept.
private struct FailedDownloadButton: View {
    @Environment(AppStore.self) private var store
    let operation: UpdateOperationState
    var done: () -> Void = {}

    var body: some View {
        if let answer = store.resumeAnswer(for: operation) {
            ResumeButton(title: store.keptDownload(for: operation) == nil ? "Start Over" : "Resume",
                         answer: answer,
                         blocker: store.resumeBlocker(driveID: operation.driveID,
                                                      assignmentID: operation.assignmentID),
                         goAhead: { store.resumeFailedOperation(operation) }, done: done)
                .accessibilityHint(operation.title)
        }
    }
}

/// "1.2 GB of 4 GB downloaded", for a failed download.
@MainActor
private func keptSummary(_ operation: UpdateOperationState, in store: AppStore) -> String? {
    guard operation.failedDownload != nil else { return nil }
    guard let kept = store.keptDownload(for: operation) else {
        return "Nothing kept, so a new try starts over"
    }
    return TransferSummary.bytes(completed: kept.bytesDownloaded,
                                 total: kept.expectedSizeBytes ?? operation.totalBytes) + " downloaded"
}

// MARK: - Other operations

private struct OperationListRow: View {
    @Environment(AppStore.self) private var store
    let operation: UpdateOperationState
    let open: () -> Void

    var body: some View {
        HStack(spacing: Space.m) {
            BrandRow(icon: operation.rowSymbol,
                     title: operation.title,
                     detail: detail,
                     status: { status },
                     action: open)
            FailedDownloadButton(operation: operation).buttonStyle(.plainAction)
        }
    }

    private var detail: String {
        [operation.version, operation.driveName, keptSummary(operation, in: store)]
            .compactMap { $0 }.joined(separator: " · ")
    }

    @ViewBuilder
    private var status: some View {
        if operation.isActive {
            HStack(spacing: Space.s) {
                BrandProgressBar(fraction: operation.phase == .verifying || operation.phase == .verifyingDevice
                                 ? nil : operation.fractionCompleted)
                    .frame(width: 90)
                Text(operation.isPaused ? "Paused" : operation.phase.label)
                    .font(.metaStrong).foregroundStyle(Brand.ink)
            }
        } else {
            switch operation.phase {
            case .completed: StatusLabel(.good, "Done")
            case .cancelled: StatusLabel(.idle, "Cancelled")
            default: StatusLabel(.failure, "Failed")
            }
        }
    }
}

/// One operation's progress and its Pause / Cancel, the same view the hero uses.
private struct OperationSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let operationID: UUID

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let operation = store.operations.first(where: { $0.id == operationID }) {
                VStack(alignment: .leading, spacing: Space.m) {
                    OperationRow(operation: operation, prominent: true)
                    if let kept = keptSummary(operation, in: store) { HelpText(kept + ".") }
                    if let reason = store.resumeAnswer(for: operation)?.reason { HelpText(reason) }
                }
                .padding(Space.xl)
            }
            HStack {
                if let operation = store.operations.first(where: { $0.id == operationID }),
                   let drive = store.driveToRetry(for: operation) {
                    ShowDriveButton(drive: drive) { dismiss() }
                }
                Spacer()
                if let operation = store.operations.first(where: { $0.id == operationID }) {
                    FailedDownloadButton(operation: operation) { dismiss() }.buttonStyle(.plainAction)
                }
                Button("Done") { dismiss() }
                    .buttonStyle(.plainAction)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, Space.xl)
            .padding(.vertical, Space.l)
            .background(Brand.surface.opacity(0.5))
        }
        .frame(width: 520)
        .background(Brand.ground)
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
