import Foundation

/// Reads a device's partitions from its own sectors, as macOS would list them.
///
/// macOS stops listing them while a raw device is open for writing, so a check
/// through that descriptor can't ask the system. The rules below (which scheme
/// wins, which entries count, what a type is called) are those macOS showed for
/// the tables in `Fixtures/PartitionTables/measured.json`.
public enum PartitionTable {
    /// Returns exactly `count` bytes at `offset`. Both are multiples of the sector size.
    public typealias Reader = (_ offset: Int64, _ count: Int) throws -> Data

    public enum Failure: Error, Equatable {
        case shortRead
        /// Larger or longer than any real table, so it was not followed to its end.
        case tooLarge
    }

    /// Empty when the device has no partitions. A failed read throws: it says
    /// nothing about what is there.
    public static func partitions(deviceSizeBytes: Int64, sectorSize: Int,
                                  read: @escaping Reader) throws -> [PartitionInfo] {
        let disk = Disk(sectorSize: sectorSize, sectors: deviceSizeBytes / Int64(sectorSize), reader: read)
        return try guid(disk) ?? fdisk(disk) ?? apple(disk) ?? []
    }

    private struct Disk {
        var sectorSize: Int
        var sectors: Int64
        var reader: Reader

        /// Nil past the end of the device.
        func read(sector: Int64, bytes: Int? = nil) throws -> [UInt8]? {
            let wanted = bytes ?? sectorSize
            let count = (wanted + sectorSize - 1) / sectorSize * sectorSize
            guard sector >= 0, sector < sectors, Int64(count / sectorSize) <= sectors - sector else { return nil }
            let data = try reader(sector * Int64(sectorSize), count)
            guard data.count == count else { throw Failure.shortRead }
            return [UInt8](data.prefix(wanted))
        }

        func partition(_ index: Int, start: Int64, count: Int64, type: String) -> PartitionInfo {
            PartitionInfo(index: index, sizeBytes: count * Int64(sectorSize), contentType: type,
                          startBytes: start * Int64(sectorSize))
        }
    }

    // MARK: - MBR

    private struct Entry {
        var flag: UInt8, type: UInt8
        var start: Int64, count: Int64
        var isExtended: Bool { [0x05, 0x0F, 0x85].contains(type) }
        var isUsed: Bool { type != 0 && count != 0 }
    }

    private static func entries(_ sector: [UInt8]) -> [Entry]? {
        guard sector[510] == 0x55, sector[511] == 0xAA else { return nil }
        return (0..<4).map { slot in
            let base = 446 + slot * 16
            return Entry(flag: sector[base], type: sector[base + 4],
                         start: Int64(little(sector, base + 8, 4)), count: Int64(little(sector, base + 12, 4)))
        }
    }

    private static let mbrTypeNames: [UInt8: String] = [
        0x01: "DOS_FAT_12", 0x04: "DOS_FAT_16_S", 0x06: "DOS_FAT_16", 0x07: "Windows_NTFS", 0x0B: "DOS_FAT_32",
        0x0C: "Windows_FAT_32", 0x0E: "Windows_FAT_16", 0x14: "DOS_FAT_16_S_Hidden", 0x16: "DOS_FAT_16_Hidden",
        0x42: "Windows_LDM", 0x82: "Linux_Swap", 0x83: "Linux", 0x8E: "Linux_LVM", 0xA5: "FreeBSD", 0xA6: "OpenBSD",
        0xA7: "Apple_Rhapsody_UFS", 0xA8: "Apple_UFS", 0xA9: "NetBSD", 0xAB: "Apple_Boot", 0xAE: "Apple_Encrypted",
        0xAF: "Apple_HFS", 0xFD: "Linux_RAID",
    ]

    /// Nil when this is no MBR. One entry that can't be right, or an extended
    /// partition that leads nowhere, makes macOS drop the whole table.
    private static func fdisk(_ disk: Disk) throws -> [PartitionInfo]? {
        var found: [PartitionInfo] = []
        var table: Int64 = 0, extended: Int64 = 0, nextIndex = 5
        for _ in 0..<256 {
            guard let sector = try disk.read(sector: table), let entries = entries(sector) else { return nil }
            var next: Int64?
            for (slot, entry) in entries.enumerated() {
                if entry.isExtended {
                    if next == nil { next = extended + entry.start }
                    continue
                }
                guard entry.isUsed else { continue }
                guard entry.flag == 0 || entry.flag == 0x80 else { return nil }
                var index = slot + 1
                if table != 0 { index = nextIndex; nextIndex += 1 }
                let start = table + entry.start
                guard start != table, start < disk.sectors else { continue }
                let type = mbrTypeNames[entry.type] ?? String(format: "0x%02X", entry.type)
                found.append(disk.partition(index, start: start, count: min(entry.count, disk.sectors - start), type: type))
            }
            guard let next, next != 0 else { return found }
            if extended == 0 { extended = next }
            guard next < disk.sectors else { return found }
            table = next
        }
        throw Failure.tooLarge
    }

