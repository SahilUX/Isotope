# Partition-table fixtures (PRD F74)

Each `*.table` file holds only the partition tables of one disk image, a
little over 1 KB, so a test can ask whether the layout looks like a Ventoy
drive without any device or any image:

- bytes `0..<512`: sector 0 (the MBR);
- bytes `512..<1024`: sector 1 (the GPT header; zeros when the image has no GPT);
- bytes `1024...`: the GPT partition entries that are in use (128 bytes each),
  re-packed from wherever the image keeps them.

`manifest.json` lists each file with its source, the date it was taken, and the
size of the image (`imageBytes`, for the measured ones) or of the device
(`deviceBytes`, for the constructed ones).

## Measured

Taken on **2026-12-04** from the current ISO of the catalog entry named in the
manifest, with an HTTP range request for the first 64 KiB only
(`curl -r 0-65535 <url>`); nothing else was downloaded. The URLs are the ones
`Scripts/verify-catalog.sh` resolved that day. These are the layouts a
dd-flashed stick of that image has, from the start of the device.

Measured so far (MBR / GPT as found):

| Image | Partition 1 | Partition 2 |
|---|---|---|
| Void (xfce, base) | start 0, whole ISO | start sector 156 (inside partition 1), 32 MiB, 0xEF |
| Ubuntu 26.04.1 | GPT, start sector 64 | GPT ESP, 5 MiB, appended after the ISO |
| Fedora Workstation Live 45 | GPT, start sector 64 | GPT ESP, 30 MiB, appended after the ISO |
| Debian 13.8.0 netinst | start 0, whole ISO | start sector 4116 (inside partition 1), 3.6 MiB, 0xEF |
| Arch 2026.12.01 | start sector 64 | 109 MiB, 0xEF, appended after the ISO |
| Clonezilla 3.3.5-3 | one partition (0x17) | none |
| Linux Mint 22.3 Cinnamon | start sector 64 | start sector 8452 (inside partition 1), 5 MiB, 0xEF |
| openSUSE Tumbleweed | the EFI partition (0xEF, 6.8 MiB) | the ISO (0x17) |

## Constructed

`ventoy-1.1.18-mbr-32gb.table` and `ventoy-1.1.18-gpt-32gb.table` were **not**
read from a stick. Ventoy2Disk writes the table for the device it is given, and
nothing in the Ventoy download contains it. They were built from Ventoy's
documented layout: a data partition from 1 MiB, then a 32 MiB EFI partition
(`VTOYEFI`) at the very end of the device. The EFI payload itself was checked
against Ventoy 1.1.18's own `ventoy.disk.img`: 33,554,432 bytes, FAT16,
volume label `VTOYEFI`. The device size (31.9 GB, a common "32 GB" stick) is
recorded in the manifest.

Both partition tables of a hybrid image (MBR and GPT) are tested against the
Ventoy check. macOS shows the GPT when it is valid and the MBR otherwise (see
below).

## What macOS lists

`measured.json` holds 103 tables and the slices that macOS 27 listed for each
(IOKit: index, offset, size, type), measured on **2027-01-01**. Every table was
written to a raw image file of its own, which was attached read-only and not
mounted. The `*.table` files above are among them, each on a device of its
image's size. The rest are small constructed cases and 24 random ones (`rnd`).
`sectors` holds the bytes that are not zero, as offset and base64.
