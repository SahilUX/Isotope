# Isotope redesign, 2026

This redesign is a steer for the lead, not a spec. Take the recommended default on each decision tag, and polish beyond the prototype.

Status: implemented on 11 December 2026, taking the recommended pick on every decision and adapting it to the page rules in sahilsaleem.com design.md §1e (DESIGN §5 says how). The [before and after screens](redesign-2026/screens/index.html) cover every page and sheet. D7 is settled: the privacy policy is at https://sahilsaleem.com/apps/isotope/privacy and feedback goes to support@sahilsaleem.com. The rest of this document is the original steer.

Isotope should look like part of Sahil's family of apps while keeping its existing drive workflow. Lime is the product accent. The drive, filename and next operation matter more than the decoration.

Open the [clickable prototype](prototype/index.html). Start with Drives found, then the card comparison. The index jumps to every screen. Light and dark share the same controls and content. Each screen has a numbered PNG in [screens](prototype/screens), with `light` and `dark` suffixes.

## Start with the current app

The source audit uses commit `c6b4286d2ea79325f48d3771f395e75a9ed77792`. It covers [the app scene](../Isotope/IsotopeApp.swift), [RootView](../Isotope/Views/RootView.swift), and all the views linked below. The current app uses SwiftUI system typography, native lists and grouped forms, standard toolbars, semantic status colours, and prominent action buttons. It has a 1040 by 660 default window and a split sidebar. There is no menu bar status item. This proposal keeps that structure and does not add one.

This is source evidence. The design was prepared on Linux, where this macOS app cannot run. No installed app, real USB drive, state folder, or cache was inspected. Every name, device path, filename, version and capacity in the prototype is synthetic. Sample versions illustrate relationships and do not claim to be current releases.

The format follows the Meterkat and Makeable redesign proposals on their `docs-redesign-2026` branches. The brand source is the sahilsaleem.com `docs/redesign/design.md` direction H system. Sahil's later review rules take precedence over older card guidance in those proposals.

## Use the brand where it helps

Use pure white `#FFFFFF` for light content, black `#111111` for dark content, and uncontained rows and tiles. No cream or off-white page ground. Separate ordinary content with spacing and type hierarchy. Use `#282828` only where a functional surface needs it, such as a sheet footer or native control in dark mode. Neutral grey window chrome in the prototype represents macOS-owned material, not a new app ground.

Lime `#C6E33A` is the sole product accent. The approved Isotope icon already has a lime centre on black, so lime connects the controls to an existing identity. Use `#111111` ink on lime and amber in both appearances. Primary buttons use `#111111` with white text. In dark mode a 2px white control boundary keeps the black button visible. Pink is reserved for small marks and highlights, not a fill behind text. Amber warning fills and red secondary destructive labels keep their semantic jobs. Cobalt and pink do not become extra accents. Light keyboard focus may use cobalt, while dark focus uses lime.

Archivo headings use width 62 and weight 900, through the font's width axis. Regular-width Archivo carries app-owned labels and values. Keep system type in menus, title bars, system pickers and permission prompts. Starting sizes are 32 to 48 pt for main headings, 18 pt for group headings, 14 pt for body text and 12 pt for metadata. The specimen deliberately uses the larger end so Sahil can judge the condensed face. Do not scale the native application to fit a small window. Only this review page scales its Mac frame to fit a phone.

No eyebrow labels sit above headings or sections. Delete decorative labels and move useful information into headings or body copy. No words use a handwritten face. Notes use regular Archivo. Hand-drawn circles, underlines, arrows and scribbles may use SVG strokes, but none is required here. The approved icon artwork, including its small signature, stays unchanged. The prototype uses Google Fonts as requested, with system fallbacks. A later native implementation would bundle licensed fonts, not fetch them at launch.

Rows and tiles have no container. Drives, ISOs, catalog entries, file selections and other icon-led or image-led content sit directly on the ground. Use spacing and type hierarchy, without padded panels, fills, outlines or shadows. Reserve filled colour blocks for groups that need a surface, such as alerts, failures and sheets. No coloured strips down the left edge, and no thin outlines on rounded boxes. The early comparison shows the same ISO three ways: no container, the default; a filled block; and a white card with a 2px `#111111` outline and `8px 8px 0 #111111` shadow. Filled and outlined card treatments appear only in that comparison. Rounded Mac windows and sheets remain platform-shaped. Buttons are compact native-style controls, not oversized website pills.

