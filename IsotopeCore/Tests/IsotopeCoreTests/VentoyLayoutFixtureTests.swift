import XCTest
@testable import IsotopeCore

/// PRD F74: the structural Ventoy check against real partition tables.
///
/// The fixtures are the first sectors of the current ISO of nine catalog
/// entries (measured 2026-12-04 with a 64 KiB range request each), plus two
/// layouts constructed from Ventoy's documented shape; see
/// `Fixtures/PartitionTables/README.md`. A dd-flashed hybrid ISO is tested on
/// sticks of several sizes, including one exactly the size of the image, and
/// under both its MBR and its GPT reading, because it is not known which of the
/// two macOS presents.
final class VentoyLayoutFixtureTests: XCTestCase {
    private struct Entry: Decodable {
        var file: String
        var kind: String
        var title: String
        var imageBytes: Int64?
        var deviceBytes: Int64?
    }

    private func entries() throws -> [Entry] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "Fixtures/PartitionTables/manifest",
                                                  withExtension: "json"))
        return try JSONDecoder().decode([Entry].self, from: Data(contentsOf: url))
    }

    private func table(_ entry: Entry) throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "Fixtures/PartitionTables/\(entry.file)",
                                                  withExtension: nil))
        return try Data(contentsOf: url)
    }

    // MARK: Reading the fixture the way the system presents it

    private func le32(_ data: Data, _ offset: Int) -> Int64 {
        Int64(data[offset]) | Int64(data[offset + 1]) << 8 | Int64(data[offset + 2]) << 16 | Int64(data[offset + 3]) << 24
    }

    private func le64(_ data: Data, _ offset: Int) -> Int64 {
        le32(data, offset) | le32(data, offset + 4) << 32
    }

    /// The MBR as a partition list (slot = index). A protective MBR (0xEE) is
    /// not a layout: the GPT is.
    private func mbrView(_ data: Data) -> [PartitionInfo] {
        guard data[510] == 0x55, data[511] == 0xAA else { return [] }
        var result: [PartitionInfo] = []
        for slot in 0..<4 {
            let base = 446 + slot * 16
            let type = data[base + 4]
            let start = le32(data, base + 8), count = le32(data, base + 12)
            if type == 0xEE { return [] }
            guard type != 0 || count != 0 else { continue }
            result.append(PartitionInfo(index: slot + 1, sizeBytes: count * 512,
                                        contentType: String(format: "0x%02X", type),
                                        startBytes: start * 512))
        }
        return result
    }

    private func guidString(_ data: Data, _ offset: Int) -> String {
        let b = Array(data[offset..<offset + 16])
        func hex(_ range: [Int]) -> String { range.map { String(format: "%02X", b[$0]) }.joined() }
        return "\(hex([3, 2, 1, 0]))-\(hex([5, 4]))-\(hex([7, 6]))-\(hex([8, 9]))-\(hex(Array(10...15)))"
    }

    private func gptView(_ data: Data) -> [PartitionInfo] {
        guard data.count >= 1024, data[512..<520] == Data("EFI PART".utf8) else { return [] }
        let entrySize = Int(le32(data, 512 + 84))
        var result: [PartitionInfo] = []
        var index = 0
        var offset = 1024
        while offset + entrySize <= data.count {
            index += 1
            defer { offset += entrySize }
            let slice = data[offset..<offset + 16]
            guard slice.contains(where: { $0 != 0 }) else { continue }
            let first = le64(data, offset + 32), last = le64(data, offset + 40)
            result.append(PartitionInfo(index: index, sizeBytes: (last - first + 1) * 512,
                                        contentType: guidString(data, offset), startBytes: first * 512))
        }
        return result
    }

    // MARK: Tests

    func testTheFixturesAreSmallAndComplete() throws {
        let all = try entries()
        XCTAssertEqual(all.filter { $0.kind == "measured" }.count, 9)
        XCTAssertEqual(all.filter { $0.kind == "constructed" }.count, 2)
        for entry in all {
            let data = try table(entry)
            XCTAssertGreaterThanOrEqual(data.count, 1024, entry.file)
            XCTAssertLessThan(data.count, 4096, entry.file)
        }
    }

    /// Not a single measured hybrid is mistaken for Ventoy, whichever table macOS
    /// shows and whatever the size of the stick it is written to.
    func testNoMeasuredHybridISOLooksLikeVentoy() throws {
        let gib: Int64 = 1 << 30
        for entry in try entries() where entry.kind == "measured" {
            let data = try table(entry)
            let image = try XCTUnwrap(entry.imageBytes)
            let sticks = [image, 2 * gib, 4 * gib, 8 * gib, 32 * gib, 128 * gib]
            for (name, view) in [("MBR", mbrView(data)), ("GPT", gptView(data))] {
                XCTAssertFalse(view.isEmpty && name == "GPT" && entry.title.contains("Ubuntu"),
                               "\(entry.title): the GPT reading should not be empty")
                for stick in sticks {
                    XCTAssertFalse(VentoyLayout.looksLikeVentoy(partitions: view, deviceSizeBytes: stick),
                                   "\(entry.title) (\(name) view) on a \(stick / (1 << 20)) MiB stick")
                }
            }
        }
    }

    func testTheFixturesReadBackAsMeasured() throws {
        let byTitle = Dictionary(uniqueKeysWithValues: try entries().map { ($0.title, $0) })
        // Void: a 32 MiB 0xEF partition that starts *inside* the ISO partition.
        let void = mbrView(try table(try XCTUnwrap(byTitle["Void Linux / Xfce (glibc)"])))
        XCTAssertEqual(void.map(\.index), [1, 2])
        XCTAssertTrue(void[1].isEFISystemPartition)
        XCTAssertEqual(void[1].sizeBytes, 32 << 20)
        XCTAssertLessThan(try XCTUnwrap(void[1].startBytes), try XCTUnwrap(void[0].endBytes), "overlaps partition 1")
        // Fedora: a GPT ESP of 30 MiB appended after the ISO.
        let fedora = gptView(try table(try XCTUnwrap(byTitle["Fedora Workstation Live"])))
        XCTAssertEqual(fedora[1].sizeBytes, 30 << 20)
        XCTAssertTrue(fedora[1].isEFISystemPartition)
        // Tumbleweed has the EFI partition first.
        let tumbleweed = mbrView(try table(try XCTUnwrap(byTitle["openSUSE Tumbleweed"])))
        XCTAssertTrue(tumbleweed[0].isEFISystemPartition)
        // Clonezilla is a single partition.
        XCTAssertEqual(mbrView(try table(try XCTUnwrap(byTitle["Clonezilla Live"]))).count, 1)
    }

    /// Void is the closest call on size alone (32 MiB exactly, type 0xEF, behind a
    /// larger partition 1); only the offsets tell it apart.
    func testVoidIsRejectedOnItsOverlapNotItsSize() throws {
        let byTitle = Dictionary(uniqueKeysWithValues: try entries().map { ($0.title, $0) })
        let void = mbrView(try table(try XCTUnwrap(byTitle["Void Linux / Xfce (glibc)"])))
        let sizeOnly = VentoyLayout.efiPartitionBytes
        XCTAssertEqual(void[1].sizeBytes, sizeOnly)
        XCTAssertFalse(VentoyLayout.looksLikeVentoy(partitions: void, deviceSizeBytes: try XCTUnwrap(void[1].endBytes)))
        // Without the overlap and gap rules it would match on a stick the size of the image:
        var shifted = void
        shifted[1].startBytes = shifted[0].endBytes
        XCTAssertTrue(VentoyLayout.looksLikeVentoy(partitions: shifted, deviceSizeBytes: try XCTUnwrap(shifted[1].endBytes)))
    }

    func testTheVentoyLayoutsAreRecognisedUnderBothTables() throws {
        for entry in try entries() where entry.kind == "constructed" {
            let data = try table(entry)
            let device = try XCTUnwrap(entry.deviceBytes)
            let view = entry.file.contains("gpt") ? gptView(data) : mbrView(data)
            XCTAssertEqual(view.map(\.index), [1, 2], entry.file)
            XCTAssertTrue(VentoyLayout.looksLikeVentoy(partitions: view, deviceSizeBytes: device), entry.file)
            // With the stick's size unknown or wrong, it is not claimed.
            XCTAssertFalse(VentoyLayout.looksLikeVentoy(partitions: view, deviceSizeBytes: device * 2), entry.file)
        }
    }
}
