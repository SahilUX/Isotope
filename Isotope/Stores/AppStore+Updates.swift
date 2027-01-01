import AppKit
import Foundation
import IsotopeCore

// MARK: - Operation state

/// One in-flight (or just-finished) update, as the Activity view sees it
/// (DESIGN §5, PRD F24).
struct UpdateOperationState: Identifiable, Hashable, Sendable {
    enum Phase: Hashable, Sendable {
        case queued
        /// PRD F73: timing mirrors before the download starts.
        case findingMirror
        case downloading
        /// PRD F85: the connection was lost and the next attempt is due.
        case reconnecting
        case verifying
        case extracting
        /// PRD F83: the ISO is ready and another one is being written to the drive.
        case waitingForDrive
        case copying
        /// PRD §8: writing the image to a raw device.
        case flashing
        /// PRD §8: reading the device back to compare hashes.
        case verifyingDevice
        case finishing
        case completed
        case failed(String)
        case cancelled

        var isTerminal: Bool {
            switch self {
            case .completed, .failed, .cancelled: return true
            default: return false
            }
        }

        /// The steps `DownloadStage` reports. Reports reach the main actor on
        /// their own tasks, so one can arrive after the operation has moved on.
        var isFetching: Bool {
            switch self {
            case .queued, .findingMirror, .downloading, .reconnecting, .verifying, .extracting: return true
            default: return false
            }
        }

        /// The steps a pause can apply to; checking and unpacking always run on.
        var isPausable: Bool {
            switch self {
            case .queued, .findingMirror, .downloading, .reconnecting: return true
            default: return false
            }
        }

        var label: String {
            switch self {
            case .queued: return "Queued"
            case .findingMirror: return "Finding the fastest mirror"
            case .downloading: return "Downloading"
            case .reconnecting: return "Reconnecting"
            case .verifying: return "Verifying"
            case .extracting: return "Unpacking"
            case .waitingForDrive: return "Waiting for the drive"
            case .copying: return "Copying to drive"
            case .flashing: return "Writing to device"
            case .verifyingDevice: return "Verifying device"
            case .finishing: return "Finishing"
            case .completed: return "Done"
            case .failed: return "Failed"
            case .cancelled: return "Cancelled"
            }
        }
    }

    let id: UUID
    var driveID: UUID
    var driveName: String
    var assignmentID: UUID
    var entryID: String
    var channelID: String
    /// "Ubuntu Desktop — LTS"
    var title: String
    var fileName: String
    var version: String
    var phase: Phase = .queued
    var isPaused = false
    /// A paused flash whose image is there. Download reports that arrive late
    /// must not take its Resume button away.
    var isHeldAfterDownload = false
    /// The user pressed Cancel and the engine has not wound down yet. Shown
    /// straight away, so the button visibly did something even when the step
    /// in progress takes a moment to notice.
    var isCancelling = false
    /// The old ISO is being deleted, or is gone, because the drive has no room
    /// for both. Stopping the copy now would leave the drive with neither.
    var isMakingRoom = false
    /// The copy is complete and is getting its name, so it is too late to cancel.
    var isPlacing = false
    /// "Keep current version" was ticked, so the old ISO gets a pin of its own
    /// at the end. Until then no other update may replace it.
    var keepsOldISO = false
    /// Cancelled because the app was about to quit, not by the user.
    var isStoppedByQuitting = false
    var completedBytes: Int64 = 0
    var totalBytes: Int64?
    var bytesPerSecond: Double?
    var eta: TimeInterval?
    /// PRD F82: the host the download is coming from.
    var serverHost: String?
    /// Set only while bytes are arriving from it.
    var downloadServer: String? {
        phase == .downloading && !isPaused && !isCancelling ? serverHost : nil
    }
    var startedAt = Date()
    var finishedAt: Date?
    /// Set once the download is identified, so pause/cancel can reach it.
    var cacheKey: String?
    /// What `cacheKey` will be. Nil for a file the user picked.
    var releaseCacheKey: String?
    /// Set when the download is what failed, so it can be resumed (PRD F86).
    var failedDownload: FailedDownload?
    /// PRD F78: the drive had nothing for this assignment when the work began,
    /// so finishing it is an addition ("added to", not "updated on").
    var isAddition = false

    struct FailedDownload: Hashable, Sendable {
        /// Nil for a flash.
        var confirmed: ConfirmedUpdate?
    }

    var fractionCompleted: Double? {
        if phase == .completed { return 1 }
        // Neither moves any bytes; an empty bar would say it stalled.
        guard phase != .findingMirror, phase != .waitingForDrive, let totalBytes, totalBytes > 0 else { return nil }
        return min(1, max(0, Double(completedBytes) / Double(totalBytes)))
    }

    var isActive: Bool { !phase.isTerminal }

    /// The symbol at the start of its Activity row.
    var rowSymbol: String {
        switch phase {
        case .completed: return "checkmark.circle"
        case .failed: return "xmark.octagon"
        case .cancelled: return "minus.circle"
        case .queued, .findingMirror, .downloading, .reconnecting, .verifying, .extracting,
             .waitingForDrive, .copying, .flashing, .verifyingDevice, .finishing: return "arrow.down.circle"
        }
    }

    /// Only a download can be paused; a copy is short and local.
    var canPause: Bool { phase != .queued && phase.isPausable && cacheKey != nil }

    var errorMessage: String? {
        if case .failed(let message) = phase { return message }
        return nil
    }
}

enum UpdateOutcome: Sendable {
    case success(PlacedISO)
    case failure(UpdateError)
}

// MARK: - Confirmation plan (PRD F17/F21)

/// What the confirmation dialog spells out before anything is downloaded.
struct UpdatePlanItem: Identifiable, Sendable {
    var id: UUID              // assignment id
    var driveID: UUID
    var driveName: String
    var entryID: String
    var channelID: String
    var title: String
    var fromVersion: String?
    var toVersion: String
    var fileName: String
    var sizeBytes: Int64?
    /// PRD F21: false → the confirmation labels this download **unverified**.
    var isVerifiable: Bool
    /// The ISO that will be deleted, when the drive replaces rather than keeps.
    var replacesFileName: String?
    /// PRD §5.4: Windows cannot be fetched automatically.
    var needsManualDownload: Bool
    var release: Release
    /// What is on the drive for this assignment right now, whatever the drive's
    /// keep-old-versions setting says will happen to it.
    var installedFileName: String?
    /// PRD F6: the drive already keeps every old ISO, so there is nothing for
    /// F35 to rescue.
    var driveKeepsOldVersions: Bool
    /// PRD F35: the user ticked "Keep current version on the drive as a pinned
    /// copy" for this item, so the old ISO stays and becomes a `keepAsIs`
    /// assignment of its own.
    var keepReplacedAsPinned = false
    /// PRD F46 amendment: release and media revision already match, and only the
    /// servicing build differs. The download is still allowed — it is the user's
    /// call — but the sheet says plainly that Microsoft's page will most likely
    /// hand back the same media, because newer builds ship through Windows
    /// Update rather than in the ISO.
    var isBuildOnlyDifference = false
    var isoFolder = ""
    /// Another assignment that holds a different ISO under the new one's name.
    var nameHolder: NameHolder?
    /// Another update that brings a different ISO under the new one's name.
    var nameRival: NameRival?
    /// The old ISO, when other assignments hold it too, so this update leaves it.
    var sharedOldISO: SharedISO?
    /// PRD F78: nothing is installed for this assignment, so this adds an ISO
    /// rather than replacing one.
    var isAddition: Bool { installedFileName == nil }

