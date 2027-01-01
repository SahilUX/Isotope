# Isotope

**Production.** Isotope's behaviour and the JSON state it keeps no longer break: files an earlier build wrote still load, and formats change only by adding optional fields. It has had one pair of eyes on it, ships no notarised build, and its catalog is only as current as the last `verify-catalog.sh` run. Read [Status](#status) before pointing it at a drive you care about.

A native macOS app that keeps the ISOs on your USB drives up to date.

Isotope tracks which operating systems live on which of your USB sticks, notices when new releases ship, and downloads, verifies and installs them once you confirm. It handles Ventoy drives, where updating means replacing `.iso` files, and flashed drives, where updating means re-imaging the whole device, balenaEtcher-style.

Requires macOS 14 or later. Universal binary (Apple Silicon + Intel). No third-party dependencies.

![A registered Ventoy drive in Isotope: the drive name as a large title, two updates available, four assigned ISOs with their installed and latest versions, and Update All at the bottom](docs/screenshots/drive-ventoy.png)

*A registered Ventoy drive. Each row shows what is on the stick, what is available, and how big it is.*

---

## What it tracks

56 operating systems across 104 channels, grouped by organization:

| | |
|---|---|
| **Ubuntu** | Ubuntu Desktop, Ubuntu Server, Kubuntu, Xubuntu, Lubuntu, Ubuntu MATE, Ubuntu Budgie, Ubuntu Studio, Ubuntu Cinnamon, Ubuntu Unity, Ubuntu Kylin, Edubuntu (LTS + Latest channels; Ubuntu MATE has LTS only) |
| **Debian family** | Debian (netinst + DVD), Debian Live (6 desktops), Linux Mint Cinnamon/MATE/Xfce, LMDE, Pop!_OS (Intel + NVIDIA), Kali Linux (installer, netinst, purple), MX Linux (Xfce, KDE, Fluxbox), Parrot OS |
| **Fedora** | Workstation, KDE Plasma, Server (DVD + netinst), Everything, Silverblue, Kinoite, and a Spins entry covering Xfce, Cinnamon, MATE, LXQt, LXDE, Sway, Budgie, i3 and COSMIC |
| **Enterprise** | Rocky Linux, AlmaLinux (Minimal/DVD/Boot), CentOS Stream (DVD + Boot), Proxmox VE, Proxmox Backup Server, Proxmox Mail Gateway, Proxmox Datacenter Manager |
| **Arch family** | Arch Linux, Manjaro (KDE, GNOME, Xfce), CachyOS (desktop + handheld) |
| **Independents** | openSUSE Leap, openSUSE Tumbleweed, NixOS (graphical + minimal), Alpine (standard, extended, virt), Void Linux (glibc + musl), Gentoo (minimal + LiveGUI), Qubes OS |
| **BSD & storage** | FreeBSD (disc1 + DVD), GhostBSD, TrueNAS |
| **Tools & rescue** | SystemRescue, GParted Live, Clonezilla Live, Memtest86+, Tails |
| **Microsoft** | Windows 11, Windows 10 (tracked by feature release, media revision and exact build, see below; download is browser-assisted) |

An entry ships only when its version can be resolved from a stable machine-readable source and the publisher publishes a SHA-256 Isotope can parse. That rule is why some popular distributions are missing: EndeavourOS and ShredOS publish SHA-512/SHA-1 only, Zorin OS and elementary OS put their downloads behind scripts rather than links, Devuan and Deepin ship no parsable sums file, XCP-ng publishes no checksums beside its ISOs. Kali's Live and Installer Everything images are left out too: since 2026.1 Kali publishes them only as torrents, so their checksums are listed but no HTTP download exists. Each of those is one `catalog.json` entry away the moment that changes.

Anything not in the catalog can be added as a custom source. There are four detection mechanisms, each with a live "Test" button so you can see exactly what it parses before saving.

![The Catalog page listing Ubuntu flavours, one row each with their channels and versions](docs/screenshots/catalog.png)

