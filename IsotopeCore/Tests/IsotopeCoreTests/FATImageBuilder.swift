import Foundation
@testable import IsotopeCore

/// Builds small FAT12/16/32 volumes in memory for tests. Not a general
/// formatter: it writes exactly the structures `FATVolume` reads, in the layout
/// `mkfs.fat` uses (the one Ventoy's own VTOYEFI image has), and lets a test
/// scatter a file's clusters, add long-name entries, or break things afterwards.
final class FATImageBuilder {
    enum Kind { case fat12, fat16, fat32 }

    indirect enum Node {
        case file(Data, scatter: Bool)
        case directory([Item])
    }

    struct Item {
        var name: String            // 8.3, "GRUB" or "GRUB.CFG"
        var node: Node
        var longName: String?       // adds LFN entries before the short entry
        var deleted = false
    }

    let kind: Kind
    let bytesPerSector: Int
    let sectorsPerCluster: Int
    let totalSectors: Int
    let label: String
    var root: [Item] = []

    private(set) var fatSectors = 0
    private(set) var reserved = 1
    private(set) var rootEntries = 512
    private(set) var image = Data()
    private(set) var fat: [UInt32] = []
    private var highWater: UInt32 = 2
    private var dataStartSector = 0

    init(kind: Kind, totalSectors: Int, sectorsPerCluster: Int = 1, bytesPerSector: Int = 512,
         label: String = "VTOYEFI") {
        self.kind = kind
        self.totalSectors = totalSectors
        self.sectorsPerCluster = sectorsPerCluster
        self.bytesPerSector = bytesPerSector
        self.label = label
    }

    /// Ventoy's VTOYEFI geometry: 32 MiB, FAT16, 512-byte clusters, 512 root entries.
    static func ventoyLike(grubConfig: String, scatter: Bool = true, label: String = "VTOYEFI") -> FATImageBuilder {
        let builder = FATImageBuilder(kind: .fat16, totalSectors: 65536, label: label)
        builder.root = [
            Item(name: "GRUB", node: .directory([
                Item(name: "GRUB.CFG", node: .file(Data(grubConfig.utf8), scatter: scatter)),
                Item(name: "CHECKSUM.CFG", node: .file(Data("x".utf8), scatter: false)),
            ]), longName: "grub"),
            Item(name: "VENTOY", node: .directory([])),
        ]
        return builder
    }

    private var bits: Int { kind == .fat12 ? 12 : (kind == .fat16 ? 16 : 32) }
    private var clusterBytes: Int { bytesPerSector * sectorsPerCluster }

    /// A grub.cfg shaped like Ventoy's: a header, `padding` bytes of other
    /// settings, then the version line, then more settings.
    static func grubConfig(version: String, paddingBytes: Int, trailingNewline: Bool = true) -> String {
        var text = "#****\n# Copyright (c) 2020, longpanda <admin@ventoy.net>\n#****\n\n"
        let filler = "set VTOY_PARAM_X=1   # filler line to move the version down the file\n"
        while text.utf8.count < paddingBytes { text += filler }
        text += "set VENTOY_VERSION=\"\(version)\"\n"
        text += "\n#ACPI not compatible with Window7/8, so disable by default\nset VTOY_PARAM_NO_ACPI=1"
        if trailingNewline { text += "\n" }
        return text
    }

    // MARK: Layout