    struct NameRival: Hashable, Sendable {
        var fileName: String
        var title: String
        /// It is under way already, not an item of the same confirmation.
        var isInProgress: Bool

        var message: String {
            "\(title)\(isInProgress ? ", whose update is already under way," : "") brings a different ISO that is also called “\(fileName)”. Only the one that is copied first is placed. The other update fails, and nothing is overwritten."
        }
    }

    struct NameHolder: Hashable, Sendable {
        /// Every record of that file; two assignments can name it.
        var held: [HeldISO]
        var fileName: String
        /// The systems it belongs to, or only those that keep it.
        var title: String
        /// Set to "Keep as is", so the engine refuses to replace it (PRD F33).
        var isKeptAsIs: Bool
        /// The user chose "Keep current version" for it, in an update that is
        /// under way or in the same confirmation (PRD F35).
        var isBeingKept = false
        /// The item that is skipped for it, when the choice was made in the same
        /// confirmation and can be taken back there.
        var skippedTitle: String?

        var message: String {
            if isBeingKept {
                let kept = "“\(fileName)” is already on the drive and belongs to \(title). You chose to keep it, so "
                if let skippedTitle {
                    return kept + "\(skippedTitle) is skipped. To update both, untick “Keep current version” under \(title)."
                }
                return kept + "it is not replaced, and the update that needs its name is not started. When the update of \(title) is done, move that file to another folder on the drive, then rescan the drive."
            }
            return isKeptAsIs
                ? "“\(fileName)” is already on the drive and belongs to \(title), which is set to “Keep as is”, so it is not replaced. Move that file to another folder on the drive, then rescan the drive."
                : "“\(fileName)” is already on the drive and belongs to \(title). The new ISO has the same name and replaces it."
        }
    }

    /// Why an ISO called `newName` can't be placed, or nil when it can: the
    /// drive keeps old versions, and the one installed has that very name.
    func keptNameMessage(for newName: String) -> String? {
        guard driveKeepsOldVersions, let installedFileName,
              DriveUpdateSnapshot.sameFile(installedFileName, newName) else { return nil }
        return "The old version on “\(driveName)” has the same file name as the new ISO, “\(installedFileName)”. Move the old one to another folder on the drive, then press Rescan on the drive’s page. Or turn off “Keep old versions after an update” in the drive’s settings, and the new ISO replaces it."
    }

    /// The same, for the file that Isotope would download.
    var keptNameMessage: String? { needsManualDownload ? nil : keptNameMessage(for: fileName) }

    /// PRD F35: the checkbox is offered only when an old file would actually be
    /// deleted — something is installed, it is not the file we are about to
    /// write, the drive replaces rather than keeps, and Isotope is doing the
    /// placing itself.
    var canKeepReplacedAsPinned: Bool {
        guard !needsManualDownload, !driveKeepsOldVersions else { return false }
        guard let installedFileName, !DriveUpdateSnapshot.sameFile(installedFileName, fileName) else { return false }
        return true
    }
}

struct UpdatePlan: Sendable, Identifiable {
    var id = UUID()
    var items: [UpdatePlanItem]
    var driveName: String

    var totalBytes: Int64? {
        let known = items.filter { !isSkippedForItsName($0) }.compactMap(\.sizeBytes)
        return known.isEmpty ? nil : known.reduce(0, +)
    }

    /// What confirming starts.
    var automatableItems: [UpdatePlanItem] { items.filter { !$0.needsManualDownload && !isSkippedForItsName($0) } }

    /// The file that has the new ISO's name stays on the drive, by the drive's
    /// setting or because the user keeps it, so the update could only fail.
    func isSkippedForItsName(_ item: UpdatePlanItem) -> Bool {
        item.keptNameMessage != nil || !item.needsManualDownload && nameHolder(of: item)?.isBeingKept == true
    }

    /// `item.nameHolder`, as "Keep current version" in this plan leaves it.
    private func nameHolder(of item: UpdatePlanItem) -> UpdatePlanItem.NameHolder? {
        guard var holder = item.nameHolder, !holder.isKeptAsIs else { return item.nameHolder }
        let keepers = items.filter { other in
            other.keepReplacedAsPinned && holder.held.contains { $0.assignmentID == other.id }
        }
        guard !keepers.isEmpty else { return holder }
        holder.isBeingKept = true
        holder.title = keepers.map(\.title).joined(separator: " and ")
        holder.skippedTitle = item.title
        return holder
    }
    var keptNameMessages: [String] { items.compactMap(\.keptNameMessage) }
    /// One message for all of them; the rows name the files.
    var keptNameSummary: String? {
        let messages = keptNameMessages
        guard messages.count > 1 else { return messages.first }
        return "\(messages.count) old versions on “\(driveName)” have the same file names as the new ISOs. Move the old ones to another folder on the drive, then press Rescan on the drive’s page. Or turn off “Keep old versions after an update” in the drive’s settings, and the new ISOs replace them."
    }

    /// PRD F78: the items counted by what would happen to them, which words the
    /// confirmation's title and button.
    static func work(of items: [UpdatePlanItem]) -> PendingWork {
        let additions = items.filter(\.isAddition).count
        return PendingWork(updates: items.count - additions, additions: additions)
    }
    var manualItems: [UpdatePlanItem] { items.filter(\.needsManualDownload) }
    var nameHolders: [UpdatePlanItem.NameHolder] {
        var seen: Set<UpdatePlanItem.NameHolder> = []
        return items.filter { !$0.needsManualDownload && $0.keptNameMessage == nil }
            .compactMap(nameHolder(of:)).filter { seen.insert($0).inserted }
    }
    var nameRivals: [UpdatePlanItem.NameRival] {
        var seen: Set<UpdatePlanItem.NameRival> = []
        return automatableItems.compactMap(\.nameRival).filter { seen.insert($0).inserted }
    }
    var hasUnverified: Bool { automatableItems.contains { !$0.isVerifiable } }
    var isEmpty: Bool { items.isEmpty }
}

// MARK: - Store surface

extension AppStore {
    // MARK: Plans

