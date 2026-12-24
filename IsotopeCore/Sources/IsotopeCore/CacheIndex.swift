import Foundation

/// One file held in the local ISO cache (`Caches/Isotope/isos/`, DESIGN §3).
///
/// `key` is both the index identity and the on-disk stem, so the index alone is
/// enough to find, evict or re-verify a file without walking the directory.
public struct CachedArtifact: Codable, Hashable, Sendable, Identifiable {
    public var key: String
    /// Name on disk inside the cache folder (already unique via `key`).
    public var fileName: String
    public var sizeBytes: Int64
    /// Verified SHA-256 of this file, when the source published one (PRD F21).
    public var sha256: String?
    /// The URL this artifact was downloaded from — half of the (URL, sha256)
    /// cache-hit test in PRD F20.
    public var sourceURL: URL?
    /// The artifact this one was extracted from, if any (Memtest86+ ships a zip).
    public var derivedFromKey: String?
    /// The release it was downloaded for. Nil in entries earlier builds wrote.
    public var version: String?
    public var addedAt: Date
    public var lastUsedAt: Date

    public var id: String { key }

    public init(key: String, fileName: String, sizeBytes: Int64, sha256: String? = nil,
                sourceURL: URL? = nil, derivedFromKey: String? = nil, version: String? = nil,
                addedAt: Date = Date(), lastUsedAt: Date = Date()) {
        self.key = key
        self.fileName = fileName
        self.sizeBytes = sizeBytes
        self.sha256 = sha256
        self.sourceURL = sourceURL
        self.derivedFromKey = derivedFromKey
        self.version = version
        self.addedAt = addedAt
        self.lastUsedAt = lastUsedAt
    }
}

/// The size-capped LRU index behind the download cache (PRD F20).
///
/// Pure value type: it decides *what* should be evicted, it never touches the
/// filesystem. The app layer applies the returned eviction list by deleting
/// files. That split keeps the policy testable and Linux-portable (DESIGN §1).
public struct CacheIndex: Codable, Sendable, Equatable {
    /// PRD F20 default. `<= 0` means "no cap".
    public static let defaultCapacityBytes: Int64 = 20 * 1024 * 1024 * 1024

    public var capacityBytes: Int64
    public private(set) var artifacts: [CachedArtifact]

    public init(capacityBytes: Int64 = CacheIndex.defaultCapacityBytes,
                artifacts: [CachedArtifact] = []) {
        self.capacityBytes = capacityBytes
        self.artifacts = artifacts
    }

    // MARK: - Reads

    public var totalBytes: Int64 { artifacts.reduce(0) { $0 + $1.sizeBytes } }

    public var isEmpty: Bool { artifacts.isEmpty }

    public func artifact(key: String) -> CachedArtifact? {
        artifacts.first { $0.key == key }
    }

    /// PRD F20 cache-hit test. A published checksum is the file's identity,
    /// whichever server or version it came with. Without one, the address can
    /// serve another release later, so the version has to match too.
    public func lookup(sourceURL: URL?, sha256: String?, version: String?) -> CachedArtifact? {
        if let wanted = sha256?.lowercased(), !wanted.isEmpty {
            return artifacts.first { $0.sha256?.lowercased() == wanted }
        }
        guard let sourceURL, let version, !version.isEmpty else { return nil }
        return artifacts.first { $0.sourceURL == sourceURL && $0.version == version }
    }

    /// The extracted child of `key`, e.g. the `.iso` unpacked from a `.iso.zip`.
    public func derived(fromKey key: String) -> CachedArtifact? {
        artifacts.first { $0.derivedFromKey == key }
    }

    // MARK: - Mutations

    /// Marks an artifact as just used, which moves it to the back of the
    /// eviction queue. No-op for unknown keys.
    public mutating func touch(key: String, at date: Date = Date()) {
        guard let index = artifacts.firstIndex(where: { $0.key == key }) else { return }
        artifacts[index].lastUsedAt = date
    }

