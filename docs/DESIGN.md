# Technical Design Document — Isotope

**Version:** 1.0 (draft for approval)
**Implements:** PRD.md v1.0

## 1. Stack & project shape

- **Language/UI:** Swift 5.10+, SwiftUI, macOS 14 deployment target. Xcode project (`Isotope.xcodeproj`) generated via XcodeGen (`project.yml`), app target + unit-test target.
- **Portability split (future Linux version):** platform-agnostic logic lives in a local Swift package **`IsotopeCore`** — data models, `ProviderConfig`/`VersionProvider` implementations, version parsing/comparison, checksum-line parsing, catalog loading. Core depends on Foundation (+ FoundationNetworking-compatible URLSession use) only — no SwiftUI, AppKit, CryptoKit, or DiskArbitration. Hashing is abstracted behind a small `Hasher` protocol (macOS app injects a CryptoKit implementation; Linux would inject swift-crypto). The app target owns UI, DriveMonitor, DownloadManager, UpdateEngine, notifications. A future Linux client reuses IsotopeCore wholesale.
- **Concurrency:** Swift structured concurrency (`async/await`, actors). `@MainActor` observable stores feed the UI.
- **Persistence:** Plain JSON via `Codable` (PRD N6). No SwiftData/Core Data — the data set is tiny and human-readable files aid debugging.
- **Sandbox/entitlements:** App Sandbox ON; `com.apple.security.network.client`; `com.apple.security.files.user-selected.read-write` + security-scoped bookmarks (`com.apple.security.files.bookmarks.app-scope`) for drive access; UserNotifications.
- **Dependencies:** none (Foundation `URLSession`, `CryptoKit` for SHA-256, `DiskArbitration`/`NSWorkspace` for volumes). Zero third-party packages.

## 2. Architecture overview

```
┌────────────────────────── SwiftUI Views ─────────────────────────┐
│  DrivesView · DriveDetailView · CatalogView · CustomSourceSheet  │
│  ActivityView · SettingsView                                     │
└───────────────┬──────────────────────────────────────────────────┘
                │ observes (@Observable stores, MainActor)
┌───────────────▼──────────────┐
│          AppStore            │  drives, catalog, releases, tasks
└──┬────────┬────────┬─────────┘
   │        │        │
┌──▼─────┐┌─▼──────┐┌─▼─────────┐   ┌───────────────┐
│Catalog ││Update  ││ Drive     │   │ Notification  │
│Service ││Engine  ││ Monitor   │   │ Service       │
└──┬─────┘└─┬──┬───┘└─┬─────────┘   └───────────────┘
   │        │  │      │ NSWorkspace mount/unmount + volume UUID
┌──▼──────┐ │ ┌▼──────▼─┐
│Version  │ │ │ Drive   │  security-scoped bookmark, file ops
│Providers│ │ │ Access  │
└─────────┘ │ └─────────┘
        ┌───▼────────┐
        │ Download   │  URLSession bg-style downloads, resume,
        │ Manager    │  SHA-256 verify, cache (LRU)
        └────────────┘
                 Persistence: JSON files (Application Support)
```

## 3. Data model

```swift
struct CatalogEntry: Codable, Identifiable {
    var id: String                  // "ubuntu-desktop", "custom-<uuid>"
    var name: String
    var kind: Kind                  // .linux, .tool, .windows, .custom
    var homepage: URL?
    var channels: [Channel]         // ≥1; single "default" channel if N/A
    var isBuiltIn: Bool
}

struct Channel: Codable, Identifiable {
    var id: String                  // "lts", "latest", "netinst"
    var name: String
    var provider: ProviderConfig    // how to resolve the latest Release
}

enum ProviderConfig: Codable {     // discriminated union, PRD §5
    case checksumFile(url: URL, filePattern: String)      // regex w/ version capture
    case gitHubReleases(repo: String, assetPattern: String)
    case staticURL(url: URL, checksumURL: URL?)           // ETag/Last-Modified
    case pageScrape(url: URL, linkPattern: String)        // regex w/ version capture
    case windowsManual(infoURL: URL, downloadPage: URL)   // PRD §5.4
}

struct Release: Codable {          // resolved "latest" for a channel
    var version: VersionToken      // semantic parts or change-date
    var isoURL: URL?
    var fileName: String
    var sha256: String?
    var sizeBytes: Int64?
    var checkedAt: Date
}

enum VersionToken: Codable, Comparable {
    case semantic([Int], raw: String)   // "24.04.3" → [24,4,3]
    case date(Date, raw: String)        // ETag sources / arch "2026.08.01"
}

struct ManagedDrive: Codable, Identifiable {
    var id: UUID
    var volumeUUID: String
    var displayName: String
    var bookmark: Data              // security-scoped
    var isoFolder: String           // relative path on drive, default ""
    var keepOldVersions: Bool       // default false (replace)
    var assignments: [Assignment]
    var lastSeenAt: Date?
    var capacityBytes: Int64?
}

struct Assignment: Codable, Identifiable {
    var id: UUID
    var entryID: String
    var channelID: String
    var installed: InstalledISO?    // nil = not yet placed
}

struct InstalledISO: Codable {
    var fileName: String
    var version: VersionToken?      // nil = unrecognized
    var placedByApp: Bool           // discovered vs. app-written (PRD F7/F22)
    var updatedAt: Date
}
```

**Files:** `Application Support/Isotope/drives.json`, `custom-sources.json`, `release-cache.json`, `history.json`; bundled `catalog.json` (built-in entries); `Caches/Isotope/isos/<sha256-or-name>.iso` + `cache-index.json`.

## 4. Key components

### 4.1 VersionProvider protocol
```swift
protocol VersionProvider {
    func fetchLatest(config: ProviderConfig) async throws -> Release
}
```
Four implementations mapping to PRD §5 (`ChecksumFileProvider`, `GitHubReleasesProvider`, `StaticURLProvider`, `PageScrapeProvider`) plus `WindowsInfoProvider`. All are pure network+parse (no UI, no disk) → unit-testable with fixture data. Shared helpers: version regex extraction → `VersionToken`, HTML anchor extraction (lightweight regex over `href=` attributes — no HTML parser dependency), checksum-line parsing (`<hash>  <filename>` and `SHA256 (<file>) = <hash>` formats).

