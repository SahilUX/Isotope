import Foundation

/// Naming rules for the download pipeline: what a downloaded file is called,
/// whether it is an archive that still has to be unpacked, and what key it takes
/// in the cache index. Pure string work so it is testable without a network or
/// a filesystem (DESIGN §7).
public enum DownloadArtifact {
    // MARK: - Kinds

    public static func isZipArchive(_ name: String) -> Bool {
        name.lowercased().hasSuffix(".zip")
    }

    public static func isISO(_ name: String) -> Bool {
        name.lowercased().hasSuffix(".iso")
    }

    /// The ISO hiding inside an archive. Upstream ships Memtest86+ only as
    /// `mt86plus_7.20_x86_64.iso.zip`, so the pipeline has to know the name it
    /// will place on the drive before it unpacks anything.
    ///
    /// `foo.iso.zip` → `foo.iso`; `foo.zip` → `foo.iso`; a non-archive is
    /// returned unchanged.
    public static func isoName(fromArchive name: String) -> String {
        guard isZipArchive(name) else { return name }
        let stem = String(name.dropLast(4))
        return isISO(stem) ? stem : stem + ".iso"
    }

    /// The name the finished ISO takes on the drive: the release's filename,
    /// unwrapped when the release is distributed as an archive. A checksum file
    /// can list it with a path (`./x.iso`), which the drive never sees.
    public static func placedFileName(for release: Release) -> String? {
        let candidate = release.fileName.isEmpty
            ? release.isoURL?.lastPathComponent
            : release.fileName
        guard let candidate, !candidate.isEmpty else { return nil }
        guard let name = candidate.split(separator: "/").last, name != ".", name != ".." else { return nil }
        return isoName(fromArchive: String(name))
    }

    /// PRD F25: copy to a hidden temporary name, rename on completion, so a
    /// failed or interrupted copy never looks like a usable ISO. The dot prefix
    /// also keeps it out of `DriveScan.isoFileNames`.
    public static func partFileName(for finalName: String) -> String {
        ".\(finalName).part"
    }

    /// True for the leftovers of an interrupted copy, cleaned up on the next
    /// connect (DESIGN §6). Only for images a Ventoy stick can start: other
    /// programs name their own unfinished files `.name.part` too.
    public static func isPartFileName(_ name: String) -> Bool {
        guard name.hasPrefix("."), name.hasSuffix(".part") else { return false }
        let final = name.dropFirst().dropLast(5).split(separator: ".", omittingEmptySubsequences: false)
        guard final.count > 1, let kind = final.last, final.dropLast().contains(where: { !$0.isEmpty })
        else { return false }
        return ["iso", "img", "wim", "vhd", "vhdx", "efi"].contains(kind.lowercased())
    }

    /// The final name a `.part` file was heading for, so cleanup can tell a
    /// stale leftover apart from an unrelated dotfile.
    public static func finalName(ofPartFile name: String) -> String? {
        guard isPartFileName(name) else { return nil }
        return String(name.dropFirst().dropLast(5))
    }

    // MARK: - Finished, not yet checked

    /// The name a finished download has until it is checked and cached.
    public static func stagedFileName(_ id: UUID = UUID()) -> String {
        "download-\(id.uuidString)"
    }

    public static func isStagedFileName(_ name: String) -> Bool {
        guard name.hasPrefix("download-"), let id = UUID(uuidString: String(name.dropFirst(9)))
        else { return false }
        return name == stagedFileName(id)
    }

    // MARK: - Cache keys

    /// Stable, filesystem-safe identity for a cached download. A published
    /// checksum is the natural key (two mirrors of one ISO share a cache entry);
    /// unverified sources fall back to a hash of the URL and the version, because
    /// the URL can serve another release later. Without a version it is the key
    /// that earlier builds gave every release at the URL.
    public static func cacheKey(sha256: String?, sourceURL: URL?, fileName: String,
                                version: String? = nil) -> String {
        if let sha256, !sha256.isEmpty {
            return "sha256-" + sha256.lowercased()
        }
        var seed = (sourceURL?.absoluteString ?? "") + "|" + fileName
        if let version, !version.isEmpty { seed += "\n" + version }
        return "url-" + fnv1aHex(seed)
    }

    /// The cache key of the ISO extracted out of `parentKey`'s archive.
    public static func extractedCacheKey(parentKey: String) -> String {
        parentKey + "-iso"
    }

    /// `<key>-<sanitised name>` — unique via the key, still recognisable to a
    /// human poking around in `~/Library/Caches/Isotope/isos/`.
    public static func cacheFileName(key: String, fileName: String) -> String {
        let safe = sanitize(fileName)
        return safe.isEmpty ? key : "\(key)-\(safe)"
    }

    static func sanitize(_ name: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-+"))
        let scalars = name.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        return String(scalars.prefix(120))
    }

    /// FNV-1a, 64-bit. Not cryptographic — it only has to be stable across
    /// launches and platforms, which `Hasher` explicitly is not.
    static func fnv1aHex(_ string: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in Array(string.utf8) {
            hash ^= UInt64(byte)
            hash = hash &* 0x1000_0000_01b3
        }
        return String(hash, radix: 16)
    }
}