    /// Builds the confirmation plan for a set of assignments on one drive.
    func updatePlan(driveID: UUID, assignmentIDs: [UUID]) -> UpdatePlan {
        guard let drive = drive(id: driveID) else {
            return UpdatePlan(items: [], driveName: "")
        }
        let wanted = Set(assignmentIDs)
        // PRD F33: a pinned assignment's file is never touched, whoever asks.
        var items = drive.assignments.filter {
            wanted.contains($0.id) && !$0.isPinned
        }.compactMap { assignment -> UpdatePlanItem? in
            guard let release = release(for: assignment) else { return nil }
            let entry = entry(id: assignment.entryID)
            let channel = entry?.channel(id: assignment.channelID)
            let manual = channel?.provider.mechanism == .windowsManual
                || DownloadArtifact.placedFileName(for: release) == nil
            let installed = assignment.installed
            return UpdatePlanItem(
                id: assignment.id,
                driveID: drive.id,
                driveName: drive.displayName,
                entryID: assignment.entryID,
                channelID: assignment.channelID,
                title: title(for: assignment),
                fromVersion: installed?.displayVersion,
                toVersion: release.displayVersion,
                fileName: DownloadArtifact.placedFileName(for: release) ?? release.fileName,
                sizeBytes: release.sizeBytes,
                isVerifiable: release.isVerifiable,
                replacesFileName: drive.keepOldVersions ? nil : installed?.fileName,
                needsManualDownload: manual,
                release: release,
                installedFileName: installed?.fileName,
                driveKeepsOldVersions: drive.keepOldVersions,
                isBuildOnlyDifference: staleness(of: assignment, on: drive) == .buildBehind,
                isoFolder: drive.isoFolder,
                nameHolder: nameHolder(of: DownloadArtifact.placedFileName(for: release), for: release,
                                       on: drive.id, besides: assignment.id),
                sharedOldISO: drive.keepOldVersions ? nil : installed.flatMap { installed in
                    SharedISO(fileName: installed.fileName,
                              others: updateSnapshot(driveID: drive.id, assignmentID: assignment.id)?
                                  .others(holding: installed.fileName) ?? [])
                })
        }
        for index in items.indices where !items[index].needsManualDownload && items[index].keptNameMessage == nil {
            items[index].nameRival = nameRival(of: items[index], among: items[..<index])
        }
        return UpdatePlan(items: items, driveName: drive.displayName)
    }

    /// The other assignment whose ISO the new one would replace, because both
    /// have the name `fileName`. Nil also when that is the same ISO, placed by
    /// Isotope for a second channel that leads to it: replacing it changes nothing.
    func nameHolder(of fileName: String?, for release: Release, on driveID: UUID,
                    besides assignmentID: UUID) -> UpdatePlanItem.NameHolder? {
        guard let fileName, let snapshot = updateSnapshot(driveID: driveID, assignmentID: assignmentID) else { return nil }
        let key = UpdateEngine.cacheKey(for: release)
        let holders = snapshot.others(holding: fileName).filter {
            $0.isPinned || $0.isBeingKept || key == nil || $0.cacheKey != key
        }
        guard let first = holders.first else { return nil }
        let pinned = holders.filter(\.isPinned)
        let kept = pinned.isEmpty ? holders.filter(\.isBeingKept) : pinned
        let titles = (kept.isEmpty ? holders : kept).map(\.title)
        return .init(held: holders.map(\.held), fileName: first.held.installed.fileName,
                     title: titles.joined(separator: " and "), isKeptAsIs: !pinned.isEmpty,
                     isBeingKept: pinned.isEmpty && !kept.isEmpty)
    }

    /// Two updates under way at once can bring one name too; the engine lets
    /// only the first have it.
    private func nameRival(of item: UpdatePlanItem,
                           among earlier: ArraySlice<UpdatePlanItem>) -> UpdatePlanItem.NameRival? {
        let key = UpdateEngine.cacheKey(for: item.release)
        func isRival(_ fileName: String, _ otherKey: String?) -> Bool {
            DriveUpdateSnapshot.sameFile(fileName, item.fileName) && (key == nil || otherKey != key)
        }
        if let running = operations.first(where: {
            $0.isActive && $0.driveID == item.driveID && $0.assignmentID != item.id
                && isRival($0.fileName, $0.releaseCacheKey)
        }) {
            return .init(fileName: item.fileName, title: running.title, isInProgress: true)
        }
        return earlier.first { !$0.needsManualDownload && $0.keptNameMessage == nil && isRival($0.fileName, UpdateEngine.cacheKey(for: $0.release)) }
            .map { .init(fileName: item.fileName, title: $0.title, isInProgress: false) }
    }

    /// PRD F17 "Update all": every stale assignment on the drive.
    func updatePlanForAllStale(driveID: UUID) -> UpdatePlan {
        guard let drive = drive(id: driveID) else { return UpdatePlan(items: [], driveName: "") }
        return updatePlan(driveID: driveID,
                          assignmentIDs: staleAssignments(on: drive).map(\.id).filter { !isUpdating($0) })
    }

    func title(for assignment: Assignment) -> String {
        let entry = entry(id: assignment.entryID)
        let name = entry?.name ?? (assignment.entryID == "local-file"
            ? assignment.installed?.fileName ?? "Local image" : assignment.entryID)
        guard let channel = entry?.channel(id: assignment.channelID),
              (entry?.channels.count ?? 0) > 1 else { return name }
        return "\(name) · \(channel.name)"
    }

    // MARK: Starting work

    /// Confirmed by the user → hand the batch to the engine (DESIGN §4.5).
    func startUpdates(_ plan: UpdatePlan) {
        let requests = plan.automatableItems.map { item in
            UpdateRequest(driveID: item.driveID, driveName: item.driveName,
                          assignmentID: item.id, entryID: item.entryID,
                          channelID: item.channelID, title: item.title, release: item.release,
                          installedFileName: item.installedFileName,
                          replacesFileName: item.replacesFileName,
                          replacesHeld: item.nameHolder?.held ?? [],
                          keepsOldVersions: item.driveKeepsOldVersions, isoFolder: item.isoFolder,
                          keepReplacedAsPinned: item.keepReplacedAsPinned)
        }
        // PRD F76: the check and the admission are one synchronous step, so a
        // Ventoy read cannot take the disk between them and the engine's marker.
        // An update that was started while the confirmation was open is not started again.
        let admitted = requests.filter { !isUpdating($0.assignmentID) && admitUpdate($0) }
        let engine = updateEngine
        launchAdmitted(admitted.map(\.id), work: admitted.isEmpty ? nil : engine.map { engine in
            { await engine.enqueue(admitted) }
        })
    }

    /// PRD §5.4: the user fetched a Windows ISO by hand; place it with the
    /// normal pre-flight/copy/rename pipeline. False when the start was refused
    /// because a Ventoy read has the drive (PRD F76). `holder` is the ISO the
    /// sheet said the file replaces.
    @discardableResult
    func placeManualISO(_ found: FoundISO, for item: UpdatePlanItem,
                        replacing holder: UpdatePlanItem.NameHolder? = nil) -> Bool {
        let request = UpdateRequest(driveID: item.driveID, driveName: item.driveName,
                                    assignmentID: item.id, entryID: item.entryID,
                                    channelID: item.channelID, title: item.title,
                                    release: item.release,
                                    installedFileName: item.installedFileName,
                                    replacesFileName: item.replacesFileName,
                                    replacesHeld: holder?.held ?? [],
                                    isoFolder: item.isoFolder)
        guard !isUpdating(item.id), admitUpdate(request) else { return false }
        let engine = updateEngine
        launchAdmitted([request.id], work: engine.map { engine in
            { await engine.enqueueManual(request, sourceFile: found.url, fileName: found.fileName) }
        })
        return true
    }

    /// Why `placeManualISO` or `startResolvedWindowsDownload` just returned false.
    func startRefusal(of item: UpdatePlanItem) -> String {
        isUpdating(item.id) ? "An update of \(item.title) is already under way" : Self.ventoyReadHoldReason
    }

    /// The vendor page a manual entry sends the user to.
    func manualDownloadPage(entryID: String, channelID: String) -> URL? {
        guard let provider = entry(id: entryID)?.channel(id: channelID)?.provider else { return nil }
        if case .windowsManual(_, let downloadPage, _, _, _, _, _) = provider { return downloadPage }
        return entry(id: entryID)?.homepage
    }

