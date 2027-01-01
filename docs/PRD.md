# Product Requirements Document: Isotope

**Version:** 1.0 (draft for approval)
**Depends on:** BRD.md (scope), DESIGN.md (technical design)

## 1. Product summary

Isotope is a windowed native macOS app (SwiftUI) that manages a set of registered Ventoy USB drives, each with assigned operating-system ISOs, and keeps those ISOs at the latest version: check → notify → confirm → download → verify → copy.

## 2. Core concepts

- **Catalog entry.** A trackable ISO source, e.g. "Ubuntu Desktop LTS", "Fedora Workstation", "SystemRescue", or a user-created custom source. Knows how to answer: *what is the latest version, where is the ISO, what is its SHA-256?*
- **Channel.** A variant within an entry where relevant (Ubuntu: *LTS* vs *Latest*; Debian: *netinst* vs *DVD*).
- **Release.** A concrete resolved version: version string, ISO URL, file size, SHA-256 (when available), release date.
- **Managed drive.** A registered USB volume, identified by volume UUID, with a list of assignments.
- **Assignment.** A (drive, catalog entry, channel) triple plus what's currently installed: filename and version.

## 3. User stories

1. As a user, I register a plugged-in Ventoy drive and assign "Ubuntu LTS", "Fedora Workstation", and "SystemRescue" to it.
2. When I open the app, it checks all tracked entries and shows me which drives/ISOs are stale.
3. When I plug in a registered drive and an update is known, I get a macOS notification; clicking it opens the app ready to update.
4. I confirm; the app downloads the ISO (resumable, verified), copies it to the drive, removes the old one, and tells me when it's safe to eject.
5. I add a custom source for an ISO the catalog doesn't know, picking one of the supported detection mechanisms, and it behaves like a built-in entry.
6. I remove a drive or an assignment at any time; the app never touches files it didn't place, except the specific old ISO it's replacing, with confirmation.

## 4. Functional requirements

### 4.1 Drive management
- **F1** Register a currently-mounted volume as a managed drive via a standard open panel (grants sandbox access; stored as security-scoped bookmark). App records volume UUID, name, capacity.
- **F2** Show all managed drives with status: connected / not connected, last seen, up-to-date / N updates available / unknown.
- **F3** Detect mount/unmount of managed drives live while the app runs.
- **F4** Warn (not fail silently) when a mounted volume's UUID no longer matches a registration (reformatted drive).
- **F5** Unregister a drive (removes tracking only; never deletes files).
- **F6** Per-drive setting: ISO destination folder on the drive (default: root); on update, **replace** old ISO (default) or **keep** old versions.
- **F7** Scan a registered drive's ISO folder on connect and reconcile: recognize assigned ISOs by filename pattern, flag unknown/missing files informationally.

### 4.2 Catalog
- **F8** Built-in catalog (data-driven, bundled JSON) covering at minimum:
  - **Linux:** Ubuntu Desktop (LTS + Latest channels), Fedora Workstation, Debian (netinst + DVD), Arch, Linux Mint (Cinnamon), openSUSE Leap, Pop!_OS.
  - **Tools/rescue:** SystemRescue, GParted Live, Clonezilla Live, Memtest86+, Tails.
  - **Windows:** Windows 11 (and Windows 10 while Microsoft publishes it). See §5.4 for the download caveat.
- **F9** Each built-in entry shows: name, logo/glyph, channels, latest known version, release date, ISO size, link to project page.
- **F10** User can create, edit, delete **custom sources** (§5) with a "Test" button that runs the check immediately and shows the parsed result before saving.
- **F11** Assignments reference catalog entries; deleting a custom source warns if assigned anywhere.

### 4.3 Version checking
- **F12** Check all entries: on app launch, on manual refresh, and on a timer while the app runs (default every 6 h, configurable).
- **F13** Checks are network-light: use JSON endpoints / checksum files / HTTP headers, never download the ISO to learn its version.
- **F14** Per-entry check status: OK (version + checked time), failed (with readable error), checking. A failing source never blocks other checks.
- **F15** Version comparison handles distro-style versions (24.04.3, 41, 12.7.0, 2026.08.01) with a documented normalization scheme; ETag-based sources compare by change-date instead (§5.3).

### 4.4 Update flow
- **F16** When a managed drive is connected and any assignment is stale → local notification ("Ubuntu 24.04.3 available for 'SanDisk 64GB'"). Clicking focuses the app on that drive.
- **F17** Updates always require explicit confirmation (per BRD decision). Batch confirmation allowed ("Update all 3").
- **F18** Download pipeline: download to local cache → verify SHA-256 against the source's published checksum → pre-flight free-space check on the drive (new ISO size vs free space + reclaimable old ISO) → copy to drive → verify copied size → delete old ISO (per F6) → mark assignment current. If the old ISO has to be deleted before the copy, that copy can no longer be cancelled (§42), and quitting the app asks first (§52).
- **F19** Downloads are resumable, show progress (speed, ETA), survive app relaunch (resume data persisted), and can be paused/cancelled. Max 2 concurrent downloads (configurable).
- **F20** Downloaded ISOs are cached; updating a second drive with the same ISO must not re-download. Cache is size-capped (default 20 GB, LRU eviction) and clearable in Settings.
- **F21** If no checksum is available for a source, the UI labels the ISO **unverified** at confirmation time; the user can proceed knowingly.
- **F22** Never modify the drive outside the configured ISO folder; only ever delete the specific old ISO being replaced.
- **F23** After updates complete, offer one-click eject (only if no operations are in flight).

### 4.5 Activity & errors
- **F24** Activity view: current downloads/copies with progress, plus a persistent history log (what was updated, when, on which drive).
- **F25** All failures produce actionable messages (e.g. "Checksum mismatch — the download was corrupted or the source's checksum file is stale. The file was discarded; try again.") and never leave a half-copied ISO on the drive (copy to temp name, rename on completion).

## 5. Custom sources: how version detection works

The open question from planning was *"maybe .iso urls? but how would we know what version it is?"* The answer is four mechanisms; the user picks one per custom source. Each built-in catalog entry internally uses the same mechanisms, so custom sources are first-class.

### 5.1 Checksum-file watch (recommended when available)
User supplies the URL of a `SHA256SUMS`-style file (nearly every distro publishes one at a stable URL, e.g. `.../current/SHA256SUMS`) plus a filename-match regex with a version capture group.
The app fetches the small text file and finds the matching line, which yields filename, version (from the capture group), and SHA-256 in one request. Cheapest and most reliable; verification comes free.

### 5.2 GitHub Releases
User supplies `owner/repo` + an asset-name regex. The app uses the GitHub Releases API: version = release tag, ISO URL = matching asset, checksum = sibling `.sha256`/checksum asset if present.

### 5.3 Static URL + change detection
User supplies a direct `.iso` URL that stays constant but whose content changes (e.g. `.../latest/foo.iso`). The app sends a `HEAD` request and compares `ETag` / `Last-Modified` / `Content-Length`. There is no semantic version, so the app displays the version as the change date ("updated 2026-08-02") and flags staleness when the header changes. With no published checksum, downloads are marked unverified (F21) unless the user also provides a checksum URL.

### 5.4 Page/directory scrape
User supplies a listing or download-page URL + a link-match regex with a version capture group (e.g. matching `ubuntu-(\d+\.\d+(\.\d+)?)-desktop-amd64\.iso`). The app parses anchors from the HTML and picks the highest version. Most fragile; the "Test" button (F10) makes the regex debuggable at creation time.