    func build() -> Data {
        reserved = kind == .fat32 ? 32 : 1
        rootEntries = kind == .fat32 ? 0 : 512
        let rootSectors = (rootEntries * 32 + bytesPerSector - 1) / bytesPerSector
        let clusters = totalSectors / sectorsPerCluster
        fatSectors = ((clusters + 2) * bits / 8 + bytesPerSector - 1) / bytesPerSector + 1
        dataStartSector = reserved + 2 * fatSectors + rootSectors
        let clusterCount = (totalSectors - dataStartSector) / sectorsPerCluster

        image = Data(count: totalSectors * bytesPerSector)
        fat = Array(repeating: 0, count: clusterCount + 2)
        fat[0] = kind == .fat12 ? 0xFF8 : (kind == .fat16 ? 0xFFF8 : 0x0FFF_FFF8)
        fat[1] = endMarker
        highWater = 2

        var rootChain: [UInt32] = []
        if kind == .fat32 {
            rootChain = allocate(clusters: max(1, clustersNeeded(forEntries: entryCount(root))), scatter: false)
        }
        // Lay out everything, then serialise directories (they need child clusters).
        let rootLayout = layout(items: root)
        if kind == .fat32 {
            writeDirectory(items: rootLayout, parent: 0, chain: rootChain, isRoot: true)
        } else {
            let start = (reserved + 2 * fatSectors) * bytesPerSector
            var bytes = serialise(rootLayout, selfCluster: 0, parentCluster: 0, dots: false)
            bytes.append(Data(count: max(0, rootEntries * 32 - bytes.count)))
            image.replaceSubrange(start..<(start + rootEntries * 32), with: bytes.prefix(rootEntries * 32))
        }
        writeBootSector()
        writeFATs()
        return image
    }

    private var endMarker: UInt32 { kind == .fat12 ? 0xFFF : (kind == .fat16 ? 0xFFFF : 0x0FFF_FFFF) }

    private func entryCount(_ items: [Item]) -> Int {
        items.reduce(0) { $0 + 1 + ($1.longName.map { ($0.count + 12) / 13 } ?? 0) } + 2
    }

    private func clustersNeeded(forEntries count: Int) -> Int {
        (count * 32 + clusterBytes - 1) / clusterBytes
    }

    private struct Laid {
        var item: Item
        var cluster: UInt32
        var size: UInt32
        var children: [Laid]
    }

    private func allocate(clusters count: Int, scatter: Bool) -> [UInt32] {
        var result: [UInt32] = []
        for index in 0..<count {
            let cluster = highWater + UInt32(scatter ? index * 2 : index)
            result.append(cluster)
        }
        highWater += UInt32(scatter ? count * 2 : count)
        precondition(Int(highWater) <= fat.count, "test image too small")
        for (index, cluster) in result.enumerated() {
            fat[Int(cluster)] = index + 1 < result.count ? result[index + 1] : endMarker
        }
        return result
    }

    private func layout(items: [Item]) -> [Laid] {
        items.map { item in
            switch item.node {
            case .file(let data, let scatter):
                if data.isEmpty { return Laid(item: item, cluster: 0, size: 0, children: []) }
                let chain = allocate(clusters: (data.count + clusterBytes - 1) / clusterBytes, scatter: scatter)
                write(data, to: chain)
                return Laid(item: item, cluster: chain[0], size: UInt32(data.count), children: [])
            case .directory(let children):
                let chain = allocate(clusters: clustersNeeded(forEntries: entryCount(children)), scatter: false)
                let laid = layout(items: children)
                writeDirectory(items: laid, parent: 0, chain: chain, isRoot: false)
                return Laid(item: item, cluster: chain[0], size: 0, children: laid)
            }
        }
    }

    private func write(_ data: Data, to chain: [UInt32]) {
        for (index, cluster) in chain.enumerated() {
            let slice = data.dropFirst(index * clusterBytes).prefix(clusterBytes)
            let offset = clusterOffset(cluster)
            image.replaceSubrange(offset..<(offset + slice.count), with: slice)
        }
    }

    func clusterOffset(_ cluster: UInt32) -> Int {
        (dataStartSector + (Int(cluster) - 2) * sectorsPerCluster) * bytesPerSector
    }

    private func writeDirectory(items: [Laid], parent: UInt32, chain: [UInt32], isRoot: Bool) {
        let selfCluster = chain[0]
        let bytes = serialise(items, selfCluster: isRoot ? 0 : selfCluster, parentCluster: parent, dots: !isRoot)
        write(bytes, to: chain)
    }

