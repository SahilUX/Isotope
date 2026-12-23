import Foundation

/// Reads `length` bytes at `offset` (from the start of the volume), or returns
/// nil when it cannot give exactly that many. A pure seam: tests hand in a
/// `Data`, the app hands in an aligned raw-device read.
public typealias FATByteReader = (_ offset: UInt64, _ length: Int) -> Data?

/// A read-only view of a FAT12, FAT16 or FAT32 volume (PRD F76): just enough
/// to walk from the root directory down to one file and read its bytes.
///
/// Every number in the image is untrusted. Each field is range-checked before
/// it is used, every offset is computed in `UInt64` from values that cannot
/// overflow it, a cluster chain is followed with a visited set and a length
/// bound, and the amount read from any file or directory is capped, so a
/// malformed or hostile image makes `init` or the lookup return nil: it never
/// traps, loops or asks for a huge read.
///
/// Names are matched on their 8.3 form. Long-file-name entries are recognised
/// and skipped, never interpreted.
public struct FATVolume {
    public enum Kind: Equatable, Sendable { case fat12, fat16, fat32 }

    /// One directory entry, short name only.
    public struct Entry: Equatable, Sendable {
        /// "GRUB    CFG" style 11 bytes, as stored.
        public var shortName: [UInt8]
        public var isDirectory: Bool
        public var firstCluster: UInt32
        public var size: UInt32
    }

    public let kind: Kind
    public let bytesPerSector: Int
    public let sectorsPerCluster: Int
    /// The label in the boot sector (padded, trimmed), when the boot sector
    /// carries one: "VTOYEFI" on Ventoy's partition.
    public let volumeLabel: String?

    private let read: FATByteReader
    private let reservedSectors: UInt64
    private let fatSectors: UInt64
    private let fatCount: UInt64
    private let rootEntryCount: Int
    private let rootCluster: UInt32
    private let totalSectors: UInt64
    private let dataStartSector: UInt64
    /// Clusters are numbered 2 ... `lastCluster`.
    private let lastCluster: UInt32

    /// Contiguous clusters are merged into one read up to this size. A single
    /// cluster can be larger (up to 128 sectors of 4096 bytes), and is read whole.
    static let maximumRunBytes = 64 * 1024
    /// A directory is scanned for at most this many entries (a FAT12/16 root
    /// holds 512 in practice, and a hostile one up to 65 535).
    static let maximumDirectoryEntries = 16 * 1024
    /// At most this many clusters of one chain are followed.
    static let maximumChainClusters = 1 << 20

