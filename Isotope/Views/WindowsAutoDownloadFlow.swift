import Foundation
import Observation

/// PRD F49: the opt-in "ask Microsoft directly" attempt in `WindowsManualSheet`,
/// kept apart from the view so the rule it enforces can be tested without UI.
///
/// The rule: a resolved link starts nothing. It only moves the attempt to
/// `.awaitingConfirmation`, and the download (which replaces the ISO on the
/// drive) is handed to the pipeline only by `confirm`, which the sheet calls
/// from an explicit button. `cancel`, or closing the sheet, starts nothing.
@MainActor
@Observable
final class WindowsAutoDownloadFlow {
    private(set) var attempt: WindowsManualSheet.AutoAttempt = .notTried
    /// Why the last confirmed download was not started (PRD F76). The attempt
    /// keeps waiting for the user, who can press the button again.
    private(set) var startRefusal: String?

    /// Asks once. Later calls do nothing, so reopening the view cannot ask twice.
    func run(_ resolve: @MainActor () async -> WindowsDownloadAttempt) async {
        guard attempt == .notTried else { return }
        attempt = .trying
        switch await resolve() {
        case .resolved(let resolved):
            attempt = .awaitingConfirmation(resolved)
        case .refused(let reason):
            attempt = .refused(reason)
        case .declined(let reason), .failed(let reason):
            attempt = .failed(reason)
        }
    }

    /// The user pressed "Download and Place" (or "Download Unverified and
    /// Place"). Calls `start` once with the link the user saw, and only while
    /// the sheet is asking. `start` returns why it did not start, or nil.
    func confirm(start: (WindowsResolvedDownload) -> String?) {
        guard case .awaitingConfirmation(let resolved) = attempt else { return }
        startRefusal = start(resolved)
        if startRefusal == nil { attempt = .started(for: resolved) }
    }

    /// The user said no. Nothing is downloaded or placed; the manual steps stand.
    func cancel() {
        guard case .awaitingConfirmation(let resolved) = attempt else { return }
        attempt = .cancelled(fileName: resolved.fileName)
    }
}