### Windows caveat
Microsoft's ISO download links are session-generated and expire; stable hotlinks don't exist. v1 behavior: the Windows entry **tracks** the latest build (via Microsoft's public release info) and shows staleness like any entry, but "Update" opens the official download page in the browser with instructions. Once the user's download lands in a watched folder (~/Downloads), the app offers to verify it (hash shown for manual comparison) and place it on the drive. Fully-automated fetch (Fido-style API dance) is a stretch goal, not a commitment.

## 6. Non-functional requirements

- **N1** Native SwiftUI, macOS 14+, universal binary. No Electron, no bundled runtimes.
- **N2** Sandboxed; drive access via user-granted security-scoped bookmarks; network client entitlement; notifications permission requested in context.
- **N3** No privileged helper, no kernel extensions (v1 never needs raw device access).
- **N4** Responsive under load: UI never blocks during downloads/copies/checks (all async).
- **N5** A full catalog check completes in < 15 s on a normal connection; individual source timeout 15 s.
- **N6** All state in `~/Library/Application Support/Isotope/`; cache in `~/Library/Caches/`. Human-readable JSON; no database server.
- **N7** No telemetry. Network calls only to ISO sources, checksum files, the mirrors the catalog lists, the GitHub API, custom sources the user adds, and Microsoft's Windows release and download services (page, release information and product data by default; session registration and download links only with the off-by-default browserless Windows download or its Test Now button, F49, F52), plus Microsoft's download host that a returned Windows link names when that download runs (F49 only accepts a link on the catalog's allowlist of Microsoft download hosts).

## 7. v1 acceptance walkthrough

1. Fresh launch → empty state explains: register a drive, assign ISOs.
2. Plug in a Ventoy USB → register it → assign Ubuntu LTS + SystemRescue → app checks versions and shows both as "not installed / unknown" → scan recognizes an existing `ubuntu-24.04.1-desktop-amd64.iso` and records it as installed 24.04.1.
3. Catalog shows 24.04.3 as latest → drive shows "1 update" → confirm → download with progress → checksum verified → copied → old ISO removed → drive shows up-to-date → eject offered.
4. Add a custom source (SystemRescue via checksum-file watch) with Test → assign → behaves identically.
5. Quit, relaunch, replug drive later after a new release → notification arrives → flow repeats.

## 8. v1.1 addendum: flashed drives (approved 2026-08-17)

A **flashed drive** is a USB stick whose entire device is an ISO image (balenaEtcher-style), as opposed to a Ventoy drive holding ISO files. Updating one means re-imaging the whole device.

### Functional requirements
- **F26** A managed drive has a kind: `ventoy` (existing behavior) or `flashed`. Chosen at registration; a flashed drive has exactly **one** assignment.
- **F27** Flashed drives are identified by **hardware identity** (USB vendor/product/serial via IOKit), not volume UUID. Flashing destroys and recreates the volume, so volume UUID cannot be the key. Volume UUID is re-recorded after each flash for informational display.
- **F28** Registration of a flashed drive: pick the physical device from a list of eligible external USB disks (name, size, current volume label); no folder/bookmark involved.
- **F29** Flash pipeline, per PRD F18's shape: download+verify ISO to cache (identical to F18) → safety gates (device is external, removable, USB-attached, not the boot/internal disk, still present, size ≥ ISO) → explicit confirmation dialog stating the device name/size and that **all data on it will be erased** → `diskutil unmountDisk` → open `/dev/rdiskN` write handle via `/usr/libexec/authopen` (macOS admin password prompt, per flash, no stored privileges) → stream-write in chunks with progress/speed/ETA → read-back verification (re-read written range, compare SHA-256; default on, Settings toggle) → eject or remount → update drive record (new volume UUID, installed version) → history entry.
- **F30** Staleness/notification/confirmation semantics are identical to Ventoy drives (F16/F17); the confirmation is never skipped for flashing regardless of any future auto-update setting.
- **F31** Safety: the app must refuse to flash any device that fails a safety gate, with the specific reason; a mid-flash device disappearance fails cleanly with an actionable message; the app never flashes without the F29 confirmation in the same session.
- **F32** Windows ISOs and any entry with no direct ISO (`windowsManual`) are **not flashable**. Assignment pickers for flashed drives exclude them, because a plain dd of a Windows ISO does not produce a bootable stick.

### Consequence for the app
- The App Sandbox is removed, since raw device access is incompatible with it. Security-scoped bookmark code remains but is no longer required. Distribution stays personal (Developer ID / from source).

## 9. v1.2 addendum: per-assignment update policy (approved 2026-08-17)

Lets some ISOs on a drive stay put while others track the latest release, including multiple versions of the same OS coexisting on one Ventoy drive.

- **F33** Each assignment has an **update policy**: `trackLatest` (default, existing behavior) or `keepAsIs` (pinned: never counted as stale, never updated, its file never touched; shown with a "Pinned" badge and its installed version).
- **F34** A drive may hold **multiple assignments of the same entry+channel** provided at most one of them is `trackLatest` (duplicate prevention relaxes accordingly). Reconcile must keep matching each assignment to its own recorded filename and never attribute one file to two assignments.
- **F35** In the update confirmation, each replaced ISO offers **"Keep current version on the drive as a pinned copy"**. Instead of deleting the old file, the app converts it into a new `keepAsIs` assignment. This is the primary way multiple versions of one OS accumulate deliberately.
- **F36** "Update All", staleness counts, and drive-connect notifications consider only `trackLatest` assignments. Switching a pinned assignment back to `trackLatest` re-evaluates staleness normally.
- **F37** Flashed drives support the policy too (`keepAsIs` = never prompts to reflash); the single-assignment invariant is unchanged.

## 10. v1.3 addendum: catalog expansion, grouping, flash auto-detect (approved 2026-08-17)

- **F38** Catalog entries gain an **organization/family** (e.g. "Microsoft", "Ubuntu", "Linux Mint", "Fedora", "Arch", "Debian", "Tools & rescue"); the Catalog view groups by it. Flavours are entries within their family (Kubuntu under Ubuntu).
- **F39** Catalog expansion (every URL live-verified at build time, same rules as F8/F13): **Proxmox VE**; **Windows 10** (if Microsoft still publishes ISOs post-EOL, otherwise the entry states that honestly); **Ubuntu flavours** (Kubuntu, Xubuntu, Lubuntu, Ubuntu MATE); and a researched set of other major current distros (candidates: Kali, Manjaro, EndeavourOS, Zorin, elementary, MX Linux, Rocky, AlmaLinux, NixOS, openSUSE Tumbleweed. Include those with stable machine-readable sources, note any excluded and why).
- **F40** **Flashed-USB auto-detect**: dd-flashed sticks retain their ISO's volume label. Entries may carry a `volumeLabelPattern` (regex, version capture group 1). During flashed-drive registration, the device list shows what each stick appears to contain and preselects the matching entry + installed version. On attach of a registered flashed drive whose label no longer matches its record (re-flashed elsewhere), update the installed version when parseable, else flag "contents changed" (F74: and withhold the flash offer). No admin privileges required, since labels come from DiskArbitration and no raw reads happen. TrueNAS images are hybrid ISOs whose ISO 9660 and HFS+ volumes are both named "ISOIMAGE" (with an EFI partition named "NO NAME"), so its pattern accepts exactly `ISOIMAGE` as well as the `TRUENAS` prefix; the label carries no version, so a recorded version is kept. Every flashable channel in the built-in catalog has a pattern or an F44 content probe, and a test keeps it so; the names come from the images themselves, because a guessed name can be wrong (14 channels were on 2026-12-23), and a name that carries only part of the version captures none.

## 11. v1.4 addendum: Ventoy content auto-detect + status-dot fix (2026-08-17)

- **F41** Ventoy scan auto-detect: unknown `.iso` files found on a registered Ventoy drive are matched against the catalog's filename patterns (same machinery as reconcile pass 2, across ALL entries, not just assigned ones). Recognized files are offered in the drive detail as "Found on drive: Ubuntu 24.04.1 — Track it?" with one-click assignment creation (policy chosen by the user: track latest, or keep-as-is pinned at the detected version). Unrecognized files remain listed informationally. Never auto-create assignments silently.
- **F42** Sidebar status dot (bug fix, refines DESIGN §5): grey strictly means *not connected*. A connected drive shows orange when ≥1 tracked assignment is stale, and green when connected with no tracked assignment stale, including all-pinned or not-yet-checked states. A "checking/unknown" affinity indicator is acceptable, but never grey while connected.

## 12. v1.5 addendum: version detection for Windows and flashed drives (2026-08-18)

Both fix "Unknown" staleness where a real comparison is possible.

- **F43** Windows entries track the **feature release** (22H2, 25H2), not the build number: that is the identity a bootable install ISO actually carries, and it is what Microsoft's filenames encode. `VersionToken` gains parsing for `NNHN` tokens so `25H2 > 22H2` compares correctly; the build number (19045.7663) stays as display detail only. Filename patterns capture the release token, so an adopted `Win11_25H2_English_x64_v2.iso` compares equal to the latest release.
- **F44** Flashed-drive **content probe**: after a flashed drive mounts, the app may read small marker files from the mounted (read-only) volume to determine the installed version, e.g. `/.disk/info` on Debian-derived images (Proxmox VE, Debian, Ubuntu), `/.treeinfo` or `/media.repo` on Fedora-family images. Catalog entries carry an optional ordered list of (path, regex with version capture). Read-only, no admin rights, no raw device access; failure is silent and falls back to the volume label (F40). Applies to Ventoy-hosted detection only where a file is genuinely readable, since the probe is for flashed drives.

## 13. v1.6 addendum: catalog width and exact Windows builds (2026-08-20)

Both address the same complaint: the app knows less than the drive does.

- **F45** **Catalog expansion, second pass.** 26 entries / 37 channels was too narrow to be the "one place my sticks are tracked" the BRD asks for. The catalog grows to **56 entries / 106 channels**, every one of them live-verified by `Scripts/verify-catalog.sh` before it ships. New families: the remaining Ubuntu flavours (Budgie, Studio, Cinnamon, Unity, Kylin, Edubuntu), Mint MATE/Xfce and LMDE, Debian Live, six more Fedora variants plus a nine-channel Spins entry, CentOS Stream, the rest of the Proxmox family (Backup Server, Mail Gateway, Datacenter Manager), Manjaro, CachyOS, Alpine, Void, Gentoo, Qubes OS, Parrot OS, FreeBSD, GhostBSD and TrueNAS, plus Kali's live/purple/everything images, MX's KDE and Fluxbox spins and boot ISOs for Rocky and AlmaLinux.

  The admission rule is unchanged and is what bounds the list: an entry ships only if its version can be resolved from a stable machine-readable source **and** the publisher ships a SHA-256 the app can parse. Excluded for that reason, not for lack of demand: EndeavourOS and ShredOS (SHA-512/SHA-1 only), Zorin OS and elementary OS (no scrapable link), Devuan and Deepin (no parsable sums file), XCP-ng (no checksums published beside the ISOs).

- **F46** **Windows media reports its exact build.** F43 was right that the *comparable* identity is the feature release, but it left the row reading "25H2 → 25H2 (build 26200.9168)", which says nothing about the ISO on the drive: Microsoft reissues media under the same filename, so `Win11_25H2_English_x64.iso` may be any build of 25H2.

  Isotope now reads the build out of the image itself, the `<BUILD>`/`<SPBUILD>` pair in the XML resource of `sources/install.wim` (or `.esd`/`.swm`), by mounting the ISO read-only. No administrator rights, no writes, and no guessing: an image that will not say is displayed as it was before. Both sides of the row then carry a build, and the comparison gains one state:

  - **`buildBehind`.** Same feature release, older build on the drive. Displayed ("Newer build shipped"), and deliberately **not** counted as an update. Microsoft services Windows monthly but refreshes the download rarely, so a newer build often cannot be downloaded at all, and prompting for it would send the user to fetch the file they already have.

  Mounting a multi-gigabyte image is slow, so it runs after the scan, off the main actor, once per (assignment, file); a reconnect retries anything that could not be read.

## 14. v1.6.1 addendum: the cache stops hoarding (2026-08-21)

- **F47** **Delete a downloaded ISO once it is on the drive.** F20 gave the cache a 20 GB LRU cap, which means it happily sits at 19 GB of ISOs the user is already carrying on a USB stick. The cache exists to save a *second* download, not to keep a second copy of everything.

  New setting, **on by default**: as soon as an ISO has been copied to a Ventoy drive or flashed onto a device, its cached copy is deleted. When an ISO was extracted from an archive (Memtest86+), the archive goes with it.

  Three cases must not delete, and are tested as such:
  - **Something is still using the file.** The existing cache holds already forbid eviction under a running copy; discard respects them.
  - **Another queued operation needs the same ISO.** "Update All" across two sticks holding the same distro deletes only after the last one has it.
  - **The operation failed.** A failed copy or flash keeps the download, so a retry does not mean fetching several gigabytes again.

  Turning the setting off restores the F20 behaviour exactly: ISOs stay cached up to the limit. The reclaimed size is written into the history line ("…· freed 5.7 GB of cache") so the space going away is visible rather than mysterious. The Windows manual path is untouched, because that file lives in the user's Downloads folder and is theirs, not Isotope's, to delete.

## 15. v1.7 addendum: Windows media revisions, an opt-in download attempt (2026-08-26)

Asked directly: can Windows be handled like Linux, without the manual download? The endpoints were tested against the live service before answering, and the answer is "partly, and here is exactly which part".

- **F48** **Track the media revision.** Microsoft reissues the media for a feature release without changing the release: 25H2 has shipped as the original ISO and again as `25H2__V2`. Their download connector answers `getskuinformationbyproductedition` to *any* client, with no login, no fingerprint and one plain GET, and returns a `ProductDisplayName` naming both. Their own filenames carry the same thing (`Win11_25H2_English_x64v2.iso`, the original having no suffix), so both sides of the comparison have it.

  A newer revision is therefore a **plain update** (`.stale`), not the advisory F46 introduced. Unlike a servicing build, a reissue is genuinely downloadable today. Precedence, highest first: feature release → media revision → servicing build. Where the file is not named the way Microsoft names its media, no revision is claimed, and nothing is inferred.

  Microsoft renumbers the product edition id when a new feature release replaces the old one, and the old id keeps answering with the old release (3321 still says `25H2__V2`; Windows 11 26H2 is 3813). A media identity that names an *older* release than the download page is therefore ignored, revision included, and the page's release stands. The same or a newer release is used as before. A display name with no feature release in it (3813 answers `Windows 11 Client - Build 26300.9457`) yields no identity either, and the page's release stands with no revision.

- **F49** **Opt-in automatic download, honest about its odds.** The sibling call that mints a real download link (`GetProductDownloadLinksBySku`) is guarded: it answers `"Sentinel marked this request as rejected"` to anything that does not look like a browser session. That is measured, not assumed. It refused a correctly sequenced, correctly headed request from an ordinary residential connection, twice, during development.

  So Isotope can *try*, behind a setting that is **off by default**. On, pressing "Get ISO…" opens the hand-off sheet, which attempts the resolve and says which of three things happened: Microsoft answered with a link Isotope uses, "Microsoft refused the automated request", or "The automatic download didn't work" (no usable answer, or a link Isotope did not use), with the manual steps right there underneath. Once Microsoft answers with an allowed link, the sheet asks for confirmation before anything is downloaded or placed: it names the file, the drive, the ISO it replaces when there is one, and whether the download is verified (a SHA-256 came with the link, and the file is checked against it) or **unverified** (F21: none came, so Isotope cannot check the file). Only "Download and Place" ("Download Unverified and Place" without a SHA-256) hands the link to the pipeline; Cancel or Close enqueues nothing, and the manual steps stand. Activity shows no verification state. The manual path is unchanged and remains the supported one.

  The link is used only if it is `https` and its host is one of Microsoft's ISO download hosts. Windows media has no SHA-256 published apart from the link: any SHA-256 arrives in the same response as the link, so it proves the transfer but not where the file came from, and it may be missing, in which case the download is labelled unverified (F21). So the host is what says the file is Microsoft's. The allowlist is catalog data, `downloadHosts` in the Windows entries' `mediaCatalog` block, optional and defaulting to `software.download.prss.microsoft.com` and `software-download.microsoft.com` when absent, so older catalogs still decode. A host matches exactly or as a dot-bounded subdomain of an allowed one, never by substring, so `software.download.prss.microsoft.com.evil.example` and `evilmicrosoft.com` fail. When the response holds several ISO links, the first allowed one is used, so a stray `http` or off-host link beside a good one does no harm. When none is allowed, the attempt fails with "Microsoft returned a download link on an unexpected host (<host>)" (or "not HTTPS") for the first refused link. The hand-off sheet then shows "The automatic download didn't work" with that reason, and the user downloads from Microsoft's page as usual; nothing opens by itself.

  Only the link's own URL is checked. Redirects issued by the allowed Microsoft host over TLS are followed as for any download; the app has no App Transport Security exception, so a redirect down to plain `http` cannot load.

- **F50** **One request per URL per check.** The catalog now has 106 channels and many of them legitimately share a URL: 24 Ubuntu-family channels behind two `changelogs.ubuntu.com` index files, 16 Fedora channels behind one `releases.json`, Kali's five images and Debian Live's six each behind a single `SHA256SUMS`. Fanning out one request per *channel* earned an HTTP 429 and reported six Ubuntu flavours as failing when nothing was wrong with them. Requests are now coalesced per (method, URL, headers), so in-flight requests join, successful answers are reused for 120 s, and failures never are. A user-initiated check clears that memory first.

## 16. v1.7.1 addendum: Settings that respond, and a way to see F49 work (2026-08-26)

- **F51** **Settings controls reflect what they do.** Every toggle and picker in Settings wrote its value straight through to `UserDefaults` and then carried on drawing the old one: the value changed, SwiftUI was never told, and the control snapped back. Reported as "toggling makes no difference", which is precisely what it looked like. `AppSettings` becomes an observable reference type so a control redraws when its own value changes. Nothing about the storage or the defaults moves.

- **F52** **"Test Now" for the Windows attempt (F49).** A setting whose whole point is that it may not work has to be able to say whether it works. Settings gains a **Test Now** button that runs the real attempt against the first Windows channel in the catalog, the same code path an update takes, and reports one of four outcomes, quoting Microsoft where they said anything:
  - *Microsoft answered with a link*, with the filename and whether a checksum came with it.
  - *Microsoft refused*, with their own words ("Sentinel marked this request as rejected."), and the note that Windows downloads stay a manual step from Microsoft's download page.
  - *Microsoft's link was not used* (added with F49's host allowlist), when the only links that came back are not HTTPS or not on Microsoft's download hosts, naming the host.
  - *The attempt could not be made*, a network failure or a changed response shape, told apart from a refusal.

  It works with the setting off, because "does this work?" is the question you ask *before* deciding to turn it on. The hand-off sheet shows the same reason text instead of a bare "refused".

- **F53** **The pin button shows its action, not its state**, and says it once. An unpinned row drew `pin.slash` while its tooltip offered "Pin this version"; a pinned row drew `pin.fill` while offering to unpin. The icons are swapped so the button says what pressing it does.

  A pinned Ventoy row then said the same thing three times, "· kept as is" in the version line, a "Pinned" status label, and the button, so the status label is dropped for that state. The flashed-drive row keeps its label: there the pin control is a checkbox further down the panel, not an icon on the row, so the label is the only inline indicator.

## 17. v1.7.2 addendum: a build-behind row you can act on (2026-08-26)

- **F54** **`buildBehind` gets a button.** F46 was right that a newer servicing build is not a downloadable update and should not be counted as one, and then wrong about what to do next: the row showed "Newer build shipped" and offered no control at all, so the honest information became a dead end. The update button now appears for `buildBehind` as well as for `stale`. Nothing about the counting changes: it is still not in "N updates available", still not swept up by Update All, and still not a reason to notify.

- **F55a** **The pin sits at the trailing edge of every row.** Only some rows carry an update button, so with the pin in front of it the icon landed in a different place depending on the row's state, a column of pins that wandered left and right down the list. It is now last in the row, always, and lines up.

- **F55** **Every updatable row can be updated on demand.** The row's context menu gains "Update Now" / "Get ISO…", enabled whenever the assignment is not pinned and a release is resolved. An up-to-date row, or one whose installed file could not be recognised, is not a row the user should have to argue with. Pinned assignments stay exactly as they were: PRD F33 outranks this, and the file is off limits however the request arrives.

- **F56** **The Windows sheet says what the download will actually get you.** When release and media revision already match and only the build differs, the hand-off sheet states plainly that the newer build ships through Windows Update rather than in the ISO, so Microsoft's page will most likely return the same media, and that downloading it again is harmless, because Isotope reads the build out of whatever is saved. Without that line the version arrow ("26200.8037 → 26200.9168") quietly implies a newer ISO exists to be fetched.

## 18. v1.7.3 addendum: the Downloads watch actually watches (2026-08-27)

- **F57** **The watch uses the catalog's recognition pattern.** It built its own from the entry's *title* instead: "Windows 11" → `^Windows.*\.iso$`, which never matches Microsoft's own `Win11_25H2_English_x64_v2.iso`. The downloaded ISO sat in the folder while the sheet said "No matching ISO yet", and neither the poll nor Rescan could ever have found it. The catalog already carries the pattern that recognises this channel's media on a drive (F41); that is now the only thing consulted, so a name is defined in exactly one place.

- **F58** **A pattern that misses is never a dead end.** The sheet now also lists every *other* `.iso` in the folder, newest first, under a line saying nothing there is named the way this image usually is. A renamed download, or a vendor changing its naming, costs the user one extra click rather than sending them to a file dialog.

- **F59** **"Cannot read the folder" is not "your download has not arrived".** macOS gates access to Downloads, and a denied read looked exactly like an empty folder. The watch reports the difference, and the sheet says where to grant access.

## 19. v1.8 addendum: sizes on the drive (2026-08-27)

- **F60** **Every ISO on a drive shows what it takes up.** A stick's free space was visible; where it had gone was not. Each tracked assignment now carries its file's size on the version line ("25H2 v2 (build 26200.8037) → … · 8.47 GB"), and the two informational lists, recognised-but-untracked ISOs and unrecognised files, carry theirs too. Free space is read again with every scan and when an operation ends, so it follows copies and deletions.

  Sizes are read during the scan that lists the folder, and held with the rest of the scan's transient output, so they cannot describe a file the drive no longer has. A folder that cannot be read yields no sizes rather than an error: a size is a nicety, and it must never be the reason a scan fails or a row shows "Zero KB".

## 20. v1.8.1 addendum: replacing a file that shares its name (2026-08-27)

- **F61** **The pre-flight counts the file it is about to replace, whatever it is called.** A Ventoy stick with 589 MB free, holding an 8.47 GB Windows ISO, refused to place the same media again: *"does not have room — it is 7.95 GB short, even after removing the version being replaced"*. The message named the very file whose bytes it had declined to count.

  The cause was one line doing two jobs. The file being replaced plays two parts, and they are not the same file set:
  - its bytes are **reclaimable** before the copy, whatever it is named;
  - only a **differently named** one is deleted *after* the copy, because the rename at the end has already overwritten a file sharing the new name.

  Reading the second rule into the first left a same-named replacement with nothing reclaimable and a shortfall equal to its own size. The two are now derived separately, and `requiresReclaimFirst` (F18) deletes the outgoing file before the copy in this case, exactly as it already did for a differently named one.

  Unchanged, deliberately: a drive set to **keep old versions**, or an item the user asked to **keep as a pinned copy** (F6/F35), still reserves room for both. Those bytes are not Isotope's to spend, so such an update still fails honestly when the stick is too full.

## 21. v1.9 addendum: the app stays responsive while it copies (2026-08-27)

- **F62** **A copy must not cost the main thread.** The app showed a spinning cursor and stopped answering while copying an ISO, though the copy itself was already running off the main actor. The main thread was busy elsewhere, and three things were feeding it:

  1. **Regexes were recompiled on every use.** Matching a drive's unclaimed files against the catalog compiled one `NSRegularExpression` per file per channel, measured at 9.7 ms per pass over the 106-channel catalog, and the drive view did two passes per redraw. Compiled patterns are now kept; a repeat is a lookup. (Measured: 9.7 ms → 1.7 ms.)
  2. **The detection ran on every read.** `detectedISOs(on:)` recomputed the whole match each time a view asked, which is many times a second while a copy reports progress. It is computed once per scan, and once more when the catalog itself changes, so a new custom source still lights up a file already on the drive without waiting for a rescan.
  3. **Every 4 MiB chunk redrew the UI.** Progress now reaches the interface at most ten times a second; the rate estimator still sees every chunk, and the final report is never dropped, so the bar still finishes where it should. The flash pipeline gets the same treatment.

  Net effect: a redraw during a copy does no pattern matching at all, and gets asked for far less often.

## 22. v1.10 addendum: speed, time remaining, and clearing the download (2026-08-27)

- **F63** **Every transfer says how fast it is going and how long is left.** The measurements already existed: `TransferRateEstimator` feeds a rate and an ETA through every download, drive copy and flash, but only the Activity list printed them. The drive row, which is where a copy is actually watched, showed a bar and a phase name. Both drive rows (Ventoy and flashed) now carry "12.3 MB/s · 4 min left" under the phase, with the byte count in the tooltip, and all three surfaces format it through one helper so they cannot drift apart. Nothing is shown before the estimator has a usable reading, so there is no "0 bytes/s" flicker at the start of a copy.

- **F64** **A hand-downloaded ISO can clear itself up.** Windows media is fetched by the user and lands in Downloads, where an 8.5 GB file then sits forever. New setting, **on by default**: once the ISO is on the drive, the download is moved to the **Trash**.

  Deliberately the Trash and not deletion. The cache is Isotope's own and is deleted outright (F47); this is the user's file, in their own folder, and they may still want it for another machine, so the space comes back while the decision stays reversible. Two refusals: a file that lives on the drive itself is never touched (Choose File… can point at one, and trashing it would delete the image just placed), and a failure to trash is silent, because a file that could not be moved is not a failed update. The history line says where it went.

## 23. v1.11 addendum: a progress display that is telling the truth (2026-08-27)

- **F65** **The copy reports the device's speed, not the page cache's.** A copy to a Ventoy stick showed 81.5 MB/s, then 202.6 MB/s, with the ETA shortening as it went. Measured against the same drive at the same moment with `iostat`: the device was doing **10–17 MB/s**. macOS was absorbing the writes into RAM and returning immediately, so the figure on screen was the speed of memory. When the cache filled, the writes began blocking at the real rate and the estimate collapsed; the final `synchronize()` then sat at 100% for minutes draining the backlog, which is indistinguishable from a hang. (The app was caught in an uninterruptible I/O wait doing exactly that.)

  Both ends of the copy now set `F_NOCACHE`, so each write waits for the device and the rate shown is the rate happening, from the first chunk, not after the illusion runs out. It also stops an 8 GB ISO from evicting everything else from the page cache on its way past. Total time is unchanged: the bytes were always going to take as long as they take.

- **F66** **The flush is part of the copy, and says so.** `ChunkedCopy` announces the final `synchronize()` so the operation switches to "Finishing" rather than sitting at 100% under "Copying to drive".

- **F67** **The two progress bars quote the same number.** Activity's bar is the width of the window and the drive row's is 70 points, so an identical 10% looked like two different amounts of progress. Both rows now spell the percentage out beside the phase ("Copying to drive · 10%").

## 24. v1.11.1 addendum: when the drive fills up, say so (2026-08-27)

Measured on the reporting user's own stick, 256 MB written twice:

| | apparent rate | true rate | final flush |
|---|---|---|---|
| buffered (before F65) | 11,249 MB/s | 11.7 MB/s | 22.8 s |
| `F_NOCACHE` (after) | 8.1 MB/s | 8.1 MB/s | 0.0 s |

The same copy, told two different ways. Scaled to an 8.47 GB ISO, that 22.8 s flush is roughly twelve minutes of an app that appears to have hung at 100%.

- **F68** **A full drive is named, not paraphrased.** The copy that prompted this ran for twelve minutes and then failed with *"The copied file is not the same size as the source. It was discarded; try again."*, a symptom offered as a diagnosis after twelve minutes of waiting. What actually happened is that the volume filled up: an 8.47 GB ISO onto a stick with barely 8.5 GB free.
  - `ChunkedCopy` recognises out-of-space in all three shapes it arrives in (Cocoa's `NSFileWriteOutOfSpaceError`, a bare POSIX `ENOSPC`, and a Cocoa error merely wrapping one) and reports `driveFull`, which the engine turns into the existing "does not have room" error with the shortfall the copy actually discovered.
  - The size check that catches everything else now says which figure it got and which it wanted, and that a short file means the drive filled up.
  - With `F_NOCACHE` (F65) this surfaces on the write that will not fit rather than at the flush twelve minutes later.

- **F69** **A wider margin for large images.** The pre-flight allowed that copy: 64 MB of headroom against 8.47 GB is 0.75%, and free space on exFAT is not accurate to 0.75%. Cluster rounding, directory growth and the allocation table all live inside that. Large transfers now reserve 1% (85 MB for this ISO), which turns a twelve-minute failure into an instant, accurate refusal. Small transfers keep 5% of themselves, unchanged.

## 25. v1.11.2 addendum — holding the current media is up to date (2026-08-27)

- **F70** **A servicing build behind the media is not a state of the row.** After a Windows ISO was placed successfully, the row went on saying **"Newer build shipped"** with a "Get ISO…" button beside it. The drive held `Win11_25H2_English_x64_v2.iso` — exactly what Microsoft serves — and its build (26200.8037) trailed the current serviced build (26200.9168), as it always will: servicing ships through Windows Update, not in the ISO.

  So the advisory could never clear, on any Windows row, ever — next to a button that would re-download the identical file, which on the reporting user's stick is a fourteen-minute round trip. That is worse than saying nothing.

  The rule is now: **the media revision answers the question wherever it can.** Same release, same revision → up to date, full stop. The build is raised only where the revision cannot answer *on the installed side*: media not named the way Microsoft names it, while the latest side has a served revision to stand beside. There a newer build is the one hint that newer media might exist, and `buildBehind` survives for exactly that case.

  The build is never raised when **no revision is served at all**. Windows 11 26H2's product edition (3813) names a build (`Windows 11 Client - Build 26300.9457`), not a release, so the connector yields no revision, and a freshly downloaded `Win11_26H2_English_x64.iso` (build 26300.9457) trails release health (26300.10075) by design. Where the latest Windows release carries no media revision, the build comparison is skipped and a level release is up to date; the build stays on the version line.

  Two consequences, accepted on purpose:
  - While an edition's SKU names only a build (Windows 11 26H2, edition 3813), a media reissue (a "v2") cannot be detected, and the app says up to date.
  - A transient connector failure for an edition that does serve revisions (Windows 10) also yields no revision, so a "Newer build shipped" row drops to up to date until the next successful check.

  The build gap has not been hidden: it is still on the version line, and the up-to-date tick now carries a tooltip saying which build the media holds, which build is current, and that the difference ships through Windows Update.

  This is a correction to F46, which introduced `buildBehind` as an advisory, and to F54, which then gave it a button. Both were reasonable in isolation; together they produced a row that nagged forever about something no download could fix.

## 26. v1.12 addendum — deleting ISOs, and eject from the sidebar (2026-10-05)

- **F71** **An ISO can be deleted from the drive.** Until now removing an assignment only stopped tracking it, and nothing on a drive could be deleted except by the update that replaced it. Freeing space meant going to Finder.
  - **One entry point, two outcomes.** An assignment row's **Remove…** (context menu or swipe) opens one confirmation with **Remove and Delete ISO** and **Stop Tracking, Keep File**. Untracking and deleting are the same decision ("I don't want this here") at different strengths, so they are offered side by side, not as two menu items the user has to tell apart. The dialog names the file and the space it frees.
  - **Untracked files too.** Rows under "Found on this drive" and "Unrecognised files" have **Delete from Drive…** in their context menu, behind its own confirmation. F7/F22 still hold in the sense that matters: Isotope never deletes these files *on its own*.
  - **Permanent, not the Trash.** On a removable volume the Trash is `.Trashes` on the same stick, so the space would stay used, and freeing space is the main reason to delete.
  - **Refused when** the drive is disconnected or read-only, an update is in flight on it, or another assignment still holds the same file. When the delete is refused or fails, the assignment is kept. A successful delete is recorded in Activity with the space freed.
- **F72** **Eject on the sidebar row.** A connected drive's sidebar row carries an eject button, as Finder's does. It works for Ventoy and flashed drives alike and is disabled while the drive has an update in flight (F23).

## 27. v1.13 addendum — downloading from the fastest mirror (2026-10-17)

- **F73** **A download comes from whichever official mirror is fastest for this user.** Every catalog download came from one URL, and one origin can be slow or far away: a measured 4.6 MB/s from a single server on a line with 35 MB/s to spare. Distributions publish mirror networks for exactly this reason; the catalog now uses them.
  - **The catalog lists mirrors as prefix rewrites.** An entry (or a channel, overriding it) may carry `mirrors: [{"from": "https://releases.ubuntu.com/", "to": ["https://mirrors.kernel.org/ubuntu-releases/", …]}]`. A resolved ISO URL starting with `from` also exists under each `to`. Only https mirrors are used. Every rule is checked against the live mirror before it ships, and `verify-catalog` re-checks them on every run, as warnings that never fail it.
  - **Isotope measures rather than guesses where the user is.** Before a fresh download, it asks the original and each mirror for the file's first MiB at once and times the answers, connection setup included. A mirror counts only if it answers with part of a file of exactly the expected size; it replaces the original only if it was at least 25% faster, so one noisy sample does not flip the choice. Probing waits at most 6 seconds, and no longer than twice the first good answer once one is in.
  - **A mirror can make a download faster, never make it fail.** A mirror that refuses, or drops before sending a byte, hands over to the next source, and the original is always on the list. The SHA-256 from the original's checksum file is verified exactly as before, whichever server sent the bytes, and a mirror that served a file failing it is not used again that session.
  - **Visible and optional.** The Activity row says "Finding the fastest mirror" while probing, and both Cancel and Pause work during it. The history line names the mirror when one was used. Settings → Downloads → **Download from the fastest mirror**, on by default; off, every download comes from the catalog's own URL and no mirror is contacted. A resumed download never probes: its resume data is tied to the server it started on.

## 28. v1.14 addendum — a flashed drive that changed is not offered a flash (2026-12-04)

- **F74** **A flashed drive whose contents changed is not offered a flash, and neither is a Ventoy drive.** F40 flagged "contents changed" when a registered flashed stick's volume label stopped fitting its record, but only as a banner: the drive page kept its "Update available" label and a live "Flash Update…" button, so a stick that had since been erased and set up as a Ventoy drive (data volume "Ventoy", EFI partition "VTOYEFI") would have been offered an erase of the Ventoy install and every ISO on it. Now:
  - **A Ventoy layout is never flashed.** A device fails the flash safety gate with its own reason, at the confirmation, again at write time (F29/F31, before anything is unmounted), and at flashed-drive registration, when either signal shows. *Names:* a partition named "Ventoy" or "VTOYEFI". *Structure:* partition 2 is an EFI partition (MBR 0xEF or the GPT ESP type) of 32 MiB, give or take 1 MiB; partition 1 is a larger non-EFI one; partition 2 starts where partition 1 ends (no overlap, at most 1 MiB gap) and ends within 4 MiB of the end of the device. The structure is there because it was measured that DiskArbitration names a FAT or exFAT data partition without mounting it but reports **no** name for an EFI-type partition, so "VTOYEFI" never appears on a real stick and a Ventoy drive whose data volume was renamed would pass a name check. Partition offsets come from IOKit (the media's "Base"), since DiskArbitration does not report them. The offset rules are what keep real hybrid ISOs out: Void's image builder makes a 32 MiB 0xEF partition too, but it starts inside the ISO partition; Fedora's appended EFI partition is 30 MiB, Ubuntu's 5 MiB, Arch's 109 MiB; and none of them ends at the end of a stick. The first 64 KiB of the current ISO of Void, Ubuntu, Fedora Workstation Live, Debian netinst, Arch, Clonezilla, Linux Mint and openSUSE Tumbleweed were measured on 2026-12-04 and are committed as fixtures (`IsotopeCore/Tests/IsotopeCoreTests/Fixtures/PartitionTables`), and none of them matches under either its MBR or its GPT reading, on sticks from 2 GB to 128 GB or exactly the size of the image. The Ventoy fixtures are constructed from Ventoy's documented layout, not read from a stick (Ventoy2Disk writes the table per device); the 32 MiB / FAT16 / `VTOYEFI` payload was checked against Ventoy 1.1.18's own `ventoy.disk.img`. A Ventoy stick installed with "reserve space at the end of the disk" is not matched by the structure, only by its names. If the device's partitions cannot all be read (the registry listing failed, the whole disk is still busy publishing its partitions, or a partition the system lists has no description, offset, size or type), the write-time check refuses with a "wait and try again" reason rather than fall back to the names it did get. The device stays in the device list, so an already registered flashed drive that turned into a Ventoy drive is found and explained rather than shown as unplugged. This holds whether or not the entry has a label pattern and whether or not anything is recorded as installed. Once raised, the warning and the hold stay until a scan that read every partition either finds something that is not Ventoy (a label that is not Ventoy, or a described layout that is not Ventoy's shape, named or not) or finds the device blank (the whole device was read while idle and lists no partitions, whatever partition scheme it still reports, as after `diskutil eraseDisk free` or an empty GPT or MBR); a sweep that sees nothing, a device that was not scanned, or a partial scan does not lift it. Change Image does not lift it either. The user's way out is to register the stick as a Ventoy drive (unregister the flashed entry first), or to erase it in Disk Utility before reusing it for a flashed image.
  - **Changed contents withhold the update.** A registered flashed drive that records an installed image, and whose label no longer fits that entry's pattern (F40: the same entry at another version still just updates the recorded version), shows "Contents changed" in place of "Update available", has its Flash button disabled, gets a confirmation with no Flash button, and raises no update notification. A drive that has never been flashed has nothing recorded to contradict, so it gets neither the warning nor the hold, and its first flash is still offered. The warning and the hold are the same state: the banner is shown exactly when the offer is held. The hold is derived from the attached device and the F40 issue, never stored. The flash start (`startFlash`) re-checks it, and says why when it refuses, so a confirmation built before the stick changed does nothing; the engine's own checks cover the Ventoy layout and the unreadable partition table, and its second gate check, after the download, asks the store whether the offer has been withdrawn since (a contents warning that appeared while the image downloaded), so a confirmation also lapses if the contents change during the download.
  - **The user answers the warning with Change Image.** Choosing the image the drive is already recorded as holding, while the hold applies, drops the stale record ("Never flashed") and the warning with it, so it does not come back; choosing another image replaces the record as before and re-checks the device against it. Unregistering also works. A Ventoy layout cannot be answered away this way. A Ventoy warning is lifted only by the rule in the first bullet, not by choosing an image.
  - **The check runs when the evidence exists.** DiskArbitration announces a device before macOS has mounted its volumes, so a volume mounting sweeps the flashed drives again. A newly attached flashed drive's update notice waits until the device has a mounted volume (what the label check can use; partition names that appear earlier do not count) or shows a Ventoy layout, and until every partition was read, so no "update available" is posted for a stick that turns out to be re-imaged or a Ventoy drive. A stick that mounts nothing is announced after 5 seconds, and the device is read again at that moment, so labels that appeared without a mount callback are used before deciding. If the scan is still incomplete then, the wait is extended up to three more times and the notice is then skipped (the drive page still shows the update); the drive stays on a list of unannounced drives, and the first later sweep (a mount, Rescan) that finds the device complete announces it, unless it is a Ventoy drive. While Isotope is writing, verifying or finishing a flash on the drive, the sweep leaves the record alone: the new image's own mount is not a stick re-imaged elsewhere and writes no history line.
  - **The stick that was confirmed is the stick that is written.** A BSD name can be handed to a different stick between the confirmation and the write. A catalog flash now carries the USB identity of the device the user confirmed. Starting it refuses unless the same device is still attached at the same BSD name; the engine then compares a fresh enumeration's identity before the download, again after it (together with the contents hold), and a third time after the administrator prompt returns and before the first byte is written, closing the descriptor and aborting on any mismatch (and, when the stick is still the confirmed one and only the check was inconclusive, putting it back as it was found). If the confirmed stick reported a serial, the stick it is compared with must report the same one; a stick that reports none is not accepted as it. A local-file flash carries the identity too and is refused, with the reason shown, by the same checks; a registration made for it is undone if the start is refused. Nothing is written to a stick that was not confirmed.
  - On disk nothing changes: no field was added to `drives.json`, and the hold is not persisted.

## 29. 2026 redesign addendum — the brand, and pages that say what matters (2026-12-11)

- **F75** **Isotope looks like the rest of Sahil's apps and every page has a clear order.** The app used stock SwiftUI lists, grouped forms and prominent buttons, so every page read at the same weight. It now uses the shared brand (white or `#111111` ground, ink text, lime as the only accent, Archivo) and the page rules in SahilUX/sahil-design `design.md` §1e, as DESIGN §5 lays out.
  - **One primary per flow.** A page or sheet that leads somewhere has one filled action at the bottom (Update All, Register, Update, Save, Place on Drive). List pages add with a + at the top right.
  - **Rows are for reading, sheets are for acting.** An assignment row opens a sheet with its Update, policy and Remove; files on a drive, drive settings and catalog entries open sheets too. Nothing the user could do before is gone; some of it is one click deeper.
  - **Destructive actions look destructive.** Unregister, Remove, Delete from Drive, Delete Source and Clear Update History are filled red, sit alone at the bottom, and always confirm in a sheet that names the drive or file. Erase and Flash is red too.
  - **Brand colours always.** Light and dark follow macOS, both in the brand palette. There is no "use system colours" option.
  - **About** (Settings and the app menu): version and build, Made by Sahil Saleem, the privacy policy at `https://sahilsaleem.com/apps/isotope/privacy`, feedback to `support@sahilsaleem.com`, the licence and the source. These open in the browser or mail app only when clicked; Isotope itself contacts none of them (N7).
- **F71 (amended)** The assignment's **Remove…** is on its own sheet (opened from the row) and stays in the row's context menu; the swipe action is gone. Both open the same confirmation with both outcomes. Untracked and unrecognised files are listed under **Files on drive**, where each file's sheet has **Delete from Drive…** behind its own confirmation.
- **F72 (amended)** Eject moved from a button on the sidebar row to the drive's own page (plain-text **Eject**, same rules), with **Eject** kept in the sidebar row's context menu as a shortcut.

## 30. Unregister addendum — reachable from the sidebar, and never greyed out without a reason (2026-12-18)

- **F5 (amended)** **Unregister is in two places and says why when it is unavailable.** It was only in the drive's settings sheet, behind a small gear, and its button went grey with no explanation while the drive had work in flight (F23), so "I can't unregister" was the whole report. Now every drive's sidebar row, connected or not, has **Unregister “name”…** in its right-click menu, which opens the same confirmation as the settings sheet (nothing on the drive is deleted, erased or changed) and calls the same store action. When Unregister is unavailable, both places say why: "Wait for this drive's downloads and updates to finish, or cancel them in Activity" ("download and flash" for a flashed drive), or, when one of them is a paused download, that it is still queued and must be resumed or cancelled. The store refuses an unregister while the drive has work in flight, so a confirmation left open while an update started cannot pull the drive out from under it. The confirmation names the drive it was opened for and unregisters exactly that one once every sheet has closed, and switching to another drive (another window, a notification) closes the drive page's sheets instead of retargeting them.
- **F23 (amended)** The in-flight rule is unchanged: it is set when an update or flash is queued and cleared when the last one for that drive succeeds, fails or is cancelled. A paused download is still in flight.

## 30. The Ventoy release on a Ventoy drive (2026-12-23)

- **F76** **A Ventoy drive can show which Ventoy it carries, and says so when it predates the new Secure Boot CA.** Ventoy 1.1.14 updated its Secure Boot shim "to solve the UEFI CA 2023 issue"; "the new release use a new CA, so you need to enroll the new key for the first boot time" (Ventoy's release notes for 1.1.14 to 1.1.16). Nothing in Isotope said which Ventoy a stick had.
  - **Where it comes from.** Partition 2 of a Ventoy disk (VTOYEFI, 32 MB, FAT16) holds `/grub/grub.cfg` with `set VENTOY_VERSION="1.1.18"`. Isotope reads that value, the same way Ventoy2Disk does.
  - **Only when asked.** A **Check Ventoy version** button on a registered Ventoy drive's page starts the check. Nothing reads the stick on connect, on launch or on a timer. The button is enabled only while the drive is attached and no update, copy or flash is running on it (delete and eject are instant and cannot overlap), and is disabled while a check runs.
  - **No mount, one administrator prompt.** Partition 2's device node is `root:operator` and unreadable to a plain user, and macOS does not mount that partition, so Isotope opens `/dev/rdiskNs2` through `authopen`, the way a flash does: one standard macOS administrator prompt, nothing stored. The open is **read-only** (`O_RDONLY`); no code path of this feature has a way to ask for write access, and a descriptor that came back writable would be closed unused. Reads are 4096-byte aligned blocks, at most 1 MB in total (about 125 KB in practice: boot sector, a few FAT blocks, the root and `grub` directories, and `grub.cfg` up to the version line), and the descriptor is closed as soon as they are in.
  - **Only the right partition.** Before anything is opened: the registered drive's volume must be partition 1 of its whole disk (same volume UUID), and the partition read must be partition 2 of that same whole disk, 16-64 MB, of MBR type 0xEF or the GPT EFI System type, named VTOYEFI when a name is reported, on a disk that passes the registration gates (external, removable, USB, whole, not the boot disk). Then, because the prompt can stay open for minutes, the disk is described again after it is answered and again after the read: if it is not the same volume, disk and partition (a different stick at the same path), nothing is read or kept. **Nothing else the user can start runs on the disk meanwhile**. From the moment the button is pressed until the read has finished, which includes the administrator prompt, the open, the read and the close, eject, delete, copy, update, flash and unregister are refused on that physical disk, and leftover `.part` files stay until the drive is next connected or rescanned, whichever registration they come from, with "Isotope is checking this drive's Ventoy version. Finish or cancel the password prompt first." A resume offer is disabled for the same time. A prompt left open therefore blocks writes to that one stick (an identical stick on another port is not affected, unless macOS lists the held stick first and a flashed drive could be either, in which case that drive waits too, but one that takes over the held stick's disk name is refused too, because `authopen` opens by name), until it is answered or cancelled, or for at most three minutes, after which Isotope stops waiting for it and the check reports "unknown"; unplugging or remounting the stick does not end the hold, because the prompt is still waiting for it, and a stick that has a serial, or one that returns under the same name, stays covered when it is plugged back in (an identical stick without a serial that comes back under a new name cannot be told from any other, and is not recognised). If a flash is refused, its confirmation sheet stays open and says why. An update, copy or flash is admitted in the same step as its start check, so a read cannot take the disk in the moment before the engine marks the operation busy, and a read cannot start while one is on its way. If something began before the read got as far as the prompt, the read does not start. The filesystem itself must be a FAT volume no bigger than the partition whose boot sector label, when it has one, is VTOYEFI.
  - **Shown, not stored.** The drive's page reads "Ventoy 1.1.18", or "Ventoy version unknown" when it could not be read (the reason is in the tooltip). The result is kept in memory only and dropped when the drive is unplugged or unregistered; `drives.json` and every other file are unchanged. Below 1.1.14 a notice says: "This drive has Ventoy X. Ventoy 1.1.14 updated its Secure Boot shim to solve the UEFI CA 2023 issue and uses a new CA, so with Secure Boot on you enrol the new key the first time you boot an updated drive. Update Ventoy on this drive to the latest release with Ventoy2Disk; 1.1.15 and 1.1.16 fixed boot issues. Isotope does not update Ventoy itself." An unknown version gets no notice.
  - **What 1.1.19 lists.** Below 1.1.19, on a drive that tracks Ubuntu Server or NixOS (pinned or not), one line says what Ventoy 1.1.19 (4 December 2026) lists for it: a fix for a storage probe problem in Ubuntu Server 22.04, 24.04 and 26.04, a fix for booting NixOS 26.05 and later, or both. It names only what the drive tracks, blocks nothing, and does not say that either system fails on the installed Ventoy, which is not established. When the 1.1.14 notice applies too, the two are one callout.

## 31. A drive macOS will not let Isotope read (2026-12-23)

- **F77** **When macOS refuses access to a drive's ISO folder, the page says where to allow it.** The banner showed only the system's error. When that error is a permission error (`NSFileReadNoPermissionError`, `EPERM` or `EACCES`, directly or as an underlying error), it now adds: "Allow Isotope in System Settings → Privacy & Security → Files and Folders → Isotope → Removable Volumes, then press Rescan." Any other error keeps its text.

## 32. Failure addendum: offline checks and failed updates (2026-12-23)

- **F14 (amended)** When every failed channel failed because the Mac has no connection, the Catalog says the Mac was offline at the last check instead of counting broken channels. Last known releases are kept, as before.
- **F24 (amended)** A failed update's sheet in Activity has **Show Drive**, which opens the drive it was for while that drive is still registered. The update is started and confirmed there as usual; nothing retries a write by itself.
- **N8** `NSRemovableVolumesUsageDescription` tells the user why Isotope reads USB drives if macOS asks for access to removable volumes.
- **F74 (amended)** A flashed drive whose source has no volume-label pattern and no content probe (custom sources; every flashable catalog channel has one or the other) is held as "contents changed" when its layout is that of a data stick: a FAT, exFAT, NTFS, HFS+ or APFS partition larger than half the device that reaches its end. A written image ends at its own size, so it does not match unless it ends within 144 MiB of the end of its stick or grew a data partition on first boot; Change Image answers the warning then. An unpartitioned stick is not recognised this way.

## 33. Add, not update (2026-12-23)

- **F78** **An ISO that is not on the drive is something to add, not an update.** An assignment with nothing installed was counted, labelled and announced as an update ("Not installed → 24.04.4", "Update All").
  - **Wording.** The assignment's sheet, its row's context menu and the confirmation say **Add**; the row reads **To add** and its version line shows the release that would be added. An installed, outdated ISO still says **Update**, and Windows manual entries keep **Get ISO…**.
  - **Counts** (drive page, sidebar, All Drives): "1 to add", "2 updates available" or both ("1 update available · 1 to add"). The drive's button is **Update All**, **Add All** or **Add and Update All**, and the confirmation words itself the same way.
  - **History and notices** say "added to" for a first placement and "updated on" for a replacement ("flashed to" for a flashed drive's first image). `history.json` is unchanged: the wording is in the message text.
  - **Flashed drives** keep their Flash wording. One that records no image counts as "1 to flash", never as an update.
- **F16 (amended)** A connect notice never lists an ISO that was never on the drive.
- **F79** **A running download is controlled where the ISO is.** The assignment's sheet and its row's context menu offer the same **Pause** / **Resume** and **Cancel** as Activity, for the same states.
- **F75 (amended)** About has **Support my work**, opening `https://pay.ziina.com/sahil` in the browser when clicked. It unlocks nothing.

## 34. Update notices for drives that are not plugged in (2026-12-23)

- **F80** **A drive is told about an update whether or not it is plugged in, once.** A notice was posted only when a drive connected, and was remembered until the app quit, so an unplugged stick stayed silent and a replug after a relaunch repeated itself.
  - **When.** After each catalog check (launch, periodic, manual), every registered drive's last recorded contents are compared with the latest releases.
  - **Once.** One notification per drive listing the updates not yet announced; each release is announced once per drive, ever, across relaunches and reconnects. An announcement is remembered only when the system accepted the notification, so with notifications off or not allowed none is marked. One thing is remembered without a notice, also when macOS doesn't allow notices: a Windows revision first seen after its release was announced (see Windows reissues). `drives.json` gains an optional `announcedReleases` list per drive.
  - **Quiet:** pinned, not installed, unknown version, build behind, a flashed drive on hold or with a failed flash, a drive with a warning, an unregistered drive. Only a release checked successfully since launch is announced, so a failed or offline check announces nothing; a plugged-in drive whose cached releases are under 6 hours old, which its mount does not re-check, is the exception. A removed source announces nothing, and a running or paused operation silences only its own ISO.
  - **Windows reissues.** A check that cannot read the media revision says nothing about a release already announced. A revision first seen after that announces only if the drive holds that release in an older issue. A higher revision than the one announced is announced, including one that follows a revision seen quietly. A release older than one already announced for that channel on that drive says nothing.
  - **Connected drives** are announced only after their scan, and flashed drives after the label wait, never from what was recorded earlier.
  - **An unplugged drive** with known updates says so in the sidebar, All Drives and its page, "as of the last scan" with the last-seen date, and asks to be plugged in first. Its dot stays grey (F42), and Update, Add and Flash stay unavailable. Its notification says it is not plugged in, and clicking it opens the drive's page.
- **F16 (amended)** The notice is no longer only a connect notice, and the in-memory "already announced" rule is replaced by F80's. A drive plugged in with an announced update shows it in the app and posts nothing.

## 35. Registering as Ventoy checks for Ventoy (2026-12-23)

- **F81** **A volume without Ventoy is not registered as a Ventoy drive unnoticed.** Any volume could be registered, and ISOs copied to a stick without Ventoy do not boot.
  - **Check.** After the volume is picked, its whole device is found among the attached USB devices by volume UUID and the F74 Ventoy check (names and partition layout) is run on the device list. Nothing on the chosen volume is opened, read or written, and there is no password prompt.
  - **Found:** registered as before.
  - **Not found:** not registered yet. The sheet says Isotope didn't find Ventoy, that without it ISOs copied to the drive won't boot, and suggests installing Ventoy or registering a flashed drive, with **Register Anyway** and **Cancel**. The wording is "didn't find", because reserved space at the end of the disk plus a renamed data volume escapes the check.
  - **Can't tell** (device not listed, or its partition data incomplete): the sheet says Isotope couldn't check, with the same two buttons.
  - Several attached devices with the same volume UUID that disagree count as "can't tell". "Register Anyway" covers only the volume it warned about; a different volume at that path is checked again.
  - Existing registrations are not re-checked.


## 36. Naming the download server (2026-12-23)

- **F82** **The server is named while downloading.** Activity's detail and the ISO's sheet show the host that is sending the file, after any redirect. Nothing is shown while probing, verifying, copying or paused, or if the host is unknown.

## 37. Resuming never deletes an ISO (2026-12-23)

- **F84** **A resumed download keeps the ISO it would have replaced.** An interrupted download did not record whether the user had chosen "Keep current version" (F35), so Resume deleted the old ISO, and it took the newest release instead of the confirmed one. Until both are recorded:
  - Resume leaves the old ISO on the drive as a pinned copy (a plain extra file on a drive set to keep old versions), and its sheet says so. If both don't fit, the update stops and nothing is deleted.
  - The engine refuses to overwrite any file on the drive for a resume, before the download, before the copy and before the rename.
  - A confirmed update never overwrites a file that a "Keep as is" assignment holds (F33), and does not delete an old ISO that another assignment also holds. Two channels that lead to the same ISO still both update.
  - Resume is refused, with the reason and **Show Drive**, when the release has changed or has no checksum to compare, when an ISO tracked on the drive has the same file name, when the assignment is now "Keep as is", and for a flashed drive. Confirming again on the drive's page carries on from the partial file if the release is the same.
  - "Resume downloads automatically" (F19) follows the same rules; what they refuse stays offered in Activity. Resume waits while the same ISO is already being updated.

## 38. Several downloads for one drive (2026-12-23)

- **F83** **One drive's ISOs download side by side.** "Concurrent downloads" is 2 by default, but updates for one drive ran strictly one after the other, so the setting only helped with a second drive.
  - **Downloads** for one drive run at the same time, up to the setting. The setting still limits all drives together.
  - **Copies** to one drive stay one at a time, in the order the downloads finish. A downloaded ISO whose drive is busy says "Waiting for the drive". It cannot be paused, and cancelling it ends it at once and keeps the download.
  - **Room.** An ISO downloads ahead of its turn only if everything downloaded or downloading and not yet on a drive, plus this one, fits the cache limit and leaves 2 GB free on the Mac. Otherwise it waits as "Queued" until there is room, as before F83. Lack of room never fails an update that would have worked one at a time.
  - **Unknown sizes.** If the catalog source does not give an ISO's size and another update for that drive is under way, its download server is asked for the size (one HEAD request, never a download). If it does not say, the ISO waits.
  - **The drive is looked at again** when its turn comes: if it was unplugged, made read-only, or given another ISO folder in the meantime, that is what counts.
  - **Only the confirmed ISO is replaced.** An update deletes or overwrites the installed ISO only if it is the file the confirmation named, its assignment still exists and it is not pinned. Any other file is kept: the new ISO goes beside it if it fits, and otherwise, or if the file already has the new ISO's name, the update fails and says which file is in the way. A file of that name that Isotope itself just wrote from the same download, may be overwritten, and so may another assignment's file of that name if the confirmation named it (F86) or it is the same ISO, so two channels that lead to the same ISO both update. If the assignment was pinned in the meantime, nothing on the drive changes.
  - **Short of room.** An ISO that does not fit waits while an update confirmed earlier for that drive is unfinished, because that one may free the room. It is tried again each time an update for the drive ends, ahead of the others waiting, and fails only when no earlier one is left.
  - **The drive stays busy** throughout: Eject, Unregister, deleting and flashing are unavailable while anything for it is downloading, waiting or copying.
- **F18 (amended)** The free-space check and everything after it happen in the drive's turn (F83). When the old ISO has to go before the copy, the download is first checked to be there, whole and readable.
- **F19 (amended)** The limit on concurrent downloads applies within one drive too. Only a download that is really transferring, or looking for a mirror, shows as paused. Lowering the limit takes effect as running downloads end, also while others are queued. Once the app is quitting, no further download or copy starts. If it waits for a copy first (§52), that holds from the end of the wait.
- **F20 (amended)** The cache limit also bounds how much is downloaded ahead of the drives. A file is protected from eviction from the moment it enters the cache until its copy ends.
- **F84 (amended)** An interrupted download now records the installed ISO its confirmation named, and Resume may replace exactly that one, also when it has the new ISO's name. A record without it (from an earlier version, confirmed with "Keep current version", or with nothing installed) still deletes and overwrites nothing. The names of "Keep as is" files are read again right before the new ISO takes its name. Names are compared without regard to case, as exFAT does.

## 39. Reconnecting after a lost connection (2026-12-23)

- **F85** **A download that loses its connection tries again by itself.** One minute without data ended a download of several GB with "The request timed out", and nothing tried again.
  - **When.** Only for a lost connection: a timeout, a dropped connection, no internet, or a server that cannot be found or reached. An HTTP error, a wrong checksum or size, a full disk and a cancel end the download as before. Another mirror that has not been tried yet comes first (F73).
  - **How often.** Up to four times, after 5, 15, 45 and 120 seconds. Once 16 MB more have arrived than at the last failure, the count starts again. After the fourth try the download fails, and what arrived is kept.
  - **Carrying on.** It continues from the bytes already on the Mac. If nothing had arrived, it asks again from the start. If bytes had arrived but macOS could not keep them, Isotope does not fetch the whole file again unasked: the download fails and says that trying again starts from the beginning.
  - **Meanwhile** the operation says "Reconnecting" and shows how much has arrived. It gives its place to another queued download and takes one again to retry. Pause holds it, Resume tries at once, Cancel ends it. Quitting keeps the offer to resume.
  - **A refused partial file.** If the server answers a request for the rest with an HTTP error, the partial file is dropped and the download starts over once, from the fastest server.
  - **A partial file that is gone.** macOS can delete it while the offer to resume still stands: its clean-up job for temporary folders is set to files older than 3 days (read on macOS 27). The offer then says "starts from the beginning" instead of a size, and a failed download's button says **Start Over**. The download starts from zero without an error (measured on macOS 27.0.1).
- **F19 (amended)** A download between two attempts can be paused and cancelled too (F85). Cancelling it deletes what had arrived, as for a running download.

## 40. Resuming a failed download (2026-12-23)

- **F86** **A failed download can be resumed where it failed.** After a failure the sheet offered only Done and Show Drive. The offer to resume appeared after a relaunch, and it did not know everything the user had confirmed.
  - **Where.** A failed download has **Resume** on its row and in its sheet in Activity, with how much is downloaded. If nothing was kept, the button says **Start Over**. Show Drive stays. A failed copy, a wrong checksum and a full drive are as before.
  - **One row per download.** While the failed operation is listed, the same download is not listed under "Interrupted downloads". It appears there after "Clear finished". A new try takes the place of the failed row.
  - **Without asking** only if it is still the update the user confirmed: the same release, the same installed ISO on the drive, the same "keep old versions" setting and ISO folder. The choice to keep the current version as a pinned copy is remembered and followed. If the source has no checksum, the version must match too. No other assignment may hold a file with the new ISO's name, unless Isotope placed this same ISO there for a second channel that leads to it.
  - **Otherwise** the button reads **Resume…** (or **Start Over…**) and opens the normal update confirmation, after saying what changed. If "Keep current version" was ticked and the same ISO is still installed, it is ticked again.
  - **The confirmation names another system's ISO that it replaces.** If, when it opens, another assignment holds a different ISO under the new one's name, the confirmation warns with the file name and the system it belongs to, for ordinary updates too. There is no warning for the same ISO from a second channel. If that assignment is "Keep as is", the warning says the file is not replaced. Two updates that bring the same file name, and the two Windows routes, are in section 43.
  - **Not at all**, with the reason, when the drive is not connected or read-only, when the drive or assignment is gone, when it is now "Keep as is", when a "Keep as is" ISO has the new one's file name, when no release is known, for an ISO from its publisher's own page, and for a flashed drive, which is confirmed again on its page.
  - A successful flash ends the offer for its download. So does any resume whose download finished or was cancelled while transferring or waiting for a download slot, also if the copy then fails or the checksum is wrong.
  - **Another release at the same address.** Without a checksum, what was downloaded is continued only for the version it is recorded for. An earlier Isotope recorded no version, so such a download starts over once.
- **F19 (amended)** What the user confirmed is recorded with an interrupted download. "Resume downloads automatically" starts only what F86 allows without asking; the rest stays offered in Activity. Cancelling a paused download deletes what had arrived.
- **F17 (amended)** The confirmation of an update names another assignment's ISO that it would replace (F86).
- **F84 (amended)** A record that does not hold everything that was confirmed, as from an earlier version, no longer resumes with the old ISO kept as a pinned copy. It opens the confirmation. A different ISO of the same name that another assignment tracks opens the confirmation too, instead of refusing the resume; only one that is "Keep as is" still refuses it.

## 41. Rescanning during an update (2026-12-24)

- **F7 (amended)** **Rescan is available while an update runs, and costs it nothing.** So is every scan that comes by itself: after a mount and after a catalog check.
  - The `.part` file of a running copy stays. Leftovers of an earlier copy are deleted only when nothing is being copied to the drive and no Ventoy check has its disk (F76).
  - If the update deleted the old ISO first to make room (F18), a scan during the copy does not log that ISO as "no longer on the drive".
  - An old ISO kept with "Keep current version" (F35) becomes a pinned copy also when a scan finds the new ISO before the update is recorded.

## 42. Changing a drive's settings during an update (2026-12-24)

- **F83 (amended)** **A change made after the confirmation counts, whenever it is made**: while the ISO downloads, while it waits for the drive, and while it is copied. The drive's record is read again when its turn comes, right before an old ISO is deleted to make room, and after the copy.
  - **Set to "Keep as is", or removed from the drive.** The update stops, a partial copy is deleted, and the old ISO stays. Before, the new ISO was still copied for a removed assignment, and nothing tracked it.
  - **"Keep old versions" turned on.** The old ISO stays beside the new one. If both don't fit, or they have the same name, the update fails and the old ISO stays. A copy confirmed with "Keep current version" is still pinned.
  - **The old ISO now belongs to another assignment.** It stays. A file with the new ISO's name that another assignment has claimed since the confirmation is not overwritten either.
  - **Another ISO folder.** The new ISO goes to the new folder, also when the change came during the copy. Nothing is deleted or overwritten in either folder, not even a file with the confirmed name.
  - **Unregister** stays unavailable until the update ends.
  - **When the old ISO was already deleted to make room** (F18), the new one is placed whatever was changed, so the drive is not left with neither. If its name was taken during the copy by a file it may not replace, it is placed beside it as “name (2).iso”. If the copy itself fails, the message and the history say that the old ISO is gone too. If its assignment was removed, it is listed under "Found on this drive".
  - **Cancel, when the old ISO has to go first** (amended 2027-01-01). A Cancel that comes before the deletion deletes nothing. After it, **Cancel** is unavailable until the copy has finished, and its help text says why. Cancelling then used to delete the unfinished copy as well, and the drive had neither ISO. Unplugging the drive still ends the copy. With room for both ISOs, Cancel works during the whole copy, the final flush included: the old ISO stays. It used to be accepted during that flush, and the update then finished all the same. Once the copy is complete and the new ISO is being put in place, **Cancel** is unavailable, and its help text says so.

## 43. Two ISOs with one file name (2026-12-24)

- **F83, F86 (amended)** **No file is overwritten that the confirmation did not name.** Any ISO of another "Track latest" assignment could be overwritten if it had the new ISO's name. On a case-sensitive volume, names that differ only in case are two files, and the confirmation of one does not count for the other.
  - **Another assignment's ISO** is replaced only if it is still exactly the one the confirmation named, or if it is the same ISO, which Isotope placed for a second channel. Otherwise the update fails, and says which file is in the way.
  - **Two updates that bring different ISOs under one name**, in one confirmation or with one already under way: the confirmation warns before anything is downloaded, and names the other system. Only the one that is copied first is placed. The other one fails.
  - **The Windows sheet** gives the same warning about another assignment's ISO as soon as the file name is known: when a file is chosen, or when Microsoft has answered with a link. It does not look for other updates under way. There the engine's refusal is all there is.

## 44. Starting updates while others run (2026-12-24)

- **F17 (amended)** **"Update All" and "Add All" leave out what is already under way**, and the button is unavailable when nothing else is left. A confirmation that was open while one of its updates started does not start that one again.
- **F18, F83 (amended)** **An old ISO that two systems share stays until the last of them is updated**, also when the drive has no room for the old and the new one together. The confirmation says so and names the other system. So does the message when the update runs out of room. If the other one is set to "Keep as is", the old ISO stays for good, and the text says that instead.
- **F86 (amended)** A download that is resumed and fails before it starts, because the drive is gone, is offered again.
- **F86 (amended)** Once a confirmed overwrite is done, the systems whose ISO it replaced no longer count it as installed. Before, a rescan could give the new file to one of them with its old version, and that one's next update deleted it. The confirmation covers every system that recorded the file, and a Windows build number read in the meantime does not void it.
- **F18, F64 (amended)** **Choose File…** refuses the ISO that the update would replace. On a full drive it was deleted to make room before it could be copied.

## 45. Another release at the same address (2026-12-24)

- **F20 (amended)** **Without a checksum, a download counts only for the version it was made for.** Some sources publish no checksum and put every release at the same address. A cached ISO was found by address alone, so if version 1 was downloaded and its copy failed, the update to version 2 took version 1 from the cache and recorded it as version 2. It could also join a version 1 download that was still running.
  - The cache now records the version of each download. A file without a checksum is used only for that version. Two versions of one address can be downloaded, paused, cancelled and cached separately.
  - With a published checksum nothing changes: the checksum says which file it is. A file that was cached without one is not used for a release that has one, because it was never checked.
  - **From an earlier version of Isotope.** A cached file with neither a checksum nor a recorded version can't be told from another release, so it is never used, and it is deleted at the first launch. An interrupted download without a checksum goes on if its version was recorded.
  - Starting a newer release still drops what was kept of an older one at the same address (F86).
  - Not covered: a publisher that replaces the file without changing the version.

## 46. Nothing left of a download that is given up (2026-12-24)

- **F89** **A download that is given up leaves nothing on the Mac.** macOS keeps the part that has arrived in its temporary folder, which can be several GB, and Isotope forgot about it.
  - **Deleted:** the partial file of a download that is cancelled (running, paused, reconnecting or waiting for a download slot), of an offer ended with Discard Download, of an older release at the same address once the newer one starts, and one that newer resume data replaces.
  - **Kept:** the partial file of a download that is paused, reconnecting, failed with an offer to resume, or cut short by quitting.
  - **Nothing else.** Other programs use the same folder. A file is deleted only if this download's own resume data names it for certain and it is a regular file. If the name can't be read, the file stays until macOS clears that folder.
  - **A finished download that was never checked**, because Isotope quit during the check, is deleted at the next launch. The history says how much space that freed.
  - Not covered: a partial file for which macOS gives no resume data, and what a crash or a forced quit leaves in the temporary folder. macOS clears that folder itself.

## 47. Pausing a flash's download (2026-12-24)

- **F19, F79 (amended)** Pause and Resume work for a flash's download as well; the buttons were there and did nothing. A paused flash writes nothing until it is resumed, even if another drive's operation resumes the download they share. A write is never paused.
- **F74 (amended)** If the device was disconnected at any time between the confirmation and the end of the download, the flash ends with nothing written and asks to be confirmed again, even if a stick is back at the same address: sticks of one model can look identical, and a pause has no time limit. The downloaded image is kept.

## 48. Telling drives apart (2026-12-24)

- **F87** **Drives with the same name can be told apart.** Every stick Ventoy sets up is called "Ventoy".
  - When two registered drives show the same name, the sidebar and All Drives add the size. If the size reads the same too, the sidebar adds when each was last connected (All Drives always shows that), and then where it is mounted or its volume ID. The Unregister and update confirmations say which one they mean.
  - Drive settings has a **Name**: a name of the user's own inside Isotope. The drive is not renamed. An empty name goes back to the drive's own, which is still followed when it changes. The flash confirmation keeps naming the device itself.
- **F88** **A stick that was set up again can keep its entry.** Installing Ventoy again gives the volume a new UUID, so registering it used to add a second entry and leave the old one behind.
  - Isotope remembers which stick a Ventoy drive was last seen on: USB vendor, product, serial number and capacity. It is recorded when the drive connects.
  - When the volume being registered is on a stick another Ventoy entry was last seen on, the sheet offers **Keep Entry** (its ISOs, name and settings continue on the new volume) and **Add as New**. With several such entries, it offers the one seen last. The sheet says it *may* be the same stick, because cheap sticks of one model can share a serial number, and neither button answers to Return. Add as New checks again that the same volume is there. Nothing on the drive changes, and the next scan settles which ISOs are still there.
  - No offer for a stick without a serial number, an entry that is connected or busy, or an entry that has not been connected since this version.

## 49. A damaged file on the Mac costs only itself (2026-12-25)

- **F90** **One unreadable file no longer empties the others.** Isotope keeps its drives, custom sources, release cache and history in four files. They were read in one go, so a damaged custom sources file left the list of drives empty as well, and the next change saved that empty list over the real one.
  - Each file is read on its own. What can be read is used.
  - A file that can't be read is not lost either. Before anything is saved in its place, Isotope copies it next to the new one ("drives.unreadable.json"). If it can't be copied, it is not replaced.
  - The Catalog, Settings and the empty Drives page name each file, say what is wrong with it and where the copy is.
  - The list of cached ISOs and the list of interrupted downloads are kept the same way. Isotope starts both again.

## 50. The disk macOS runs from, also when it is a USB disk (2026-12-25)

- **F31 (amended)** The gate compared a device with the disk of the startup volume. macOS starts from an APFS container, which counts as a disk of its own, so on a Mac started from an external USB disk the gate named the container and the USB disk itself passed.
- **F91** **Isotope follows a volume down to the hardware.** The startup volumes' containers and every disk that stores them are refused.
  - If Isotope can't tell which disks those are, it writes to no device and says so. The device stays in the list, so the reason can be read.
  - Volumes inside a container on a stick count as that stick's volumes. An image stored on one is refused as the source for flashing it, and so is an image on a volume whose disk Isotope can't determine.
  - The Ventoy version check refuses in the same cases.

## 51. Cancelled flashes, shared downloads and honest reports (2026-12-25)

- **F31 (amended)** **Cancelling a flash before anything is written says so.** The stick used to be marked as ruined even if the flash was still queued, downloading or waiting for the password. Now the history says that nothing was written, the drive keeps its state, and a stick that was unmounted for the write is mounted again. Cancelling during the write or the check afterwards still marks it.
  - A flash that fails before the first byte is treated the same way: an image that can't be read, or a device that can't be opened. The image is opened before the stick is unmounted.
  - If the password for the check after the write is refused, the drive is marked and the message says that it could not be read back. It used to say that nothing was changed.
- **F92** **Pause and Cancel act on one drive.** Drives that want the same ISO share one download, and stopping it for one stopped it for all.
  - Cancel removes only that drive. The download goes on for the others and stops with the last one.
  - Pause holds only that drive: its copy or flash starts after Resume, even if the download is done by then. The transfer itself stops once every drive that is left has paused it, and goes on when one resumes or another drive joins.
  - After a quit, the download is offered to a drive that still wanted it.
- **F93** **What could not be deleted or ejected is not reported as done.**
  - If the old ISO can't be deleted after an update, the history says that it is still on the drive, and why.
  - A cached ISO that can't be deleted still counts in the cache size, and the next clean-up tries again. **Clear cache** also deletes ISOs in its folder that its list does not know. The size in Settings counts them too, so the button is available when only such ISOs are left.
  - If a flashed drive can't be ejected, its page says so, and says not to unplug it yet. The message goes away with the next try, or when the stick is gone.
  - An ISO unpacked from an archive is deleted with it. Before, its file could stay in the cache with nothing pointing to it.
- **F25 (amended)** **The clean-up of unfinished copies leaves other programs' files alone.** It deleted every hidden `.name.part` in the ISO folder. Now the name inside must be an image: `.iso`, `.img`, `.wim`, `.vhd`, `.vhdx` or `.efi`. What an interrupted copy of any other file leaves has to be deleted by hand.

## 52. Fixes from an outside review (2027-01-01)

- **F71 (amended)** **Delete ISO deletes only the ISO the question named.** An update that ended, or a rescan, while Remove… was open could point the assignment at another file, and Delete ISO then deleted that one. If the ISO or the drive's ISO folder is not what it was when the question opened, nothing is deleted, the assignment stays and the message says so. A Windows build number read in the meantime does not count as a change. **Delete from Drive…** on an untracked file also checks the ISO folder.
- **F6, F17 (amended)** **"Keep old versions" also protects an ISO that has the new one's file name.** Some channels (both of NixOS, for example) use one file name for every release. The confirmation said "old version kept", and the update then overwrote it. Two files can't have one name, so such an update is not started.
  - The update confirmation and the Windows sheet say so, and say what to do: move the old file to another folder on the drive and rescan, or turn off "Keep old versions after an update" for the drive. They offer no start button for it.
  - **Update All** lists such an ISO as "Skipped: same file name" and updates the others. The title counts what will run: "Update 1 of 3 ISOs". Several such ISOs share one message.
  - If the setting is turned off after the confirmation, the old ISO is still kept.
  - An interrupted download that an earlier version started in this situation can't be resumed until one of the two is done, and the reason is shown.
- **F74 (amended)** **A flash belongs to the stick as it was attached when it was confirmed.** Two sticks of one model can report the same identity, so one put in the other's place while macOS asked for the password could be erased. Any disconnection between the confirmation and the first byte now ends the flash with nothing written, and the stick that is there is left alone.
  - The same goes for the confirmed stick itself if its partitions are changed in that time, for example in Disk Utility, or if a blank stick gets partitions: nothing is written, and the message asks to check what is on it and confirm again. The comparison starts from what was on the stick when the confirmation opened, so a change while it is open counts too. If macOS was still listing the partitions then, it starts from the stick as the flash begins. The partitions are compared when the flash begins, after the download, and again after the password prompt and before the first byte; that last time Isotope reads the partition table from the stick itself. If it can't be read, nothing is written. Erasing a stick to the very same layout is not noticed.
- **F35 (amended)** **"Keep current version" also works for an ISO that two systems share.** No pinned copy was made while another system on the drive had the same file, and that system's own update then deleted it. Now the copy is pinned, and after a scan the file belongs to the pin. Activity does not report it as gone.
  - **Another update does not take the kept file's name.** The new ISO of a second system can be called what the kept one is called (Ubuntu Latest and Ubuntu LTS on one drive, for example). If it was placed first, it overwrote the file and no pin was made. Now an ISO that is being kept is protected like a pinned one from the confirmation on. The confirmation lists the second update as "Skipped: same file name" and says who keeps the file. An update that was already under way fails with nothing replaced.
- **F33 (amended)** **"Keep as is" set while an update finishes stays.** If a scan gave the new ISO to another system of that drive and the user kept it, before the update was recorded, the recording cleared it again. The next update could then delete that ISO.
- **F23 (amended)** **Two connected volumes with one ID** (a stick copied block by block) can't be told apart by Isotope, so Eject refuses and asks to eject in Finder. A connected drive stays with the volume it is connected at when its copy is plugged in, also after Rescan. When that volume is unplugged, the drive moves to the copy that is still connected.
- **F18, F19 (amended)** **Quitting asks first while a copy must finish.** When the old ISO was deleted to make room, quitting during the copy left the drive with neither ISO. Now a question names the ISO and the drive, or all of them. Every other quit is as before.
  - **Quit When Done** (the default) quits once the copy is done. It also waits for anything else that is being written to a drive by then, such as an update that was started meanwhile. If the copy fails, Isotope stays open and shows why. It also stays open if the copy's row was cleared before its end was seen. If a window in Isotope holds up the quit at that moment, it is tried again.
  - **Cancel** goes on as if nothing had been asked, also when an earlier Quit When Done is still waiting.
  - **Quit Anyway** quits at once.
  - From Quit When Done or a quit on, no old ISO is deleted to make room. An update that needs that is stopped, its old ISO stays, and the history says that Isotope was about to quit.
  - A log-out or shutdown is held up by the question too. After Quit When Done it has to be started again.
- **F22 (amended)** **Another stick in the drive's place is left alone.** macOS can mount another stick where the drive was. Before it writes, before it deletes an old ISO or what is left of a copy, and before it gives a finished copy its name, Isotope now checks that the volume there is still the registered one. If it is not, or can't be identified, the update stops and nothing there is deleted or replaced. **Delete ISO** checks the same.
- **F22 (amended)** **Only a plain file name reaches the drive.** The checksum file of a custom source can list its ISO with a path, such as `./distro-2.iso`. The partial copy then went outside the ISO folder. Now only the last part of the path names the file on the drive, and an update whose ISO has no usable file name stops before anything on the drive is changed. The same goes for a name of more than 249 characters: while it is copied, the file's name is six characters longer, and a name can have at most 255. It also goes for an ISO folder so deep that the whole path of that longer name is too long for macOS (1024 bytes or more). If such a folder is chosen during a copy, the new ISO stays in the folder it was copied to.
- **F18 (amended)** **An ISO that the drive's format can't hold is refused before anything is deleted.** FAT32 holds files of less than 4 GiB. On such a drive without room for both ISOs, the old one was deleted first, and the copy of a larger one then failed at that limit, on every try. Isotope now compares the size with the largest file the volume can hold, before the download if the release states its size and always before the copy. The message names the cause and says that formatting the data partition as exFAT helps and erases it.
- **F25 (amended)** **The old ISO stays if the new one of the same name can't take its place.** It was deleted first, so a failed rename left neither. Now one step replaces it. If that step fails and the old ISO is gone all the same, which an error on a FAT drive can cause, or if the old ISO had to be deleted to make room and the finished copy can't be given its name, the copy is not deleted. The message and the history say what it is called on the drive and how to use it, and that Isotope deletes it when the drive is rescanned or connected again, or when Isotope is reopened.
- **F90 (amended)** A state file that Isotope may not look at, because its folder is closed to it, is reported as unreadable. It counted as missing, so the list started empty without a message, and the first save after the folder was opened again replaced the real file. The list of interrupted downloads is not replaced in that case either: it is copied first ("interrupted.unreadable.json"), and if that fails, nothing is saved.
- **F76 (amended)** A Ventoy version check also waits for a copy to another registered drive that is on the same stick.
- **F7 (amended)** An ISO folder that can't be read is reported as unreadable. In some cases it counted as empty, and every ISO on the drive was recorded as gone. Only a folder that doesn't exist, on a drive that is still there, counts as empty.
- **F14 (amended)** The Catalog's messages about the last check (offline, or channels that could not be checked) are hidden while a check is running.
- **F78 (amended)** The history line of a flash says "flashed to" for the drive's first image and "updated on" after that, as the notice does.
- **F80 (amended)** A release that its source spells differently later (24.04, then 24.04.0) is not announced again.
- **Smaller:** setting the Mac's clock no longer changes how long the password prompt of a Ventoy check waits. A Microsoft answer with neither a link nor an error is shown as a failed attempt, not as a refusal. A drive's free space is read even when its ISO folder can't be, and the last figure stays when a reading has none.