    private func serialise(_ items: [Laid], selfCluster: UInt32, parentCluster: UInt32, dots: Bool) -> Data {
        var out = Data()
        if dots {
            out.append(entry(name: ".          ", attributes: 0x10, cluster: selfCluster, size: 0))
            out.append(entry(name: "..         ", attributes: 0x10, cluster: parentCluster, size: 0))
        }
        for laid in items {
            if let long = laid.item.longName { out.append(contentsOf: longNameEntries(long)) }
            var isDirectory = false
            if case .directory = laid.item.node { isDirectory = true }
            var record = entry(name: Self.paddedName(laid.item.name), attributes: isDirectory ? 0x10 : 0x20,
                               cluster: laid.cluster, size: laid.size)
            if laid.item.deleted { record[0] = 0xE5 }
            out.append(record)
        }
        return out
    }

    static func paddedName(_ name: String) -> String {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        let base = String(parts[0]).padding(toLength: 8, withPad: " ", startingAt: 0)
        let ext = (parts.count > 1 ? String(parts[1]) : "").padding(toLength: 3, withPad: " ", startingAt: 0)
        return base + ext
    }

    func entry(name: String, attributes: UInt8, cluster: UInt32, size: UInt32) -> Data {
        var record = [UInt8](repeating: 0, count: 32)
        for (index, byte) in name.utf8.prefix(11).enumerated() { record[index] = byte }
        record[11] = attributes
        record[20] = UInt8((cluster >> 16) & 0xFF)
        record[21] = UInt8((cluster >> 24) & 0xFF)
        record[26] = UInt8(cluster & 0xFF)
        record[27] = UInt8((cluster >> 8) & 0xFF)
        for shift in 0..<4 { record[28 + shift] = UInt8((size >> (8 * UInt32(shift))) & 0xFF) }
        return Data(record)
    }

    /// Long-name entries as `mkfs`-compatible tools write them: attribute
    /// 0x0F, UTF-16 pieces. Only their shape matters here; the reader skips them.
    private func longNameEntries(_ name: String) -> [UInt8] {
        let units = Array(name.utf16)
        let pieces = (units.count + 12) / 13
        var out: [UInt8] = []
        for piece in stride(from: pieces, through: 1, by: -1) {
            var record = [UInt8](repeating: 0xFF, count: 32)
            record[0] = UInt8(piece) | (piece == pieces ? 0x40 : 0)
            record[11] = 0x0F
            record[12] = 0
            record[26] = 0; record[27] = 0
            let offsets = [1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30]
            for (slot, offset) in offsets.enumerated() {
                let index = (piece - 1) * 13 + slot
                let unit: UInt16 = index < units.count ? units[index] : (index == units.count ? 0 : 0xFFFF)
                record[offset] = UInt8(unit & 0xFF)
                record[offset + 1] = UInt8(unit >> 8)
            }
            out.append(contentsOf: record)
        }
        return out
    }

    // MARK: Boot sector and FATs

    private func writeBootSector() {
        var boot = [UInt8](repeating: 0, count: 512)
        func put16(_ at: Int, _ value: Int) { boot[at] = UInt8(value & 0xFF); boot[at + 1] = UInt8((value >> 8) & 0xFF) }
        func put32(_ at: Int, _ value: Int) { for i in 0..<4 { boot[at + i] = UInt8((value >> (8 * i)) & 0xFF) } }
        boot[0] = 0xEB; boot[1] = 0x3C; boot[2] = 0x90
        for (i, byte) in "mkfs.fat".utf8.enumerated() { boot[3 + i] = byte }
        put16(11, bytesPerSector)
        boot[13] = UInt8(sectorsPerCluster)
        put16(14, reserved)
        boot[16] = 2
        put16(17, rootEntries)
        put16(19, totalSectors < 65536 ? totalSectors : 0)
        boot[21] = 0xF8
        put16(22, kind == .fat32 ? 0 : fatSectors)
        put16(24, 63); put16(26, 255)
        put32(32, totalSectors < 65536 ? 0 : totalSectors)
        let labelBytes = Array(label.padding(toLength: 11, withPad: " ", startingAt: 0).utf8)
        if kind == .fat32 {
            put32(36, fatSectors)
            put32(44, 2)
            boot[66] = 0x29
            for (i, byte) in labelBytes.enumerated() { boot[71 + i] = byte }
            for (i, byte) in "FAT32   ".utf8.enumerated() { boot[82 + i] = byte }
        } else {
            boot[36] = 0x80
            boot[38] = 0x29
            for (i, byte) in labelBytes.enumerated() { boot[43 + i] = byte }
            for (i, byte) in (kind == .fat12 ? "FAT12   " : "FAT16   ").utf8.enumerated() { boot[54 + i] = byte }
        }
        boot[510] = 0x55; boot[511] = 0xAA
        image.replaceSubrange(0..<512, with: boot)
    }

