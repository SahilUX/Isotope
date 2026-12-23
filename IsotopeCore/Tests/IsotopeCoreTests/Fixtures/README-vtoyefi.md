# vtoyefi-1.1.18.extents

The bytes of Ventoy 1.1.18's own VTOYEFI image (`ventoy/ventoy.disk.img.xz` in
`ventoy-1.1.18-linux.tar.gz`, sha256
`d86ff9de63d94c8b8f1f6b14d23c55af4b88e8207bf2893890892a6a97b1ad54`, as published
in the release's `sha256.txt`) that `VentoyEFIImage.version` reads to find
`set VENTOY_VERSION="1.1.18"` in `/grub/grub.cfg`: the boot sector, the FAT
entries it follows, the root directory, the `grub` directory and the first 80 KB
of `grub.cfg`, in 4096-byte blocks (126 976 bytes of the 32 MiB image). Ventoy is
GPL-3.0, as this repository is.

Format: repeated records of `offset` (u64 little-endian), `length` (u32
little-endian) and that many bytes. A read outside those extents fails, so the
test proves the parser needs nothing else.
