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
`URLSession` download tasks; resume data persisted to disk on failure/quit (PRD F19); max-2 semaphore; progress via delegate → `AppStore`. On completion: stream-hash with `CryptoKit.SHA256` (incremental, memory-safe for 6 GB files), compare to `Release.sha256`, move into cache, update LRU index, evict beyond cap. Cache hit check by (URL, sha256) before downloading (F20).

### 4.5 UpdateEngine (actor)
Orchestrates one `UpdateOperation` per confirmed assignment:
1. Resolve target drive path via bookmark (`startAccessingSecurityScopedResource`).
2. Free-space pre-flight: `volumeAvailableCapacityForImportantUsage` + reclaimable old ISO size (F18).
3. Ensure ISO in cache (delegate to DownloadManager).
4. Copy to drive as `.<name>.iso.part`, then atomic-ish rename to final name (F25). Copy uses chunked streaming with progress.
5. Delete old ISO (unless keepOldVersions).
6. Update `Assignment.installed`, append history, notify completion.
Failure at any step rolls back the `.part` file and surfaces a typed `UpdateError` with the PRD's actionable messages.

### 4.6 NotificationService
`UNUserNotificationCenter`; permission requested on first drive registration (in context, N2). One notification per drive-connect summarizing available updates (F16); action deep-links to the drive via `AppStore.selectedDrive`.

## 5. UI design

Isotope follows the shared page rules in sahilsaleem.com `docs/redesign/design.md` **section 1e** (hierarchy, lists, actions by kind, no "use system colours"). The 2026 redesign ([proposal](redesign-2026.md), [before and after screens](redesign-2026/screens/index.html)) is how this app applies them. Every new page or sheet is checked against 1e before it merges.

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
- **Ventoy drive** (`DriveDetailView`): hero status and capacity; Eject and Rescan as plain text; + adds an ISO; assignment rows open the assignment sheet; Update All pinned when more than one is stale; Files on drive and drive settings in sheets.
- **Flashed drive** (`FlashedDriveDetailView`): the one image as hero, device details muted, the flash action as the pinned primary, read-back and Unregister in its settings sheet.
- **Confirmations** (`UpdateConfirmationSheet`, `FlashConfirmationSheet`, local-file copy and flash): `BrandSheet` with the plan, warnings as callouts, Cancel plain, one action. The flash sheet names the exact device and stays disabled while the safety gate fails.
- **Catalog** (`CatalogView`): list page grouped by organisation; an entry's sheet holds channels, sizes, check times, the publisher link, and Edit/Delete for custom sources.
- **Activity** (`ActivityView`): the current transfer as hero with a lime bar (indeterminate while hashing); other transfers and interrupted downloads below; history muted.
- **Settings** (`SettingsView`): About first, then the groups as before, with Clear Update History alone at the bottom.
- **Screenshots**: `IsotopeTests/ScreenSnapshotTests*.swift` renders every page and sheet from fixture data in light and dark when `TEST_RUNNER_ISOTOPE_SNAPSHOT_DIR` is set (skipped otherwise). No real drive, state folder or network is involved.

## 6. Edge cases & policies

| Case | Behavior |
|---|---|
| Drive unplugged mid-copy | Operation fails cleanly; `.part` file abandoned on drive is deleted on next connect |
| App quit mid-download | Resume data persisted; offered on relaunch |
| Checksum mismatch | Discard file, keep resume-less retry available, actionable error (F25) |
| Two drives need same ISO | Single download, two copies (F20) |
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
  1. Safety gates (re-run at flash time, not just registration): external, removable, USB, not boot disk (`diskN` of `/`), attached, `deviceSize ≥ isoSize`. Typed `FlashError` per gate.
  2. Confirmation is collected by UI beforehand; engine asserts a fresh confirmation token.
  3. `diskutil unmountDisk force? no — plain unmountDisk` via `Process`, parse exit.
  4. Acquire fd: spawn `/usr/libexec/authopen -stdoutpipe -o <O_WRONLY> /dev/rdiskN` style invocation — receive the file descriptor over the socketpair (SCM_RIGHTS). macOS shows the admin auth prompt. Wrap in `AuthopenClient` with a small C-shim-free Swift implementation (CMSG parsing via `recvmsg`).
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