    /// Parses the boot sector. `sizeLimit`, when given, is the size of the
    /// partition the bytes come from: a volume that claims to be bigger is
    /// refused.
    public init?(read: @escaping FATByteReader, sizeLimit: UInt64? = nil) {
        guard let raw = read(0, 512), raw.count == 512 else { return nil }
        let boot = [UInt8](raw)
        guard boot[510] == 0x55, boot[511] == 0xAA else { return nil }

        func u16(_ at: Int) -> Int { Int(boot[at]) | Int(boot[at + 1]) << 8 }
        func u32(_ at: Int) -> UInt64 {
            UInt64(boot[at]) | UInt64(boot[at + 1]) << 8 | UInt64(boot[at + 2]) << 16 | UInt64(boot[at + 3]) << 24
        }

        let bytesPerSector = u16(11)
        let sectorsPerCluster = Int(boot[13])
        let reserved = UInt64(u16(14))
        let fats = UInt64(boot[16])
        let rootEntries = u16(17)
        let total16 = UInt64(u16(19))
        let fatSize16 = UInt64(u16(22))
        let total32 = u32(32)
        let fatSize32 = u32(36)
        let rootCluster32 = UInt32(truncatingIfNeeded: u32(44))

        guard [512, 1024, 2048, 4096].contains(bytesPerSector),
              sectorsPerCluster > 0, sectorsPerCluster <= 128, sectorsPerCluster & (sectorsPerCluster - 1) == 0,
              reserved >= 1, (1...2).contains(fats)
        else { return nil }
        let total = total16 != 0 ? total16 : total32
        let fatSize = fatSize16 != 0 ? fatSize16 : fatSize32
        guard total > 0, fatSize > 0 else { return nil }
        if let sizeLimit, total * UInt64(bytesPerSector) > sizeLimit { return nil }

        let rootDirSectors = (UInt64(rootEntries) * 32 + UInt64(bytesPerSector) - 1) / UInt64(bytesPerSector)
        let dataStart = reserved + fats * fatSize + rootDirSectors
        guard dataStart < total else { return nil }
        let clusterCount = (total - dataStart) / UInt64(sectorsPerCluster)
        guard clusterCount >= 1, clusterCount < 0x0FFF_FFF5 else { return nil }

        let kind: Kind
        if clusterCount < 4085 { kind = .fat12 } else if clusterCount < 65525 { kind = .fat16 } else { kind = .fat32 }
        // FAT32 has no fixed root directory and keeps its size in the 32-bit field.
        if kind == .fat32 {
            guard rootEntries == 0, fatSize16 == 0, rootCluster32 >= 2, UInt64(rootCluster32) < clusterCount + 2
            else { return nil }
        } else {
            guard rootEntries > 0, rootEntries <= 65535 else { return nil }
        }
        // The FAT must be big enough to hold an entry for every cluster.
        let bitsPerEntry: UInt64 = kind == .fat12 ? 12 : (kind == .fat16 ? 16 : 32)
        guard (clusterCount + 2) * bitsPerEntry <= fatSize * UInt64(bytesPerSector) * 8 else { return nil }

        // The label: BS_VolLab sits after an extended-boot-signature byte, at
        // 43 for FAT12/16 and 71 for FAT32.
        let labelOffset = kind == .fat32 ? 71 : 43
        let signatureOffset = kind == .fat32 ? 66 : 38
        var label: String?
        if boot[signatureOffset] == 0x29 {
            let text = String(decoding: boot[labelOffset..<(labelOffset + 11)], as: UTF8.self)
                .trimmingCharacters(in: CharacterSet(charactersIn: " \0"))
            label = text.isEmpty ? nil : text
        }

        self.kind = kind
        self.bytesPerSector = bytesPerSector
        self.sectorsPerCluster = sectorsPerCluster
        self.volumeLabel = label
        self.read = read
        self.reservedSectors = reserved
        self.fatSectors = fatSize
        self.fatCount = fats
        self.rootEntryCount = rootEntries
        self.rootCluster = rootCluster32
        self.totalSectors = total
        self.dataStartSector = dataStart
        self.lastCluster = UInt32(clusterCount + 1)
    }

    var clusterBytes: Int { bytesPerSector * sectorsPerCluster }

    // MARK: - FAT

    /// The FAT entry for `cluster`, or nil when it cannot be read. End-of-chain
    /// and bad-cluster markers come back as their raw values; `next(after:)`
    /// interprets them.
    private func fatEntry(_ cluster: UInt32) -> UInt32? {
        let base = reservedSectors * UInt64(bytesPerSector)
        switch kind {
        case .fat12:
            let offset = base + UInt64(cluster) + UInt64(cluster) / 2
            guard let data = read(offset, 2), data.count == 2 else { return nil }
            let bytes = [UInt8](data)
            let pair = UInt32(bytes[0]) | UInt32(bytes[1]) << 8
            return cluster & 1 == 0 ? pair & 0x0FFF : pair >> 4
        case .fat16:
            guard let data = read(base + UInt64(cluster) * 2, 2), data.count == 2 else { return nil }
            let bytes = [UInt8](data)
            return UInt32(bytes[0]) | UInt32(bytes[1]) << 8
        case .fat32:
            guard let data = read(base + UInt64(cluster) * 4, 4), data.count == 4 else { return nil }
            let bytes = [UInt8](data)
            let value = UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24
            return value & 0x0FFF_FFFF
        }
    }

    private enum Next { case cluster(UInt32), end, invalid }

    private func next(after cluster: UInt32) -> Next {
        guard let value = fatEntry(cluster) else { return .invalid }
        let endMarker: UInt32
        let badMarker: UInt32
        switch kind {
        case .fat12: endMarker = 0xFF8; badMarker = 0xFF7
        case .fat16: endMarker = 0xFFF8; badMarker = 0xFFF7
        case .fat32: endMarker = 0x0FFF_FFF8; badMarker = 0x0FFF_FFF7
        }
        if value >= endMarker { return .end }
        if value == badMarker || value < 2 || value > lastCluster { return .invalid }
        return .cluster(value)
    }