    /// PRD F41: the regex that recognises a channel's media by filename — the
    /// same one drive scans match with. The Downloads watch uses it too, so
    /// "what this ISO is called" is defined in exactly one place: the catalog.
    func mediaFileNamePattern(entryID: String, channelID: String) -> String? {
        guard let pattern = entry(id: entryID)?.channel(id: channelID)?.provider.fileNamePattern,
              !pattern.isEmpty else { return nil }
        return pattern
    }

    /// PRD F73: other servers carrying the file at `url`, from the entry's
    /// mirror rules. Empty for most entries and for every custom source, which
    /// is what keeps probing from running where it has nothing to compare.
    func mirrorAlternates(entryID: String, channelID: String, for url: URL) -> [URL] {
        guard let entry = entry(id: entryID) else { return [] }
        return Array(entry.downloadCandidates(for: url, channelID: channelID).dropFirst())
    }

    /// What identifies every *other* entry's media, so the Downloads watch does
    /// not offer one image's ISO as a fallback for another: each channel's
    /// recognition pattern (`Win10_22H2_English_x64.iso`) and each entry's name
    /// (`Windows11_Client_x64_en-us_26300_9457.iso`, which no pattern claims
    /// because Microsoft does not name its media that way).
    func otherMediaFileNamePatterns(excludingEntryID entryID: String) -> [String] {
        let others = allEntries.filter { $0.id != entryID }
        let recognition = others.flatMap(\.channels)
            .compactMap { $0.provider.fileNamePattern }
            .filter { !$0.isEmpty }
        return recognition + others.compactMap { DownloadsWatcher.namePattern(for: $0.name) }
    }

    /// PRD F48/F49: the download-connector configuration for a Windows channel.
    func windowsMediaCatalog(entryID: String, channelID: String) -> WindowsMediaCatalog? {
        guard let provider = entry(id: entryID)?.channel(id: channelID)?.provider,
              case .windowsManual(_, _, _, _, _, _, let catalog) = provider else { return nil }
        return catalog
    }

    /// PRD F49: try to resolve a real download link for a Windows item.
    ///
    /// Reports *what happened* rather than just failing quietly — Microsoft
    /// refusing, an entry with no connector configuration and a dead network are
    /// three different things, and the sheet says which. For all of them the
    /// sheet's manual steps stand.
    func attemptWindowsDownload(for item: UpdatePlanItem) async -> WindowsDownloadAttempt {
        await attemptWindowsDownload(entryID: item.entryID, channelID: item.channelID)
    }

    /// The same attempt addressed by channel, which is what Settings' "Test"
    /// button uses: it answers "is this working?" without needing a drive, an
    /// assignment or a pending update.
    func attemptWindowsDownload(entryID: String, channelID: String) async -> WindowsDownloadAttempt {
        guard let catalog = windowsMediaCatalog(entryID: entryID, channelID: channelID),
              let referer = manualDownloadPage(entryID: entryID, channelID: channelID)
        else { return .failed("This entry has no Microsoft download configuration to try.") }
        return await windowsResolver.attempt(catalog: catalog, referer: referer)
    }

    /// The first Windows channel in the catalog, for a test that is about the
    /// mechanism rather than about one particular entry.
    var firstWindowsChannel: (entryID: String, channelID: String)? {
        for entry in allEntries where entry.kind == .windows {
            for channel in entry.channels
            where windowsMediaCatalog(entryID: entry.id, channelID: channel.id) != nil {
                return (entry.id, channel.id)
            }
        }
        return nil
    }

    /// The other assignment's ISO that a hand-downloaded file would replace.
    func nameHolder(for found: FoundISO, placedFor item: UpdatePlanItem) -> UpdatePlanItem.NameHolder? {
        // Isotope can't tell which ISO the file is, so no holder has the same one.
        var release = item.release
        release.isoURL = nil
        return nameHolder(of: found.fileName, for: release, on: item.driveID, besides: item.id)
    }

    func nameHolder(for resolved: WindowsResolvedDownload, placedFor item: UpdatePlanItem) -> UpdatePlanItem.NameHolder? {
        let release = Self.release(of: resolved, for: item)
        return nameHolder(of: DownloadArtifact.placedFileName(for: release), for: release,
                          on: item.driveID, besides: item.id)
    }

    private static func release(of resolved: WindowsResolvedDownload, for item: UpdatePlanItem) -> Release {
        var release = item.release
        release.isoURL = resolved.url
        release.fileName = resolved.fileName
        release.sha256 = resolved.sha256
        return release
    }

    /// PRD F49: hand a resolved Windows link to the ordinary pipeline —
    /// download, verify against the checksum that came with it (unverified when
    /// none did, PRD F21), place.
    /// From here on nothing about it is special-cased.
    /// True when the download was started; false when a Ventoy read has the disk
    /// (it is recorded in Activity and can be retried).
    @discardableResult
    func startResolvedWindowsDownload(_ resolved: WindowsResolvedDownload, for item: UpdatePlanItem,
                                      replacing holder: UpdatePlanItem.NameHolder? = nil) -> Bool {
        let release = Self.release(of: resolved, for: item)
        let request = UpdateRequest(driveID: item.driveID, driveName: item.driveName,
                                    assignmentID: item.id, entryID: item.entryID,
                                    channelID: item.channelID, title: item.title,
                                    release: release,
                                    installedFileName: item.installedFileName,
                                    replacesFileName: item.replacesFileName,
                                    replacesHeld: holder?.held ?? [],
                                    keepsOldVersions: item.driveKeepsOldVersions, isoFolder: item.isoFolder,
                                    keepReplacedAsPinned: item.keepReplacedAsPinned)
        guard !isUpdating(item.id), admitUpdate(request) else { return false }
        let engine = updateEngine
        launchAdmitted([request.id], work: engine.map { engine in { await engine.enqueue([request]) } })
        return true
    }

    /// The Activity row does not know which engine owns an operation, and a
    /// flash appears there exactly like an update — so both are told. Each
    /// ignores an id it does not own.
    func cancelOperation(id: UUID) {
        guard let operation = operations.first(where: { $0.id == id }),
              operation.isActive, !operation.isMakingRoom, !operation.isPlacing else { return }
        mutateOperation(id: id) { $0.isCancelling = true }
        let updates = updateEngine
        let flashes = flashEngine
        Task {
            await updates?.cancel(operationID: id)
            await flashes?.cancel(operationID: id)
        }
    }

    func pauseOperation(id: UUID) {
        let updates = updateEngine
        let flashes = flashEngine
        Task {
            await updates?.pause(operationID: id)
            await flashes?.pause(operationID: id)
        }
    }

    func resumeOperation(id: UUID) {
        let updates = updateEngine
        let flashes = flashEngine
        Task {
            await updates?.resume(operationID: id)
            await flashes?.resume(operationID: id)
        }
    }

    func clearFinishedOperations() {
        operations.removeAll { !$0.isActive }
    }

    // MARK: Resume offers (PRD F19)

    /// What resuming a download that stopped early would do now.
    enum ResumeAnswer {
        /// It is still the update the user confirmed.
        case goAhead(UpdateRequest)
        case confirm(UpdatePlan, reason: String)
        case unavailable(reason: String)

        var reason: String? {
            switch self {
            case .goAhead: return nil
            case .confirm(_, let reason), .unavailable(let reason): return reason
            }
        }
    }

