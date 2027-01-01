import Foundation
import IsotopeCore

/// The on-disk half of the download cache (PRD F20). All eviction *policy* lives
/// in `IsotopeCore.CacheIndex`; this actor owns the files, the index file and
/// the "don't evict what a copy is reading right now" holds.
actor ISOCache {
    private let locations: CacheLocations
    private var index: CacheIndex
    /// Keys currently being copied to a drive — never evicted underneath us.
    private var holds: [String: Int] = [:]

    init(locations: CacheLocations, capacityBytes: Int64 = CacheIndex.defaultCapacityBytes) {
        self.locations = locations
        var loaded = JSONStore.loadKeepingUnreadable(CacheIndex.self, from: locations.index)
            ?? CacheIndex(capacityBytes: capacityBytes)
        loaded.capacityBytes = capacityBytes
        let unidentified = loaded.removeUnidentified()
        self.index = loaded
        try? locations.ensureDirectoriesExist()
        guard !unidentified.isEmpty else { return }
        for artifact in unidentified {
            try? FileManager.default.removeItem(at: locations.isos.appendingPathComponent(artifact.fileName))
        }
        try? JSONStore.save(loaded, to: locations.index)
    }

    // MARK: - Reads

    var snapshot: CacheIndex { index }

    var totalBytes: Int64 { index.totalBytes }
    /// With the files that the index does not know, which `clear()` deletes too.
    var bytesOnDisk: Int64 {
        unlistedFiles().compactMap(PartialFiles.regularFileSize).reduce(index.totalBytes, +)
    }

    /// The cache limit; `<= 0` means none.
    var capacityBytes: Int64 { index.capacityBytes }

    func fileURL(_ artifact: CachedArtifact) -> URL {
        locations.isos.appendingPathComponent(artifact.fileName)
    }

    /// PRD F20 cache-hit test. A hit whose file has vanished (user emptied
    /// `~/Library/Caches`, macOS purged it) self-heals into a miss.
    func hit(sourceURL: URL?, sha256: String?, version: String? = nil,
             at date: Date = Date()) -> CachedArtifact? {
        guard let candidate = index.lookup(sourceURL: sourceURL, sha256: sha256, version: version) else { return nil }
        guard FileManager.default.fileExists(atPath: fileURL(candidate).path) else {
            delete(index.remove(key: candidate.key, protecting: Set(holds.keys)))
            persist()
            return nil
        }
        index.touch(key: candidate.key, at: date)
        persist()
        return index.artifact(key: candidate.key)
    }

    /// `hit`, narrowed to the ISO a copy can read (for an archive, the ISO
    /// unpacked from it) and held in the same step, so nothing can evict it
    /// before its user has it. The caller owes one `release`.
    func holdHit(sourceURL: URL?, sha256: String?, version: String? = nil,
                 isArchive: Bool) -> CachedArtifact? {
        guard let found = hit(sourceURL: sourceURL, sha256: sha256, version: version) else { return nil }
        let unpacked = isArchive || DownloadArtifact.isZipArchive(found.fileName)
        guard let usable = unpacked ? extracted(fromKey: found.key) : found else { return nil }
        retain(key: usable.key)
        return usable
    }

    func artifact(key: String) -> CachedArtifact? {
        guard let artifact = index.artifact(key: key),
              FileManager.default.fileExists(atPath: fileURL(artifact).path) else { return nil }
        return artifact
    }

    func extracted(fromKey key: String) -> CachedArtifact? {
        guard let child = index.derived(fromKey: key) else { return nil }
        return artifact(key: child.key)
    }

    // MARK: - Writes

    /// Moves a finished download (or an extracted ISO) into the cache and
    /// enforces the cap, deleting whatever the index evicts. `holds` are taken in
    /// the same step: a hold taken later leaves a gap in which another drive's
    /// `adopt` or `release` can evict this file.
    @discardableResult
    func adopt(fileAt source: URL, key: String, fileName: String,
               sha256: String?, sourceURL: URL?, derivedFromKey: String? = nil, version: String? = nil,
               holds taken: Int = 0, at date: Date = Date()) throws -> CachedArtifact {
        try locations.ensureDirectoriesExist()
        let storedName = DownloadArtifact.cacheFileName(key: key, fileName: fileName)
        let destination = locations.isos.appendingPathComponent(storedName)
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        // Same volume in practice (both under ~/Library), but fall back to a
        // copy so a temp dir on another volume still works.
        do {
            try FileManager.default.moveItem(at: source, to: destination)
        } catch {
            try FileManager.default.copyItem(at: source, to: destination)
            try? FileManager.default.removeItem(at: source)
        }
        let size = (try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        let artifact = CachedArtifact(key: key, fileName: storedName, sizeBytes: size,
                                      sha256: sha256, sourceURL: sourceURL,
                                      derivedFromKey: derivedFromKey, version: version,
                                      addedAt: date, lastUsedAt: date)
        retain(key: key, count: taken)
        let evicted = index.insert(artifact, protecting: Set(holds.keys))
        delete(evicted)
        persist()
        return artifact
    }

    func touch(key: String, at date: Date = Date()) {
        index.touch(key: key, at: date)
        persist()
    }

    /// PRD F47: drop an artifact as soon as it has been placed, rather than
    /// leaving it to the LRU cap. Refuses while anything still holds it — a
    /// second drive copying the same ISO must not have the file deleted from
    /// under it — and takes the archive an ISO was extracted from with it, since
    /// the `.zip` is dead weight once the `.iso` is gone.
    ///
    /// Returns the bytes actually reclaimed (0 when the key is held, unknown or
    /// already gone), so the caller can report what it freed.
    @discardableResult
    func discardIfUnused(key: String) -> Int64 {
        guard holds[key] == nil, let artifact = index.artifact(key: key) else { return 0 }
        var removed = index.remove(key: key, protecting: Set(holds.keys))
        // The parent archive, if this ISO came out of one and nothing is using
        // the parent either.
        if let parentKey = artifact.derivedFromKey, holds[parentKey] == nil,
           index.derived(fromKey: parentKey) == nil {
            removed += index.remove(key: parentKey)
        }
        let freed = delete(removed)
        persist()
        return freed
    }

    func forget(key: String) {
        delete(index.remove(key: key, protecting: Set(holds.keys)))
        persist()
    }

    /// Settings' "Clear cache" (PRD F20). Returns the bytes reclaimed. Takes
    /// files the index does not know with it, which a lost index leaves behind.
    @discardableResult
    func clear() -> Int64 {
        let removed = index.clear(protecting: Set(holds.keys))
        let freed = delete(removed) + deleteUnlisted()
        persist()
        return freed
    }

    func setCapacity(_ bytes: Int64) {
        index.capacityBytes = bytes
        delete(index.evictBeyondCapacity(protecting: Set(holds.keys)))
        persist()
    }

    // MARK: - Holds

    func retain(key: String, count: Int = 1) {
        guard count > 0 else { return }
        holds[key, default: 0] += count
    }

    func release(key: String) {
        guard let count = holds[key] else { return }
        if count <= 1 {
            holds[key] = nil
            // A copy just finished; the cap may have been exceeded while it ran.
            delete(index.evictBeyondCapacity(protecting: Set(holds.keys)))
            persist()
        } else {
            holds[key] = count - 1
        }
    }

    // MARK: - Internals

    /// Returns the bytes freed. A file that cannot be deleted stays in the index,
    /// so it still counts and the next clean-up tries again.
    @discardableResult
    private func delete(_ artifacts: [CachedArtifact]) -> Int64 {
        var freed: Int64 = 0
        for artifact in artifacts {
            let url = fileURL(artifact)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            do {
                try FileManager.default.removeItem(at: url)
                freed += artifact.sizeBytes
            } catch {
                index.restore(artifact)
            }
        }
        return freed
    }

    private func deleteUnlisted() -> Int64 {
        unlistedFiles().compactMap(PartialFiles.removeRegularFile).reduce(0, +)
    }

    private func unlistedFiles() -> [URL] {
        let listed = Set(index.artifacts.map(\.fileName))
        let names = (try? FileManager.default.contentsOfDirectory(atPath: locations.isos.path)) ?? []
        return names.filter { !listed.contains($0) }.map { locations.isos.appendingPathComponent($0) }
    }

    private func persist() {
        try? JSONStore.save(index, to: locations.index)
    }
}

extension CacheLocations {
    /// `~/Library/Caches/Isotope/` (PRD N6).
    static func userCaches() -> CacheLocations {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return CacheLocations(root: base.appendingPathComponent("Isotope", isDirectory: true))
    }
}