*The catalog, grouped by organization. Every channel names the source it was resolved from and when it was last checked.*

## Use your own files

A file from your Mac, including an image outside the catalog, is reached from the drive it is meant for. There is no separate file list.

- On a Ventoy drive's page, open the **+** menu (Add Assignment) and choose **Local file…**. Pick the file and confirm the copy into the drive's configured folder. A file with the same name already on the drive is never replaced: the copy is refused instead.
- On a flashed drive's page, open **Choose Image** (or **Change Image**) and choose **Local file…**. Pick an ISO or raw IMG image, then confirm the erase in the flash confirmation, which names the device. You can also pick **Local file…** as the image when you register a flashed drive.

Your original file stays in place, regardless of the download cleanup settings. A local image has no published checksum, so the flash confirmation labels it unverified. Local flashes offer read-back verification and are recorded as kept as is, so Isotope offers no update for them. Raw flashing needs a bootable disk image; Windows installer ISOs require a different layout. Watch transfers and their results in **Activity**.

## Keeping updates safe

- Catalog downloads with a published checksum are SHA-256 verified before they touch a drive. Sources without a published checksum are labelled unverified rather than silently trusted.
- Copies land under a temporary name and are renamed on completion, so a half-written ISO never appears on your drive.
- Only the specific old ISO being replaced is ever deleted. Nothing else on the drive is touched.
- The free-space pre-flight counts the ISO being replaced, including one that shares the incoming file's name, and fails with the exact shortfall rather than running out mid-copy.
- Updates always require explicit confirmation. Nothing is ever flashed or replaced automatically.
- Downloaded ISOs are deleted as soon as they are on the drive (on by default). The cache is there to save a second download, not to keep a second copy of what you are already carrying on a stick. An image another queued drive still needs is kept until that drive has it too, and a failed copy keeps its download for the retry. Cancelling or discarding a download deletes the part that had arrived.

![The Activity page with the current download as its hero, an interrupted download and the history below](docs/screenshots/activity.png)

*Activity records every download, copy and flash. Failures stay in the history with the reason they failed, and a failed update leads back to its drive.*

## Several downloads at once

ISOs for the same drive download side by side, up to **Concurrent downloads** in Settings (2 by default, counted across all drives). They are still copied to a drive one at a time, in the order the downloads finish; one that is ready early shows "Waiting for the drive". An ISO that does not fit yet waits for the updates you confirmed before it, in case they free the space. Only the ISO named when you confirmed is ever replaced: if the drive holds another one by then, or you set it to be kept, that file stays. When the cache limit or the free space on your Mac has no room for another ISO, or its size can't be found out, it waits until the one before it is on the drive.

## When the connection drops

A download that loses its connection carries on by itself from where it stopped. It tries up to four times, after 5, 15, 45 and 120 seconds, and starts counting again once another 16 MB have arrived. Activity shows **Reconnecting** meanwhile, other queued downloads run, and you can pause or cancel as usual. If the connection stays away, the download fails and what had arrived is kept. **Resume** on the failed download in Activity carries on from there, without a restart; if nothing was kept, the button says **Start Over**. If the release, the ISO on the drive or the drive's settings changed since you confirmed the update, you confirm it again first.

## Downloading from the fastest mirror

One distribution server can be slow or far away from you. For entries whose publishers run official mirror networks (Ubuntu and its flavours, Debian, Kali, MX Linux, FreeBSD and Tails), the catalog lists a few long-lived https mirrors on different continents. Before a download starts, Isotope requests the first 1 MiB of the file from the original server and from each mirror at the same time, and uses the fastest. This takes a few seconds at most, and Activity shows **Finding the fastest mirror** while it runs.

