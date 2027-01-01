import SwiftUI
import UserNotifications

@main
struct IsotopeApp: App {
    @State private var store: AppStore
    @State private var monitor: DriveMonitor
    /// Held for the app's lifetime: `UNUserNotificationCenter` keeps its
    /// delegate weakly.
    private let notificationDelegate = NotificationDelegate()
    /// PRD F19: a clean quit has to park in-flight downloads first, which needs
    /// `applicationShouldTerminate` — SwiftUI has no equivalent hook.
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    /// Production, or throwaway folders and no outside reach under XCTest.
    private let launch: LaunchEnvironment

    init() {
        BrandFont.register()
        let launch = LaunchEnvironment.current
        self.launch = launch
        let store = AppStore(locations: launch.storeLocations)
        _store = State(initialValue: store)
        _monitor = State(initialValue: DriveMonitor(store: store))
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(store)
                .environment(monitor)
                .task {
                    appDelegate.store = store
                    await store.loadAtLaunch()
                    store.startPipeline(cacheLocations: launch.cacheLocations)
                    if launch.routesNotifications { installNotificationRouting() }
                    // Volumes first: a drive that is already plugged in should be
                    // connected and scanned before the catalog sweep lands (F3/F7).
                    if launch.startsDriveMonitor { monitor.start() }
                    if launch.startsPeriodicRefresh { store.startPeriodicRefresh() }
                    if launch.refreshesCatalogAtLaunch {
                        await store.refreshCatalog()   // launch trigger (PRD F12)
                    }
                }
        }
        // The minimum size is declared per column (sidebar in `RootView`, detail
        // in `RootView.detail`) and the window is held to their sum. A single
        // `.frame(minWidth:)` on the split view itself is what broke this
        // before: AppKit handed the *detail* column that whole minimum, the
        // split view grew wider than the window, and the sidebar was pushed off
        // the leading edge — a blank sidebar and a left-clipped detail pane.
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1040, height: 660)
        .commands {
            // About and Settings open Isotope's own pages: one Settings, in
            // the sidebar, reached from here with ⌘, as well.
            CommandGroup(replacing: .appInfo) {
                Button("About Isotope") { store.presentingAbout = true }
            }
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { store.selection = .settings }
                    .keyboardShortcut(",")
            }
            CommandGroup(after: .newItem) {
                Button("Check for Updates") {
                    Task { await store.refreshCatalog() }
                }
                .keyboardShortcut("r")
            }
        }
    }

    /// PRD F16: clicking a drive notification focuses the app on that drive.
    private func installNotificationRouting() {
        guard UserNotificationService.isAvailable else { return }
        UNUserNotificationCenter.current().delegate = notificationDelegate
        NotificationRouter.shared.onOpenDrive = { [store] driveID in
            guard store.drive(id: driveID) != nil else { return }
            store.selection = .drive(driveID)
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
    }
}