    func resumeAnswer(for download: InterruptedDownload) -> ResumeAnswer {
        resumeAnswer(driveID: download.driveID, assignmentID: download.assignmentID, confirmed: download.confirmed)
    }

    /// Nil unless the operation's download failed.
    func resumeAnswer(for operation: UpdateOperationState) -> ResumeAnswer? {
        operation.failedDownload.map {
            resumeAnswer(driveID: operation.driveID, assignmentID: operation.assignmentID, confirmed: $0.confirmed)
        }
    }

    private func resumeAnswer(driveID: UUID?, assignmentID: UUID?, confirmed: ConfirmedUpdate?) -> ResumeAnswer {
        let drive = driveID.flatMap { self.drive(id: $0) }
        let assignment = drive?.assignments.first { $0.id == assignmentID }
        guard let drive, let assignment else {
            return .unavailable(reason: reason(.notRegistered, driveName: ""))
        }
        let release = release(for: assignment)
        var plan = updatePlan(driveID: drive.id, assignmentIDs: [assignment.id])
        let holder = plan.items.first?.nameHolder
        let current = ResumeCheck.Current(
            isFlashed: drive.isFlashed, isPinned: assignment.isPinned, isConnected: isConnected(drive),
            isReadOnly: volumeInfo(for: drive)?.isReadOnly == true,
            needsManualDownload: !plan.manualItems.isEmpty,
            newNameHolder: holder.map { $0.isKeptAsIs || $0.isBeingKept ? .keptAsIs : .tracked },
            update: release.flatMap { release in
                UpdateEngine.cacheKey(for: release).map { key in
                    ConfirmedUpdate(cacheKey: key, hasChecksum: release.isVerifiable, version: release.version.raw,
                                    installedFileName: assignment.installed?.fileName,
                                    keepsOldVersions: drive.keepOldVersions, isoFolder: drive.isoFolder)
                }
            })
        switch ResumeCheck.outcome(confirmed: confirmed, current: current) {
        case .goAhead:
            guard let release, let confirmed else {
                return .unavailable(reason: reason(.noRelease, driveName: drive.displayName))
            }
            if let message = plan.items.first?.keptNameMessage { return .unavailable(reason: message) }
            return .goAhead(UpdateRequest(driveID: drive.id, driveName: drive.displayName,
                                          assignmentID: assignment.id, entryID: assignment.entryID,
                                          channelID: assignment.channelID,
                                          title: title(for: assignment), release: release,
                                          installedFileName: confirmed.installedFileName,
                                          replacesFileName: confirmed.replacesFileName,
                                          keepsOldVersions: confirmed.keepsOldVersions,
                                          isoFolder: confirmed.isoFolder,
                                          keepReplacedAsPinned: confirmed.keepsReplacedAsPinned))
        case .confirm(let change):
            if let confirmed, confirmed.keepsReplacedAsPinned, let item = plan.items.first, item.canKeepReplacedAsPinned,
               DriveUpdateSnapshot.sameFile(confirmed.installedFileName, item.installedFileName) {
                plan.items[0].keepReplacedAsPinned = true
            }
            return .confirm(plan, reason: reason(change, plan: plan))
        case .unavailable(let obstacle):
            return .unavailable(reason: reason(obstacle, driveName: drive.displayName, holder: holder))
        }
    }

    private func reason(_ change: ResumeCheck.Change, plan: UpdatePlan) -> String {
        switch change {
        case .notRecorded:
            // Without a checksum, `DownloadManager` drops bytes of an unknown version.
            let rest = plan.hasUnverified
                ? "It may start from the beginning, because its source has no checksum."
                : "If the release is still the same, it carries on from what is already downloaded."
            return "Isotope has no record of everything you confirmed for this download, so you confirm the update again. " + rest
        case .release:
            return "The release has changed since you confirmed this download, so you confirm the update again."
        case .installedISO:
            return "The ISO on the drive is not the one you confirmed this update for, so you confirm it again."
        case .driveSettings:
            return "The drive's settings have changed since you confirmed this update, so you confirm it again."
        case .newNameTaken:
            return [plan.items.first?.nameHolder?.message, "Confirm the update again to go on."]
                .compactMap { $0 }.joined(separator: " ")
        }
    }

    private func reason(_ obstacle: ResumeCheck.Obstacle, driveName: String,
                        holder: UpdatePlanItem.NameHolder? = nil) -> String {
        switch obstacle {
        case .notRegistered: return "The drive or the ISO this was for is no longer in Isotope."
        case .flashedDrive: return "Flashing erases the device, so it is confirmed again on the drive's page. It usually carries on from what is already downloaded."
        case .pinned: return "This ISO is now set to “Keep as is”, so it is not updated."
        case .newNameKeptAsIs:
            return holder?.message ?? "Another ISO on the drive has the new one's name and is set to “Keep as is”."
        case .noRelease: return "Isotope doesn't know the current release of this ISO. Check for updates first."
        case .manualDownload: return "This ISO comes from its publisher's own page. Start it again on the drive's page."
        case .disconnected: return "Connect “\(driveName)” to carry on."
        case .readOnly: return "“\(driveName)” is read-only, so nothing can be copied to it."
        }
    }

    /// The offers Activity lists on their own. One whose operation is listed is
    /// offered on that operation's row instead.
    var listedInterruptedDownloads: [InterruptedDownload] {
        interruptedDownloads.filter { download in
            !operations.contains { operation in
                operation.failedDownload != nil && operation.cacheKey == download.id
                    || operation.isActive && (operation.cacheKey == download.id
                                              || operation.assignmentID == download.assignmentID)
            }
        }
    }

    /// What is on the Mac of a failed operation's download. Nil means a new try
    /// starts from the beginning.
    func keptDownload(for operation: UpdateOperationState) -> InterruptedDownload? {
        guard operation.failedDownload != nil else { return nil }
        return interruptedDownloads.first { $0.id == operation.cacheKey && $0.bytesDownloaded > 0 }
    }

    func refreshInterruptedDownloads() {
        guard let downloads = downloadManager else { return }
        Task { [weak self] in
            let resumable = await downloads.resumableDownloads()
            self?.interruptedDownloads = resumable
        }
    }

    /// False when it was not started; the offer then stands.
    @discardableResult
    func resumeInterruptedDownload(_ download: InterruptedDownload) -> Bool {
        guard case .goAhead(let request) = resumeAnswer(for: download), start(request) else { return false }
        interruptedDownloads.removeAll { $0.id == download.id }
        return true
    }

    @discardableResult
    func resumeFailedOperation(_ operation: UpdateOperationState) -> Bool {
        guard case .goAhead(let request)? = resumeAnswer(for: operation), start(request) else { return false }
        operations.removeAll { $0.id == operation.id }
        return true
    }

    private func start(_ request: UpdateRequest) -> Bool {
        guard let engine = updateEngine,
              resumeBlocker(driveID: request.driveID, assignmentID: request.assignmentID) == nil,
              // PRD F76: the offer stays when a read has the disk, so the user can resume afterwards.
              admitUpdate(request, recordRefusal: false) else { return false }
        launchAdmitted([request.id], work: { await engine.enqueue([request]) })
        return true
    }

    func discardInterruptedDownload(_ download: InterruptedDownload) {
        interruptedDownloads.removeAll { $0.id == download.id }
        guard let downloads = downloadManager else { return }
        Task { await downloads.discardResumable(key: download.id) }
    }