`PageScrapeProvider` asks for its index and directory-listing pages with `Accept-Encoding: identity` (checksum sidecars keep the client's defaults). A CDN that caches one copy of a page per `Accept-Encoding` can leave the `gzip` copy that URLSession requests by default stale for days while the `identity` copy stays fresh: `mirror.stream.centos.org` served a listing of a CentOS Stream build the mirror had already removed, so the resolved ISO answered 404. Listings are small, so the uncompressed copy costs nothing.

**Built-in catalog wiring (all use the generic providers):**
| Entry | Mechanism |
|---|---|
| Ubuntu Desktop (LTS/Latest) | checksumFile on `releases.ubuntu.com/<series>/SHA256SUMS`; the LTS series is resolved from `changelogs.ubuntu.com/meta-release-lts`, the Latest series from the directory listing the sums live under (`releases.ubuntu.com/` here, `cdimage.ubuntu.com/<flavour>/releases/` for the flavours; plain `NN.NN/` directories only; the non-LTS `meta-release` feed lagged and skipped 26.10). For both channels the three newest series are tried in turn, so one with only beta images or no sums falls back to the one before |
| Fedora Workstation | Fedora's `releases.json` endpoint (small dedicated parser, same protocol) |
| Debian netinst/DVD | checksumFile on `cdimage.debian.org/debian-cd/current/...SHA256SUMS` |
| Arch | `archlinux.org/releng/releases/json/` |
| Mint / openSUSE / Pop!_OS | checksumFile or pageScrape on their stable "current" URLs |
| SystemRescue / GParted / Clonezilla / Memtest86+ | gitHubReleases or checksumFile |
| Tails | Tails' published JSON (`tails.net/install/v2/…`) |
| Windows 11 | windowsManual (PRD §5.4) |
Exact URLs are data in `catalog.json`, verified at build time; format drift is fixed by editing JSON, not code (BRD risk #1).

### 4.2 CatalogService (actor)
Merges bundled + custom entries; runs checks (`TaskGroup`, per-source 15 s timeout, failures isolated per PRD F14); caches `Release`s with `checkedAt`; publishes results to `AppStore`. Triggers: launch, manual, 6 h timer, drive-mount (checks only that drive's entries if cache is stale).

### 4.3 DriveMonitor
`NSWorkspace.shared.notificationCenter` mount/unmount notifications + initial enumeration of `/Volumes`. Resolves volume UUID via `URLResourceValues.volumeUUIDString`. Matches against `ManagedDrive.volumeUUID`; UUID mismatch on a bookmark-resolved volume → "drive changed" state (PRD F4). On mount of a managed drive: start bookmark access, scan ISO folder (F7), reconcile assignments (match filenames against each entry's known filename patterns), report staleness → NotificationService.

### 4.4 DownloadManager (actor)
`URLSession` download tasks; resume data persisted to disk on failure/quit (PRD F19); max-2 semaphore; progress via delegate → `AppStore`. On completion: stream-hash with `CryptoKit.SHA256` (incremental, memory-safe for 6 GB files), compare to `Release.sha256`, move into cache, update LRU index, evict beyond cap. Cache hit check before downloading, by sha256, or by (URL, version) when there is none (F20).

**Lost connections (F85).** `download` is one loop per file: take a slot, run a transfer, give the slot back. A lost connection stores the resume data and the manifest record, gives the slot back, waits, and goes round again. `DownloadRetry` (IsotopeCore) decides which errors count, how long to wait and when to stop; it measures progress from the byte count at the last failure. `reconnecting` marks a key from the failure until it has a slot again, so a pause, cancel or quit in between has something to act on: the first two end the wait or leave the slot queue, and a quit parks it. The files a quit needs are already written. A transfer that wrote to the partial file and then failed without resume data also makes the older resume data useless, so that is deleted.

An HTTP error on a resumed transfer throws `PartialRefused`, which clears the resume data and the ranking and starts over once per run. A server may also answer 200 with the whole file. URLSession then drops the partial file and reports `didResumeAtOffset` 0, and the byte count follows that offset.

`DownloadTransport` is the seam under the loop: `start` begins one transfer, from a URL or from resume data. `URLSessionTransport` is the real one. Tests script it, because a `URLProtocol` stub cannot make URLSession produce resume data.

**Resuming (F86).** `ConfirmedUpdate` (IsotopeCore) is what a confirmation agreed to: cache key, version, installed ISO, keep-old-versions, keep-as-pinned and ISO folder. `UpdateRequest.confirmed` builds it, and `InterruptedDownload` stores it in optional fields, so a manifest from an earlier build loads and yields nil. `ResumeCheck.outcome` compares it with the drive as it is now and answers *go ahead*, *confirm* (with what changed) or *unavailable* (with the obstacle). `AppStore.resumeAnswer` is the only caller. The offer, the failed operation and the automatic resume at launch all go through it, and only *go ahead* yields a request, built from the confirmed values. The drive can still change afterwards; `Replacement` (§29) guards that, by the rules for any confirmed update.

**Being kept.** `UpdateOperationState.keepsOldISO` comes from the request in `beginOperation`, so a resumed update sets it again and nothing is stored. `updateSnapshot` turns it into `Other.isBeingKept`, which `Replacement` treats like a pin. It is apart from `isPinned`, because two updates that keep one shared ISO would otherwise each leave the pin to the other. In a plan, the ticks decide: `UpdatePlan.nameHolders` and `automatableItems` look at `keepReplacedAsPinned`, so the sheet's title, rows and button follow the checkbox. For `ResumeCheck` a file that is being kept counts as *kept as it is*.

`UpdatePlanItem.nameHolder` is another assignment's different ISO under the new name. `updatePlan` works it out, `UpdateConfirmationSheet` warns about it, and `resumeAnswer` takes it from the plan, so the resume check and the sheet cannot disagree. A tracked holder leads to *confirm*. One set to "Keep as is" leads to *unavailable*, because `Replacement` refuses it whatever is confirmed.

The resume data and the record are dropped as soon as the transfer has the whole file, before it is verified, and when a request without a checksum asks for another version at the record's address, or the record has no version (`InterruptedDownload.isSuperseded`). A record in flight is left alone.

**The cache key (F20).** `DownloadArtifact.cacheKey` is the checksum, or a hash of address, file name and version when there is none. The files on disk, the resume data, the holds, `UpdateEngine`'s claims and pause and cancel all go by that key, so two versions of one address never meet. `CachedArtifact.version` is optional and an earlier build ignores it. `CacheIndex.removeUnidentified`, run when `ISOCache` loads the index, drops entries with neither a checksum nor a version, which no lookup can return. Earlier builds left the version out of the key: `DownloadManager.init` moves such a record and its resume data to `InterruptedDownload.currentID` when the record names its version. Keys with a checksum are unchanged.

**Partial files (F89).** URLSession keeps a partial file as `CFNetworkDownload_<random>.tmp` in the temporary folder. The app is not sandboxed, so that folder is shared, and only resume data says which file is ours. A cancel therefore asks for resume data, as a pause does, and gives it to `discardPartial`. `dropResumable` does the same with stored resume data whenever a record ends. `ResumeData.partialFileName` (IsotopeCore, pure) reads the name from the two known forms, a binary property list and a keyed archive, and answers nil at any doubt, because the format is undocumented. `PartialFiles` deletes that file with `unlink`, after checking that it is a regular file and not a link. `PartialFiles.isMissing` is true only if the data names a file for certain and it is not there; `resumableDownloads` then returns the offer with 0 bytes and leaves the record as it is. The resume data is still tried first. On macOS 27.0.1 URLSession answers missing partial data with a full request (HTTP 200, no `didResumeAtOffset`, no error), so nothing else is needed.

When the name can't be read, the file stays until macOS clears the temporary folder. `URLSession` offers no other way: on macOS 27 the file was still there after a plain `cancel()`, and also after a task was made from the resume data and cancelled, which [Apple's developer support describes](https://developer.apple.com/forums/thread/792482) as the way to clean up. `Scripts/check-cancelled-download.swift` shows on a Mac what each of the three does. Isotope doesn't sweep the folder, because other programs use the same file names.

The resume data of a pause arrives on its own, before or after the end of the transfer. `storeResumeData` keeps it only while the run that was paused is still the one under its key; otherwise its partial file is deleted. The attempt ID that `reportProgress` checks would not do, because `finishTransfer` may have ended the paused attempt already.

A finished download waits in the resume folder as `download-<UUID>` while it is checked. `DownloadManager.init` deletes those files before any transfer can start, so none is in use; resume data never refers to them. `reclaimedAtLaunch` carries their size to the history. Like the resume folder itself, this assumes one running Isotope per cache folder.

`UpdateOperationState.failedDownload` marks an operation whose download failed. `finishOperation` then reads the offers from `DownloadManager` again, which leaves out keys in flight. `listedInterruptedDownloads` hides an offer whose operation is listed, so one download has one row.

### 4.5 UpdateEngine (actor)
Orchestrates one `UpdateOperation` per confirmed assignment, in two stages (F83, §29). Several operations of one drive can be in the first stage at once; the second belongs to one operation per drive at a time.

Getting the ISO:
1. Check that the drive is connected, its bookmark resolves and it is writable, so a hopeless update fails before the download. The security scope is released again.
2. Work out what is placed: the release's link and file name.
3. Ensure ISO in cache (delegate to DownloadManager).

The drive's turn:
4. Wait for the turn, then read the drive's state again and open it via its bookmark (`startAccessingSecurityScopedResource`).
5. Free-space pre-flight: `volumeAvailableCapacityForImportantUsage` + reclaimable old ISO size (F18). Short of room with an earlier-confirmed operation unfinished: give the turn back and wait (§29). Copy to drive as `.<name>.iso.part`, then atomic-ish rename to final name (F25). Copy uses chunked streaming with progress.
6. Delete old ISO (only the one that was confirmed, unless keepOldVersions; §29), update `Assignment.installed`, append history, notify completion.

A file the user picked (F64, local files) has only the second stage.

Failure at any step rolls back the `.part` file and surfaces a typed `UpdateError` with the PRD's actionable messages.

### 4.6 NotificationService
`UNUserNotificationCenter`; permission requested on first drive registration (in context, N2). One notification per drive listing the updates not yet announced, plugged in or not (F16, F80, §26); action deep-links to the drive via `AppStore.selectedDrive`.

## 5. UI design

Isotope follows the shared page rules in SahilUX/sahil-design `design.md` **section 1e** (hierarchy, lists, actions by kind, no "use system colours"). The 2026 redesign ([proposal](redesign-2026.md), [before and after screens](redesign-2026/screens/index.html)) is how this app applies them. Every new page or sheet is checked against 1e before it merges.

### 5.1 Brand system (`Isotope/Brand/`)

- **Colour** (`BrandTheme.swift`): white `#FFFFFF` ground in light, `#111111` in dark; ink text; one muted grey for secondary text; lime `#C6E33A` is the only accent (the icon's centre). Text on lime or amber is always `#111111`. Red is for destructive actions and failures, amber for warnings. Both appearances are brand palettes and follow macOS's light or dark mode. There is no "use system colours" option (1e.4).
- **Type**: Archivo, bundled (`Resources/Fonts/Archivo.ttf`, SIL OFL) and registered for the process at launch. Titles use the condensed width (62) at weight 900; labels and values use the regular width. Page titles 40 pt, sheet titles 28 pt, group headings 16 pt, body 14 pt, metadata 12 pt. Menus, title bars, the open panel and the administrator prompt keep system type.
- **Spacing**: an 8 pt rhythm, 32 pt page margins.
- **Icon**: the approved artwork, `Scripts/icon/isotope.svg`, placed on the macOS icon grid by `Scripts/make-app-icon.swift`.

### 5.2 Page rules as Isotope applies them (design.md 1e)

| Rule (1e) | In Isotope |
| --- | --- |
| One clear primary, filled, pinned bottom or bottom-trailing, for flows and forms only | `PrimaryButtonStyle` in a `BrandPage` footer or a `BrandSheet` footer: Update All on a drive, Register, Update, Save, Place on Drive. List pages (Drives, Catalog) have none. |
| Adding to a list is a + at the top right | Drives (register), a drive's ISOs (add assignment), Catalog (custom source). |
| One hero, a large title, secondary smaller and muted | `BrandPage`: condensed title, one hero line or number under it (updates waiting, drive status and capacity, the current transfer), content at full weight, metadata in muted 12 pt. Group headings are light, never a stack of heavy headings. |
| Lists: one roomy row per item, details and actions one level deeper | `BrandRow`: icon, name, one line, status, chevron. An assignment's Update, policy and Remove live in its sheet; files on a drive, drive settings and catalog entries open sheets. Rows carry no buttons. |
| Edit is an icon beside the thing | A gear beside a drive's name opens its settings; a pen beside a custom source's name edits it. |
| Destructive: alone at the bottom, filled red, always confirmed; trash only when something is deleted | `DestructiveButtonStyle` at the end of the page or sheet, then a `ConfirmSheet`: Unregister Drive (no trash: nothing is deleted), Remove assignment / Delete ISO from Drive (trash), Delete Source, Clear Update History. Erase and Flash is the flash sheet's one action and is filled red. Unregister's confirmation is one view (`UnregisterDriveConfirm`) shared by both settings sheets and the sidebar menu; a disabled Unregister shows `AppStore.unregisterBlocker(for:)` underneath. From a settings sheet the unregister runs after that sheet has closed, because it leaves the drive page that presented it. |
| Neutral actions are plain text; never a row of same-looking buttons | `PlainActionStyle`: Cancel, Eject, Rescan, Files on drive, Check now, Clear finished, Pause, Resume. |
| No eyebrows, no handwritten marks, no containers on rows | Rows and tiles sit on the ground. The only filled blocks are `Callout`s (warnings, failures) and sheet footers. |

### 5.3 Structure

- **Shell** (`RootView`): `NavigationSplitView` with a hand-drawn brand sidebar (the "Isotope" wordmark with no icon tile, since the icon is already in the Dock and About, Sahil 2026-12-12; All Drives, each drive with its status mark, Catalog, Activity with an active-transfer count, Settings; check interval and "Check now" muted at the foot). The selected row is lime with ink text. Eject moved from the sidebar row to the drive page. A drive row's right-click menu holds Eject (connected drives only) and Unregister… (every drive, with the reason underneath when it is disabled). Settings has one entry point: the sidebar page, which ⌘, and the app menu also open. About opens as a sheet from Settings and from the app menu.
- **Drives** (`DrivesView`): list page. Hero: updates waiting across drives. First run: three numbered steps and Register Drive as the primary.
- **Ventoy drive** (`DriveDetailView`): hero status and capacity; Eject and Rescan as plain text; + adds an ISO; assignment rows open the assignment sheet; Update All / Add All / Add and Update All pinned when more than one is waiting; Files on drive and drive settings in sheets.
- **Flashed drive** (`FlashedDriveDetailView`): the one image as hero, device details muted, the flash action as the pinned primary, read-back and Unregister in its settings sheet.
- **Confirmations** (`UpdateConfirmationSheet`, `FlashConfirmationSheet`, local-file copy and flash): `BrandSheet` with the plan, warnings as callouts, Cancel plain, one action. The flash sheet names the exact device and stays disabled while the safety gate fails.
- **Catalog** (`CatalogView`): list page grouped by organisation; an entry's sheet holds channels, sizes, check times, the publisher link, and Edit/Delete for custom sources.
- **Activity** (`ActivityView`): the current transfer as hero with a lime bar (indeterminate while hashing); other transfers and interrupted downloads below; history muted. A failed transfer's sheet has Show Drive, which opens the page where the update is confirmed again; there is no one-press retry, because every write is confirmed.
- **Settings** (`SettingsView`): About first, then the groups as before, with Clear Update History alone at the bottom.
- **Screenshots**: `IsotopeTests/ScreenSnapshotTests*.swift` renders every page and sheet from fixture data in light and dark when `TEST_RUNNER_ISOTOPE_SNAPSHOT_DIR` is set (skipped otherwise). No real drive, state folder or network is involved.

## 6. Edge cases & policies

| Case | Behavior |
|---|---|
| Drive unplugged mid-copy | Operation fails cleanly; `.part` file abandoned on drive is deleted on next connect |
| App quit mid-download | Resume data persisted; offered on relaunch |
| Checksum mismatch | Discard file, keep resume-less retry available, actionable error (F25) |
| Two drives need same ISO | Single download, two copies (F20) |
| Drive unplugged while an ISO waits for it | That update fails with "not connected"; the download stays cached (F83) |
| Mac short of space, or cache limit full | Downloads for a drive go one at a time; nothing fails that did not fail before (F83) |
| Custom source regex matches nothing | Test button and check status show "no match" with the fetched context snippet |
| Same entry assigned twice to one drive | Prevented at assignment time |
| Drive full even after reclaiming old ISO | Pre-flight fails with exact shortfall figure |
| Volume is not writable / read-only mount | Detected at pre-flight; surfaced clearly |

## 7. Testing

- **Unit (XCTest):** version parsing/comparison table tests; each provider against bundled fixture files (checksum files, GitHub API JSON, HTML listings, Fedora/Arch/Tails JSON); checksum-line parser formats; LRU cache eviction; free-space math; assignment reconciliation from a fake file listing.
- **Integration (manual script):** a `make`-style checklist against a real Ventoy stick covering PRD §7.
- **Network fixtures over live tests:** CI-safe; live endpoint verification is a separate developer script (`Scripts/verify-catalog.swift`) run when editing `catalog.json`.

## 8. Build plan (execution phases)

1. **Skeleton:** Xcode project, entitlements, data models, JSON persistence, AppStore, navigation shell.
2. **Catalog & providers:** provider protocol + 4 implementations + tests + `catalog.json` with verified URLs; CatalogView; CustomSourceSheet with Test.
3. **Drives:** DriveMonitor, registration/bookmarks, scan & reconcile, DriveDetailView.
4. **Pipeline:** DownloadManager (resume, hash, cache), UpdateEngine, ActivityView, notifications.
5. **Polish:** empty states, settings, history, edge-case passes, PRD §7 acceptance walkthrough.

Each phase compiles and is demoable on its own; Opus 5 agents execute phases sequentially with review between phases.

## 9. v1.1 addendum — flashing (implements PRD §8)

### Entitlements change
`com.apple.security.app-sandbox` is removed (raw device access is incompatible). Keep hardened-runtime-compatible code; keep bookmark code paths (harmless, no longer required). Downloads entitlement becomes unnecessary; plain file access suffices.

### Model changes (IsotopeCore — stays Foundation-only)
- `ManagedDrive.kind: DriveKind` (`ventoy` / `flashed`, default `ventoy` on decode for migration of existing drives.json).
- `ManagedDrive.hardwareID: HardwareID?` — struct of USB `vendorID`, `productID`, `serialNumber` (serial may be absent → fall back to vendor+product+capacity heuristic and mark identity "weak" in UI). Primary identity for flashed drives (PRD F27); Ventoy drives keep volume-UUID identity.
- Flashed drive invariant: exactly one `Assignment`; enforced at model level (helper) and in UI.
- Flash eligibility on `CatalogEntry`/`ProviderConfig`: `windowsManual` ⇒ not flashable (PRD F32).

### App-layer components
- **DeviceEnumerator** (app): lists candidate physical devices via DiskArbitration/IOKit — BSD name (`diskN`), whole-disk only, `deviceInternal == false`, removable/USB protocol, size, vendor/product/serial, current volume label(s). Also maps a `HardwareID` → currently attached `diskN`, and detects attach/detach (feeds DriveMonitor for flashed drives, which have no mounted-volume requirement).
- **FlashEngine** (actor, app): pipeline per PRD F29 —
  1. Safety gates (re-run at flash time, not just registration): external, removable, USB, not a disk macOS runs from (§32), attached, `deviceSize ≥ isoSize`. Typed `FlashError` per gate.
  2. Confirmation is collected by UI beforehand; engine asserts a fresh confirmation token.
  3. `diskutil unmountDisk force? no — plain unmountDisk` via `Process`, parse exit.
  4. Acquire fd: spawn `/usr/libexec/authopen -stdoutpipe -o <O_RDWR> /dev/rdiskN` style invocation — receive the file descriptor over the socketpair (SCM_RIGHTS). macOS shows the admin auth prompt. Wrap in `AuthopenClient` with a small C-shim-free Swift implementation (CMSG parsing via `recvmsg`).
  5. Stream-write cached ISO → fd in 4 MiB chunks aligned writes; hash while writing; progress (bytes, speed, ETA) → AppStore operations list (reuse `UpdateOperationState` phases; add `.flashing`, `.verifyingDevice`).
  6. Read-back verify (default on, `AppSettings.flashVerification`): reopen device read-only via authopen (or reuse fd if seekable — reopen is cleaner), read written byte count, SHA-256, compare to ISO hash.
  7. `diskutil eject` (or remount to read new volume UUID first: mount → read `volumeUUIDString` → record → optional eject per F23-style offer).
  8. Update `ManagedDrive` (new volumeUUID, `installed` version, `placedByApp: true`), append `HistoryEvent`, notify.
- **Failure handling**: device detached mid-write (write returns ENXIO/EIO) → clean fail, actionable message, drive marked "flash failed — reflash required" state (the stick is in an undefined state; staleness shows as such). Verify mismatch → same state + suggest retry/replace stick.
- **UI**: registration sheet gains kind picker; flashed-drive registration lists DeviceEnumerator candidates (name, size, label). Flashed `DriveDetailView`: single assignment, device info, "Flash update" (or "Flash now" when never flashed) → confirmation dialog naming device + size + "erases everything on it", then admin prompt appears during pipeline. Assignment picker filters non-flashable entries.
- **Testing**: safety-gate logic, HardwareID matching/fallback, flash-state machine with a fake device writer (protocol over the fd operations), chunk/hash math — all unit-testable without hardware or root. `AuthopenClient` gets a manual integration path only (documented in code); never invoked in tests.

### Explicitly not done
No auto-flash ever (PRD F30); no internal-disk override; no Windows flashing (F32); no persistent privilege (each flash re-prompts).

## 10. v1.6 addendum — exact Windows builds (implements PRD F46)

### Split, as usual, along the portability line
- **IsotopeCore — `WindowsImageReader`** owns the format and no I/O: `xmlResource(header:)` reads the 208-byte `WIMHEADER_V1_PACKED` and returns the (offset, size) of the XML resource; `decodeXML` handles UTF-16LE + BOM; `identity(xml:)` regex-extracts `<BUILD>`/`<SPBUILD>` (highest across images — a multi-edition ISO carries one `<IMAGE>` per edition) and `<EDITIONID>`s. The caller supplies bytes, which is what makes it testable from a synthetic 208-byte header instead of a 6 GB ISO, and portable to a Linux loop mount later.
- **App — `WindowsISOInspector`** is the platform glue: `hdiutil attach -readonly -nobrowse -noverify -noautoopen -plist`, locate `sources/install.{wim,esd,swm}` case-insensitively, two bounded reads, `hdiutil detach`. Reachable through `DriveProbe.windowsBuild`, so app tests answer it without a mount.

Refusals are structural, not stylistic: a non-WIM magic, a compressed XML resource (never seen in Microsoft's media, and this reader implements no decompressor), a resource larger than 16 MiB or an offset inside the header all return nil rather than a guess.

### Model
- `InstalledISO.build: String?` — the build the image on the drive recorded inside itself; `displayVersion` renders "25H2 (build 26200.6584)". Optional, so `drives.json` written before this loads unchanged.
- `Release.build: String?` replaces the stored `displayDetail`, which becomes computed. Structured because it is now compared, not just printed; a stale `release-cache.json` simply loses the detail until the next check.
- `Staleness.buildBehind`, with `needsUpdate == false` and `isCurrent == true`. The build comparison only runs once the release comparison came out level, only when both sides have a `.semantic` build, and (F70) only when the latest release carries a media revision (no served revision, e.g. Windows 11 26H2, means no build advisory) — feature release and build number remain different namespaces (F43).

### Scheduling
`refreshWindowsBuilds(driveID:)` runs after `scanAndReconcile` and after a placement. It filters to `kind == .windows` assignments with an installed file and no recorded build, skips any (assignment, file) already attempted (`AppStore.windowsBuildAttempts`), and does the mount in a detached utility-priority task. The write back to the drive re-checks that the file it read is still the installed one — an unplug or an update between mount and answer must not stamp a build onto a different ISO.

## 11. v1.6.1 addendum — discard after placement (implements PRD F47)

- **`ISOCache.discardIfUnused(key:)`** — removes the artifact from the index and deletes the file, refusing while `holds[key]` exists, and taking a parent archive with it when nothing else derives from it. Returns bytes reclaimed.
- **`DownloadManager.endUse(cacheKey:discard:)`** — release the hold, then (when asked) discard. Releasing is already the moment the file becomes deletable, so it is the natural place for the decision. The `ISOProviding` protocol carries the `discard` flag so `UpdateEngine` can be tested against a fake.
- **`UpdateEngine.queuedCacheKeys`** — a counted set of the cache keys the queue still has work for, incremented at `enqueue` (the key is derivable from the release before the operation runs) and decremented when each operation ends. `shouldDiscard` requires the count to be ≤ 1, which is what stops the first of two sticks from deleting the ISO the second is queued for.
- **`FlashEngine`** sets `flashed = true` only on the success path; the `defer` reads it when it fires, so a failed flash keeps its download.
- **`AppSettings.discardAfterPlacement`** defaults to `true`; `AppStore.discardsCacheAfterPlacement` exposes it to the two actors, which cannot touch the `@MainActor` store's properties directly.

`PlacedISO.reclaimedCacheBytes` carries the freed size back to the store for the history line, so the deletion is reported rather than merely done.

## 12. v1.7 addendum — media revisions and request coalescing (implements PRD F48–F50)

### Core
- **`WindowsMediaName`** — the release/revision pair out of a `ProductDisplayName` (`Windows 11 25H2__V2`, `Windows 10 22H2_v1` — the separator differs by product) and the revision out of a filename (`…_x64v2.iso` → 2, no suffix → 1, anything not Microsoft-shaped → nil). The release pattern deliberately uses a lookbehind rather than `\b`: an underscore is a word character, so `\b` would refuse to match `25H2__V2` at all.
- **`WindowsMediaCatalog`** — `url`, `productEditionID` (3813 / 2618, renumbered with a feature release, hence data), `language`, `profile`. Builds the request and reads the SKU response. Attached to `ProviderConfig.windowsManual` as `mediaCatalog`.
- **`Release.mediaRevision`**, `Release.displayRelease` ("25H2 v2"), `InstalledISO.mediaRevision` derived from the filename. `Staleness` compares revisions only after the releases come out level, and returns `.stale` — the build check that follows still yields `.buildBehind`.
- **`CoalescingHTTPClient`** — actor wrapping any `HTTPClient`; in-flight coalescing plus a 120 s success-only memory, keyed by (method, URL, headers). `VersionResolver(http:coalescing:)` wraps by default; provider tests that count requests pass `coalescing: false`.

### App
- **`WindowsDownloadResolver`** — the F49 attempt: session registration, SKU lookup, link request. The response is mined for an `http(s)` URL ending in `.iso` and a 64-hex sibling **by shape, not by key name**, because Microsoft has renamed those fields more than once and a hard-coded key fails silently the day it changes. A rejection payload contains neither and falls out as nil with no special-casing. A found link is then vetted by `resolution(in:catalog:)`: it must be `https` on a host that `WindowsMediaCatalog.allowsDownloadLink` accepts (the catalog's `downloadHosts`, else `defaultDownloadHosts`, matched exactly or as a dot-bounded subdomain), or it is passed over: `http` links are found only so the reason can say why one was not used, and only `https` on an allowed host is ever used. Every candidate is collected in a fixed order (object keys sorted, arrays in order) and the first allowed one is used, so a stray link beside a good one does no harm; only when none is allowed is the attempt `.declined`, naming the first refused link's host. `WindowsManualSheet` shows `.declined` and `.failed` under one heading ("The automatic download didn't work"), apart from Microsoft's refusal, and the manual steps stand; the user opens Microsoft's page from there, and nothing opens by itself. Settings' Test Now shows `.declined` under its own heading ("Microsoft's link was not used"), apart from "The attempt could not be made". An allowed link starts nothing by itself. `WindowsAutoDownloadFlow` moves the attempt to `.awaitingConfirmation`, and the sheet asks: it names the file, the drive (and the ISO it replaces, or that the installed one stays), and whether the download is verified (a SHA-256 came with the link) or unverified (F21). Only the explicit button, "Download and Place" or "Download Unverified and Place", calls `confirm`, which hands the link to `startResolvedWindowsDownload`; Cancel moves to `.cancelled`, and closing the sheet drops the flow, so neither enqueues anything. After confirmation the sheet repeats the verified or unverified state (`AutoAttempt.started(fileName:verified:)`); Activity shows no verification state. Only the first URL is vetted: redirects from the allowed host over TLS are followed as for any download, and with no ATS exception an `http` downgrade cannot load.
- **`AppStore.resolveWindowsDownload(for:)` / `startResolvedWindowsDownload(_:for:)`** — patches the resolved URL/name/checksum into the release and enqueues an ordinary update; nothing downstream is special-cased. `WindowsManualSheet` runs the attempt on appear, through `WindowsAutoDownloadFlow`, and shows one of its states: `notTried` (the setting is off, so nothing shows), `trying`, `awaitingConfirmation`, `started`, `cancelled`, `refused` or `failed`.
- **`AppSettings.attemptWindowsAutoDownload`** (default false); `CatalogService.check` resets the coalescing memory before a sweep.

### A concurrency note worth keeping
`UpdateEngine.shouldDiscard` (F47) reads the setting *before* releasing the operation's claim on a cache key. Awaiting the main actor between the release and the check let two drives finishing the same ISO both release, both resume, and both conclude they were last — deleting a file the other still wanted. Claims are also registered for the whole batch up front, because `beginOperation` suspends and the first operation could otherwise finish before the second was counted. Both were caught by a test that failed one run in three; the fix is ordering, not retries.

## 13. v1.7.1 addendum — observable settings, a visible attempt (implements PRD F51–F53)

`AppSettings` is now an `@Observable final class`. The macro instruments *stored* properties only, and every property here is computed over `UserDefaults`, so each one calls `access(keyPath:)` in its getter and `withMutation(keyPath:)` in its setter by hand — that is what makes a read inside a view body register a dependency. All of its readers are already on the main actor (`AppStore` is `@MainActor`; the two engines go through `AppStore.discardsCacheAfterPlacement`), so the reference type costs nothing in isolation.

`AppSettingsObservationTests` asserts the observation itself with `withObservationTracking`, not the storage — storage was never the part that broke.

`WindowsDownloadResolving` returns `WindowsDownloadAttempt` (`.resolved` / `.refused(String)` / `.failed(String)`) instead of an optional. The distinction is the feature: a refusal is Microsoft saying no and is expected, a failure is everything else, and an optional could express neither. `WindowsDownloadResolver.refusal(in:)` lifts `Errors[].Value` out of the payload so the UI quotes rather than paraphrases.

`AppStore.attemptWindowsDownload(entryID:channelID:)` is the seam Settings' Test button uses — no drive, no assignment, and no dependence on the setting being on.

## 14. v1.8 addendum — ISO sizes (implements PRD F60)

`DriveAccess.isoSizes(inFolder:)` reads `.fileSizeKey` from the same directory enumeration the listing walks, and `isoSizes(bookmark:isoFolder:)` wraps it in the security scope. It is exposed as its own `DriveProbe` member rather than by widening `listISOs` to return pairs: the existing seam — and every test that injects it — stays exactly as it was, and a probe that cannot read sizes reports none instead of failing.

`AppStore.isoSizes[driveID]` is written by `apply(_:to:)` alongside `unknownISOFiles`, so it is refreshed by every scan and dropped with the drive. `isoSize(fileName:on:)` is the single read the views use; `isoSizeText` in `DriveDetailView` renders " · 8.47 GB" or nothing at all.

## 15. v1.8.1 addendum — same-name replacement (implements PRD F61)

In `UpdateEngine.place`, `installedName` (what is on the drive), `oldName` (what is deleted afterwards — nil when it shares `finalName`) and `replacedURL` (what may be freed beforehand — nil only when the drive keeps old versions) are three separate derivations of one file. They were one, which is why a same-named replacement reported a shortfall equal to the size of the file it was replacing.

The early delete now targets `replacedURL`. Its input can be the drive's own file when the user picks it in Choose File…, so `write` first refuses a source that is `replacedURL` or the destination, by path and by file number. `oldName` still drives both the post-copy delete and F35's retained pin, which is what an existing test caught when the first attempt collapsed the two.

## 16. v1.9 addendum — main-thread cost during a copy (implements PRD F62)

- **`RegexCache`** (IsotopeCore) sits behind `PatternMatcher.init`: a lock-guarded `[pattern+caseInsensitive: NSRegularExpression]`, capped at 512 so the custom-source editor cannot grow it without bound. `NSRegularExpression` is immutable and safe to match on concurrently, so one compiled copy serves every caller. Failures are not cached — the editor compiles what the user is still typing. It exposes `compileCount`, which is what the tests assert: a pattern compiles once, and a second pass over a catalog compiles nothing. Timing assertions were tried first and were flaky the moment another test warmed the same pattern.
- **`AppStore.detectedISOsByDrive`** holds the F41 detection, written by `refreshDetectedISOs(driveID:)` from `apply(_:to:)`, from the two places that mutate `unknownISOFiles` directly, and for every drive when custom entries change. `detectedISOs(on:)` is now a dictionary read; `unrecognizedISOFiles(on:)` derives from it.
- **`ProgressThrottle`** (app) is a small reference type with a lock and a last-emitted timestamp, used by `UpdateEngine.place`, `FlashEngine.writeImage` and `FlashEngine.verifyDevice`. `shouldEmit(force:)` lets the final report through unconditionally.

## 17. v1.10 addendum — transfer summaries and manual-source cleanup (implements PRD F63/F64)

`TransferSummary` (app) formats rate, remaining time and byte counts; `ActivityView`, `OperationBadge` and `FlashOperationBadge` all read it, and `ActivityView`'s private `DateComponentsFormatter` moved into it. Each part returns nil rather than a placeholder, so a caller shows what is known and nothing else.

`UpdateEngine.executeManual` trashes its source after a successful `place`, gated on `AppStore.trashesManualSourceAfterPlacement`. `trashSource(_:volume:)` is static and path-based so it is testable without a drive: it compares resolved, standardised paths and refuses anything at or under the destination volume, then uses `FileManager.trashItem`. `PlacedISO.trashedSourceName` carries the fact back for the history line.

## 18. v1.11 addendum — honest transfer numbers (implements PRD F65–F67)

`ChunkedCopy.bypassCache(_:)` sets `F_NOCACHE` on both descriptors and is deliberately non-fatal: a descriptor that refuses means the numbers are optimistic again, not that the data is at risk. It is `@discardableResult` and tested against a real descriptor and a bogus one.

`ChunkedCopy.run` gained an optional `willSynchronize` callback, fired after the last write and before the flush; `UpdateEngine` uses it to move the operation to `.finishing`. The parameter is optional so the existing callers and their tests are untouched.

`TransferSummary.phaseAndPercent(_:fraction:)` renders "Copying to drive · 10%", used by both drive-row badges. Activity keeps its full-width bar and byte counts.

Worth keeping in mind for anything that writes to removable media: a write that returns quickly has not necessarily happened. `FlashEngine` was already honest, because a raw `/dev/rdiskN` write bypasses the cache by definition — which is why flash rates never showed this.

## 19. v1.13 addendum — mirror probing (implements PRD F73)

Split along the portability line, as usual. **IsotopeCore** owns the data and every decision: `MirrorRule` (on `CatalogEntry`, with an optional `Channel` override that replaces it, like `contentProbes`), `MirrorCandidates.candidates(for:rules:)`, `MirrorProbeRun.collect` (the concurrent probe and its deadlines, written against an injected per-URL closure so it is tested with fake timings), and `MirrorRanking.rank`, which turns results into an ordered URL list. `CatalogEntry` gained a hand-written `encode(to:)` so an entry without mirrors is written exactly as before.

The **app** supplies the measurement and the wiring. `MirrorProbing` is the seam `DownloadManager` takes in its initialiser; `URLSessionMirrorProber` is the default, with its own ephemeral session and a data task per candidate, so a server that ignores `Range` is cut off at the response rather than read. `ISORequest.alternateURLs` carries the candidates from `AppStore.mirrorAlternates` (used by both `UpdateEngine` and `FlashEngine`) and is deliberately outside `cacheKey`: the cache is keyed, and adopted, under the catalog URL whichever server delivered.

In `DownloadManager.download`, probing happens after the slot is acquired and only when there is no resume data. The probe is an unstructured task in `probeTasks`, so `cancel` and `pause` can stop it. `transferFromBestSource` walks the ranking; `finishTransfer` throws the private `FailOver` in place of an HTTP refusal, or of a transport failure at zero bytes, whenever another source remains — so the existing failure handling, resume bookkeeping included, only ever sees the last source's outcome. `DownloadStage.probing` maps to `UpdateOperationState.Phase.findingMirror`, which is pausable and draws an indeterminate bar. Resume data does not name its server, so `InterruptedDownload.startedFromURL` records the URL the transfer began from (written with the resume data, `suspendForQuit` included; optional, so older manifests load). A resume after relaunch restores it for the history line's "downloaded from <host>" and still skips probing; if that URL is no longer among the entry's candidates the host is shown anyway.

## 20. Test launch isolation

`IsotopeTests` is a hosted bundle, so `xcodebuild test` starts the real app. `LaunchEnvironment` (app target, no XCTest import) decides at launch from the process environment: when `XCTestConfigurationFilePath` or `XCTestBundlePath` is set, `IsotopeApp` builds the `AppStore` over a fresh `IsotopeTestRun-<UUID>` folder under the temporary directory (state and caches in separate subfolders), starts the pipeline over those cache locations, and skips the drive monitor, the periodic and launch catalog refresh (the network) and the notification-centre wiring. Without the variable it resolves to `~/Library/Application Support/Isotope/` and `~/Library/Caches/Isotope/` and the full launch sequence, as before. The value takes the environment dictionary and the temporary directory as parameters, so `LaunchEnvironmentTests` drive it with a fake environment and only compare paths; they never read or write the real folders.

Settings and notifications: `AppSettings` reads `UserDefaults.standard` at hosted launch (reads only; every write comes from a Settings control). No test writes to it: tests that change a setting build their store with `AppSettings(defaults: UserDefaults(suiteName: <unique name>)!)` and remove the suite afterwards, and the other tests only read the defaults. Under XCTest `AppStore.notifications` defaults to `RecordingNotificationService` rather than the real notification centre, because a hosted run has the real app's bundle identifier. The temporary run folder is small and left to the system's temporary-file cleanup.

## 21. v1.14 addendum — a flashed drive that changed is not offered a flash (implements PRD F74)

- **IsotopeCore — `VentoyLayout`** has two pure checks, either of which is enough. `looksLikeVentoy(volumeLabels:)` is a case- and whitespace-insensitive exact match on "Ventoy" or "VTOYEFI". `looksLikeVentoy(partitions:deviceSizeBytes:)` takes `[PartitionInfo]` (slice index, size, byte offset `startBytes`, DiskArbitration content type, optional name) and requires all of: slot 2 EFI-typed (`0xEF`, or the ESP GUID `C12A7328-F81F-11D2-BA4B-00A0C93EC93B`) and 32 MiB ±1 MiB; slot 1 a larger non-EFI partition; slot 2 starting at or at most 1 MiB after the end of slot 1; slot 2 ending within 4 MiB of the end of the device. A partition without an offset cannot match. Measured on disk images attached with `-nomount`: DiskArbitration gives the FAT data slice its volume name and `Mountable` true, and gives the 0xEF slice (and a GPT ESP) no name, no volume kind and `Mountable` false, whether or not a neighbour is mounted; IOKit's media entry carries the offset as `"Base"`. So the names alone do not see a real Ventoy stick, and size, type and slot alone also match real hybrid ISOs (Void's `-isohybrid-gpt-basdat` image has a 32 MiB 0xEF partition in slot 2, starting inside the ISO partition); the offset rules separate them. The tables of eight catalog ISOs (nine images) measured on 2026-12-04 are fixtures under `Fixtures/PartitionTables` with their provenance, and `VentoyLayoutFixtureTests` asserts that none matches, under either table, on sticks of several sizes.
- **`FlashDevice`** (app, new defaulted fields) holds `partitionLabels` (names DiskArbitration gives partitions, mounted or not), `partitions` (the `PartitionInfo` list) and `partitionsReadable`. `volumeNames` stays "mounted volumes", which F40 label matching and the content probe use; `allVolumeLabels` is the two together and `looksLikeVentoy` applies both checks. `DeviceEnumerator` lists slices from the IOKit media registry once per sweep, with each one's `Base`, and describes each slice of a whole disk only when that disk already passes the external, removable, USB, whole-disk and not-boot gates (`qualifiesForPartitionScan`), so internal APFS volumes and mounted disk images are not queried. `partitionScan(wholeDisk:slices:wholeDiskBusy:)` is the pure part. A scan is complete only when the whole disk has *settled* and every partition can be judged. `wholeDiskBusy` is `IOServiceGetBusyState` of the whole-disk media (if unreadable, assumed busy): measured on disk images it is 1–2 for a few milliseconds while the partitions are probed and published (a disk read in that window can be missing slices, the EFI one included), 0 afterwards, also while a volume on it is mounted, and an empty GPT is idle with its scheme and no slices. `settledSnapshot` reads the whole disks, then the slices, then the whole disks again, and a disk counts as idle only if it was idle both times and is the same media (registry entry ID) both times, so a slice published between the listing and a later busy read cannot leave a stale, idle-looking scan. A failed listing (`nil`), a slice without a description, offset, size or content type also make it incomplete; a described slice with no name does not.
- **`FlashDeviceDescription`** (`volumeLabels`, `partitions`, `partitionsReadable`, `hardwareID`, all defaulted; `registryID` since §34) and **`FlashGateFailure.ventoyLayout` / `.partitionsUnreadable`**: `FlashSafetyGate.evaluate` refuses a Ventoy layout (labels or structure) and then an unreadable partition table, after the boot, attached, whole-disk, external, removable and USB gates and before the size gate. `isEligibleForRegistration` evaluates without any of that, so a Ventoy stick stays in `attachedDevices`; filtering it out would make a registered flashed drive that turned into a Ventoy drive read as "not connected", with no explanation. `DeviceEnumerator.gateDescription()` carries all three, so `FlashEngine`'s write-time re-check (`io.describe`, evaluated by `checkDevice` before the download, again before `unmountDisk`, and a third time after `openForWriting` returns and before the first write) sees what a fresh enumeration finds, and `registerFlashedDrive` refuses such a stick.
- **`AppStore.flashOfferHold(for:)`** (`FlashOfferHold`: `ventoyLayout` or `contentsChanged`) is derived, never stored. `ventoyLayout` is the attached device showing either signal, or a retained Ventoy issue (`driveIssues`, case `DriveIssue.ventoyLayout`, in memory only), which stays until `reconcileFlashedContents` gets a complete scan (`scanComplete`) that finds something that is not Ventoy, named or not, so a sweep with no labels, an empty device or a partial scan cannot demote it to a hold Change Image can answer. `contentsChanged` is the visible F40 issue with an installed image recorded. `reconcileFlashedContents` raises a non-Ventoy warning only when something is installed, so the banner and the hold are the same state. `flashPlan` carries the hold in `FlashPlan.hold` (`canFlash` needs both `gateFailure` and `hold` nil), `startFlash` re-evaluates it for catalog flashes and returns the reason when it refuses (the engine re-checks the Ventoy layout and the unreadable table in every `checkDevice`, and the store's hold at step 3 through `flashOfferWithdrawnReason`, which ignores the in-flight suppression; the contents hold itself depends on store state), `announceUpdates` skips held drives, and `FlashedDriveDetailView` swaps "Update available" for "Contents changed", disables the button and says why. A local-file flash is the user naming the file and the device, so the contents hold does not apply to it, but the identity checks do (see below).
- **`reconcileFlashedContents`** checks the Ventoy layout (mounted names, unmounted names, structure) before label and probe evidence and records it as `DriveIssue.ventoyLayout(label:expected:)` (its own case, in memory only, not a flag parsed out of the text), whose `label` carries `VentoyLayout.structuralDescription` when only the structure gave it away. A retained Ventoy issue is lifted only by a scan that was complete (`scanComplete`) and either saw a label or partition that is not Ventoy or `scanned` the whole device and found it blank (the scan lists no partitions and the whole disk was idle, whatever scheme it reports: an empty GPT reports its scheme with no slices); one it cannot rule out is returned unchanged before any label or probe evidence is looked at. While Isotope is writing, verifying or finishing a flash on the drive (`flashContentsAreBeingWritten`) the whole reconcile is skipped, so the mount its own `remount` provokes is not recorded as a stick re-imaged elsewhere; the download phase is not skipped, since the step-3 check needs it. **`setFlashedAssignment`** is the user's answer: the same image again drops the stale record and the warning; another image replaces the record, clears a non-Ventoy warning and calls `recheckFlashedContents`. Neither lifts a Ventoy hold.
- **`DataStickLayout`** (IsotopeCore) finds a FAT, exFAT, NTFS, HFS+ or APFS partition larger than half the device that ends within 144 MiB of its end. `reconcileFlashedContents` uses it only for an entry with neither a label pattern nor a content probe, and only on a complete scan, to raise `DriveIssue.contentsChanged`. A complete scan of any other layout, or of a blank device, takes the issue back.
- **`DriveMonitor`**: the sweep is `applyDevices(_:)` (the list injected; `deviceSource` replaces the enumeration in tests). `volumeDidMount` re-runs it when any flashed drive is registered. A newly attached flashed drive's update announcement waits until the device has a mounted volume or shows a Ventoy layout, and until its scan is complete (partition names that appear before the mount do not count: the label check can only use a mounted name). For a stick that mounts nothing, `labelGracePeriod` (5 s) ends the wait, and the timer first re-reads the device and reconciles it, then announces only if it is still waiting and the scan is complete (an incomplete one is given up to `labelGraceExtensions` more periods and then moved to `unannounced`, which every later sweep that finds the scan complete resolves, whether or not anything is mounted, and detaching clears), because a notice that has been posted cannot be taken back and `lastAnnouncedUpdates` would then swallow the right answer.
- Nothing is persisted, so `drives.json`, `history.json`, `custom-sources.json` and `release-cache.json` are unchanged.
- **The confirmed stick is the stick written.** `FlashRequest` carries `expectedHardwareID` and `expectedSizeBytes` (both required) from the confirmed plan; `startFlash` (through `flashStartRefusal`, which has no side effects) refuses unless `attachedDevice(for:)` is still at the plan's BSD name with the plan's hardware ID. `startLocalFlash` asks the same question before it registers anything, throws `LocalFileError.refused(reason)` so the sheet shows why, and unregisters a drive it registered if the start is refused after all. `HardwareID.confirmsSameDevice` is stricter than the tracking match: a confirmed identity that had a serial needs the same serial back, and only one without a serial falls back to model and capacity. In `FlashEngine`, `checkDevice` (a fresh `io.describe`, the identity comparison with `HardwareID.confirmsSameDevice`, then the gate) runs at step 1, at step 3 together with the contents hold re-check (`flashOfferWithdrawnReason`, which ignores the "flash in flight" suppression because a warning that appears after the confirmation is the point), and once more after `openForWriting` returns and before the first write; a mismatch there calls `handle.abort()` and throws `FlashError.deviceChanged` (or `deviceReconnected`, §34); any other refusal at that point (a transient unreadable partition table) also aborts and then asks `io.remount` to put the same stick back as it was found, and so does a failed or cancelled `openForWriting`; before either remount a fresh `describe` must still show the confirmed stick (`confirmsSameDevice`), so a swapped or vanished stick is never remounted. A stick that reports no identity is not taken for the confirmed one. Physically swapping sticks mid-flash is covered by tests with fake IO only.

## 22. Brand redesign (2026, implements PRD F75)

The [2026 redesign proposal](redesign-2026.md) and its [clickable prototype](prototype/index.html) were the steer; §5 describes what shipped. The architecture, the on-disk formats and every safety gate are unchanged: the redesign moved controls between pages and sheets, it did not change what they do.

## 23. Reading the Ventoy version (implements PRD F76)

The first design mounted VTOYEFI read-only as the user. It failed on a real stick: its device nodes are `root:operator` `rw-r-----`, so the plain-user FSKit mount got "Permission denied", and `diskutil mount` refuses the MBR 0xEF partition of Ventoy's default layout. (Disk images passed only because `hdiutil` nodes belong to the user.) Nothing is mounted now: the partition is read raw through `authopen`, so there is nothing to unmount or clean up. The read is on demand, so none starts by itself.

**IsotopeCore** owns every decision and the format, Foundation only, tested without hardware.
- `VentoyVersion` parses dot-separated decimal components and compares them numerically (1.1.9 < 1.1.14 < 1.1.18; missing trailing components are zero); `parse(grubConfig:)` takes the first uncommented `[set ]VENTOY_VERSION="…"` line, tolerating whitespace and CRLF. `needsSecureBootCANotice` is `< 1.1.14`, and `secureBootNotice` is the notice text, which says only what Ventoy's release notes say. `VentoyVersionReading` is `.known` or `.unknown(reason)`; an unknown reading never warns. `notice(trackedEntryIDs:)` decides what the drive's page shows (`VentoyNotice`: kind, title, message): the 1.1.14 notice, the 1.1.19 line for a drive that tracks `ubuntu-server` or `nixos`, one callout with both, or nothing.
- `VentoyEFIPartitionRule.refusal(for:)` decides whether a partition may be opened, from a plain-data `VentoyEFIPartitionCandidate` (partition 1 is the data volume, partition 2 is on the same whole disk, 16-64 MB, type 0xEF or GPT EFI, named VTOYEFI when named, and the disk passes `FlashSafetyGate.isEligibleForRegistration`).
- `FATVolume` reads a FAT12, FAT16 or FAT32 volume through a `FATByteReader` closure (`(offset, length) -> Data?`): boot sector, FAT, fixed or chained root directory, subdirectories and a file's cluster chain, 8.3 names (long-name entries are skipped). Everything in the image is untrusted: each field is range-checked; the FAT must cover every cluster; cluster chains carry a visited set and a length bound, so a loop, a bad-cluster marker, an out-of-range cluster or a chain shorter than the file's size returns nil; directory scans stop at 16 384 entries; a file over 1 MiB or of size 0 is refused; the volume may not claim more sectors than its partition has. `VentoyEFIImage.version(read:sizeLimit:)` walks `grub` → `grub.cfg`, requires a boot-sector label of VTOYEFI when there is one, and reads the file in runs of at most 64 KB until the version line has been seen (about 80 KB into Ventoy's file).
- `AlignedBlockReader` is the only thing between the parser and the device: it widens every request to 4096-byte blocks (a multiple of 512- and 4096-byte sectors), asks for each missing run once and caches it, refuses anything at or past the partition's end, and enforces a hard total budget (1 MB) however the parser behaves.

**The app** supplies the DiskArbitration description, the privileged open and the wiring. `AuthopenClient.openReadOnly(devicePath:)` takes no flags (it passes `readOnlyFlags`, `O_RDONLY`) and then checks the received descriptor's access mode with `F_GETFL`. `VentoyPartitionOpening.openReadOnly(partitionBSDName:)` has no access-mode parameter either, accepts only a name shaped `diskNsM`, and returns a handle that can only `pread`. `VentoyVersionReader.readVersion` is: describe the volume's disk (`VentoyDiskInspecting`; fake in tests) → registered volume UUID matches → partition rule → open (the prompt) → describe again and compare (`isSameDevice`) → read and parse → close → describe again and compare → `.known` or `.unknown(reason)`. It is blocking and runs on its own concurrent queue (one stick's prompt never holds another stick's check), never on the main actor or the cooperative pool.

**The store** (`AppStore+VentoyVersion`) keeps `ventoyVersions`, `ventoyChecks`, `ventoyReadHolds` and `admittedOperations` in memory. `ventoyCheckBlocker(for:)` is the single source for whether the button is enabled: Ventoy kind, volume attached, no check or hold already running, no update, copy or flash in flight on the drive, no flash on the same physical disk (any flash, when the device list cannot say which disk is the drive's), and no admitted operation on its way. Delete and a Ventoy drive's eject are synchronous on the main actor, so neither can be running when a check starts; a flashed registration's eject hands `diskutil eject` to a detached task that may still be finishing, and ejecting under an open read-only descriptor only makes the read fail. A result is recorded only if its token is still current and the drive is still connected at the same URL; an unplug, replug or unregister drops it, and if an update started while the prompt was open the result is recorded as unknown rather than shown. Under XCTest the reader is `DisabledVentoyVersionReader`.

**The hold.** While Isotope reads partition 2, nothing may start on that physical disk, so the disk is reserved **before** anything privileged runs and kept until the reader returns. Pressing the button, on the main actor, records a `VentoyReadHold` (drive, the whole disk and the stick's USB identity when the device list knows them) under the check's token. The reader then describes the disk, accepts the partition, and calls `VentoyReadGate.begin(disk)` with its own fresh description of the disk (BSD name, USB identity, capacity), which hops to the main actor to record that on the hold and to re-check that the drive is still connected and idle, that no flash runs on the disk, that nothing is being admitted on it and that no other read holds it. Only then does it launch `authopen`, which shows the administrator prompt, hands over the descriptor, and is followed by the read and the close. The store releases the hold when the reader returns, which is after the descriptor is closed and the disk described again, on every path: success, a cancelled prompt, an `authopen` failure, a swapped or garbage partition, a failed read and a refused `begin` (in which case no prompt is ever shown).

The hold is **not** released by an unplug, unmount or unregister. Those forget the check and its result (`pruneVentoyVersions`), but the reader may still be at the prompt or reading, and a remount or replug must not let a write start next to its descriptor. Whether something is the held stick (`holdCovers`) is decided conservatively but not carelessly. A registration is held if it is the check's own drive. Otherwise: when both disks are named and the held one is still attached, **by BSD name alone**, so an identical stick on another disk is not held (`HardwareID.matches` alone would call any same-model stick without a serial the same one, and cheap sticks share serials). The held stick counts as gone when its BSD name is missing from the device list, when it has ever dropped out of it (remembered on the hold, so another stick that later takes the name does not bring it back), or, if it can be told apart, when the device at that name is no longer it. Only then, which is what an unplug or replug looks like, is the stick recognised by a **strong identity**: serial present on both sides and equal, same vendor and product, same capacity. A target that cannot be named at all counts only on that strong match, or, when the reader could not establish the held stick's identity, because it cannot be told apart (fail closed); a clearly different attached disk is still not held then, and a replug of an identity-less stick under a new name is the one case this does not recognise. When several attached sticks match one flashed registration (identical models without a serial), `attachedDevice(for:)` takes the first match. The flash plan, eject, the monitor and the Ventoy checks all use that one resolver, so they agree on which disk a drive is. Where the drive was last seen does not decide it: a flash of the second identical stick is refused, and a hold on the first match also holds the registration. The check button and `begin` also compare against the disks the flashes in flight are actually writing to (`flashTargetDisks`, set from the request's `bsdName`), so a read can never start on a disk with a flash in flight, whatever a registration thinks; `begin` checks both the disk the device list gives for the drive and the disk the reader actually found, because the list can lag behind. The identity recorded on the hold is the reader's own description, passed to `begin`; failing that, the device list's entry for the name the reader found; the identity taken at the button counts only if the reader found that same disk, and an entry under another name is never used. The only way out of an orphaned hold is to answer or cancel the prompt, which is why the reason text points at it, and the read-only path gives up on a prompt that is left alone: `AuthopenClient.openReadOnly` polls the socket for up to three minutes, then stops `authopen` (`SIGTERM`, a wait of at most five seconds, then `SIGKILL`, so waiting for it to exit cannot block for good) and throws `timedOut`, the reader returns "unknown", and the hold is released. The flash path has no timeout and is unchanged. A prompt left open on a present stick therefore blocks writes to that one stick, and to one that takes over its disk name (`authopen` opens by name), for at most three minutes unless it is cancelled earlier. The "contents changed" warning (F40) and the flash hold it causes are hidden only by a real operation (`isBusyWithOperations`), never by a read. While held, `hasOperationsInFlight` is true for the covered registrations, which closes Eject, Delete, Copy, local flash, Unregister and the buttons that use them, and a resume offer is disabled with the reason as help. The flash confirmation sheet stays open and shows "Not started: …" if its flash is refused. The busy reason reads "Isotope is checking this drive's Ventoy version. Finish or cancel the password prompt first".

**Independent probes.** Each check runs on a concurrent queue, so one stick's check never waits behind another stick's prompt; the gate refuses two reads of one disk.

**Admission.** The other half of the race is an operation that has passed its start check but is not yet marked in flight, because the engine does that after an asynchronous hand-over. `admitStart(operationID:driveID:wholeDisk:hardwareID:)` therefore does the hold check and records an `OperationAdmission` in one synchronous main-actor step; `startUpdates`, `placeManualISO`, `startResolvedWindowsDownload`, `resumeInterruptedDownload`, `copyLocalFile` and `startFlash` all go through it before the hand-over, and a refusal is recorded in Activity ("Not started: …"; a resume offer stays offered, a local copy throws `busy`, the Windows download sheet keeps its confirmation open and says it was not started). `startFlash` runs every F74 check first (`flashStartRefusal`: the plan's gate failure and hold, the current `flashOfferHold`, the confirmed identity) and admits last, with nothing in between that can suspend; the request carries the confirmed identity and size for the engine's own checks. A local flash is checked before its flashed registration is created, and if `startFlash` still refuses, the registration made in that same step is dropped with `forgetDrive`, not `unregisterDrive`, which would refuse while the hold is what caused the refusal. Unregister is refused while something is admitted for the drive, as it is while something is in flight. The check button and `begin` refuse while any admission is pending on the drive or disk. Because a hold and an admission exclude each other at the moment either is created, the engine's `beginOperation` and `beginFlashOperation` never have to re-check the hold. The marker is cleared when the engine marks the operation in flight, and by `launchAdmitted`, which releases it in a `defer` when the hand-over ends however it ends, and at once when there is nothing to hand to. **There is no timeout.** A marker that somehow leaked could therefore only keep a read from starting, never let a write start next to one; it clears only on relaunch. A test hook (`operationHandOff`) replaces the engine's enqueue so a hand-over can be held half way.

**Tests.** IsotopeCore: a FAT12/16/32 image builder (Ventoy's own geometry: 32 MiB, 512-byte clusters, 512 root entries; scattered chains, long-name entries, deleted entries) with malformed-image and randomly-corrupted-image tests, and `vtoyefi-1.1.18.extents`, the 125 KB of Ventoy 1.1.18's real VTOYEFI image the parser reads (the test fails if the parser asks for anything outside it). App layer: fakes for the partition lookup and the open, and a staged reader that stands in for the prompt, the descriptor and the close (eject, delete, copy, update and flash are refused through all three, through a second registration of the same disk too, and allowed again afterwards), every failure path (cancelled prompt, authopen failure, swapped, garbage and failing reads, a refused `begin`) releasing the hold, unplug, remount and unregister during the prompt leaving the hold in place (a flash to the replugged stick is refused until the prompt is cancelled), a second stick's check running and finishing while the first stick's prompt is orphaned, and admission markers cleared by the engine and by the end of the hand-over, however long it took; the reader refuses a wrong-disk, wrong-size, wrong-type or wrong-volume partition without opening it, never reads when the drive changed during the prompt, keeps its reads aligned and under the cap, and closes the descriptor on every path; `AuthopenClient.readOnlyFlags` is exactly `O_RDONLY`, a writable descriptor is not accepted as read-only, and a source tripwire checks the read path names no write mode. `authopen` itself and the real prompt are exercised only by hand.

## 24. Unreadable drives (implements PRD F77)

`FolderReadFailure.message(for:)` (IsotopeCore, pure) builds the text of `DriveIssue.unreadable` in `scanAndReconcile`. It walks the error's `NSUnderlyingErrorKey` chain, at most eight deep, looking for a permission code in the Cocoa or POSIX domain.

## 25. Add and update (implements PRD F78, F79)

`Staleness.needsUpdate` still means "Isotope can act on this", which plans rely on. The split is made where it is counted: `AppStore.pendingWork(on:)` sorts those assignments by whether anything is recorded as installed into `PendingWork` (IsotopeCore: updates, additions, first flashes), which also words the summaries and verbs. `DriveStatus.pending(PendingWork)` carries it to the dot and the pages, and `UpdatePlanItem.isAddition` to the confirmation. Whether a finished operation was an addition is read when it begins (`UpdateOperationState.isAddition`), because placing the file fills `installed`. `OperationActions` is the one view of Pause/Resume and Cancel, used by Activity, the assignment sheet and the row's context menu.

## 26. Update notices (implements PRD F80)

`UpdateAnnouncement.unannounced(on:releases:)` (IsotopeCore) decides from the drive's record what is new; `ManagedDrive.announcedReleases` holds what was handed over, keyed `entry#channel@version[#mediaRevision]` on the drive rather than the assignment, so re-adding an assignment does not repeat a notice. A nil media revision is read as unknown, never as a different issue; the first revision seen for a version announced without one is recorded without a notice (`quietBaselines`), and a release older than one already told for that channel on that drive is quiet. The app adds the conditions only it knows: notifications on, no drive issue or flash hold, a catalog entry that still exists, no operation on that assignment, and a channel checked successfully in this run. A plugged-in drive with a cached release younger than `AppStore.releaseCacheMaxAge` also passes without a check, because its mount skips one and the connect notice would otherwise be lost. A drive, connected or not, that shares a channel with a drive whose mount check is running is skipped while that channel is checking, and may be told only after the next catalog check. `NotificationPosting.postDriveUpdates` returns true only when the system accepted the request, and `AppStore.announcementsInFlight` covers the gap until the record is written. `refreshCatalog` ends with `announceAfterCatalogCheck`; connected drives go through `DriveMonitor`, which rescans a Ventoy drive unless a copy to it is running, and leaves a drive still mounting or waiting for labels to its own sequence. A flashed stick's contents warning is in memory only, so after a relaunch an unplugged stick is judged by its record.

## 27. The registration check (implements PRD F81)

`VentoyLayout.presence(in:)` (IsotopeCore) is the three-way decision over `VentoyEvidence`; nil evidence means the device is not listed, and `presence(across:)` answers unknown when devices sharing the volume UUID disagree. A positive signal wins even on a partial scan; "not found" requires a complete partition list with offsets. `AppStore.ventoyCheck(forVolumeAt:)` shares `registerDrive`'s refusals, so nobody is warned about a volume that could not be registered anyway, and registers nothing. `RegisterDriveSheet` refreshes the device list, asks, and either registers or shows the warning; Register Anyway has no default key and checks again: it passes the warning only for the volume UUID it was about.


## 28. The download server (implements PRD F82)

`TransferProgress.serverHost` is filled from the transfer task's current request, so it follows redirects and is known for a transfer resumed after a relaunch. `UpdateOperationState.downloadServer` hides it outside an unpaused download, and pausing or resuming forgets it until bytes arrive. The sheet shows it on its own line; rows do not, to keep their width. The history line still names the mirror the transfer started from.

## 29. Downloading ahead of the drive (implements PRD F83)

**Two stages.** `UpdateEngine` runs one task per operation. The operations of one drive meet at two places. The *admission queue* decides when a download may start. The *drive's turn* is a first-in, first-out lock per drive, joined when the ISO is ready, so a slow or paused download never blocks a finished one. `end(_:)` is the only place that gives back an operation's claim, admission and turn. It runs after `finishOperation`, so the next operation's snapshot already has the file just installed, and it does not suspend.

**A fresh look at the drive.** `openDrive` runs twice: once before the download as a check, and once inside the turn, whose snapshot is the one that is used. Connection, bookmark, read-only state, ISO folder and installed file name may all have changed. The security scope is held only inside the turn.

**What may be deleted.** A fresh installed name is not a confirmed one: a rescan during the download can record a file the user copied by hand. `UpdateRequest` therefore carries the plan's `installedFileName` and `replacesFileName`. `Replacement` is the one guard over the drive's files. It allows a deletion only if the installed name in the turn equals `replacesFileName`, the ISO folder is still the confirmed one, the drive replaces, and no other assignment holds the file. For a file that already has the new name it answers *never* (a pinned assignment holds it, or it is the ISO installed at confirmation and the drive keeps old versions now or kept them then), *allowed* (it is the ISO installed at confirmation and the drive replaces, or every other assignment that holds it holds the same ISO, as two channels can resolve to one, or exactly the one the confirmation named) or *only an own copy* (Isotope wrote it from the same download: same cache key, size and date). `mayTake` applies that before the download, at the start of the turn and, from a new snapshot, right before the rename. The holder the confirmation named is `UpdateRequest.replacesHeld`, the assignment's id with its whole `InstalledISO`, so another file it has recorded since is not covered. The same ISO means placed by Isotope, the version of that channel's release, and the same cache key; that needs nothing from `writtenFiles`, which a relaunch empties. A resume carries no holder, because `ResumeCheck` asks again when there is one. Names compare without regard to case, as on exFAT. Both names are stored in `InterruptedDownload` as optional fields, with the rest of the confirmation (F86, §4.4).

**One old ISO, several assignments.** `Replacement` never deletes a file that another assignment holds, so of several that share an old ISO the last one to be updated deletes it. It is not deleted early to make room either (F18). `SharedISO` names the other holders, in the confirmation and in the out-of-room message.

**No second start.** `AppStore.isUpdating` covers an active operation and one that is admitted but not begun, for which `OperationAdmission` carries the assignment. `updatePlanForAllStale`, `startUpdates` and Resume all ask it.

**Changed meanwhile.** `refuseIfWithdrawn` stops an update whose assignment is gone or pinned, each time the drive is opened and after the copy. Reading the volume can take seconds, so the record is read once more right before the early deletion of F18; if that deletion is no longer allowed, `DriveRecordChanged` starts the pre-flight again. That read also asks again whether the new name may be taken. After the deletion the finished copy is never thrown away: if its name was taken meanwhile, it goes beside that file as “name (2).iso”. `PlacedISO.isoFolder` says where it went, and the store records nothing for an ISO outside the drive's current folder. `deletedForRoom` lets a failed copy say that the old ISO is gone. A folder changed during the copy only changes where the final rename goes, which is on the same volume. The record is not locked while a file is deleted, so a change within those milliseconds comes too late.

**Cancel and the early deletion.** The main actor decides which of the two comes first. `beginMakingRoom` sets `UpdateOperationState.isMakingRoom`, or refuses if `isCancelling` is set, and from then on `cancelOperation` does nothing. The engine asks for it before it reads the record the last time, looks at its own cancellation flag once more right before the deletion, and calls `stopMakingRoom` if nothing was deleted after all. `UpdateEngine.cancel` also ignores an operation that is in `deletedForRoom`. `recordReconcileHistory` leaves out an assignment whose operation is making room, because the phase is still not *copying* at the moment the file goes. Quitting the app is not a Cancel: it ends a running copy. `beginMakingRoom` refuses once `AppStore.isQuitting` is set, and `isStoppedByQuitting` then gives the history the real reason.

**Cancel and the rename.** With room for both ISOs, the same question comes up once more at the end: `beginPlacing` sets `isPlacing`, or refuses if `isCancelling` is set, right after the copy and before the engine reads the record for the last time. If it refuses, the partial file is deleted, after the check that the volume is still the same one, and the old ISO stays. An early deletion overrides it, because that copy has to finish. It is a flag of its own, so that `copiesThatMustFinish` and the question at quit are only about drives that would be left with neither ISO. `beginPlacing` does not look at `isQuitting`: a quit in that moment neither asks nor stops the placing.

**The largest file.** `VolumeInfo.maximumFileBytes` is `volumeMaximumFileSize`: 4 294 967 295 on a FAT32 disk image and `Int64.max` on an exFAT one (measured). `refuseIfTooLarge` compares it with the release's size before the download, unless that is the size of an archive, and with the real size in the pre-flight, before the free space is judged. A limit that is missing or not positive is no limit. FAT32 is named only if the volume's format description says so, because FAT16 has a limit too.

**The final name.** `DriveWriting.move` gives the `.part` file its name. If a file of that name may be replaced, that is one `rename(2)`; the checks before it are the same. A failure normally leaves the old file as it was, but not always on FAT: macOS removes the old directory entry first there, so an I/O error in between loses it. After a failure the engine therefore looks with `lstat`. If the old file is gone, this is treated like a failure after an early deletion, and the records of that file are cleared. If it can't tell, it reports a disconnection. Measured on FAT32 and exFAT disk images: it replaces a file whose name differs only in case too, and the new spelling stays. With the old ISO gone, a failed rename is `UpdateError.notNamed`, and the complete copy stays under its partial name until the next clean-up.

**Names and paths that are too long.** Before anything is deleted, `write` refuses a name whose `.part` form has more than 255 UTF-16 units, and a folder in which `lstat` of the `.part` path says `ENAMETOOLONG`. `lstat` is asked instead of counting to 1024, because macOS counts the target of a symbolic link in the path too. Measured on exFAT, FAT32 and APFS disk images: a path of 1023 bytes can be created and renamed and one of 1024 can't, and `lstat` says so each time. A folder chosen during the copy has to pass the same check, or the ISO goes to the folder it was copied to. `ChunkedCopy` creates the partial file with `open`. `FileManager.createFile` first writes a file with a longer name of its own, so with a short name it failed at up to 18 bytes below the limit (measured).

**One file or two.** `DriveUpdateSnapshot.sameFile` ignores case. That is right for what protects a file, but not for what may be overwritten on a case-sensitive volume. So `Overwriting.allowed` carries the recorded names of the confirmed files, and `mayTake` wants the file in the new ISO's place to be one of them by volume and file number. Measured on disk images: on exFAT and FAT32, `Old.iso` and `old.iso` give the same number, and on case-sensitive APFS two files give two. On such a volume an old ISO whose name differs only in case is not deleted after the update; it stays as an untracked file.

**Short of room.** Copies go in the order the downloads finish, so an ISO can come up before the update that would free its space. Its pre-flight then throws `ShortOfRoom`, which `waitForRoom` turns into a wait if an operation confirmed earlier on that drive is unfinished. When any operation on the drive ends, the waiting ones go to the front of the turn queue in confirmation order and repeat the pre-flight. The earliest unfinished operation never waits this way, and it is never held in the admission queue either (first come, first served per drive, numbered in the same actor step), so there is no cycle. Each retry is caused by an operation ending, so there is no spinning.

**Admission.** `DownloadAhead.mayStart` (IsotopeCore, pure) lets a drive's first operation start always, whatever its size, so running out of room can only cost the head start and nothing can deadlock. Another one starts early only if every admitted ISO that is not placed yet, on all drives, plus this one, fits both the cache limit and the Mac's free space less 2 GB. A finished download counts against the cache limit only. A running one counts in full against the free space, although part of it is already written: too cautious, never too bold. A zip counts eleven times its size (itself plus an assumed tenfold ISO, because no source publishes the unpacked size). One drive never downloads the same file for two operations at once, so Pause and Cancel act on one of them. The queue is reviewed when an operation is queued, has its ISO, or ends, and when a size is learnt; a changed cache limit is noticed at the next review.

**Sizes.** 81 of the catalog's 104 channels resolve from a checksum file or a page that gives no size, and an unknown size never goes ahead. Once an operation has to wait, `DownloadHeadroom.remoteSize` therefore asks for the missing sizes with one HEAD request each. It uses `headOnly`, not `head`, whose fallback for a refused HEAD is a ranged GET: a server that ignores the range would send the whole ISO into memory. The answer is used for this decision only; the download, its mirror ranking and its size check do not see it. An HTML answer, a refusal or a `Content-Range` without a total leaves the size unknown.

**What it does not see.** Flashes are not in the budget. A flash that is downloading reduces the free space as it goes, but its remaining bytes are not reserved.

**Limit on transfers.** Still `DownloadManager`'s slots alone (F19). An admitted operation without a slot stays "Queued". A slot that ends while more run than a lowered limit allows is dropped, not handed on.

**Holds.** `ISOCache.adopt(holds:)` and `holdHit` take the hold in the same actor step that stores or finds the file. Before, it was taken after a hop back, and with more ISOs held than the limit allows, another operation's `release` could evict the file in between. A shared download is adopted with one hold, and the run tops it up to one per caller immediately before it returns. An archive is held while it is unpacked. The F47 claims are now keyed by operation and compare the download's own key; the old comparison used the unpacked ISO's key, which no claim ever has, so an archive shared by two drives could be deleted too early.

**Quit.** `suspendForQuit` parks transfers, which frees slots. From then on no slot is granted, and a mirror probe that is running is stopped before it can start a transfer. Before that, `UpdateEngine.stopGrantingTurns` ends the granting of turns, so no waiting copy starts; one already running is left alone.

**Quitting while a copy must finish.** `applicationShouldTerminate` asks while `copiesThatMustFinish` (active and making room) is not empty, and looks again after the answer, because the main actor goes on while the alert is open. It sets `isQuitting` in the same step that lets the quit go on, so no early deletion can begin in the seconds `prepareForQuit` takes. Quit When Done answers `.terminateCancel` and looks every half second. It remembers which of the copies it was asked about it has seen completed or cancelled. One that is neither among those nor active has failed, or its row was cleared before its end was seen; the quit is then called off. It quits when all of them have ended and no operation has its turn on a drive (`UpdateEngine.isUsingADrive`) or is flashing. It goes on looking after it has asked AppKit to quit: a quit that goes through cancels the wait in `applicationShouldTerminate`, and one that AppKit ignores, because a sheet opened just before, is asked for again. `stopGrantingTurns` is not called before that, because it can't be undone and the user can still choose Cancel.

Measured in a small AppKit app whose `.terminateLater` is answered from a main-actor task:

| `NSApp.terminate` called from | Result |
|---|---|
| a main-actor task, directly | hangs: the delegate is asked, and the task that answers never runs |
| `DispatchQueue.main.async` | hangs the same way |
| `RunLoop.main.perform` | quits |
| `RunLoop.main.perform`, with a sheet or a modal window open | ignored, and the delegate is not asked |

So the wait calls it from the run loop, and not before sheets and modal windows are closed.

**Pause.** `ISOProviding.pause` says whether it paused anything, and the operation is marked paused only then. Progress reports travel on their own tasks and may arrive late: `updateOperationProgress` ignores a download report once the operation is waiting, copying or over, and `updateOperationPhase` ignores any phase once it is over. A flash also keeps its own paused flag in `FlashEngine` and waits after the download, before the second gate check, whatever became of the download (§33). `flashTargetsDetached` remembers a target disk that dropped out of the device list meanwhile, and ends the flash.

**Part files.** A mount runs `PartFileCleanup` in the same main-actor step that marks the drive connected, so an operation that finds the drive connected in its turn starts after the clean-up. The gap was a turn that read its snapshot just before an unplug and replug. `DriveMonitor` now skips the clean-up while an operation on that drive is copying or finishing, a phase the engine enters before it creates the file, and while a Ventoy read holds the disk (§23); a leftover it skips is removed at the next connect or Rescan. Rescan therefore stays enabled during an update. A scan can record the new ISO between its rename and `finishOperation`, so `PlacedISO.retained` carries the old ISO's record from the turn's snapshot instead of leaving `applyPlacement` to read it back.

## 30. Drive names and sticks (implements PRD F87, F88)

`ManagedDrive.volumeName` holds the volume's name under the old JSON key `displayName`, so older files load and an older build still reads a name. `customName` is a new optional key. `displayName` is computed from the two, which is why no view had to change.

`ManagedDrive.stick` (`StickIdentity`, optional) is separate from `hardwareID` on purpose. `DeviceEnumerator.device(matching:)` finds the device to flash by `hardwareID`, and some of its callers do not ask for the drive's kind, so filling that field for Ventoy drives would change what may be registered and flashed. `StickIdentity.isSameStick` is stricter than `HardwareID.matches`: it needs a serial number and the device's capacity. The stick is taken from the attached device that reports the volume's UUID, and from none if two do. A volume can mount before its device is listed, so `DriveMonitor.applyDevices` records it as well as `markConnected`. Usually it is the other way round, the device is listed before it has a volume, so `connect` sweeps the devices again when no listed one reports the volume. A reading without a serial number never replaces one that has it.

The sidebar wraps the line that tells drives of one name apart and lets the row grow. Cut to one line, two sticks of the same size looked alike, because the difference is at the end.

Carrying over changes the entry's volume UUID and bookmark and checks again that the entry is on this stick, not connected and not busy.

## 31. Unreadable state files (implements PRD F90)

`AppStore.loadAtLaunch` loads each file through `loadState`, which records a failure in `unreadableFiles` and `readProblems` instead of throwing. `persist` calls `JSONStore.keepUnreadable` before the first save over such a file. It copies rather than moves, so a save that then fails still leaves the original where it was, and a copy that fails stops the save. Nothing is copied at launch: a file that only a newer build can read stays in place until something has to be saved. The release cache is saved at the first check, so its copy appears soon.

`readProblems` and `saveProblems` are keyed by file name, and `lastLoadError` joins them. A successful save clears that file's `saveProblems`. The message about an unreadable file stays until the next launch, because it says where the old file went.

`ISOCache` and `DownloadManager` use `loadKeepingUnreadable`, which moves the file aside at once and goes on even if that fails: both files describe what can be downloaded again. (`DownloadManager` uses its throwing form, `loadMovingUnreadable`. If the move fails, `persistInterrupted` calls `keepUnreadable` before the next save, and doesn't save if that fails.) The ISOs that a lost cache index named are not tracked any more.

## 32. Tracing disks to their hardware (implements PRD F91)

`StorageTree.wholeDisks` (IsotopeCore, pure) walks from a disk's registry entry through all parents and collects every whole disk on the way. A path is complete when it reaches an `IOBlockStorageDriver`, which every disk with hardware of its own hangs off. An APFS container's disk hangs off the container scheme, and that off the partitions that store it, more than one for a Fusion Drive. A path that ends earlier or an entry that can't be read gives nil, which means "can't tell".

`DeviceEnumerator.bootDiskNames` starts from the disks of `/` and `/System/Volumes/Data`, and gives nil if either has no disk or an incomplete path. nil becomes `isBootDiskKnown == false` on every device. `FlashSafetyGate.evaluate` refuses that with `.bootDiskUnknown`; `isEligibleForRegistration` ignores it, like a Ventoy layout (§21), so the device is listed and the refusal is read. `groupByWholeDisk` lists a mounted volume under every disk of its trace. A volume without a complete trace goes to `untracedMountPoints` of every device, which only `localFlashSourceIsSafe` reads.

A container's own disk is not a device: `makeDevice` reports `isWholeDisk == false` for a disk that is stored on another one, so it is never listed or written to. A mounted disk image ends at its own virtual driver, so an ISO inside a `.dmg` that is itself on the target stick is not recognised as being there.

The walk itself can't be tested without a Mac. `testBootVolumeResolvesToAWholeDiskOnThisMachine` runs it read-only on the Mac that runs the tests.

## 33. One operation in a shared download (implements PRD F92)

`DownloadManager` keeps one run per cache key, and a `Waiter` for every `ensureLocalISO` call, keyed by the operation (`ISORequest.operationID`). `pause`, `resume` and `cancel` take that ID. The versions without it act on the transfer itself.

A cancelled waiter leaves its run at once if another one shares it, and gives back its place in `callers`, so that the run ends with one hold per caller that is left. If it is the last one, the transfer is cancelled as before and its error ends the wait. A waiter that leaves between the end of the run and `deliver` is remembered in `leftAfterTheEnd`, because the run has already taken its hold. A cancel that comes before the call is waiting is remembered in `cancelledEarly`.

A paused waiter gets no progress reports, and `deliver` puts the file in `ready` until the operation is resumed. The transfer is paused when no unpaused waiter is left. Pause is refused when there is no transfer to stop, also for a shared one, because a row that is checking or unpacking shows no Resume button. For the same reason the engines resume at once if `markOperationPaused` refuses.

`download` also looks for unpaused waiters before and after it waits for a slot, and before it turns to the next mirror, because a cancel between two transfers finds nothing to pause. When a waiter leaves, the interrupted record of a paused or reconnecting run passes to the oldest one left. A call that comes while a cancelled run is still ending waits for its end and starts a new one.

Known limit: unpacking can't be stopped. A drive that joins a cancelled download while it unpacks waits for that end, and if it is cancelled too, its row ends only when the unpacking does.

Known limit: a paused operation whose file is in `ready` still counts as one that will download, so the free-space check reserves its size twice until it is resumed. That can only make another download wait longer.

## 34. What a confirmation covers (implements PRD §52)

`deleteISO(confirmedFolder:)` refuses when the drive's ISO folder is not the one it had when the file's sheet opened. `removeAssignment(deleting:)` takes a `ConfirmedISODeletion`: the `InstalledISO` and the ISO folder that `AssignmentRemoval` copied when the question opened. It compares them with the record through `HeldISO.isStill`, as the update engine does for the files it may overwrite.

`UpdatePlanItem.keptNameMessage` says why an ISO can't be placed beside a kept one of the same name. `UpdatePlan.automatableItems` leaves such an item out, so nothing starts it, and both sheets show the message instead of their start button. The file name of a Windows ISO is known only when a file is chosen or Microsoft has answered, so that sheet asks `keptNameMessage(for:)` then. The engine's own refusal (§29) comes before the download. Keeping both by renaming one was rejected, and the messages do not suggest it. A renamed file may no longer fit the channel's file-name pattern, and then the next scan loses it. Or it still fits a pattern that has no version in it (NixOS), and then the scan records it with an unknown version, which offers no update. They suggest another folder on the drive, because only the ISO folder itself is scanned.

**The attachment.** `confirmsSameDevice` can't tell two sticks apart that report no serial, or share one. `FlashDevice.registryID` is the IORegistry entry ID of the whole-disk media, from the same `settledSnapshot` listing as the busy state. macOS gives a new one each time a device is attached. Measured on a disk image: it stayed the same through an unmount, a read-write open of the raw node, its close and a mount, and changed after a detach and attach. That was not measured on a USB stick; if a stick re-enumerates by itself, the flash is refused, not misdirected. `FlashRequest.expectedRegistryID` comes from the plan's device. `flashIdentityRefusal`, every `checkDevice` and `isStillTheConfirmedStick` compare it through `isSameAttachment(confirmed:now:)`, where a missing or zero ID never matches. The refusal is `FlashError.deviceReconnected`, and the device that is there is neither written nor remounted. The ID is never stored.

**The contents, until the first byte.** `execute` keeps the description that its first check returned, before the download, and compares its partitions (`hasSameLayout`: index, offset, size and type) with those found after the download and again after the prompt. The list after the prompt can't come from macOS. Measured on a disk image, with the raw node `/dev/rdiskN`:

| Open flags | Slices listed while it is open | After the close |
|---|---|---|
| `O_RDONLY` | all | all |
| `O_WRONLY` | none | all, at once |
| `O_RDWR` | none | all, at once |
| `O_RDWR \| O_SHLOCK` | all | all |

So the device is opened `O_RDWR`, and `FlashDeviceWriting.partitions(deviceSizeBytes:)` reads the partition table through that handle before the first write. `pread` leaves the write position at 0. `checkDevice` puts that list in the description, so the Ventoy gate sees it too. `FlashRequest.confirmedDevice` is the plan's device, and the first gate compares its partitions in the same way. It comes from the last device sweep. It is nil when that sweep didn't read every partition of the device, and the later checks then start from the first gate. A sweep while the device is open for writing lists no partitions, but macOS announces them again at the close, which starts another sweep; a plan built in between is refused and has to be confirmed again. The field is never stored. A table that can't be read is `.partitionsUnreadable`, never "no partitions". A difference is `offerWithdrawn`. In both cases the stick, which is the confirmed one, is left as it was: after the download it has not been unmounted yet, and after the prompt the descriptor is closed and the stick is mounted again. Names are not compared, because they can be missing from a reading. So a stick erased to the same layout is not noticed.

Rejected: opening with `O_SHLOCK`, because then volumes could mount during the write; a separate read-only open, because it asks for the password again.

`PartitionTable` (IsotopeCore) turns the sectors into the list that macOS would give, because any difference refuses a flash. Its rules are measured, not taken from a specification: macOS's list was compared with the parser's for 431 tables on disk images (the catalog ISOs' own, damaged ones and random ones), and 103 of them are the fixture `PartitionTables/measured.json`. All had 512-byte sectors. A scheme that `PartitionTable` does not know, or a device with 4096-byte sectors that macOS reads differently, would be refused every time, which is why the message names a way out: erase the stick first.

## 35. Smaller fixes from the same review (implements PRD §52)

**Pins before trackers.** `UpdateEngine` skips a pin for the replaced ISO only if another *pinned* assignment holds it; a tracker would delete the file with its own update. `DriveReconciler` gives a file that both record to the pin, whatever the order of the assignments, so the tracker reads as not installed after the next scan. `recordReconcileHistory` says nothing then, because the file is still on the drive.

**One volume UUID on two sticks.** `AppStore.devices(reportingVolumeUUID:)` is the one question behind `stickIdentity` and `eject`. `DriveMonitor.volumeDidMount` ignores a volume whose drive is connected at another place that is still mounted, and `rescan` looks for the connected place first. A volume that was ignored this way sends no second mount notification. So when a drive's volume is unmounted, `volumeDidUnmount` looks in the mounted volumes for another one with the same UUID and connects the drive to it. That also covers a stick plugged in again whose new mount is announced before the old unmount.

**Another volume at the same path.** A path says nothing about which stick is mounted there, and an update uses one for minutes. `DriveWriting.isVolume` compares the UUID of the volume at the path now with the drive's. It reads from a new `URL`, because a URL keeps the values it has read, and takes an unreadable UUID for another volume. `UpdateEngine` asks when it opens the drive (before a stale bookmark is rewritten), right before the early deletion, right after the copy, before its size is checked and a short one deleted, and once more ahead of everything else it does with files there. Nothing is awaited between each of the last three checks and the file calls it covers. `ChunkedCopy` asks the same through its `mayRemove` closure, before it creates the partial file and before each removal of one; the check for each chunk stays the cheap one, whether the ISO folder's path is still there. After the copy the partial file is not deleted, because it is on the stick that is gone; the clean-up finds it when that stick is back. `DriveAccess.deleteISO` asks too. What is left is the instant between a check and its file call.

The bookmark itself was measured with two exFAT disk images, A and B, of the same name, and a bookmark made while A was at `/Volumes/NAME`:

| Mounted | The bookmark resolves to |
|---|---|
| B alone, at `/Volumes/NAME` | nothing: "The file doesn’t exist" |
| B at `/Volumes/NAME`, A at `/Volumes/NAME 1` | `/Volumes/NAME 1`, with A's UUID |
| A at `/Volumes/NAME`, B at `/Volumes/NAME 1` | `/Volumes/NAME`, with A's UUID |

So it never led to the other volume, and the check when the drive is opened is a second safeguard. The later two are needed for the path. This was not measured on USB sticks.

**Ventoy read and copies.** `copyBlocker` sits beside `flashBlocker` in `ventoyCheckBlocker` and `beginVentoyRead`. Unlike that one, it counts only disks the device list can name, so a copy to an unrelated drive never blocks a check.

**Told releases.** The stored ids are unchanged. `UpdateAnnouncement` compares the version in them by text or, when both texts parse, as versions. The release's own token is not used for that, because the one of a change date has a time of day that its text leaves out.

**Late resume data.** `download` looks for the saved data of a pause when it is resumed, not when it is paused, because the data can arrive after the transfer's end. Data of a pause that arrives after its run has ended is thrown away with its partial file, unless the offer made meanwhile names the same file.
