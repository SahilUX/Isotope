import IsotopeCore
import SwiftUI

/// PRD F12/F16/F19/F20/F24/F73: check interval, notifications, download
/// concurrency, resume policy and mirror choice, the ISO cache, and the
/// history log.
struct SettingsView: View {
    @Environment(AppStore.self) private var store
    @State private var cacheBytes: Int64?
    @State private var clearing = false
    @State private var confirmingHistoryClear = false
    /// PRD F49: the result of Settings' "Test" button, so the toggle is not the
    /// only feedback a feature this likely to be refused ever gives.
    @State private var windowsTest: WindowsDownloadAttempt?
    @State private var isTestingWindows = false

    var body: some View {
        BrandPage("Settings") {
            VStack(alignment: .leading, spacing: Space.xl) {
                BrandRow(icon: "info.circle", title: "About Isotope", detail: "Version, credits and licence") {
                    store.presentingAbout = true
                }
                settingsGroup("Checks") {
                    BrandPicker(title: "Interval", selection: intervalBinding, options: [
                        ("Every hour", TimeInterval(3600)), ("Every 6 hours", TimeInterval(6 * 3600)),
                        ("Every 12 hours", TimeInterval(12 * 3600)), ("Once a day", TimeInterval(24 * 3600))])
                    DetailLine(label: "Per-source timeout", value: "15 seconds")
                }
                settingsGroup("Notifications") {
                    Toggle("Notify me when a drive has updates", isOn: notificationsBinding).toggleStyle(.brand)
                    HelpText("Isotope announces each new release once per drive, plugged in or not, and posts a notice when an update finishes while the app is in the background.")
                }
                settingsGroup("Downloads") {
                    BrandPicker(title: "Concurrent downloads", selection: concurrencyBinding,
                                options: (1...4).map { (String($0), $0) })
                    BrandPicker(title: "Interrupted downloads", selection: autoResumeBinding, options: [
                        ("Offer to resume in Activity", false), ("Resume automatically on launch", true)])
                    // PRD F73: on by default; says what it contacts.
                    Toggle("Download from the fastest mirror", isOn: probeMirrorsBinding).toggleStyle(.brand)
                    HelpText("For distributions with official mirrors, Isotope briefly tests each one with a 1 MiB request before downloading and uses the fastest. The checksum is verified the same way whichever server sends the file. Off, every download comes from the distribution's own server.")
                    BrandPicker(title: "Cache limit", selection: cacheCapacityBinding, options: [
                        ("5 GB", Int64(5) << 30), ("10 GB", Int64(10) << 30),
                        ("20 GB", Int64(20) << 30), ("50 GB", Int64(50) << 30), ("No limit", Int64(0))])
                    HStack(spacing: Space.l) {
                        Text("Cached ISOs").font(.body).foregroundStyle(Brand.ink)
                        Text(cacheBytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "Unknown")
                            .font(.meta).foregroundStyle(Brand.muted)
                        Spacer()
                        Button("Refresh") { Task { await refreshCacheSize() } }.buttonStyle(.plainAction)
                        Button(clearing ? "Clearing…" : "Clear cache") { clearCache() }
                            .buttonStyle(.plainAction).disabled(clearing || (cacheBytes ?? 0) == 0)
                    }
                    // PRD F47: on by default — the cache is a download-saver, not a
                    // second copy of every ISO the user already has on a stick.
                    Toggle("Delete a downloaded ISO once it is on the drive", isOn: discardAfterPlacementBinding).toggleStyle(.brand)
                    HelpText("On (the default), a download is deleted the moment it has been copied or flashed, so ISOs do not pile up in ~/Library/Caches. An image another drive is still waiting for is kept until that drive has it too. Off, ISOs stay cached up to the limit above, so updating a second drive on another day needs no download. Files a copy is using right now are never deleted either way.")
                }
                settingsGroup("Windows") {
                    // PRD F49: off by default, and the copy says why rather than
                    // implying it usually works.
                    Toggle("Try to download Windows ISOs without the browser", isOn: windowsAutoDownloadBinding).toggleStyle(.brand)
                    HelpText("Microsoft's download service refuses requests that do not come from a browser, so this usually fails, and you download the ISO from Microsoft's page as usual; nothing opens by itself. When it does work, the ISO is checked against the SHA-256 that comes with the link, or labelled unverified if none does. Nothing is downloaded without your say-so either way.")
                    // PRD F64: on by default, and to the Trash rather than gone.
                    Toggle("Move the downloaded ISO to the Trash once it is on the drive",
                           isOn: trashManualSourceBinding).toggleStyle(.brand)
                    HelpText("Windows ISOs are downloaded by hand and are yours, not Isotope's, so this moves them to the Trash rather than deleting them. The space comes back, and the file is still there if you want it. A file already on the drive is never touched.")
                    // The toggle alone tells you nothing about whether Microsoft
                    // will play along. This asks them, now, and shows the answer.
                    HStack {
                        Text("Check whether it works").font(.body).foregroundStyle(Brand.ink)
                        Spacer()
                        Button(isTestingWindows ? "Asking Microsoft…" : "Test Now") { testWindowsDownload() }
                            .buttonStyle(.plainAction)
                            .disabled(isTestingWindows || store.firstWindowsChannel == nil)
                    }
                    if let windowsTest { windowsTestResult(windowsTest) }
                }
                settingsGroup("Flashing") {
                    // PRD F29: read-back verification, on by default.
                    Toggle("Verify the device after flashing", isOn: flashVerificationBinding).toggleStyle(.brand)
                    HelpText("After writing an image to a flashed drive, Isotope reads the whole device back and compares SHA-256 with the ISO. It roughly doubles the time a flash takes. Flashing always asks for confirmation and for your administrator password, whatever this is set to.")
                }
                settingsGroup("History") {
                    DetailLine(label: "Recorded updates", value: "\(store.history.count)")
                }
                if let error = store.lastLoadError {
                    Callout(kind: .failure, title: "Last error", message: error)
                }
                Button { confirmingHistoryClear = true } label: {
                    Label("Clear Update History…", systemImage: "trash")
                }
                .buttonStyle(.destructive).disabled(store.history.isEmpty)
            }
        }
        .sheet(isPresented: $confirmingHistoryClear) {
            ConfirmSheet(title: "Clear the update history?",
                         message: "Only the log is discarded. Nothing on any drive changes.",
                         confirmTitle: "Clear History", confirmIcon: "trash") { store.clearHistory() }
        }
        .task { await refreshCacheSize() }
    }