    // MARK: Engine callbacks

    func updateSnapshot(driveID: UUID, assignmentID: UUID) -> DriveUpdateSnapshot? {
        guard let drive = drive(id: driveID) else { return nil }
        let assignment = drive.assignments.first { $0.id == assignmentID }
        let others = drive.assignments.filter { $0.id != assignmentID }
        return DriveUpdateSnapshot(driveID: drive.id,
                                   driveName: drive.displayName,
                                   bookmark: drive.bookmark,
                                   volumeUUID: drive.volumeUUID,
                                   isoFolder: drive.isoFolder,
                                   keepOldVersions: drive.keepOldVersions,
                                   hasAssignment: assignment != nil,
                                   installed: assignment?.installed,
                                   assignmentIsPinned: assignment?.isPinned ?? false,
                                   others: others.compactMap { other in
                                       guard let installed = other.installed else { return nil }
                                       let release = release(for: other)
                                       let isRelease = installed.placedByApp && installed.version == release?.version
                                       return .init(held: HeldISO(assignmentID: other.id, installed: installed),
                                                    title: title(for: other),
                                                    isPinned: other.isPinned,
                                                    isBeingKept: operations.contains {
                                                        $0.isActive && $0.keepsOldISO && $0.driveID == drive.id
                                                            && $0.assignmentID == other.id
                                                    },
                                                    cacheKey: isRelease ? release.flatMap(UpdateEngine.cacheKey) : nil)
                                   },
                                   isConnected: isConnected(drive))
    }

    /// A stale bookmark still works but should be rewritten (DESIGN §4.5 step 1).
    func refreshBookmark(_ bookmark: Data, for driveID: UUID) {
        guard var drive = drive(id: driveID), drive.bookmark != bookmark else { return }
        drive.bookmark = bookmark
        updateDrive(drive)
    }

    func beginOperation(for request: UpdateRequest) {
        var state = UpdateOperationState(
            id: request.id, driveID: request.driveID, driveName: request.driveName,
            assignmentID: request.assignmentID, entryID: request.entryID,
            channelID: request.channelID, title: request.title,
            fileName: DownloadArtifact.placedFileName(for: request.release) ?? request.release.fileName,
            version: request.release.version.raw,
            totalBytes: request.release.sizeBytes)
        state.releaseCacheKey = UpdateEngine.cacheKey(for: request.release)
        state.keepsOldISO = request.keepReplacedAsPinned
        if let assignment = drive(id: request.driveID)?.assignments.first(where: { $0.id == request.assignmentID }) {
            state.isAddition = assignment.installed == nil
        }
        // A new try takes the place of the failed download it follows.
        operations.removeAll {
            $0.id == request.id || $0.failedDownload != nil && $0.assignmentID == request.assignmentID
        }
        operations.append(state)
        // PRD F23: Eject and Unregister stay disabled while this runs.
        drivesWithOperationsInFlight.insert(request.driveID)
        // PRD F76: the in-flight flag takes over from the admission marker.
        admittedOperations[request.id] = nil
    }

    /// Copies that leave their drive with neither ISO if they are cut short.
    var copiesThatMustFinish: [UpdateOperationState] { operations.filter { $0.isActive && $0.isMakingRoom } }

    /// Whether a copy or a flash has a drive in use. Quitting would cut it short.
    func isWritingToAnyDrive() async -> Bool {
        if await updateEngine?.isUsingADrive == true { return true }
        return operations.contains { $0.isActive && ($0.phase == .flashing || $0.phase == .verifyingDevice || $0.phase == .finishing) }
    }

    /// Asked before the old ISO is deleted to make room. Cancel is refused from
    /// here on, and false means that it, or quitting the app, came first.
    func beginMakingRoom(id: UUID) -> Bool {
        guard let operation = operations.first(where: { $0.id == id }), !operation.isCancelling else { return false }
        guard !isQuitting else {
            mutateOperation(id: id) { $0.isStoppedByQuitting = true }
            return false
        }
        mutateOperation(id: id) { $0.isMakingRoom = true }
        return true
    }

    /// Nothing was deleted after all.
    func stopMakingRoom(id: UUID) {
        mutateOperation(id: id) { $0.isMakingRoom = false }
    }

    /// Asked before the finished copy gets its name. Cancel is refused from here
    /// on, and false means that it came first. Quitting the app is no reason to
    /// refuse: the copy is there, and placing it takes a moment.
    func beginPlacing(id: UUID) -> Bool {
        guard let operation = operations.first(where: { $0.id == id }), !operation.isCancelling else { return false }
        mutateOperation(id: id) { $0.isPlacing = true }
        return true
    }

    func setOperationCacheKey(id: UUID, key: String) {
        mutateOperation(id: id) { $0.cacheKey = key }
    }

    func updateOperationProgress(id: UUID, stage: DownloadStage?, progress: TransferProgress) {
        mutateOperation(id: id) { operation in
            if let stage {
                guard operation.phase.isFetching, !operation.isHeldAfterDownload else { return }
                switch stage {
                case .probing: operation.phase = .findingMirror
                case .reconnecting: operation.phase = .reconnecting
                case .cached, .downloading: operation.phase = .downloading
                case .verifying: operation.phase = .verifying
                case .extracting: operation.phase = .extracting
                }
                if !operation.phase.isPausable { operation.isPaused = false }
            }
            operation.completedBytes = progress.completedBytes
            if let total = progress.totalBytes, total > 0 { operation.totalBytes = total }
            operation.bytesPerSecond = progress.bytesPerSecond
            operation.eta = progress.eta
            // A report still queued when Pause was pressed must not outlive it.
            operation.serverHost = operation.isPaused ? nil : progress.serverHost
        }
    }

    func updateOperationPhase(id: UUID, phase: UpdateOperationState.Phase, totalBytes: Int64?) {
        mutateOperation(id: id) { operation in
            // The copy reports from its own task, so this can come after the end.
            guard !operation.phase.isTerminal else { return }
            operation.phase = phase
            operation.isPaused = false
            if let totalBytes { operation.totalBytes = totalBytes }
            // An ISO waiting for the drive is all there.
            operation.completedBytes = phase == .waitingForDrive ? operation.totalBytes ?? 0 : 0
            operation.bytesPerSecond = nil
            operation.eta = nil
            operation.serverHost = nil
        }
    }

    /// False for a pause that lost the race with the end of the download.
    @discardableResult
    func markOperationPaused(id: UUID, paused: Bool) -> Bool {
        var isMarked = false
        mutateOperation(id: id) {
            if paused, !$0.phase.isPausable { return }
            $0.isPaused = paused
            $0.serverHost = nil
            isMarked = true
        }
        return isMarked
    }

    /// PRD F25: whether a copy to the drive has a `.part` file open, which the
    /// clean-up on connect must leave alone. The engine enters `.copying` before
    /// it creates the file.
    func isWritingToDrive(id driveID: UUID, for assignmentID: UUID? = nil) -> Bool {
        operations.contains {
            $0.driveID == driveID && ($0.phase == .copying || $0.phase == .finishing)
                && (assignmentID == nil || $0.assignmentID == assignmentID)
        }
    }