    /// Inserts (or replaces) an artifact and enforces the cap. The artifact just
    /// inserted is never the one evicted — it was downloaded because it is
    /// needed right now, even if it alone exceeds the cap.
    @discardableResult
    public mutating func insert(_ artifact: CachedArtifact,
                                protecting: Set<String> = []) -> [CachedArtifact] {
        artifacts.removeAll { $0.key == artifact.key }
        artifacts.append(artifact)
        return evictBeyondCapacity(protecting: protecting.union([artifact.key]))
    }

    /// Removes an artifact and what was extracted from it, and returns them so
    /// the caller can delete the files. An extracted ISO in `protecting` stays.
    @discardableResult
    public mutating func remove(key: String, protecting: Set<String> = []) -> [CachedArtifact] {
        guard artifact(key: key) != nil else { return [] }
        let removed = artifacts.filter {
            $0.key == key || $0.derivedFromKey == key && !protecting.contains($0.key)
        }
        artifacts.removeAll { removed.contains($0) }
        return removed
    }

    /// Puts back an artifact whose file could not be deleted.
    public mutating func restore(_ artifact: CachedArtifact) {
        guard self.artifact(key: artifact.key) == nil else { return }
        artifacts.append(artifact)
    }

    /// Removes what `lookup` can never return: downloads with neither a checksum
    /// nor a version, as earlier builds wrote them, and the ISOs unpacked from
    /// them. Returns them so the caller can delete the files.
    public mutating func removeUnidentified() -> [CachedArtifact] {
        let keys = Set(artifacts.filter {
            $0.derivedFromKey == nil && $0.sha256?.isEmpty != false && $0.version?.isEmpty != false
        }.map(\.key))
        let removed = artifacts.filter { keys.contains($0.key) || $0.derivedFromKey.map(keys.contains) == true }
        artifacts.removeAll { removed.contains($0) }
        return removed
    }

    /// Settings' "Clear cache" (PRD F20): returns everything so the caller can
    /// delete the files.
    @discardableResult
    public mutating func clear(protecting: Set<String> = []) -> [CachedArtifact] {
        let removed = artifacts.filter { !protecting.contains($0.key) }
        artifacts.removeAll { !protecting.contains($0.key) }
        return removed
    }

    /// Least-recently-used eviction down to `capacityBytes`. Keys in
    /// `protecting` (in-flight copies) are never evicted; an extracted child is
    /// evicted with its parent so the pair never half-survives.
    @discardableResult
    public mutating func evictBeyondCapacity(protecting: Set<String> = []) -> [CachedArtifact] {
        guard capacityBytes > 0, totalBytes > capacityBytes else { return [] }
        var evicted: [CachedArtifact] = []
        // Oldest use first; ties broken by insertion time for determinism.
        let order = artifacts.sorted {
            $0.lastUsedAt == $1.lastUsedAt ? $0.addedAt < $1.addedAt : $0.lastUsedAt < $1.lastUsedAt
        }
        for candidate in order {
            guard totalBytes > capacityBytes else { break }
            guard !protecting.contains(candidate.key) else { continue }
            guard artifacts.contains(where: { $0.key == candidate.key }) else { continue }
            // Never strand a child whose parent is protected, and vice versa.
            if let parent = candidate.derivedFromKey, protecting.contains(parent) { continue }
            let family = artifacts.filter { $0.key == candidate.key || $0.derivedFromKey == candidate.key }
            guard !family.contains(where: { protecting.contains($0.key) }) else { continue }
            artifacts.removeAll { $0.key == candidate.key || $0.derivedFromKey == candidate.key }
            evicted.append(contentsOf: family)
        }
        return evicted
    }
}

/// Where cached downloads live (PRD N6: `~/Library/Caches/Isotope/`).
public struct CacheLocations: Sendable {
    public let root: URL

    public init(root: URL) { self.root = root }

    public var isos: URL { root.appendingPathComponent("isos", isDirectory: true) }
    public var index: URL { root.appendingPathComponent("cache-index.json") }
    /// Persisted `URLSession` resume data + its manifest (PRD F19).
    public var resume: URL { root.appendingPathComponent("resume", isDirectory: true) }
    public var resumeManifest: URL { resume.appendingPathComponent("interrupted.json") }

    public func ensureDirectoriesExist() throws {
        for directory in [root, isos, resume] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }
}