    /// The cluster chain from `first`: nil if it starts out of range, leaves
    /// the volume, hits a bad cluster, loops, or is longer than `limit`. A
    /// chain that is simply longer than `limit` clusters is cut there when
    /// `truncating` is set, as a file read stops at its size.
    private func chain(from first: UInt32, limit: Int, truncating: Bool) -> [UInt32]? {
        guard first >= 2, first <= lastCluster, limit > 0 else { return nil }
        var result: [UInt32] = []
        var seen = Set<UInt32>()
        var current = first
        while true {
            guard seen.insert(current).inserted else { return nil }
            result.append(current)
            if result.count >= limit {
                if truncating { return result }
                // One more look: a chain exactly `limit` long ends here.
                if case .end = next(after: current) { return result }
                return nil
            }
            switch next(after: current) {
            case .end: return result
            case .invalid: return nil
            case .cluster(let following): current = following
            }
        }
    }

    // MARK: - Data

    private func offset(ofCluster cluster: UInt32) -> UInt64 {
        (dataStartSector + UInt64(cluster - 2) * UInt64(sectorsPerCluster)) * UInt64(bytesPerSector)
    }

    /// The bytes of a chain, in reads of at most `maximumRunBytes`, merging
    /// clusters that are contiguous on disk. Calls `consume` with each piece;
    /// stops, returning true, when it says so.
    private func forEachRun(of clusters: [UInt32], byteLimit: Int, _ consume: (Data) -> Bool) -> Bool? {
        var index = 0
        var remaining = byteLimit
        while index < clusters.count, remaining > 0 {
            var end = index + 1
            var bytes = clusterBytes
            while end < clusters.count, clusters[end] == clusters[end - 1] + 1,
                  bytes + clusterBytes <= Self.maximumRunBytes {
                bytes += clusterBytes
                end += 1
            }
            let want = min(bytes, remaining)
            guard let data = read(offset(ofCluster: clusters[index]), want), data.count == want else { return nil }
            if consume(data) { return true }
            remaining -= want
            index = end
        }
        return false
    }

    // MARK: - Directories

    /// Scans one directory for `name` (8.3, 11 bytes). `cluster` is nil for
    /// the FAT12/16 root. Returns nil on any malformed structure, and
    /// `.some(nil)` when the directory is fine and has no such entry.
    private func find(shortName name: [UInt8], inDirectory cluster: UInt32?, wantsDirectory: Bool) -> Entry?? {
        var found: Entry?
        var scanned = 0
        var malformed = false

        /// Handles one chunk of directory bytes; true when scanning should stop.
        func scan(_ data: Data) -> Bool {
            let bytes = [UInt8](data)
            var at = 0
            while at + 32 <= bytes.count {
                let record = bytes[at..<(at + 32)]
                at += 32
                scanned += 1
                if scanned > Self.maximumDirectoryEntries { malformed = true; return true }
                let first = record[record.startIndex]
                if first == 0x00 { return true }          // no entries after this one
                if first == 0xE5 { continue }              // deleted
                let attributes = record[record.startIndex + 11]
                if attributes & 0x3F == 0x0F { continue }  // long file name piece
                if attributes & 0x08 != 0 { continue }     // volume label
                let isDirectory = attributes & 0x10 != 0
                guard record.prefix(11).map({ $0 >= 0x61 && $0 <= 0x7A ? $0 - 0x20 : $0 }) == name,
                      isDirectory == wantsDirectory else { continue }
                let low = UInt32(record[record.startIndex + 26]) | UInt32(record[record.startIndex + 27]) << 8
                let high = UInt32(record[record.startIndex + 20]) | UInt32(record[record.startIndex + 21]) << 8
                let size = UInt32(record[record.startIndex + 28]) | UInt32(record[record.startIndex + 29]) << 8
                    | UInt32(record[record.startIndex + 30]) << 16 | UInt32(record[record.startIndex + 31]) << 24
                found = Entry(shortName: Array(record.prefix(11)), isDirectory: isDirectory,
                              firstCluster: kind == .fat32 ? (high << 16 | low) & 0x0FFF_FFFF : low, size: size)
                return true
            }
            return false
        }

        if let cluster {
            let limit = min(Self.maximumChainClusters, Self.maximumDirectoryEntries * 32 / clusterBytes + 1)
            guard let clusters = chain(from: cluster, limit: limit, truncating: false) else { return nil }
            guard forEachRun(of: clusters, byteLimit: Self.maximumDirectoryEntries * 32, scan) != nil else { return nil }
        } else {
            // The fixed root of FAT12/16, read in pieces of whole entries.
            let rootBytes = rootEntryCount * 32
            var position = 0
            while position < rootBytes {
                let want = min(Self.maximumRunBytes, rootBytes - position)
                let start = (reservedSectors + fatCount * fatSectors) * UInt64(bytesPerSector) + UInt64(position)
                guard let data = read(start, want), data.count == want else { return nil }
                if scan(data) { break }
                position += want
            }
        }
        return malformed ? nil : .some(found)
    }