    /// Terminal step: write the assignment back, log history, release the
    /// in-flight flag, notify (DESIGN §4.5 step 6).
    /// `deletedForRoom` is the old ISO that had to go before the copy.
    func finishOperation(request: UpdateRequest, result: UpdateOutcome, deletedForRoom: String? = nil) {
        var event: HistoryEvent
        // Read before the placement is recorded, which fills `installed`.
        let isAddition = operations.first { $0.id == request.id }?.isAddition ?? false
        switch result {
        case .success(let placed):
            mutateOperation(id: request.id) { operation in
                operation.phase = .completed
                operation.finishedAt = Date()
                operation.completedBytes = placed.sizeBytes
                operation.totalBytes = placed.sizeBytes
                operation.bytesPerSecond = nil
                operation.eta = nil
            }
            let elsewhere = isOutsideISOFolder(placed, on: request.driveID)
                ? " · it is in the drive's earlier ISO folder, so Isotope does not track it" : ""
            applyPlacement(placed, request: request)
            // Its partial file is gone, whichever way this download was started.
            if let key = UpdateEngine.cacheKey(for: request.release) {
                interruptedDownloads.removeAll { $0.id == key }
            }
            // An older release's, at the same address, may have gone with it.
            refreshInterruptedDownloads()
            let replaced = placed.removedFileName.map { " (replaced \($0))" } ?? placed.removalFailure.map { " · \($0)" } ?? ""
            // PRD F47: say so when the download was deleted again, so the
            // reclaimed space is visible rather than mysterious.
            let reclaimed = placed.reclaimedCacheBytes > 0
                ? " · freed \(ByteCountFormatter.string(fromByteCount: placed.reclaimedCacheBytes, countStyle: .file)) of cache"
                : ""
            // PRD F64: moving someone's own download is worth saying out loud,
            // including where it went.
            let trashed = placed.trashedSourceName.map { " · moved “\($0)” to the Trash" } ?? ""
            // PRD F73: name the mirror when one was used, so a bad one can be
            // traced to the server that sent it.
            let mirror = placed.mirrorHost.map { " · downloaded from \($0)" } ?? ""
            event = HistoryEvent(driveID: request.driveID, driveName: request.driveName,
                                 entryID: request.entryID, channelID: request.channelID,
                                 fileName: placed.fileName, version: placed.version,
                                 outcome: .succeeded,
                                 message: "\(request.title) \(placed.version.raw) \(isAddition ? "added to" : "updated on") “\(request.driveName)”\(replaced)\(mirror)\(reclaimed)\(trashed)\(elsewhere)")
        case .failure(let error):
            let cancelled = error == .cancelled
            var message = error.errorDescription ?? "The update failed."
            if cancelled, operations.first(where: { $0.id == request.id })?.isStoppedByQuitting == true {
                message = "The update was stopped because Isotope was about to quit. Nothing on “\(request.driveName)” was deleted. Start the update again."
            }
            if let deletedForRoom {
                message += " “\(deletedForRoom)” had already been deleted to make room"
                if case .notNamed = error { message += "." } else { message += ", so neither ISO is on the drive." }
                forgetInstalled(deletedForRoom, of: request)
            }
            if case .notNamed(_, let fileName, _, _) = error, deletedForRoom == nil {
                message += " The old “\(fileName)” is gone."
                forgetInstalled(fileName, of: request)
                clearOverwrittenRecords(fileName, request: request)
            }
            mutateOperation(id: request.id) { operation in
                operation.phase = cancelled ? .cancelled : .failed(message)
                operation.finishedAt = Date()
                if case .downloadFailed = error { operation.failedDownload = .init(confirmed: request.confirmed) }
            }
            refreshInterruptedDownloads()
            event = HistoryEvent(driveID: request.driveID, driveName: request.driveName,
                                 entryID: request.entryID, channelID: request.channelID,
                                 fileName: DownloadArtifact.placedFileName(for: request.release)
                                     ?? request.release.fileName,
                                 version: request.release.version,
                                 outcome: cancelled ? .cancelled : .failed,
                                 message: message)
        }
        appendHistory(event)
        // A failed update can have freed or filled space on the drive too.
        refreshVolumeInfo(driveID: request.driveID)
        releaseInFlight(driveID: request.driveID)
        notifyCompletion(request: request, result: result, placement: isAddition ? .added : .updated)
    }

    private func isOutsideISOFolder(_ placed: PlacedISO, on driveID: UUID) -> Bool {
        guard let folder = placed.isoFolder, let drive = drive(id: driveID) else { return false }
        return folder != drive.isoFolder
    }

    private func forgetInstalled(_ fileName: String, of request: UpdateRequest) {
        guard var drive = drive(id: request.driveID),
              let index = drive.assignments.firstIndex(where: { $0.id == request.assignmentID }),
              DriveUpdateSnapshot.sameFile(drive.assignments[index].installed?.fileName, fileName) else { return }
        drive.assignments[index].installed = nil
        updateDrive(drive)
    }

    /// The other assignments that recorded a different ISO under the placed name
    /// no longer have it. Left as they are, the next scan would give them the new
    /// file with their old version, and their next update would delete it. A pin is
    /// left alone: the engine replaces no file that a pin holds, so this one was
    /// set afterwards and means the new ISO.
    private func clearOverwrittenRecords(_ fileName: String, request: UpdateRequest) {
        guard let snapshot = updateSnapshot(driveID: request.driveID, assignmentID: request.assignmentID),
              var drive = drive(id: request.driveID) else { return }
        let key = UpdateEngine.cacheKey(for: request.release)
        let overwritten = Set(snapshot.others(holding: fileName)
            .filter { !$0.isPinned && (key == nil || $0.cacheKey != key) }.map(\.held.assignmentID))
        guard !overwritten.isEmpty else { return }
        for index in drive.assignments.indices where overwritten.contains(drive.assignments[index].id) {
            drive.assignments[index].installed = nil
        }
        updateDrive(drive)
    }

    private func applyPlacement(_ placed: PlacedISO, request: UpdateRequest) {
        // Names are recorded for the drive's current folder, where this one could
        // be another system's ISO.
        if isOutsideISOFolder(placed, on: request.driveID) {
            if let removed = placed.removedFileName { forgetInstalled(removed, of: request) }
            scanAndReconcile(driveID: request.driveID)
            return
        }
        clearOverwrittenRecords(placed.fileName, request: request)
        guard var drive = drive(id: request.driveID),
              let index = drive.assignments.firstIndex(where: { $0.id == request.assignmentID })
        else {
            // Removed after the old ISO had to go first: the new one is listed
            // with the files nobody tracks.
            if !request.isLocalFile { scanAndReconcile(driveID: request.driveID) }
            return
        }
        drive.assignments[index].installed = InstalledISO(fileName: placed.fileName,
                                                          version: placed.version,
                                                          placedByApp: true,
                                                          updatedAt: Date())
        // PRD F35: the old ISO was deliberately left on the drive, so it becomes
        // a pinned assignment of its own rather than an untracked stray file.
        // Never on a flashed drive — one image per device is unchanged (F26/F37).
        if let retained = placed.retained, !drive.isFlashed {
            drive.assignments.insert(Assignment(entryID: request.entryID,
                                                channelID: request.channelID,
                                                installed: retained,
                                                updatePolicy: .keepAsIs),
                                     at: index + 1)
        }
        updateDrive(drive)
        // PRD F43 addendum: a freshly placed Windows ISO is the one case where
        // the file that just landed still has not said which build it is.
        refreshWindowsBuilds(driveID: request.driveID)
        // The replaced file is no longer on the drive, so drop it from the
        // informational "other ISOs" list if it was ever listed there.
        // A kept one that a rescan listed there is tracked again.
        if let settled = placed.removedFileName ?? placed.retained?.fileName {
            unknownISOFiles[request.driveID]?.removeAll { $0 == settled }
            refreshDetectedISOs(driveID: request.driveID)
        }
    }