- A mirror is used only if it serves a file of exactly the expected size, and only if it was at least 25% faster than the original server.
- If the chosen mirror refuses the download or fails before sending any data, Isotope moves to the next server. The original server is always on that list.
- The SHA-256 checksum still comes from the original server and is verified as usual, whichever server sent the file.
- The history line names the mirror when one was used.
- While a download runs, Activity and the ISO's sheet name the server sending it.
- To turn it off, clear **Download from the fastest mirror** in Settings. Every download then comes from the original server, and no mirror is contacted.

## The awkward cases

- **Windows.** Microsoft's links are session-generated, so its ISOs can't be hotlinked. Isotope tracks the current feature release, opens the official download page, then places the file you downloaded and shows its SHA-256 for you to compare with Microsoft's. Once it is on the drive the download is moved to the Trash by default. It is your file, so it stays recoverable.
- **Windows media identity.** A filename is not enough. Isotope asks Microsoft which revision of a release is currently being served, and reads the exact build out of the image itself. Rows read *25H2 (build 26200.6584) → 25H2 v2 (build 26200.9168)* instead of *25H2 → 25H2*.
- **Memtest86+.** It ships only a zipped ISO upstream, so Isotope unzips it before placing.
- **Genuinely unknown versions.** Where a version can't be determined, the app says "unknown" instead of guessing.

---

## Drive types

### Ventoy drives

Register a mounted Ventoy volume, assign the ISOs you want tracked, and Isotope replaces them in place as new releases ship. It identifies drives by volume UUID and warns if a registered drive is reformatted. If macOS will not let it read the drive, the page says where to allow that in System Settings.

When you register a volume, Isotope looks for Ventoy on its device, using only what macOS already says about the partitions (no password, nothing read from or written to the stick). If it does not find Ventoy, it says so before registering, because ISOs copied to such a drive will not boot; if it cannot tell, it says that instead. Either way you can **Register Anyway** or cancel. The check can miss a Ventoy install that reserved space at the end of the disk and whose data volume was renamed. Drives already registered are not re-checked.

Ventoy names every stick "Ventoy". When two registered drives share a name, Isotope shows their size, and when each was last connected if the size is the same. You can give a drive your own name in its settings (the gear by its name); the stick itself is not renamed. If you install Ventoy again on a stick Isotope knows, registering it offers to keep the earlier entry with its list of ISOs and settings. Some cheap sticks share a serial number, so check that it really is the same stick first. That needs a stick with a serial number that Isotope has seen connected since it started recording this.

ISOs already sitting on the drive are matched against the catalog and listed under **Files on drive**; open one to choose **Track Latest** or **Pin as Is**. Files it can't identify are listed, and Isotope never changes them on its own. Every ISO shows its size, so it is clear where a full stick went.

To get rid of an ISO, open its row, choose **Remove…** and then **Delete ISO**, or **Stop Tracking** to leave it on the stick. Untracked and unrecognised files are listed under **Files on drive**, where each one has **Delete from Drive…**. Every delete asks first, and deletes are permanent rather than to the Trash, because on a USB stick the Trash keeps the space in use. **Eject** is on the drive's page, and in its sidebar row's right-click menu. To stop managing a drive, right-click its sidebar row and choose **Unregister…**, or use **Unregister Drive…** in the drive's settings (the gear by its name); nothing on the drive is deleted. While the drive has a download, update or flash in progress, Unregister is unavailable and says so, including when a paused download is still holding it.