    /// The entry at `path` (each component an 8.3 name like "GRUB" or
    /// "GRUB.CFG"; the last is a file, the rest directories), or nil when it
    /// is missing or anything on the way is malformed.
    public func entry(atPath path: [String]) -> Entry? {
        guard !path.isEmpty else { return nil }
        var directory: UInt32? = kind == .fat32 ? rootCluster : nil
        for (index, component) in path.enumerated() {
            guard let name = Self.shortName(component) else { return nil }
            let isLast = index == path.count - 1
            guard let lookup = find(shortName: name, inDirectory: directory, wantsDirectory: !isLast),
                  let entry = lookup else { return nil }
            if isLast { return entry }
            directory = entry.firstCluster
        }
        return nil
    }

    /// "GRUB.CFG" → "GRUB    CFG" as bytes; nil for a name that has no 8.3 form.
    static func shortName(_ component: String) -> [UInt8]? {
        let upper = component.uppercased()
        guard upper.utf8.allSatisfy({ $0 < 0x80 }) else { return nil }
        let parts = upper.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2, let base = parts.first, !base.isEmpty, base.utf8.count <= 8,
              (parts.count == 1 || parts[1].utf8.count <= 3) else { return nil }
        let ext = parts.count == 2 ? parts[1] : ""
        var name = Array(base.utf8) + Array(repeating: UInt8(0x20), count: 8 - base.utf8.count)
        name += Array(ext.utf8) + Array(repeating: UInt8(0x20), count: 3 - ext.utf8.count)
        return name
    }

    // MARK: - Files

    /// Reads the file at `entry`, in pieces, handing each to `consume` until it
    /// returns true. `maximumBytes` caps the file: a larger file, an empty one,
    /// or a chain that does not cover its size is refused (nil). Returns
    /// whether `consume` asked to stop.
    public func readFile(_ entry: Entry, maximumBytes: Int, _ consume: (Data) -> Bool) -> Bool? {
        guard !entry.isDirectory, entry.size > 0, Int(entry.size) <= maximumBytes else { return nil }
        let size = Int(entry.size)
        let needed = (size + clusterBytes - 1) / clusterBytes
        guard let clusters = chain(from: entry.firstCluster, limit: needed, truncating: true),
              clusters.count == needed else { return nil }
        return forEachRun(of: clusters, byteLimit: size, consume)
    }
}

/// Ventoy's VTOYEFI partition: a FAT16 volume whose `/grub/grub.cfg` records
/// the installed Ventoy release (PRD F76).
public enum VentoyEFIImage {
    /// `grub.cfg` is about 90 KB; anything past this is not Ventoy's.
    public static let maximumConfigBytes = 1 << 20
    public static let configPath = ["grub", "grub.cfg"]

    /// The Ventoy version on the volume `read` gives access to, or nil when
    /// the bytes are not a FAT volume labelled VTOYEFI holding a `grub.cfg`
    /// with a parsable version. A volume that carries a label other than
    /// VTOYEFI is refused; one with no label in its boot sector is not.
    ///
    /// The file is read front to back and the read stops as soon as the
    /// version line has been seen, which in Ventoy's own file is about 80 KB
    /// in.
    public static func version(read: @escaping FATByteReader, sizeLimit: UInt64? = nil) -> VentoyVersion? {
        guard let volume = FATVolume(read: read, sizeLimit: sizeLimit) else { return nil }
        if let label = volume.volumeLabel,
           label.caseInsensitiveCompare(VentoyEFIPartitionRule.volumeName) != .orderedSame { return nil }
        guard let entry = volume.entry(atPath: configPath) else { return nil }

        let marker = Array("VENTOY_VERSION".utf8)
        var text: [UInt8] = []
        var searchedFrom = 0
        var result: VentoyVersion?
        let stopped = volume.readFile(entry, maximumBytes: maximumConfigBytes) { piece in
            text.append(contentsOf: piece)
            // Only parse once the marker and the end of its line are in hand.
            guard let at = firstIndex(of: marker, in: text, from: searchedFrom) else {
                searchedFrom = max(0, text.count - marker.count + 1)
                return false
            }
            guard let newline = text[at...].firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) else {
                searchedFrom = at   // the line is still arriving
                return false
            }
            // Only its own line: parsing from the start each time would take
            // seconds on a file that names the marker thousands of times.
            let lineStart = text[..<at].lastIndex(where: { $0 == 0x0A || $0 == 0x0D }).map { $0 + 1 } ?? 0
            result = VentoyVersion.parse(grubConfig: String(decoding: text[lineStart..<newline], as: UTF8.self))
            if result != nil { return true }
            // This occurrence was a comment or not an assignment; look past it.
            searchedFrom = newline
            return false
        }
        if result != nil { return result }
        // The whole file was read without a parsable line before its last
        // newline: try it once more as a whole (a file with no final newline).
        guard stopped == false else { return nil }
        return VentoyVersion.parse(grubConfig: String(decoding: text, as: UTF8.self))
    }

    private static func firstIndex(of needle: [UInt8], in haystack: [UInt8], from start: Int) -> Int? {
        guard needle.count <= haystack.count, start <= haystack.count - needle.count else { return nil }
        for index in start...(haystack.count - needle.count) where haystack[index] == needle[0] {
            if haystack[index..<(index + needle.count)].elementsEqual(needle) { return index }
        }
        return nil
    }
}

