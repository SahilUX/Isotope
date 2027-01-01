import AppKit
import IsotopeCore
import SwiftUI
import UniformTypeIdentifiers

/// PRD §5.4 / F21. Microsoft generates one-shot download links, so Isotope
/// tracks the build, sends the user to the official page, watches `~/Downloads`
/// for the ISO to appear, shows its computed SHA-256 for manual comparison, and
/// then places it on the drive with the normal pipeline.
struct WindowsManualSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var watcher = DownloadsWatcher()
    @State private var selected: FoundISO?
    @State private var hash: String?
    @State private var isHashing = false
    @State private var hashError: String?
    @State private var placeRefusal: String?
    /// PRD F49: where the opt-in "ask Microsoft directly" attempt has got to.
    @State private var flow: WindowsAutoDownloadFlow

    /// Where the attempt is, and the sheet says which.
    enum AutoAttempt: Equatable {
        case notTried
        case trying
        /// Microsoft answered with an allowed link. Nothing is downloaded or
        /// placed yet: the sheet names the file, the drive and whether the
        /// download is verified, and waits for the user to confirm.
        case awaitingConfirmation(WindowsResolvedDownload)
        /// The user confirmed; the normal pipeline has the link now.
        /// `verified` is whether a SHA-256 came with the link: without one the
        /// download is unverified (PRD F21), and the sheet says so.
        case started(fileName: String, verified: Bool)
        /// The user cancelled at the confirmation. Nothing was downloaded or
        /// placed; the manual steps below stand.
        case cancelled(fileName: String)
        /// Microsoft said no. Carries their own words where they gave any; the
        /// manual steps below stand.
        case refused(String)
        /// No usable answer, or a link Isotope declined (not HTTPS, or not on
        /// Microsoft's download hosts). Carries the reason; the manual steps
        /// below stand.
        case failed(String)

        static func started(for resolved: WindowsResolvedDownload) -> AutoAttempt {
            .started(fileName: resolved.fileName, verified: resolved.sha256 != nil)
        }
    }

    let item: UpdatePlanItem
    let downloadPage: URL?

    /// `selected` and `flow` let a render start at a later step.
    @MainActor
    init(item: UpdatePlanItem, downloadPage: URL?, selected: FoundISO? = nil,
         flow: WindowsAutoDownloadFlow? = nil) {
        self.item = item
        self.downloadPage = downloadPage
        _selected = State(initialValue: selected)
        _flow = State(initialValue: flow ?? WindowsAutoDownloadFlow())
    }

    var body: some View {
        BrandSheet("Get \(item.title) \(item.toVersion)",
                   subtitle: "Microsoft's download links are generated per session and expire, so this one step is manual.",
                   width: 500) {
            // PRD F46 amendment: say what this download will actually get you,
            // rather than letting the version arrow imply a newer ISO exists.
            if item.isBuildOnlyDifference {
                Callout(kind: .info,
                        title: "You already have the current media for this release.",
                        message: "The newer build ships through Windows Update, not in the ISO, so the download page will most likely hand you the same file. Downloading it again is harmless. Isotope reads the build out of whatever you save and will show it here.")
            }
            autoAttemptSection
            steps
            foundSection
                .padding(.top, Space.s)
            if let selected, !watcher.candidates.contains(selected), !watcher.otherISOs.contains(selected) {
                VStack(alignment: .leading, spacing: Space.xs) {
                    SheetFieldLabel("Chosen file")
                    fileChoice(selected)
                }
            }
            if let message = selectedKeptName { KeptNameCallout(message: message) }
            if let selectedHolder { NameHolderCallout(holder: selectedHolder) }
            if selected != nil { checksumSection }
        } footer: {
            Button("Close", role: .cancel) { dismiss() }
                .buttonStyle(.plainAction)
                .keyboardShortcut(.cancelAction)
            Spacer()
            if selectedKeptName != nil {
                HelpText("Same file name as the old version").fixedSize()
            } else if selectedHolder?.isBeingKept == true {
                HelpText("File name already taken").fixedSize()
            }
            Button("Place on Drive") { place() }
                .buttonStyle(.primary)
                .fixedSize()
                .keyboardShortcut(.defaultAction)
                .disabled(selected == nil || isHashing || selectedKeptName != nil
                          || selectedHolder?.isBeingKept == true)
        }
        .onAppear {
            watcher.pattern = Self.pattern(
                for: item,
                catalogPattern: store.mediaFileNamePattern(entryID: item.entryID,
                                                           channelID: item.channelID))
            watcher.excludedPatterns = store.otherMediaFileNamePatterns(excludingEntryID: item.entryID)
            watcher.start()
            tryAutomaticDownload()
        }
        .onDisappear { watcher.stop() }
    }

    /// Why the chosen file can't be placed beside the old version.
    private var selectedKeptName: String? { selected.flatMap { item.keptNameMessage(for: $0.fileName) } }

    private var selectedHolder: UpdatePlanItem.NameHolder? {
        selected.flatMap { store.nameHolder(for: $0, placedFor: item) }
    }

    /// PRD F49. Shown only when the user turned the attempt on: it is off by
    /// default because Microsoft refuses it far more often than not, and a
    /// permanently failing spinner would be worse than no attempt at all.
    @ViewBuilder
    private var autoAttemptSection: some View {
        switch flow.attempt {
        case .notTried:
            EmptyView()
        case .trying:
            HStack(spacing: Space.s) {
                ProgressView().controlSize(.small)
                Text("Asking Microsoft for a direct download link…")
                    .font(.body).foregroundStyle(Brand.ink)
            }
        case .awaitingConfirmation(let resolved):
            confirmation(resolved)
        case .started(let fileName, let verified):
            VStack(alignment: .leading, spacing: Space.xs) {
                statusLine(.good, "Downloading “\(fileName)”")
                if verified {
                    HelpText("It is being downloaded, checked against the SHA-256 that came with the link and placed on “\(item.driveName)”. You can close this window; progress is in Activity.")
                } else {
                    StatusLabel(.warning, "Unverified")
                    HelpText("No checksum came with the link, so this download is unverified: Isotope cannot check the file it receives. It is being downloaded and placed on “\(item.driveName)”. You can close this window; progress is in Activity.")
                }
            }
        case .cancelled(let fileName):
            VStack(alignment: .leading, spacing: Space.xs) {
                statusLine(.idle, "Not downloaded")
                HelpText("You cancelled, so “\(fileName)” was not downloaded and nothing on “\(item.driveName)” changed. Carry on below to download the ISO from Microsoft's page, or close this window.")
            }
        case .refused(let reason):
            VStack(alignment: .leading, spacing: Space.xs) {
                statusLine(.warning, "Microsoft refused the automated request")
                Text(reason)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Brand.muted)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                HelpText("Their download service rejects clients that are not a browser, which is why this stays a manual step. Carry on below: it is three clicks.")
            }
        case .failed(let reason):
            VStack(alignment: .leading, spacing: Space.xs) {
                statusLine(.warning, "The automatic download didn't work")
                Text(reason)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Brand.muted)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                HelpText("Carry on below and download the ISO from Microsoft's page as usual: it is three clicks.")
            }
        }
    }

    /// PRD F49 / F21: the explicit confirmation before a resolved link is
    /// downloaded and placed. It names the file, the drive, what it replaces
    /// and whether the download is verified. Only the button below starts
    /// anything; Cancel or Close starts nothing.
    private func confirmation(_ resolved: WindowsResolvedDownload) -> some View {
        let verified = resolved.sha256 != nil
        let keptName = item.keptNameMessage(for: resolved.fileName)
        let holder = store.nameHolder(for: resolved, placedFor: item)
        let canStart = keptName == nil && holder?.isBeingKept != true
        return VStack(alignment: .leading, spacing: Space.xs) {
            statusLine(canStart ? .good : .idle, "Microsoft answered with a download link")
            HelpText(canStart
                     ? "Nothing has been downloaded yet. Confirm to download this file and place it on the drive."
                     : "Nothing has been downloaded.")
            SheetFieldLabel("File").padding(.top, Space.xs)
            Text(resolved.fileName)
                .font(.bodyStrong).foregroundStyle(Brand.ink)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            SheetFieldLabel("Drive").padding(.top, Space.xs)
            Text("“\(item.driveName)”")
                .font(.bodyStrong).foregroundStyle(Brand.ink)
            if let keptName {
                KeptNameCallout(message: keptName)
                    .padding(.vertical, Space.m)
            } else if let replaced = item.replacesFileName {
                HelpText("Replaces “\(replaced)” on the drive.")
            } else if let installed = item.installedFileName {
                HelpText("“\(installed)” stays on the drive.")
            }
            if let holder { NameHolderCallout(holder: holder) }
            if !canStart {
                // Nothing can start from here, so there is nothing to say about the download.
            } else if verified {
                StatusLabel(.good, "Verified").padding(.top, Space.xs)
                HelpText("A SHA-256 came with the link. The file is checked against it before it is placed.")
            } else {
                StatusLabel(.warning, "Unverified").padding(.top, Space.xs)
                HelpText("No SHA-256 came with the link, so this download is unverified: Isotope cannot check the file it receives before it is placed.")
            }
            if let refusal = flow.startRefusal {
                Callout(kind: .warning, title: "The download was not started",
                        message: refusal + ". Then press the button again.")
                    .padding(.top, Space.xs)
            }
            if canStart {
                HStack(spacing: Space.m) {
                    Button("Cancel") { flow.cancel() }
                        .buttonStyle(.plainAction)
                    Button(verified ? "Download and Place" : "Download Unverified and Place") {
                        flow.confirm {
                            store.startResolvedWindowsDownload(
                                $0, for: item, replacing: store.nameHolder(for: $0, placedFor: item)
                            ) ? nil : store.startRefusal(of: item)
                        }
                    }
                    .buttonStyle(.primary)
                }
                .padding(.top, Space.xs)
            }
        }
    }

    /// A status that may wrap: symbol and words, never colour alone.
    private func statusLine(_ kind: StatusKind, _ text: String) -> some View {
        Label {
            Text(text).font(.bodyStrong).foregroundStyle(Brand.ink)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: kind.symbol).foregroundStyle(kind.color)
        }
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            step(1, "Open Microsoft's download page and choose the ISO for x64.")
            step(2, "Save it to your Downloads folder. Isotope is watching for it.")
            step(3, "Compare the checksum Microsoft shows with the one Isotope computes, then place it on “\(item.driveName)”.")
            if store.settings.trashManualSourceAfterPlacement {
                HelpText("Once it is on the drive, the download is moved to the Trash. Settings ▸ Windows turns that off.")
            }
            if let downloadPage {
                Button {
                    NSWorkspace.shared.open(downloadPage)
                } label: {
                    HStack(spacing: 4) {
                        Text("Open Microsoft Download Page")
                        Image(systemName: "arrow.up.right").font(.system(size: 10, weight: .bold))
                    }
                }
                .buttonStyle(.plainAction)
                .padding(.top, Space.xs)
            }
        }
    }

    private func step(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.s) {
            Text("\(number)")
                .font(.metaStrong)
                .monospacedDigit()
                .foregroundStyle(Brand.muted)
                .frame(width: 14, alignment: .leading)
            Text(text)
                .font(.body)
                .foregroundStyle(Brand.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var foundSection: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(alignment: .center, spacing: Space.s) {
                Text("In your Downloads folder")
                    .font(.bodyStrong)
                    .foregroundStyle(Brand.ink)
                Spacer()
                Button("Rescan") { watcher.scan() }
                    .buttonStyle(PlainActionStyle(size: 12))
            }
            if !watcher.folderIsReadable {
                Callout(kind: .warning,
                        title: "Isotope could not read your Downloads folder.",
                        message: "Grant it access in System Settings → Privacy & Security → Files and Folders, or use Choose File… to point at the ISO directly.")
            } else if watcher.candidates.isEmpty, watcher.otherISOs.isEmpty {
                Text("No ISO here yet. Isotope re-checks every few seconds, or use Choose File… to point at it yourself.")
                    .font(.body).foregroundStyle(Brand.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if watcher.candidates.isEmpty, !watcher.otherISOs.isEmpty {
                HelpText("Nothing here is named the way Microsoft names this image, so these are the other ISOs in the folder, newest first, leaving out ones Isotope recognises as a different image. Pick the one you downloaded.")
            }
            VStack(alignment: .leading, spacing: 0) {
                ForEach(watcher.candidates + watcher.otherISOs) { candidate in
                    fileChoice(candidate)
                }
            }
            // The watch matches a filename pattern; if the user renamed the
            // ISO or saved it elsewhere, picking it by hand always works.
            Button("Choose File…") { chooseFile() }
                .buttonStyle(.plainAction)
        }
    }

    /// One ISO the user can pick. The chosen one says it is unverified: a
    /// manual download has no publisher checksum Isotope can check (PRD F21).
    private func fileChoice(_ candidate: FoundISO) -> some View {
        let isSelected = selected == candidate
        return Button {
            selected = candidate
            hash = nil
            hashError = nil
            placeRefusal = nil
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: Space.m) {
                SheetChoiceMark(isSelected: isSelected)
                VStack(alignment: .leading, spacing: 2) {
                    Text(candidate.fileName)
                        .font(.bodyStrong)
                        .foregroundStyle(Brand.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(ByteCountFormatter.string(fromByteCount: candidate.sizeBytes, countStyle: .file))
                        .font(.meta)
                        .foregroundStyle(Brand.muted)
                }
                Spacer(minLength: Space.s)
                if isSelected { StatusLabel(.warning, "Unverified") }
            }
            .padding(.vertical, Space.s)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    /// The local SHA-256, for the user to compare by hand. A computed hash is
    /// not a verification: Isotope has nothing to compare it with.
    private var checksumSection: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Button(isHashing ? "Computing…" : "Compute Checksum") { computeHash() }
                .buttonStyle(.plainAction)
                .disabled(isHashing)
            if let hash {
                SheetFieldLabel("SHA-256 of the downloaded file")
                    .padding(.top, Space.xs)
                Text(hash)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Brand.ink)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                HelpText("Compare this with the checksum Microsoft publishes for the build you downloaded. Isotope cannot verify it for you.")
            }
            if let placeRefusal { Callout(kind: .warning, title: placeRefusal) }
            if let hashError {
                Callout(kind: .warning, title: hashError)
                    .padding(.top, Space.xs)
            }
        }
    }

    /// PRD F49: ask Microsoft for a direct link, only when the user turned the
    /// setting on. A resolved link starts nothing: the flow waits for the
    /// confirmation above.
    private func tryAutomaticDownload() {
        guard store.settings.attemptWindowsAutoDownload, flow.attempt == .notTried else { return }
        let store = store
        let item = item
        Task { await flow.run { await store.attemptWindowsDownload(for: item) } }
    }

    /// PRD §5.4 alternative to the pattern watch: pick the downloaded ISO
    /// directly. The open panel is also what grants the sandbox access to it.
    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.title = "Choose ISO"
        panel.message = "Choose the ISO you downloaded from the vendor."
        panel.prompt = "Use ISO"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = watcher.folder
        if let iso = UTType(filenameExtension: "iso") {
            panel.allowedContentTypes = [iso]
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        selected = FoundISO(url: url, fileName: url.lastPathComponent,
                            sizeBytes: Int64(values?.fileSize ?? 0),
                            modifiedAt: values?.contentModificationDate ?? Date())
        hash = nil
        hashError = nil
        placeRefusal = nil
    }

    private func computeHash() {
        guard let selected else { return }
        isHashing = true
        hashError = nil
        placeRefusal = nil
        let hashing = store.hashing
        let url = selected.url
        Task {
            let digest = await Task.detached(priority: .userInitiated) {
                try? hashing.sha256Hex(ofFileAt: url)
            }.value
            await MainActor.run {
                isHashing = false
                if let digest {
                    hash = digest
                } else {
                    hashError = "The file could not be read. If it is still downloading, wait for it to finish."
                }
            }
        }
    }

    private func place() {
        guard let selected else { return }
        guard store.placeManualISO(selected, for: item,
                                   replacing: store.nameHolder(for: selected, placedFor: item)) else {
            placeRefusal = store.startRefusal(of: item) + "."
            return
        }
        dismiss()
    }

    /// Match what the vendor actually names the file, loosely enough to survive
    /// a naming change: any ISO starting with the entry's first word.
    /// What to watch for in Downloads.
    ///
    /// The catalog already carries the pattern that recognises this channel's
    /// media on a drive (PRD F41), and that is the authority — deriving one from
    /// the entry's *title* was the bug this replaces: "Windows 11" gave
    /// `^Windows.*\.iso$`, which never matches Microsoft's own
    /// `Win11_25H2_English_x64_v2.iso`, so a downloaded ISO sat in the folder
    /// unseen.
    ///
    /// The fallback stays deliberately loose, because a pattern that misses is
    /// worse than one that offers too much: anything unmatched is still listed
    /// as an "other ISO" for the user to pick.
    static func pattern(for item: UpdatePlanItem, catalogPattern: String?) -> String {
        catalogPattern ?? #"(?i)^win.*\.iso$"#
    }
}