The drive's page has a **Check Ventoy version** button, which shows which Ventoy release is installed on the stick. Nothing reads the stick until you press it. Ventoy keeps its version on a small hidden partition (VTOYEFI), and macOS only lets an administrator open that partition's device, so Isotope asks for your password once, as it does for a flash, opens the partition **read-only**, reads about 125 KB of it (the filesystem's boot sector, directories and the first part of `grub.cfg`, never more than 1 MB), and closes it again. Nothing is mounted and nothing is written. The page then reads "Ventoy 1.1.18", or "Ventoy version unknown" if the partition is not the one Isotope expects (it must be partition 2 of the same disk, about 32 MB, an EFI partition, and labelled VTOYEFI when it has a label) or could not be read. The button appears while the drive is connected and is disabled while an update, copy or flash is running on it and while a check runs; from the moment you press it until the read is over, including while the password prompt is open, eject, delete, copy, update, flash and unregister are refused on that drive, so start them again afterwards (cancel the prompt to release them, or it gives up by itself after three minutes; unplugging does not release them, because the prompt is still waiting for the stick). A flash that is refused for this reason leaves its confirmation sheet open and says so. If the release is older than 1.1.14, a notice says what Ventoy's release notes say: 1.1.14 updated its Secure Boot shim to solve the UEFI CA 2023 issue and uses a new CA, so with Secure Boot on you enrol the new key the first time you boot an updated drive; update Ventoy on the drive to the latest release with Ventoy2Disk (1.1.15 and 1.1.16 fixed boot issues). If it is older than 1.1.19 and the drive tracks Ubuntu Server or NixOS, one line says which fix Ventoy 1.1.19 lists for them. Isotope does not update Ventoy itself, and the result is not saved.

### Flashed drives

Register a physical USB device (identified by USB vendor/product/serial, since flashing destroys the volume identity), assign one image, and Isotope re-images the whole device when a new release ships.

Flashing runs a safety gate every time. The device must be external, removable, USB-attached, not a disk macOS runs from (an external startup disk included), and large enough. If Isotope can’t tell which disk that is, it writes to none. It then requires a confirmation naming the exact device before macOS prompts for your administrator password via Apple's `authopen`. No root daemon is installed and no privileges are stored; every flash re-prompts. Before the first byte, and again after the password prompt, Isotope checks that the device at that address is still the one you confirmed, and refuses if the stick was swapped. After writing, the device is read back and hash-compared by default.

To identify what's already on a flashed stick, Isotope reads its volume label and, where available, a small marker file such as `/.disk/info`. No admin rights, no raw reads.

If a registered stick later holds something else (it was re-imaged elsewhere, or erased and set up as a Ventoy drive), the drive page says **Contents changed** and offers no flash. A stick laid out as a Ventoy drive is never offered one at all, even when macOS has not mounted its partitions. Isotope recognises it by the "Ventoy" and "VTOYEFI" names and by Ventoy's partition layout (a 32 MiB EFI partition at the end of the device), so a renamed data volume is still caught; the exception is a Ventoy install that reserved free space at the end of the disk, which is recognised by its names only. A changed-contents stick can be flashed again after you choose **Change Image** (the same image again is fine) or unregister it. **Change Image does not lift the Ventoy hold**: register the stick as a Ventoy drive, or erase it in Disk Utility first.

---

## Adding and updating

An ISO you have assigned but that is not on the drive yet is something to **add**, not an update. Its button says **Add**, the counts read "1 to add", "2 updates available" or both, and the button for a whole drive reads **Add All**, **Update All** or **Add and Update All**. History and the finished notice say "added to" or "updated on" to match, and the notice about a plugged-in drive lists only ISOs that were already on it. While an ISO is downloading, its own sheet and its row's right-click menu have the same **Pause**, **Resume** and **Cancel** as Activity. If the drive has no room for both ISOs, the old one is deleted before the copy, and from then on that copy can't be cancelled. If you quit Isotope during it, Isotope asks first, and can quit when the copy is done. The download for a flash can be paused too; once the drive is being written, it can only be cancelled.

---

## Notices for drives that are not plugged in

After every check for new releases (at launch, on the timer and when you ask), Isotope compares each registered drive's last recorded contents with what is new, plugged in or not. You get one notification per drive for the releases you have not been told about, and each release is announced once per drive, ever. A plugged-in drive is scanned first. An unplugged one says so in the notice, shows its updates in the sidebar, under All Drives and on its page "as of the last scan", and asks you to plug it in before updating. Pinned ISOs, ISOs never put on the drive, unrecognised versions, newer Windows builds of the same media, half-flashed sticks and drives with a warning stay quiet, and so does a check that fails or runs offline.

---

## Pinning: choosing what updates

Every assignment has an update policy. **Track latest** is the default: it counts toward staleness and gets update prompts. **Keep as is** pins the assignment, which is never counted as stale, never updated, and whose file is never touched.

Because of this, one Ventoy drive can hold several versions of the same OS: one tracking the latest release, plus any number pinned. When you confirm an update, each item offers *"Keep current version on the drive as a pinned copy"*. Instead of deleting the outgoing ISO, it becomes its own pinned assignment. That's the intended way to accumulate versions deliberately. A resumed download remembers that choice and replaces only the ISO you confirmed. If an earlier version of Isotope started the download, or something changed meanwhile, you confirm the update again. The confirmation warns you when the new ISO has the same file name as one that belongs to another system on the drive, and names both.

---

## Windows: release, revision, build

Windows is the one entry where the filename does not identify the file. Microsoft names every 25H2 ISO `Win11_25H2_English_x64.iso`, and reissues it under almost that same name, so two sticks with near-identical filenames can hold months of difference.

Isotope pins it down with three things, in order of how much they matter:

- **Feature release.** 25H2, 24H2, 22H2. The identity that means something across media, and the first thing compared.
- **Media revision.** Microsoft reissues a release as `25H2__V2`, and their filenames say so (`…_x64v2.iso`, the original having no suffix). Isotope asks Microsoft's download connector what it is serving right now, one plain GET with no login, and compares it against what your ISO's name claims. A newer revision is a real update, because unlike a build, it can actually be downloaded today.
- **Build.** 26200.6584, read out of `sources/install.wim` by mounting the ISO read-only, with no administrator rights and no writes. Compared only once release and revision match, and only where Microsoft serves a media revision for that release (Windows 11 26H2's product edition names only a build, so there it is never raised), and shown as "Newer build shipped" rather than an update. Microsoft services Windows monthly but reissues the ISO rarely, so counting it would send you to fetch the file you already have. The button is still there if you want to fetch it anyway, and the sheet tells you what you will actually get.

A row therefore reads *25H2 (build 26200.6584) → 25H2 v2 (build 26200.9168)*, and you can tell at a glance which part of that you can do something about. An image that will not identify itself simply shows less; nothing is inferred from a filename Microsoft did not write.

### Can it download Windows automatically?

Partly. Microsoft's download service has two relevant endpoints. The one that reports what is being served answers anybody, and that is what the revision tracking above uses. The one that mints a download link is behind an anti-automation check that replies `"Sentinel marked this request as rejected"` to anything that is not a browser session. It refused correctly-formed requests from an ordinary home connection during development, which is why Rufus's Fido script fails for so many people too.

So there is a setting, **Try to download Windows ISOs without the browser**, off by default, that attempts it anyway and tells you on the hand-off sheet what happened. Pressing **Get ISO…** opens that sheet. When Microsoft answers with an HTTPS link on its own download hosts, the sheet asks before doing anything: it names the file, the drive, the ISO it replaces when there is one, and whether the download is verified (a SHA-256 came with the link, and the file is checked against it) or unverified (none came, so Isotope cannot check the file). Nothing is downloaded or placed until you press **Download and Place** (**Download Unverified and Place** when there is no SHA-256); Cancel or Close leaves the drive as it was. After that the ISO goes through the same pipeline as any other. When Microsoft refuses, you see their own words for it; when the attempt fails or the link is not one Isotope uses, you see why. Either way the normal three-click hand-off is right there, and you open Microsoft's page from it yourself. Nothing is downloaded without your say-so either way.

Next to that setting is **Test Now**, which runs the real attempt and reports the outcome: answered, refused (quoting Microsoft), Microsoft's link was not used (not HTTPS, or not on its download hosts), or could not be tried. It works with the setting off, because that is the question you want answered before turning it on.

If you keep your own mirror, a custom source pointing at your ISO plus its checksum makes Windows behave exactly like every Linux entry. That path has always been open.

---

## Building and installing

Requires Xcode and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`). The Xcode project is generated from `project.yml`, so edit that, not the `.xcodeproj`.

```sh
xcodegen generate
xcodebuild -project Isotope.xcodeproj -scheme Isotope -configuration Release build
```

Then copy the built app into `/Applications`:

```sh
APP=$(xcodebuild -project Isotope.xcodeproj -scheme Isotope -configuration Release \
      -showBuildSettings | awk '/ BUILT_PRODUCTS_DIR =/{print $3}')/Isotope.app
ditto "$APP" /Applications/Isotope.app
```

Or just open `Isotope.xcodeproj` in Xcode and run.

The app is not sandboxed, because raw device access for flashing is incompatible with the App Sandbox. A source build is signed ad-hoc, so it needs nobody's certificate. `Scripts/release.sh` builds the maintainer's release instead: signed with Developer ID, notarized when a `notarytool` profile is stored, and installed to `/Applications`. Distribution is from source or via Developer ID, not the App Store.

### Tests

```sh
swift test --package-path IsotopeCore     # portable logic
xcodebuild -project Isotope.xcodeproj -scheme Isotope test   # app layer
```

Everything runs offline against fixtures. No network, no USB device, no admin rights required.

### Checking the catalog against the live internet

```sh
./Scripts/verify-catalog.sh
```

Resolves every entry against its real source and prints the version, ISO URL, and checksum status. It also sends a HEAD request to each mirror of the resolved ISO and prints a warning when a mirror does not return 200, the same Content-Length as the original, and `Accept-Ranges: bytes`. Mirror warnings do not change the exit status. Run this after editing `catalog.json`, or whenever you suspect a distro changed its layout.

---

## Project layout

```
IsotopeCore/          Swift package, platform-agnostic, Foundation only
  Models/             Data model: catalog, drives, versions, policies
  Providers/          Version detection (checksum files, JSON feeds, scraping…)
  *.swift             Reconcile, staleness, safety gates, cache index, matchers
Isotope/              macOS app
  Services/           Downloads, updates, flashing, device enumeration, probes
  Stores/             AppStore (observable state) + settings
  Brand/              Colours, Archivo type, buttons, rows and sheets
  Views/              SwiftUI
  Resources/          catalog.json, the built-in OS catalog, the Archivo font
IsotopeTests/         App-layer tests
Scripts/              verify-catalog.sh, check-cancelled-download.swift, make-app-icon.swift, icon/ (approved artwork)
docs/                 BRD, PRD, technical design
```

`IsotopeCore` depends on Foundation alone. No SwiftUI, AppKit, CryptoKit, or DiskArbitration. Hashing sits behind a protocol the app fills in with CryptoKit. That keeps all of the app's decision-making portable, so a future Linux version can reuse it and rewrite only the UI and platform glue.

The catalog is data, not code. Distros change their URL layouts; when that happens the fix is an edit to `catalog.json` and a run of `verify-catalog.sh`, not a recompile.

---

## Where things live at runtime

| Path | Contents |
|---|---|
| `~/Library/Application Support/Isotope/` | `drives.json`, `custom-sources.json`, `release-cache.json`, `history.json`. A file that can’t be read is copied to `<name>.unreadable.json` before a new one is saved |
| `~/Library/Caches/Isotope/` | Downloaded ISOs in `isos/`, plus `cache-index.json` and interrupted-download resume data |

All state is human-readable JSON.

The cache does not accumulate. By default an ISO is deleted the moment it has been copied or flashed, so `~/Library/Caches/Isotope/` stays near empty between updates; what remains is interrupted downloads and anything still in use. Turn *Delete a downloaded ISO once it is on the drive* off in Settings and ISOs are kept instead, up to the cache limit (20 GB by default, LRU, clearable in Settings). That is worth it if the same image goes onto several drives on different days, since the second drive then needs no download.

![Isotope's Settings page: About first, then check interval, notification and download options](docs/screenshots/settings.png)

*Settings. Every option that changes what touches your disk explains itself in place.*

No telemetry: no account, analytics or crash reporting, and nothing about you or your drives is sent to the developer. The app talks to:

- the ISO sources in the catalog, their checksum files, the mirrors the catalog lists for them, the GitHub API for entries that use it, and any custom source you add. Before each new download of an entry with mirrors, every listed mirror receives one 1 MiB range request for that ISO, unless **Download from the fastest mirror** is off. When an update has to wait behind another one for the same drive, the download server of each ISO of unknown size receives one HEAD request for it;
- Microsoft, for Windows, on every release check: its download page, the release-information pages on learn.microsoft.com and its download-connector product data, which is how the app tracks releases and media revisions;
- Microsoft's session registration (`vlscppe.microsoft.com`) and download-link service, only when **Try to download Windows ISOs without the browser** is on (it is off by default) or you press **Test Now** next to it in Settings. Test Now runs the same requests to get a link but downloads nothing. When the setting is on and a link comes back, the ISO is downloaded only if the link is HTTPS on one of Microsoft's download hosts (`software.download.prss.microsoft.com` or the older `software-download.microsoft.com`, listed in the catalog). A link anywhere else is not used: the hand-off sheet says why the automatic download didn't work, naming the host, and you download the ISO from Microsoft's page as usual.

Microsoft's product-data, registration and download-link requests carry a random session ID that is not stored: each release check makes a new one, and a browserless attempt uses one ID for all its requests. The requests to Microsoft's pages, product data, registration and link service send a browser-style User-Agent; every other request, ISO downloads included, carries the app's name. Each server sees your IP address, as with any download.

---

## Status

The shape is settled and the guts are tested. 514 unit tests in `IsotopeCore`, 812 in the app layer, all offline. What it has not been through is anyone else's hands or anyone else's hardware.

What that means in practice:

- **Flashing erases a whole device.** The safety gates and the naming confirmation are real and tested, but the consequence of a bug here is somebody's disk. Read the device name in the confirmation dialog every time.
- **The catalog is only as fresh as the last verification run.** Distributions move their URLs without warning. Every entry was live-verified on 2026-08-20; if a source drifts, checks report a failure for that channel rather than a wrong version, and the fix is a `catalog.json` edit plus `Scripts/verify-catalog.sh`.
- **There is no published notarised build yet.** Build from source; source builds are signed ad-hoc.
- **State files stay readable.** State is human-readable JSON under `~/Library/Application Support/Isotope/`. Files from earlier builds load, unknown fields are tolerated, and formats change only by adding optional fields.
- **Windows build detection has been exercised against synthetic images and real media on one machine.** Unusual media, custom or repacked ISOs, may simply report no build.

The most useful bug report names the drive type, the entry, and what the row said versus what was actually on the stick.

If Isotope is useful to you, the About sheet has **Support my work** ([pay.ziina.com/sahil](https://pay.ziina.com/sahil)). It unlocks nothing: everything works the same whether or not you use it.

---

## Documentation

`docs/` holds the full specification: [BRD.md](docs/BRD.md) (scope and rationale), [PRD.md](docs/PRD.md) (numbered requirements, including every addendum), and [DESIGN.md](docs/DESIGN.md) (architecture and technical decisions). The 2026 redesign's [before and after screens](docs/redesign-2026/screens/index.html) show every page and sheet in light and dark.

## License

Copyright (c) 2026 Sahil Saleem. Licensed under GPL-3.0: you may reuse, change and sell it, but anything you distribute that includes it must stay GPL-3.0 with source. See [LICENSE](LICENSE).

The bundled Archivo font is © The Archivo Project Authors, under the SIL Open Font License 1.1 ([Isotope/Resources/Fonts/Archivo-OFL.txt](Isotope/Resources/Fonts/Archivo-OFL.txt)).