/// Clean-quit handling (PRD F19, DESIGN §6 "app quit mid-download"): downloads
/// are paused and their resume data persisted before the process exits, so the
/// relaunch can offer to carry on where it left off.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var store: AppStore?

    enum QuitAnswer { case whenDone, cancel, anyway }

    /// Replaces the question, for tests.
    var askBeforeQuitting: ([UpdateOperationState]) -> QuitAnswer = AppDelegate.ask
    /// Replaces the end of a wait, for tests. `terminate` runs an event loop until
    /// the quit is answered, and that answer comes from a main-actor task. Called
    /// from such a task, or from a main-queue block, it hangs (measured), so it is
    /// called from the run loop.
    var quit: () -> Void = {
        RunLoop.main.perform { MainActor.assumeIsolated { NSApp.terminate(nil) } }
    }

    /// Give the parking a couple of seconds; a wedged `URLSession` must never
    /// stop the user quitting.
    static let quitTimeout: TimeInterval = 3

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let store else { return .terminateNow }
        guard !isAsking else { return .terminateCancel }
        var named: Set<UUID> = []
        // Again after the answer: another such copy can have begun meanwhile.
        while case let copies = store.copiesThatMustFinish, !named.isSuperset(of: copies.map(\.id)) {
            named.formUnion(copies.map(\.id))
            isAsking = true
            let answer = askBeforeQuitting(copies)
            isAsking = false
            switch answer {
            case .whenDone:
                quitWhenDone(named.union(store.copiesThatMustFinish.map(\.id)), in: store)
                return .terminateCancel
            case .cancel:
                waitToQuit?.cancel()
                store.isQuitting = false
                return .terminateCancel
            case .anyway:
                break
            }
        }
        waitToQuit?.cancel()
        store.isQuitting = true
        guard store.downloadManager != nil else { return .terminateNow }
        Task {
            await store.prepareForQuit()
            reply(to: sender)
        }
        // A wedged URLSession must never stop the user quitting.
        Task {
            try? await Task.sleep(nanoseconds: UInt64(Self.quitTimeout * 1_000_000_000))
            reply(to: sender)
        }
        return .terminateLater
    }

    private var hasReplied = false

    private func reply(to sender: NSApplication) {
        guard !hasReplied else { return }
        hasReplied = true
        sender.reply(toApplicationShouldTerminate: true)
    }

    // MARK: - A copy that must finish (PRD F18)

    private var isAsking = false
    private var waitToQuit: Task<Void, Never>?

    /// Quits once `copies` are done and nothing else is being written to a drive,
    /// or not at all if one of them fails, so that its message is seen.
    private func quitWhenDone(_ copies: Set<UUID>, in store: AppStore) {
        waitToQuit?.cancel()
        store.isQuitting = true
        waitToQuit = Task { [weak self] in
            var ended: Set<UUID> = []
            while !Task.isCancelled {
                let isWriting = await store.isWritingToAnyDrive()
                guard let self, !Task.isCancelled else { return }
                let waitedFor = store.operations.filter { copies.contains($0.id) }
                ended.formUnion(waitedFor.filter { $0.phase == .completed || $0.phase == .cancelled }.map(\.id))
                // A row that was cleared before its end was seen can have been a failure.
                if !copies.subtracting(ended).isSubset(of: waitedFor.filter(\.isActive).map(\.id)) {
                    store.isQuitting = false
                    return
                }
                // A quit that goes through cancels this task. One that AppKit
                // ignores, because a sheet opened just then, is tried again.
                if !isWriting, !waitedFor.contains(where: \.isActive), !isAsking, !Self.isQuitBlocked { quit() }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    /// AppKit ignores `terminate` while a sheet or a modal window is open, and
    /// does not ask the delegate either.
    private static var isQuitBlocked: Bool {
        NSApp.modalWindow != nil
            || NSApp.windows.contains { $0.attachedSheet?.preventsApplicationTerminationWhenModal == true }
    }

    private static func ask(about copies: [UpdateOperationState]) -> QuitAnswer {
        let question = question(about: copies)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = question.title
        alert.informativeText = question.text
        alert.addButton(withTitle: "Quit When Done")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Quit Anyway").hasDestructiveAction = true
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .whenDone
        case .alertThirdButtonReturn: return .anyway
        default: return .cancel
        }
    }

    /// The title and the text of the question.
    static func question(about copies: [UpdateOperationState]) -> (title: String, text: String) {
        if copies.count == 1, let copy = copies.first {
            return ("“\(copy.title)” is still being copied to “\(copy.driveName)”",
                    "The old ISO was deleted to make room. If Isotope quits now, neither the old nor the new ISO is on the drive.")
        }
        let names = copies.map { "“\($0.title)” to “\($0.driveName)”" }.joined(separator: "\n")
        return ("\(copies.count) ISOs are still being copied",
                "\(names)\nThe old ISOs were deleted to make room. If Isotope quits now, neither the old nor the new ISOs are on these drives.")
    }
}
