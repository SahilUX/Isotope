import XCTest
@testable import IsotopeCore

/// The partition list read from a device's own sectors must be the one macOS
/// gives: the flash compares the two, and a difference refuses the flash.
final class PartitionTableTests: XCTestCase {
    /// One table, and the slices macOS listed for it. See `Fixtures/PartitionTables/README.md`.
    private struct Case: Decodable {
        struct Run: Decodable {
            var offset: Int
            var bytes: Data
            init(from decoder: Decoder) throws {
                var values = try decoder.unkeyedContainer()
                offset = try values.decode(Int.self)
                bytes = try values.decode(Data.self)
            }
        }
        struct Slice: Decodable {
            var index: Int, start: Int64, size: Int64, type: String
        }
        var name: String
        var deviceBytes: Int64
        /// The bytes that are not zero.
        var sectors: [Run]?
        /// Or a `.table` file beside this one.
        var table: String?
        var partitions: [Slice]
    }

    private func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: XCTUnwrap(Bundle.module.url(forResource: "Fixtures/PartitionTables/\(name)", withExtension: nil)))
    }

    private func runs(of item: Case) throws -> [(offset: Int, bytes: Data)] {
        if let sectors = item.sectors { return sectors.map { ($0.offset, $0.bytes) } }
        let table = try fixture(XCTUnwrap(item.table))
        // The file keeps the GPT entries at 1024, wherever the image had them.
        let entries = table[584..<592].reversed().reduce(0) { $0 << 8 | Int($1) } * 512
        return [(0, table.prefix(1024)), (entries, table.dropFirst(1024))]
    }

    private func read(_ runs: [(offset: Int, bytes: Data)], offset: Int64, count: Int) -> Data {
        var buffer = Data(count: count)
        for run in runs {
            let wanted = Int(offset)..<Int(offset) + count
            let part = wanted.clamped(to: run.offset..<run.offset + run.bytes.count)
            guard !part.isEmpty else { continue }
            let from = run.bytes.startIndex + part.lowerBound - run.offset
            buffer.replaceSubrange(part.lowerBound - Int(offset)..<part.upperBound - Int(offset),
                                   with: run.bytes[from..<from + part.count])
        }
        return buffer
    }

    func testEveryTableReadsAsMacOSListedIt() throws {
        let cases = try JSONDecoder().decode([Case].self, from: fixture("measured.json"))
        XCTAssertGreaterThan(cases.count, 90)
        for item in cases {
            let runs = try runs(of: item)
            let found = try PartitionTable.partitions(deviceSizeBytes: item.deviceBytes, sectorSize: 512) {
                self.read(runs, offset: $0, count: $1)
            }
            XCTAssertEqual(found, item.partitions.map {
                PartitionInfo(index: $0.index, sizeBytes: $0.size, contentType: $0.type, startBytes: $0.start)
            }, item.name)
        }
    }

    /// The Ventoy gate has to work on what is read this way.
    func testTheVentoyLayoutsAreRecognised() throws {
        let cases = try JSONDecoder().decode([Case].self, from: fixture("measured.json"))
        for item in cases where item.table != nil {
            let runs = try runs(of: item)
            let found = try PartitionTable.partitions(deviceSizeBytes: item.deviceBytes, sectorSize: 512) {
                self.read(runs, offset: $0, count: $1)
            }
            XCTAssertEqual(VentoyLayout.looksLikeVentoy(partitions: found, deviceSizeBytes: item.deviceBytes),
                           item.name.contains("ventoy"), item.name)
        }
    }

    /// A read that fails or comes back short says nothing, so it is never "no partitions".
    func testAFailedReadIsNotABlankDevice() throws {
        struct Broken: Error {}
        XCTAssertThrowsError(try PartitionTable.partitions(deviceSizeBytes: 64 << 20, sectorSize: 512) { _, _ in throw Broken() })
        XCTAssertThrowsError(try PartitionTable.partitions(deviceSizeBytes: 64 << 20, sectorSize: 512) { _, count in Data(count: count - 1) }) {
            XCTAssertEqual($0 as? PartitionTable.Failure, .shortRead)
        }
        // The same for a later sector: an extended partition that can't be followed.
        let cases = try JSONDecoder().decode([Case].self, from: fixture("measured.json"))
        for name in ["mbr-ext", "gpt-two", "apm"] {
            let item = try XCTUnwrap(cases.first { $0.name == name })
            let runs = try runs(of: item)
            XCTAssertThrowsError(try PartitionTable.partitions(deviceSizeBytes: item.deviceBytes, sectorSize: 512) {
                if $0 > 0 { throw Broken() }
                return self.read(runs, offset: $0, count: $1)
            }, name)
        }
    }

    /// Sectors point at each other for ever.
    func testAChainWithoutAnEndIsRefused() {
        var sector = Data(count: 512)
        sector[446 + 4] = 5
        sector[446 + 8] = 1
        sector[510] = 0x55
        sector[511] = 0xAA
        XCTAssertThrowsError(try PartitionTable.partitions(deviceSizeBytes: 64 << 20, sectorSize: 512) { _, _ in sector }) {
            XCTAssertEqual($0 as? PartitionTable.Failure, .tooLarge)
        }
    }

    /// Entries count in sectors, whatever their size.
    func testOffsetsFollowTheSectorSize() throws {
        var sector = Data(count: 4096)
        sector.replaceSubrange(450..<462, with: [0x0C, 0, 0, 0, 0, 1, 0, 0, 0, 2, 0, 0] as [UInt8])
        sector[510] = 0x55
        sector[511] = 0xAA
        let found = try PartitionTable.partitions(deviceSizeBytes: 64 << 20, sectorSize: 4096) { _, count in
            XCTAssertEqual(count % 4096, 0)
            return sector.prefix(count)
        }
        XCTAssertEqual(found, [PartitionInfo(index: 1, sizeBytes: 512 * 4096, contentType: "Windows_FAT_32",
                                             startBytes: 256 * 4096)])
    }
}