    private func writeFATs() {
        var bytes = [UInt8](repeating: 0, count: fatSectors * bytesPerSector)
        for (cluster, value) in fat.enumerated() {
            switch kind {
            case .fat12:
                let offset = cluster + cluster / 2
                if cluster & 1 == 0 {
                    bytes[offset] = UInt8(value & 0xFF)
                    bytes[offset + 1] = (bytes[offset + 1] & 0xF0) | UInt8((value >> 8) & 0x0F)
                } else {
                    bytes[offset] = (bytes[offset] & 0x0F) | UInt8((value << 4) & 0xF0)
                    bytes[offset + 1] = UInt8((value >> 4) & 0xFF)
                }
            case .fat16:
                bytes[cluster * 2] = UInt8(value & 0xFF); bytes[cluster * 2 + 1] = UInt8((value >> 8) & 0xFF)
            case .fat32:
                for i in 0..<4 { bytes[cluster * 4 + i] = UInt8((value >> (8 * UInt32(i))) & 0xFF) }
            }
        }
        for copy in 0..<2 {
            let start = (reserved + copy * fatSectors) * bytesPerSector
            image.replaceSubrange(start..<(start + bytes.count), with: bytes)
        }
    }

    // MARK: Poking

    /// Sets one FAT entry in both FAT copies of an already built image.
    func setFATEntry(_ cluster: Int, to value: UInt32, in data: inout Data) {
        for copy in 0..<2 {
            let base = (reserved + copy * fatSectors) * bytesPerSector
            switch kind {
            case .fat16:
                data[base + cluster * 2] = UInt8(value & 0xFF)
                data[base + cluster * 2 + 1] = UInt8((value >> 8) & 0xFF)
            case .fat32:
                for i in 0..<4 { data[base + cluster * 4 + i] = UInt8((value >> (8 * UInt32(i))) & 0xFF) }
            case .fat12:
                let offset = base + cluster + cluster / 2
                if cluster & 1 == 0 {
                    data[offset] = UInt8(value & 0xFF)
                    data[offset + 1] = (data[offset + 1] & 0xF0) | UInt8((value >> 8) & 0x0F)
                } else {
                    data[offset] = (data[offset] & 0x0F) | UInt8((value << 4) & 0xF0)
                    data[offset + 1] = UInt8((value >> 4) & 0xFF)
                }
            }
        }
    }

    /// The byte offset of the directory entry named `shortName` inside the
    /// directory whose clusters start at `directoryStart` (or the fixed root).
    func entryOffset(named shortName: String, inDirectoryAt directoryStart: Int, in data: Data) -> Int? {
        let wanted = Array(Self.paddedName(shortName).utf8)
        var offset = directoryStart
        while offset + 32 <= data.count {
            if data[offset] == 0 { return nil }
            if data[offset + 11] != 0x0F, Array(data[offset..<(offset + 11)]) == wanted { return offset }
            offset += 32
        }
        return nil
    }

    var fixedRootOffset: Int { (reserved + 2 * fatSectors) * bytesPerSector }
}

/// A `FATByteReader` over an in-memory image that records what was asked.
final class RecordingImageReader {
    let data: Data
    private(set) var requests: [(offset: UInt64, length: Int)] = []
    private(set) var bytesRequested = 0

    init(_ data: Data) { self.data = data }

    func read(_ offset: UInt64, _ length: Int) -> Data? {
        requests.append((offset, length))
        bytesRequested += length
        guard length >= 0, offset <= UInt64(data.count), UInt64(length) <= UInt64(data.count) - offset else { return nil }
        return data.subdata(in: Int(offset)..<(Int(offset) + length))
    }

    var reader: FATByteReader { { [self] offset, length in read(offset, length) } }
}