The early delete now targets `replacedURL`. Its input is always the cache or the user's Downloads folder, never the drive file, so removing it cannot take the copy's own source with it. `oldName` still drives both the post-copy delete and F35's retained pin, which is what an existing test caught when the first attempt collapsed the two.

## 16. v1.9 addendum — main-thread cost during a copy (implements PRD F62)

- **`RegexCache`** (IsotopeCore) sits behind `PatternMatcher.init`: a lock-guarded `[pattern+caseInsensitive: NSRegularExpression]`, capped at 512 so the custom-source editor cannot grow it without bound. `NSRegularExpression` is immutable and safe to match on concurrently, so one compiled copy serves every caller. Failures are not cached — the editor compiles what the user is still typing. It exposes `compileCount`, which is what the tests assert: a pattern compiles once, and a second pass over a catalog compiles nothing. Timing assertions were tried first and were flaky the moment another test warmed the same pattern.
- **`AppStore.detectedISOsByDrive`** holds the F41 detection, written by `refreshDetectedISOs(driveID:)` from `apply(_:to:)`, from the two places that mutate `unknownISOFiles` directly, and for every drive when custom entries change. `detectedISOs(on:)` is now a dictionary read; `unrecognizedISOFiles(on:)` derives from it.
- **`ProgressThrottle`** (app) is a small reference type with a lock and a last-emitted timestamp, used by `UpdateEngine.place` and `FlashEngine.writeImage`. `shouldEmit(force:)` lets the final report through unconditionally.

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
- **`FlashDeviceDescription`** (`volumeLabels`, `partitions`, `partitionsReadable`, `hardwareID`, all defaulted) and **`FlashGateFailure.ventoyLayout` / `.partitionsUnreadable`**: `FlashSafetyGate.evaluate` refuses a Ventoy layout (labels or structure) and then an unreadable partition table, after the boot, attached, whole-disk, external, removable and USB gates and before the size gate. `isEligibleForRegistration` evaluates without any of that, so a Ventoy stick stays in `attachedDevices`; filtering it out would make a registered flashed drive that turned into a Ventoy drive read as "not connected", with no explanation. `DeviceEnumerator.gateDescription()` carries all three, so `FlashEngine`'s write-time re-check (`io.describe`, evaluated by `checkDevice` before the download, again before `unmountDisk`, and a third time after `openForWriting` returns and before the first write) sees what a fresh enumeration finds, and `registerFlashedDrive` refuses such a stick.
- **`AppStore.flashOfferHold(for:)`** (`FlashOfferHold`: `ventoyLayout` or `contentsChanged`) is derived, never stored. `ventoyLayout` is the attached device showing either signal, or a retained Ventoy issue (`driveIssues`, case `DriveIssue.ventoyLayout`, in memory only), which stays until `reconcileFlashedContents` gets a complete scan (`scanComplete`) that finds something that is not Ventoy, named or not, so a sweep with no labels, an empty device or a partial scan cannot demote it to a hold Change Image can answer. `contentsChanged` is the visible F40 issue with an installed image recorded. `reconcileFlashedContents` raises a non-Ventoy warning only when something is installed, so the banner and the hold are the same state. `flashPlan` carries the hold in `FlashPlan.hold` (`canFlash` needs both `gateFailure` and `hold` nil), `startFlash` re-evaluates it for catalog flashes and returns the reason when it refuses (the engine re-checks the Ventoy layout and the unreadable table in every `checkDevice`, and the store's hold at step 3 through `flashOfferWithdrawnReason`, which ignores the in-flight suppression; the contents hold itself depends on store state), `announceUpdates` skips held drives, and `FlashedDriveDetailView` swaps "Update available" for "Contents changed", disables the button and says why. A local-file flash is the user naming the file and the device, so the contents hold does not apply to it, but the identity checks do (see below).
- **`reconcileFlashedContents`** checks the Ventoy layout (mounted names, unmounted names, structure) before label and probe evidence and records it as `DriveIssue.ventoyLayout(label:expected:)` (its own case, in memory only, not a flag parsed out of the text), whose `label` carries `VentoyLayout.structuralDescription` when only the structure gave it away. A retained Ventoy issue is lifted only by a scan that was complete (`scanComplete`) and either saw a label or partition that is not Ventoy or `scanned` the whole device and found it blank (the scan lists no partitions and the whole disk was idle, whatever scheme it reports: an empty GPT reports its scheme with no slices); one it cannot rule out is returned unchanged before any label or probe evidence is looked at. While Isotope is writing, verifying or finishing a flash on the drive (`flashContentsAreBeingWritten`) the whole reconcile is skipped, so the mount its own `remount` provokes is not recorded as a stick re-imaged elsewhere; the download phase is not skipped, since the step-3 check needs it. **`setFlashedAssignment`** is the user's answer: the same image again drops the stale record and the warning; another image replaces the record, clears a non-Ventoy warning and calls `recheckFlashedContents`. Neither lifts a Ventoy hold.
- **`DriveMonitor`**: the sweep is `applyDevices(_:)` (the list injected; `deviceSource` replaces the enumeration in tests). `volumeDidMount` re-runs it when any flashed drive is registered. A newly attached flashed drive's update announcement waits until the device has a mounted volume or shows a Ventoy layout, and until its scan is complete (partition names that appear before the mount do not count: the label check can only use a mounted name). For a stick that mounts nothing, `labelGracePeriod` (5 s) ends the wait, and the timer first re-reads the device and reconciles it, then announces only if it is still waiting and the scan is complete (an incomplete one is given up to `labelGraceExtensions` more periods and then moved to `unannounced`, which every later sweep that finds the scan complete resolves, whether or not anything is mounted, and detaching clears), because a notice that has been posted cannot be taken back and `lastAnnouncedUpdates` would then swallow the right answer.
- Nothing is persisted, so `drives.json`, `history.json`, `custom-sources.json` and `release-cache.json` are unchanged.
- **The confirmed stick is the stick written.** `FlashRequest` carries `expectedHardwareID` and `expectedSizeBytes` (both required) from the confirmed plan; `startFlash` (through `flashStartRefusal`, which has no side effects) refuses unless `attachedDevice(for:)` is still at the plan's BSD name with the plan's hardware ID. `startLocalFlash` asks the same question before it registers anything, throws `LocalFileError.refused(reason)` so the sheet shows why, and unregisters a drive it registered if the start is refused after all. `HardwareID.confirmsSameDevice` is stricter than the tracking match: a confirmed identity that had a serial needs the same serial back, and only one without a serial falls back to model and capacity. In `FlashEngine`, `checkDevice` (a fresh `io.describe`, the identity comparison with `HardwareID.confirmsSameDevice`, then the gate) runs at step 1, at step 3 together with the contents hold re-check (`flashOfferWithdrawnReason`, which ignores the "flash in flight" suppression because a warning that appears after the confirmation is the point), and once more after `openForWriting` returns and before the first write; a mismatch there calls `handle.abort()` and throws `FlashError.deviceChanged`; any other refusal at that point (a transient unreadable partition table) also aborts and then asks `io.remount` to put the same stick back as it was found, and so does a failed or cancelled `openForWriting`; before either remount a fresh `describe` must still show the confirmed stick (`confirmsSameDevice`), so a swapped or vanished stick is never remounted. A stick that reports no identity is not taken for the confirmed one. Physically swapping sticks mid-flash is covered by tests with fake IO only.

## 22. Brand redesign (2026, implements PRD F75)

The [2026 redesign proposal](redesign-2026.md) and its [clickable prototype](prototype/index.html) were the steer; §5 describes what shipped. The architecture, the on-disk formats and every safety gate are unchanged: the redesign moved controls between pages and sheets, it did not change what they do.