Use an 8 pt rhythm, 24 to 32 pt content margins and 12 to 16 pt gaps within groups. Keep status words alongside symbols. Connected but still checking must not read as disconnected or current. Eject must stay unavailable while the drive is in use. Error messages say what failed and whether anything reached the drive.

## Keep the approved icon

The prototype embeds the exact bytes of `public/icons/apps/isotope.svg` from sahilsaleem.com as a data URL. It is the approved white cycle glyph with a lime centre, black tile and small S. It is not redrawn, recoloured, or presented as a new icon decision. No app asset is replaced in this PR. Platform export sizes and masks belong to a later implementation check.

## Keep the interactions

| Current source | Retained interaction | Proposed visual change and reason |
| --- | --- | --- |
| [RootView](../Isotope/Views/RootView.swift), [DrivesView](../Isotope/Views/DrivesView.swift) | All Drives, individual drives, Catalog, Activity, Settings, per-drive status and eject | Keep sidebar order. Use lime selection and short condensed content headings so the drive list remains familiar. A selected drive still occupies the existing detail column. |
| [RegisterDriveSheet](../Isotope/Views/RegisterDriveSheet.swift) | Ventoy versus flashed, volume picker, eligible USB device choice, detected-image suggestion, local file | Keep a sheet over Drives and a stable footer. Do not turn registration into a new multi-page wizard. |
| [DriveDetailView](../Isotope/Views/DriveDetailView.swift) | Assign ISO, Update All, per-item Update, Track Latest, Pin, remove, recognized-file adoption, untracked files, folder, keep-old policy and unregister | Keep drive-level actions in place. Propose a sheet for assignment details and a sheet for less-used drive settings. These expose existing controls without creating a new navigation destination. |
| [FlashedDriveDetailView](../Isotope/Views/FlashedDriveDetailView.swift) | One image, Change image, local file, pin, read-back setting, device metadata and unregister | Separate the image and physical device with headings and space, without containers. Whole-device operations always keep their destructive wording. |
| [UpdateConfirmationSheet](../Isotope/Views/UpdateConfirmationSheet.swift) | Per-item replaced-file information, pin old copy, manual exclusion, unverified warning, actual automatable count | Preserve the explicit confirmation. The footer stays in place while the plan scrolls. |
| [FlashConfirmationSheet](../Isotope/Views/FlashConfirmationSheet.swift) | Exact device, size, node, volumes, image, erase warning, read-back choice and safety-gate failure | Keep the warning ahead of the action. Erase and Flash is the single ink-filled primary action, and stays disabled when the safety gate fails. macOS owns subsequent administrator authorisation. |
| [ActivityView](../Isotope/Views/ActivityView.swift) | Transfer phases, speed, ETA, pause where supported, cancel, interrupted downloads, Clear finished and history | Give the current phase a readable title and keep history secondary. A checksum match is a stage, not another approval step. Failure never uses a success tile. |
| [CatalogView](../Isotope/Views/CatalogView.swift), [CustomSourceSheet](../Isotope/Views/CustomSourceSheet.swift) | Organization groups, channels, versions, sizes, check times, project links, custom add/edit/delete, four user mechanisms and Test | Keep the catalog grouped. The source form changes its fields with the mechanism. Failed tests stay editable. The prototype uses fixed test results. |
| [WindowsManualSheet](../Isotope/Views/WindowsManualSheet.swift) | Browser handoff, discovered files, Rescan, Choose File, Compute Checksum, Place on Drive | Keep Place on Drive as the explicit action in the existing sheet. Show unverified beside the selected file. A locally computed hash requires manual comparison with Microsoft's published checksum. |
| [LocalFileActionModifier](../Isotope/Views/LocalFileActionModifier.swift) | macOS file picker, Ventoy copy confirmation, no same-name replacement, original kept, local flash confirmation | Keep user-owned originals distinct from disposable downloaded cache files. No automatic publisher-verification claim for a local image. |
| [SettingsView](../Isotope/Views/SettingsView.swift) | Check interval, notifications, concurrency, resume, mirror probing, cache, cleanup, Windows test and Trash policy, read-back, history | Keep immediate settings changes and all current defaults. Group the form more clearly. Add a proposed About entry rather than an account or subscription area. |