    // MARK: - GPT

    /// Nil when this is no valid GPT, which needs exactly one protective MBR
    /// entry too. The backup table at the end of the device is not looked at.
    private static func guid(_ disk: Disk) throws -> [PartitionInfo]? {
        guard let first = try disk.read(sector: 0),
              entries(first)?.filter({ $0.type == 0xEE }).count == 1,
              var header = try disk.read(sector: 1), header.starts(with: Array("EFI PART".utf8)) else { return nil }
        let headerSize = Int(little(header, 12, 4))
        guard (92...disk.sectorSize).contains(headerSize) else { return nil }
        let checksum = UInt32(little(header, 16, 4))
        header.replaceSubrange(16..<20, with: [0, 0, 0, 0])
        guard crc32(header.prefix(headerSize)) == checksum else { return nil }

        let count = Int(little(header, 80, 4)), size = Int(little(header, 84, 4))
        guard size >= 128, let start = Int64(exactly: little(header, 72, 8)) else { return nil }
        guard count <= 4096, size <= 4096 else { throw Failure.tooLarge }
        guard count > 0 else { return [] }
        guard let array = try disk.read(sector: start, bytes: count * size),
              crc32(array[...]) == UInt32(little(header, 88, 4)) else { return nil }
        return (0..<count).compactMap { number in
            let base = number * size
            guard array[base..<base + 16].contains(where: { $0 != 0 }),
                  let first = Int64(exactly: little(array, base + 32, 8)),
                  let last = Int64(exactly: little(array, base + 40, 8)),
                  first < last, last < disk.sectors else { return nil }
            return disk.partition(number + 1, start: first, count: last - first + 1, type: guidText(array, base))
        }
    }

    private static func guidText(_ bytes: [UInt8], _ base: Int) -> String {
        [[3, 2, 1, 0], [5, 4], [7, 6], [8, 9], [10, 11, 12, 13, 14, 15]]
            .map { $0.map { String(format: "%02X", bytes[base + $0]) }.joined() }.joined(separator: "-")
    }

    private static func crc32(_ bytes: ArraySlice<UInt8>) -> UInt32 {
        ~bytes.reduce(~0) { crc, byte in
            (0..<8).reduce(crc ^ UInt32(byte)) { value, _ in value & 1 == 1 ? value >> 1 ^ 0xEDB8_8320 : value >> 1 }
        }
    }

    // MARK: - Apple partition map

    private static func apple(_ disk: Disk) throws -> [PartitionInfo]? {
        guard let first = try disk.read(sector: 0) else { return nil }
        let named = first.starts(with: Array("ER".utf8)) ? Int(big(first, 2, 2)) : 0
        let blockSize = named == 0 ? disk.sectorSize : named
        guard blockSize % disk.sectorSize == 0 else { return nil }
        let scale = Int64(blockSize / disk.sectorSize)
        var found: [PartitionInfo] = []
        var number = 1, count = 1
        while number <= count {
            guard let block = try disk.read(sector: Int64(number) * scale),
                  block.starts(with: Array("PM".utf8)) else { return nil }
            count = Int(big(block, 4, 4))
            guard count <= 4096 else { throw Failure.tooLarge }
            let start = Int64(big(block, 8, 4)) * scale, length = Int64(big(block, 12, 4)) * scale
            let type = String(decoding: block[48..<80].prefix { $0 != 0 }, as: UTF8.self)
            if type != "Apple_Free", length > 0, start < disk.sectors {
                found.append(disk.partition(number, start: start, count: min(length, disk.sectors - start), type: type))
            }
            number += 1
        }
        return found
    }

    // MARK: - Numbers

    private static func little(_ bytes: [UInt8], _ offset: Int, _ count: Int) -> UInt64 {
        (0..<count).reversed().reduce(0) { $0 << 8 | UInt64(bytes[offset + $1]) }
    }

    private static func big(_ bytes: [UInt8], _ offset: Int, _ count: Int) -> UInt64 {
        (0..<count).reduce(0) { $0 << 8 | UInt64(bytes[offset + $1]) }
    }
}