/// Reads a raw device the way a raw device wants to be read (PRD F76):
/// whole, aligned blocks, nothing beyond the partition, and never more than a
/// fixed budget in total, however the parser behaves.
///
/// The parser asks for arbitrary byte ranges; this widens each to 4096-byte
/// blocks (a multiple of both 512- and 4096-byte sectors), asks `readBlocks`
/// for the blocks it has not already got, and keeps them. `readBlocks` is the
/// only thing that touches the device, and it only ever sees an aligned offset
/// and length.
public final class AlignedBlockReader {
    public static let blockSize = 4096

    private let sizeBytes: UInt64
    private let maximumBytes: Int
    private let readBlocks: FATByteReader
    private var blocks: [UInt64: Data] = [:]
    /// Bytes actually requested from the device so far.
    public private(set) var bytesRead = 0

    /// - Parameters:
    ///   - sizeBytes: the partition's size; nothing at or past it is read.
    ///   - maximumBytes: the total budget for `readBlocks`.
    ///   - readBlocks: reads exactly `length` bytes at `offset`, both multiples
    ///     of 512, or returns nil.
    public init(sizeBytes: UInt64, maximumBytes: Int, readBlocks: @escaping FATByteReader) {
        self.sizeBytes = sizeBytes
        self.maximumBytes = maximumBytes
        self.readBlocks = readBlocks
    }

    /// The `FATByteReader` over this reader.
    public func read(offset: UInt64, length: Int) -> Data? {
        let block = UInt64(Self.blockSize)
        guard length > 0, length <= 4 << 20, offset < sizeBytes,
              UInt64(length) <= sizeBytes - offset else { return nil }
        let end = offset + UInt64(length)
        let firstBlock = offset / block
        let lastBlock = (end - 1) / block

        // Fetch each maximal run of missing blocks with one aligned read.
        var index = firstBlock
        while index <= lastBlock {
            if blocks[index] != nil { index += 1; continue }
            var runEnd = index
            while runEnd < lastBlock, blocks[runEnd + 1] == nil { runEnd += 1 }
            let start = index * block
            // The last block may be short when the partition is not a multiple of 4096.
            let stop = min((runEnd + 1) * block, sizeBytes / 512 * 512)
            guard stop > start else { return nil }
            let count = Int(stop - start)
            guard count <= maximumBytes - bytesRead else { return nil }
            bytesRead += count
            guard let data = readBlocks(start, count), data.count == count else { return nil }
            let bytes = Data(data)
            var blockIndex = index
            while blockIndex <= runEnd {
                let from = Int((blockIndex - index) * block)
                let to = min(from + Self.blockSize, count)
                if from < to { blocks[blockIndex] = bytes.subdata(in: from..<to) }
                blockIndex += 1
            }
            index = runEnd + 1
        }

        var result = Data(capacity: length)
        var position = offset
        while position < end {
            let blockIndex = position / block
            guard let data = blocks[blockIndex] else { return nil }
            let inBlock = Int(position - blockIndex * block)
            let take = min(data.count - inBlock, Int(end - position))
            guard take > 0 else { return nil }
            result.append(data.subdata(in: inBlock..<(inBlock + take)))
            position += UInt64(take)
        }
        return result
    }
}