No assignment reorder control exists in the current source, so none is added. If reordering is approved later, use a drag handle, never arrow buttons. Native menu shortcuts, macOS folder access, system file pickers and administrator prompts keep platform behaviour.

## Screen-by-screen review

Every entry below has both light and dark PNGs. The filename prefix is the tour position. The clickable prototype carries the same title and description. These are reviewable examples of the proposed layouts, not a claim to simulate the app's pipelines.

| Screen | What changes and why |
| --- | --- |
| [01. Drives found](prototype/index.html#drives) | The existing sidebar and per-drive status stay. Lime identifies the product, while words explain each status. |
| [02. Choose the card treatment](prototype/index.html#cards) | D2. The same ISO in three treatments. No container is the default. Filled and outlined blocks appear here only for comparison. |
| [03. No drives yet](prototype/index.html#empty) | Keep the current three-step first run. No separate onboarding carousel. |
| [04. ISO out of date](prototype/index.html#ventoy) | Keep the drive page and inline Update actions. Assignment details open over it. D3 covers the compact heading and overlay treatment. |
| [05. Drive not connected](prototype/index.html#disconnected) | Disconnected remains distinct from checking, failure and up to date. Actions that need the drive are unavailable. |
| [06. Register a drive](prototype/index.html#register) | Keep the existing Ventoy and Flashed choice. No new setup wizard. Flow controls sit in a fixed footer. |
| [07. Register a flashed drive](prototype/index.html#register-flashed) | An existing whole-device path, with the detected image only a suggestion. No real device is selected in this prototype. |
| [08. Choose a Ventoy volume](prototype/index.html#permission) | macOS owns the folder picker and disk permissions. This schematic shows the handoff, not a replacement permission dialog. |
| [09. Add an ISO](prototype/index.html#assign) | Keep the existing catalog menu and Local file entry. This represents its expanded menu over the drive, not a separate page. |
| [10. SystemRescue details](prototype/index.html#assignment) | Keep Track Latest, Pin and Remove. D3 proposes a sheet for the row details while leaving the drive behind it. |
| [11. Update Ubuntu LTS?](prototype/index.html#update) | Keep the existing per-item pin choice, download total and manual-item exclusion. Update still requires an explicit confirmation. |
| [12. Downloading](prototype/index.html#downloading) | Keep speed, size, ETA, pause and cancel. D5 keeps transfer stages distinct. The review controls advance the fixture. |
| [13. Download paused](prototype/index.html#paused) | Pause keeps the partial download. Resume returns to the same transfer. |
| [14. Interrupted download](prototype/index.html#interrupted) | Keep the existing relaunch recovery in Activity. Resume and Discard stay explicit. |
| [15. SHA-256 verifying](prototype/index.html#verifying) | Indeterminate progress, not a fabricated percentage. No pause control during hashing. The ISO has not reached the drive. |
| [16. SHA-256 verified](prototype/index.html#verified) | The matched checksum is explicit before copy. This is an observed stage, not an extra confirmation gate. |
| [17. Copying to drive](prototype/index.html#copying) | Keep placement separate from download verification. Eject remains unavailable during the write. |
| [18. Update completed](prototype/index.html#complete) | Show the placed filename and reclaimed space. Default cleanup remains on. Eject is offered once the write is finished. |
| [19. Checksum mismatch](prototype/index.html#checksum-failed) | Never offer to copy the mismatched file. The failure states what did not happen. |
| [20. Download failed](prototype/index.html#network-failed) | A failed request is distinct from a disconnected drive. Recovery starts from the existing drive action. |
| [21. Copy failed](prototype/index.html#write-failed) | Do not report success or reclaim the ISO on a failed copy. Keep the verified download for another attempt. |
| [22. Operation cancelled](prototype/index.html#cancelled) | Show cancellation as its own terminal status. No success badge and no automatic retry. |
| [23. Flashed drive](prototype/index.html#flashed) | Keep one image, pinning, local-file choice, device metadata and read-back setting. Reflash opens an erase confirmation. |
| [24. Erase and flash Rescue stick?](prototype/index.html#flash) | Keep the exact device, capacity, volumes, image and erase warning. D4 keeps native permission prompts and explicit destructive wording. |
| [25. macOS authorisation](prototype/index.html#authorization) | The real app uses the system administrator prompt. This is a noninteractive schematic. It does not collect credentials. |
| [26. Writing a whole device](prototype/index.html#flashing) | Flashing has no pause. Preserve the current phase and cancel behavior without promising that cancellation restores old contents. |
| [27. Verifying the written device](prototype/index.html#readback) | Read-back compares device bytes with the ISO, separately from publisher SHA-256 verification. |
| [28. Flash complete](prototype/index.html#flash-complete) | Offer eject after successful device verification. Do not call the drive safe before the operation ends. |
| [29. Source test failed](prototype/index.html#source-failed) | Keep the existing test failure visible beside editable source fields. Save remains unavailable for this failed fixture. |
| [30. Flash cancelled](prototype/index.html#flash-cancelled) | Cancellation does not restore erased contents. The drive must not look ready. |
| [31. Device verification failed](prototype/index.html#readback-failed) | Do not mark this stick ready. Failure wording makes the incomplete outcome clear. |
| [32. Flash blocked](prototype/index.html#blocked) | Keep the safety gate visible and disable the destructive action when a device cannot be identified safely. |
| [33. Catalog](prototype/index.html#catalog) | Keep organization groups, channels, sizes, check times, project links and explicit unverified labels. No catalog entries are changed. |
| [34. Publisher information](prototype/index.html#catalog-info) | Project links remain publisher links in the app. This prototype keeps navigation local. |
| [35. Catalog check failed](prototype/index.html#catalog-failed) | Keep the last known release visible alongside the check failure. Do not replace it with a reassuring current status. |
| [36. Custom source](prototype/index.html#source) | Retain mechanism-specific fields and Test before Save. This example uses the checksum-file mechanism. |
| [37. Source test passed](prototype/index.html#source-tested) | The resolved filename and checksum status remain visible. Saving returns to Catalog. |
| [38. Get a Windows ISO](prototype/index.html#windows) | Keep browser download, Rescan, Choose File, Compute Checksum and Place on Drive. A local hash alone does not mean publisher verification. |
| [39. Windows file found](prototype/index.html#windows-found) | Keep the unverified label where no publisher checksum exists. Place on Drive remains the explicit action in this sheet. |
| [40. Local SHA-256 computed](prototype/index.html#windows-hash) | Keep the existing local hash and manual comparison guidance. A computed hash does not mean verified. |
| [41. Manual ISO placed](prototype/index.html#manual-complete) | Do not reuse the verified-success screen for an unverified Windows ISO. |
| [42. Copy a local file to Field kit?](prototype/index.html#local-copy) | Keep the existing local-file copy confirmation. The original stays on the Mac and a same-name destination is never replaced. |
| [43. Local file copied](prototype/index.html#local-copy-complete) | Local-file placement does not use the download cleanup policy on a file owned by the user. |
| [44. Choose a local image](prototype/index.html#local) | Keep Local file in Change image. Raw flashing still warns about bootability and Windows installer layouts. |
| [45. Erase and flash a local image?](prototype/index.html#local-flash) | Local images keep the same device identity and destructive confirmation, with an explicit unverified warning. |
| [46. Authorise local flash](prototype/index.html#local-authorization) | The macOS-owned authorisation follows the local image confirmation. |
| [47. Writing a local image](prototype/index.html#local-writing) | Keep local images unverified even after device read-back. Read-back only checks that the written bytes match your image. |
| [48. Local image read-back](prototype/index.html#local-readback) | Device read-back is a separate integrity check from publisher verification. |
| [49. Local flash complete](prototype/index.html#local-complete) | Do not label a local image publisher-verified. The user-owned original remains on the Mac. |
| [50. Rescue stick settings](prototype/index.html#flashed-settings) | Keep per-drive read-back verification and unregister separate from Ventoy folder settings. |
| [51. Unregister Rescue stick?](prototype/index.html#unregister-flashed) | Forgetting a flashed drive does not erase it. |
| [52. Drive settings](prototype/index.html#drive-settings) | Retain the existing folder, old-version policy and unregister controls. Flashed drives retain read-back settings instead of an ISO folder. |
| [53. Files on Field kit](prototype/index.html#files) | Keep tracked, pinned and untracked files distinguishable. Adoption remains an explicit choice. |
| [54. Track this ISO?](prototype/index.html#adopt) | Preserve the existing Track Latest and Pin as Is choices for recognized files. |
| [55. Remove assignment?](prototype/index.html#remove) | Keep Stop Tracking separate from deleting the on-drive file. |
| [56. Delete ISO from Field kit?](prototype/index.html#delete) | Destructive file actions name the drive and file. Brand lime never means Delete. |
| [57. Unregister Field kit?](prototype/index.html#unregister) | Keep forgetting a drive separate from deleting files. |
| [58. Eject outcome](prototype/index.html#eject) | The app uses the existing eject action. This fixture shows a failure so the recovery remains reviewable. |
| [59. Settings](prototype/index.html#settings) | Preserve every existing settings group. D6 keeps immediate changes and adds a proposed About sheet, without adding accounts or billing. |
| [60. Cache cleared](prototype/index.html#cache-cleared) | Report actual reclaimed space. Active files and queued dependencies must remain protected. |
| [61. Windows download test](prototype/index.html#windows-test) | Keep the current Test Now result explicit. Browser fallback remains the normal recovery. |
| [62. Clear update history?](prototype/index.html#clear-history) | Retain the existing confirmation. Clearing history never clears a drive or cache. |
| [63. No activity yet](prototype/index.html#activity-empty) | Preserve the existing empty Activity state and guidance. |
| [64. About Isotope](prototype/index.html#about) | D6 keeps About in Settings and the app menu. The shared contents follow the standard order. D7 covers the unpublished privacy policy. |
| [65. Privacy policy](prototype/index.html#privacy) | D7. Isotope has no published policy in the audited source. Keep this review placeholder explicit rather than inventing a live URL. |

## Decisions for Sahil

1. **D1. Use lime as Isotope's accent.** Recommended. It follows the approved icon and gives the app a clear family colour. See Drives found. Keep black text on lime and retain native semantic warning and destructive colours.
2. **D2. Use no container for rows and tiles.** This follows Sahil's review direction. Compare all three treatments on screen 02. Spacing and type hierarchy separate drives, ISOs and icon-led content. Filled and outlined cards are comparison options, not the default. Keep functional surfaces for alerts, failures and sheets.
3. **D3. Keep the sidebar and use short Archivo headings, with assignment details in a sheet.** Recommended. See ISO out of date and SystemRescue details. Keep existing drive selection in the main detail column. The new sheet replaces drilling into assignment information, not drive navigation.
4. **D4. Keep macOS pickers and permission prompts native.** Recommended. See Choose a Ventoy volume and Erase and flash Rescue stick. Brand the app-owned explanation and confirmation only. Keep device identity and erase wording fully readable, with explicit destructive wording and the existing warning.
5. **D5. Use separate transfer-stage labels with a restrained lime progress bar.** Recommended. See Downloading, SHA-256 verifying, SHA-256 verified and Copying to drive. Hashing stays indeterminate. Publisher verification and device read-back remain different checks. No extra approval is inserted between them.
6. **D6. Keep immediate Settings and reach About from Settings and the app menu.** Recommended. The standard order is icon and name, version and build, one plain description, Made by Sahil Saleem linking to `https://sahilsaleem.com`, Privacy policy, Send feedback by email, Open-source licences, and the GitHub mark with an external arrow. The version and build shown are source-based samples. Feedback uses `hello@sahilsaleem.com`, the public contact address in the brand site source. Licences link to the public GPL-3.0 file and GitHub links to this public repository. No account, paywall or support payment link.
7. **D7. Approve the privacy policy before implementation.** No Isotope policy is present in the audited repo or brand-site routes. The prototype opens an explicit pending-policy sheet instead of inventing a published URL. Approve the policy and its final destination before shipping the standard About screen.

The approved icon is not a pending decision. No question needs an answer before reviewing this prototype. Implementation remains a separate instruction after these decisions are recorded.

## Prototype limits and future acceptance

The prototype is one self-contained HTML file with inline CSS, JavaScript and SVG. Its icon is embedded. Google Fonts is the only remote asset request. Browser buttons, index navigation, theme switching, checkboxes and form fields work locally. Browser and disk handoffs use labelled fixtures. About has real creator, email, licence and public repository links, while Privacy policy opens the labelled review placeholder. They never open a real permission prompt or write a drive. The schematic Isotope menu opens About directly rather than reproducing every standard menu item.

The Mac frame is 1000 by 690 CSS pixels, scaled down to the available phone width. A full-size caption and duplicate action buttons below it make the flow tappable at 390 px. Next and Previous are review controls, not new app navigation. Progress advances only through labelled preview controls, so each state stays still for review. There is no automatic animation.

Back is top-left navigation with a chevron and label, never a footer action. Only the forward or primary action stays pinned at the bottom. Each screen has at most one ink-filled, white-text primary action. Cancel, Skip and other secondary actions are plain text. Primary actions use the available width and all button labels stay on one line. Progress and information-only screens do not invent a forward action. The Settings form scrolls, and all proposed sheets keep their footer at the same vertical position. The full-size phone controls stay readable below the frame. Native sheets would retain keyboard focus, Escape, default actions, focus return and system accessibility behaviour. The HTML specimen does not prove a native accessibility implementation or native permission flow.

The prototype shows representative catalog rows, fields and operation results rather than the full bundled catalog. It does not simulate every provider mechanism, custom-source deletion, every setting's persistence, real file enumeration or the complete history list. Existing controls omitted from a specimen remain required in implementation. No catalog entry, default, storage format, checksum rule, or cleanup rule changes here.

Before implementation can ship, use synthetic data to check all existing navigation and actions, dark and light, larger text, keyboard navigation, contrast, permission denial, drive removal and failure recovery. Measure text at 4.5:1 and essential control edges at 3:1 or better. Do not rely on colour alone. Test the actual Mac window at its minimum size; never shrink essential text to reproduce the phone review scale. Keep optional motion off with Reduce Motion.

Any later drive-touching implementation still requires the repository's independent reviews, offline tests, version and installation checks, and the maintainer's spare-stick test. This proposal supplies no evidence that those gates have passed.

## Validation and reproduction

The capture script renders every screen in both themes and checks every screen at 390 px. It checks navigation targets, sheet footers and the absence of unwanted content containers, eyebrow labels and handwritten text. It verifies a single bottom-pinned primary, top-left Back navigation, plain secondary actions and single-line labels. It also checks button colours, ink on lime and amber, the standard About order and the privacy handoff. It exercises update, pause/resume, verification, flash and custom-source test paths. PNGs show the prototype Mac window, not an installed app.

With Node and Playwright installed, run from the repository root:

```sh
node docs/prototype/capture.cjs
```

If Playwright is installed outside this project, set `PLAYWRIGHT_MODULE` to its module path. Set `PLAYWRIGHT_CHROMIUM` to an existing Chromium executable when using a cached browser. No dependency or package manifest is added to Isotope. On a machine with a build queue, run through that queue. Remove stale exported PNGs before regenerating if screen names or ordering change.

This proposal contains 65 screens and 130 Mac-window PNGs. Automated browser checks passed with no script errors, broken targets, unwanted row or tile containers, clipped footers, phone overflow, or undersized phone action buttons. Representative light, dark, comparison, confirmation and phone renders were inspected. Native app tests and builds were not run because no app source changed and the task is design only.