    private func releaseInFlight(driveID: UUID) {
        let stillBusy = operations.contains { $0.driveID == driveID && $0.isActive }
        if !stillBusy { drivesWithOperationsInFlight.remove(driveID) }
    }

    private func notifyCompletion(request: UpdateRequest, result: UpdateOutcome,
                                  placement: PlacementKind) {
        // Only when the user is not looking at the app (DESIGN §4.6), and only
        // when notifications are switched on in Settings.
        guard settings.notificationsEnabled, !NSApplication.shared.isActive else { return }
        let service = notifications
        switch result {
        case .success:
            Task { await service.postOperationFinished(title: request.title,
                                                       driveName: request.driveName,
                                                       succeeded: true, placement: placement,
                                                       message: nil) }
        case .failure(let error):
            guard error != .cancelled else { return }
            Task { await service.postOperationFinished(title: request.title,
                                                       driveName: request.driveName,
                                                       succeeded: false, placement: placement,
                                                       message: error.errorDescription) }
        }
    }

    private func mutateOperation(id: UUID, _ body: (inout UpdateOperationState) -> Void) {
        guard let index = operations.firstIndex(where: { $0.id == id }) else { return }
        body(&operations[index])
    }

    // MARK: Update notifications (PRD F16, F80)

    /// After a catalog check, every registered drive is compared with what it
    /// is recorded as holding, plugged in or not.
    func announceAfterCatalogCheck() {
        for drive in drives {
            if isConnected(drive) {
                announceConnectedDrive?(drive.id)
            } else {
                announceUpdates(for: drive.id)
            }
        }
    }

    /// Posts one notice listing the drive's updates that have not been
    /// announced before. For a connected drive, call only after it has been
    /// scanned (or, flashed, has said what it holds).
    func announceUpdates(for driveID: UUID) {
        // With notifications off nothing is handed over, so nothing is marked.
        // A drive with a warning, or a flash offer held back (PRD F74), is
        // not what its record says it is.
        guard settings.notificationsEnabled, let drive = drive(id: driveID),
              driveIssues[driveID] == nil, flashOfferHold(for: drive) == nil else { return }
        let inFlight = announcementsInFlight[driveID] ?? []
        let mayJudge = { [self] (item: UpdateAnnouncement) -> Bool in
            guard entry(id: item.assignment.entryID) != nil else { return false }
            // Only what was checked in this run. A plugged-in drive's mount
            // skips the check while its cache is fresh, so that counts too.
            switch status(for: item.assignment.releaseKey) {
            case .ok: break
            case .never:
                guard isConnected(drive),
                      Date().timeIntervalSince(item.release.checkedAt) <= Self.releaseCacheMaxAge
                else { return false }
            case .failed, .checking: return false
            }
            return !inFlight.contains(item.id)
                && !operations.contains { $0.assignmentID == item.assignment.id && $0.isActive }
        }
        let baselines = UpdateAnnouncement.quietBaselines(on: drive, releases: releases).filter(mayJudge)
        if !baselines.isEmpty { recordAnnounced(baselines.map(\.id), on: driveID) }
        let found = UpdateAnnouncement.unannounced(on: drive, releases: releases).filter(mayJudge)
        guard !found.isEmpty else { return }
        let ids = found.map(\.id)
        announcementsInFlight[driveID, default: []].formUnion(ids)
        let summaries = found.map { item in
            let name = entry(id: item.assignment.entryID)?.name ?? item.assignment.entryID
            return "\(name) \(item.release.displayRelease)"
        }
        let service = notifications
        let name = drive.displayName
        let connected = isConnected(drive)
        Task {
            let delivered = await service.postDriveUpdates(driveID: driveID, driveName: name,
                                                           summaries: summaries, connected: connected)
            if delivered { recordAnnounced(ids, on: driveID) }
            announcementsInFlight[driveID]?.subtract(ids)
        }
    }

    private func recordAnnounced(_ ids: [String], on driveID: UUID) {
        guard var drive = drive(id: driveID) else { return }
        let known = drive.announcedReleases ?? []
        drive.announcedReleases = known + ids.filter { !known.contains($0) }
        updateDrive(drive)
    }

    /// Updates known for a drive that is not plugged in, from what the last
    /// scan recorded. Empty for a connected drive, and for one whose record is
    /// in doubt.
    func knownUpdatesWhileAway(on drive: ManagedDrive) -> [Assignment] {
        guard !isConnected(drive), driveIssues[drive.id] == nil, drive.flashFailure == nil else { return [] }
        return drive.assignments.filter {
            $0.installed != nil && entry(id: $0.entryID) != nil && staleness(of: $0) == .stale
        }
    }

    /// The drive's status in words, naming the updates an unplugged drive is
    /// known to be waiting for.
    func statusSummary(of drive: ManagedDrive) -> String {
        let status = status(of: drive)
        let away = knownUpdatesWhileAway(on: drive).count
        guard status == .disconnected, away > 0 else { return status.summary }
        return "\(status.summary) · \(PendingWork(updates: away).summary)"
    }

    /// The line under an unplugged drive's status, or nil when there is nothing
    /// to say about it.
    func awayNote(for drive: ManagedDrive) -> String? {
        guard !knownUpdatesWhileAway(on: drive).isEmpty else { return nil }
        let seen = drive.lastSeenAt
            .map { " (last seen \($0.formatted(date: .abbreviated, time: .shortened)))" } ?? ""
        return "As of the last scan\(seen). Plug the drive in to update."
    }

    // MARK: History from scans (Phase 3 left this open)

    /// PRD F7/F24: a tracked ISO that vanished between scans is worth logging —
    /// the user deleted it, or a copy failed on another machine.
    func recordReconcileHistory(_ result: ReconcileResult, driveID: UUID) {
        guard let drive = drive(id: driveID) else { return }
        for outcome in result.changes where outcome.change == .missing {
            // The update deletes the old ISO first when there is no room for both.
            guard !isWritingToDrive(id: driveID, for: outcome.assignmentID),
                  !operations.contains(where: {
                      $0.driveID == driveID && $0.assignmentID == outcome.assignmentID && $0.isActive && $0.isMakingRoom
                  }) else { continue }
            guard let previous = outcome.previousFileName,
                  let assignment = drive.assignments.first(where: { $0.id == outcome.assignmentID }),
                  // Another assignment holds it now: a pin takes the file it shared with a tracker.
                  !result.outcomes.contains(where: { $0.installed?.fileName == previous })
            else { continue }
            appendHistory(HistoryEvent(date: result.scannedAt,
                                        driveID: driveID, driveName: drive.displayName,
                                        entryID: assignment.entryID, channelID: assignment.channelID,
                                        fileName: previous, version: assignment.installed?.version,
                                        outcome: .failed,
                                        message: "“\(previous)” is no longer on the drive."))
        }
    }
}