    private func settingsGroup<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Space.l) {
            Text(title).font(.metaStrong).foregroundStyle(Brand.muted)
            content()
        }
    }

    private var intervalBinding: Binding<TimeInterval> {
        Binding(get: { store.refreshInterval }, set: { value in
            store.settings.refreshInterval = value
            store.refreshInterval = value
            store.startPeriodicRefresh()
        })
    }

    private var notificationsBinding: Binding<Bool> {
        Binding(get: { store.settings.notificationsEnabled }, set: { value in
            store.settings.notificationsEnabled = value
            // Turning them on in Settings is as good a moment as any to ask for
            // the system permission, if it was never granted (PRD N2).
            guard value else { return }
            let service = store.notifications
            Task { await service.requestAuthorization() }
        })
    }

    private var flashVerificationBinding: Binding<Bool> {
        Binding(get: { store.settings.flashVerification },
                set: { store.settings.flashVerification = $0 })
    }

    private var autoResumeBinding: Binding<Bool> {
        Binding(get: { store.settings.autoResumeDownloads },
                set: { store.settings.autoResumeDownloads = $0 })
    }

    private var probeMirrorsBinding: Binding<Bool> {
        Binding(get: { store.settings.probeMirrors }, set: { value in
            store.settings.probeMirrors = value
            if let downloads = store.downloadManager {
                Task { await downloads.setProbesMirrors(value) }
            }
        })
    }

    private var concurrencyBinding: Binding<Int> {
        Binding(get: { store.settings.maxConcurrentDownloads }, set: { value in
            store.settings.maxConcurrentDownloads = value
            if let downloads = store.downloadManager {
                Task { await downloads.setMaxConcurrent(value) }
            }
        })
    }

    /// Runs the real attempt against the first Windows channel in the catalog —
    /// the same code path an update takes, so a pass here means a pass there.
    private func testWindowsDownload() {
        guard let channel = store.firstWindowsChannel else { return }
        isTestingWindows = true
        windowsTest = nil
        Task {
            windowsTest = await store.attemptWindowsDownload(entryID: channel.entryID,
                                                             channelID: channel.channelID)
            isTestingWindows = false
        }
    }

    @ViewBuilder
    private func windowsTestResult(_ attempt: WindowsDownloadAttempt) -> some View {
        switch attempt {
        case .resolved(let download):
            VStack(alignment: .leading, spacing: 2) {
                StatusLabel(.good, "Microsoft answered with a link")
                Text(download.fileName).font(.caption.monospaced()).textSelection(.enabled)
                Text(download.sha256 == nil
                     ? "No checksum came with it, so a download would be labelled unverified."
                     : "A checksum came with it, so downloads will be verified as usual.")
                    .font(.caption).foregroundStyle(Brand.muted)
            }
        case .refused(let reason):
            VStack(alignment: .leading, spacing: 2) {
                StatusLabel(.warning, "Microsoft refused")
                Text(reason).font(.caption.monospaced()).textSelection(.enabled)
                Text("Expected: their service rejects non-browser clients. Windows downloads stay a manual step from Microsoft's download page, which works.")
                    .font(.caption).foregroundStyle(Brand.muted)
            }
        case .declined(let reason):
            VStack(alignment: .leading, spacing: 2) {
                StatusLabel(.warning, "Microsoft's link was not used")
                Text(reason).font(.caption).foregroundStyle(Brand.muted).textSelection(.enabled)
                Text("Isotope uses a link only when it is HTTPS on one of Microsoft's download hosts. Windows downloads stay a manual step from Microsoft's download page.")
                    .font(.caption).foregroundStyle(Brand.muted)
            }
        case .failed(let reason):
            VStack(alignment: .leading, spacing: 2) {
                StatusLabel(.failure, "The attempt could not be made")
                Text(reason).font(.caption).foregroundStyle(Brand.muted).textSelection(.enabled)
            }
        }
    }

    private var trashManualSourceBinding: Binding<Bool> {
        Binding(get: { store.settings.trashManualSourceAfterPlacement },
                set: { store.settings.trashManualSourceAfterPlacement = $0 })
    }

    private var windowsAutoDownloadBinding: Binding<Bool> {
        Binding(get: { store.settings.attemptWindowsAutoDownload },
                set: { store.settings.attemptWindowsAutoDownload = $0 })
    }

    private var discardAfterPlacementBinding: Binding<Bool> {
        Binding(get: { store.settings.discardAfterPlacement },
                set: { store.settings.discardAfterPlacement = $0 })
    }

    private var cacheCapacityBinding: Binding<Int64> {
        Binding(get: { store.settings.cacheCapacityBytes }, set: { value in
            store.settings.cacheCapacityBytes = value
            guard let cache = store.isoCache else { return }
            Task {
                await cache.setCapacity(value)
                await refreshCacheSize()
            }
        })
    }

    private func refreshCacheSize() async {
        guard let cache = store.isoCache else { return }
        cacheBytes = await cache.bytesOnDisk
    }

    private func clearCache() {
        guard let cache = store.isoCache else { return }
        clearing = true
        Task {
            _ = await cache.clear()
            await refreshCacheSize()
            clearing = false
        }
    }
}
