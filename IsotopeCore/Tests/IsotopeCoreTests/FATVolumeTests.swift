import XCTest
@testable import IsotopeCore

/// PRD F76: finding Ventoy's version inside VTOYEFI without mounting it.
final class FATVolumeTests: XCTestCase {
    private let version118 = VentoyVersion("1.1.18")!

    private func ventoyImage(version: String = "1.1.18", padding: Int = 82_000,
                             trailingNewline: Bool = true) -> (FATImageBuilder, Data) {
        let builder = FATImageBuilder.ventoyLike(
            grubConfig: FATImageBuilder.grubConfig(version: version, paddingBytes: padding,
                                                   trailingNewline: trailingNewline))
        return (builder, builder.build())
    }

    private func version(_ data: Data, sizeLimit: UInt64? = nil) -> VentoyVersion? {
        let reader = RecordingImageReader(data)
        return VentoyEFIImage.version(read: reader.reader, sizeLimit: sizeLimit ?? UInt64(data.count))
    }

    // MARK: - Ventoy's layout

    func testReadsVersionFromVentoyShapedFAT16() throws {
        let (_, data) = ventoyImage()
        XCTAssertEqual(data.count, 32 * 1024 * 1024)
        let volume = try XCTUnwrap(FATVolume(read: RecordingImageReader(data).reader))
        XCTAssertEqual(volume.kind, .fat16)
        XCTAssertEqual(volume.volumeLabel, "VTOYEFI")
        XCTAssertEqual(version(data), version118)
    }

    func testStopsReadingOnceTheVersionLineIsSeen() {
        let (_, data) = ventoyImage(padding: 4_000)
        let reader = RecordingImageReader(data)
        XCTAssertEqual(VentoyEFIImage.version(read: reader.reader), version118)
        // Boot sector, a FAT entry or two, the root, the grub directory and
        // the first run of the file: nowhere near the whole file.
        XCTAssertLessThan(reader.bytesRequested, 160 * 1024)
    }

    func testReadsAFileWhoseVersionIsFarDownAndScattered() {
        // 300 KB of padding, every cluster separated from the next by an unused one.
        let (_, data) = ventoyImage(padding: 300_000)
        XCTAssertEqual(version(data), version118)
    }

    func testVersionOnTheLastLineWithoutANewline() {
        let builder = FATImageBuilder.ventoyLike(grubConfig: "# header\nset VENTOY_VERSION=\"1.0.97\"")
        XCTAssertEqual(version(builder.build()), VentoyVersion("1.0.97"))
    }

    func testOlderVersionIsReportedAsRead() {
        let (_, data) = ventoyImage(version: "1.0.99")
        XCTAssertEqual(version(data)?.description, "1.0.99")
        XCTAssertTrue(version(data)!.needsSecureBootCANotice)
    }

    func testSkipsACommentedVersionBeforeTheRealOne() {
        let text = "# set VENTOY_VERSION=\"0.0.1\"\n" + String(repeating: "# pad\n", count: 2000)
            + "set VENTOY_VERSION=\"1.1.14\"\n"
        XCTAssertEqual(version(FATImageBuilder.ventoyLike(grubConfig: text).build()), VentoyVersion("1.1.14"))
    }

    /// The read holds the stick, so its cost must grow with the file, not with
    /// the square of how often the file names the marker.
    func testManyBareMarkersDoNotStallTheRead() {
        let line = "VENTOY_VERSION" + String(repeating: " ", count: 512 - 15) + "\n"
        let text = String(repeating: line, count: 1500) + "set VENTOY_VERSION=\"1.1.18\"\n"
        let data = FATImageBuilder.ventoyLike(grubConfig: text).build()
        let started = Date()
        XCTAssertEqual(version(data), version118)
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }

    func testCRLFGrubConfigThroughTheFilesystem() {
        let crlf = "# header\r\nset timeout=0\r\n" + String(repeating: "# pad\r\n", count: 3000)
            + "set VENTOY_VERSION=\"1.1.18\"\r\nset x=1\r\n"
        XCTAssertEqual(version(FATImageBuilder.ventoyLike(grubConfig: crlf).build()), version118)
        let small = "# header\r\nset VENTOY_VERSION=\"1.1.18\"\r\n"
        XCTAssertEqual(version(FATImageBuilder.ventoyLike(grubConfig: small).build()), version118)
        XCTAssertEqual(version(FATImageBuilder.ventoyLike(grubConfig: "# header\r\nset VENTOY_VERSION=\"1.1.17\"").build()),
                       VentoyVersion("1.1.17"))
    }

    func testNoVersionLineGivesNil() {
        let builder = FATImageBuilder.ventoyLike(grubConfig: "set timeout=5\n")
        XCTAssertNil(version(builder.build()))
    }

    // MARK: - Other FAT types

    func testFAT12() throws {
        let builder = FATImageBuilder(kind: .fat12, totalSectors: 2880)
        builder.root = [Item("GRUB", dir: [Item("GRUB.CFG", text: "set VENTOY_VERSION=\"1.1.16\"\n")])]
        let data = builder.build()
        let volume = try XCTUnwrap(FATVolume(read: RecordingImageReader(data).reader))
        XCTAssertEqual(volume.kind, .fat12)
        XCTAssertEqual(version(data), VentoyVersion("1.1.16"))
    }

    func testFAT12WithScatteredOddAndEvenClusters() {
        let builder = FATImageBuilder(kind: .fat12, totalSectors: 4000)
        let text = FATImageBuilder.grubConfig(version: "1.1.9", paddingBytes: 20_000)
        builder.root = [Item("GRUB", dir: [Item("GRUB.CFG", text: text, scatter: true)])]
        XCTAssertEqual(version(builder.build()), VentoyVersion("1.1.9"))
    }

    func testFAT32() throws {
        let builder = FATImageBuilder(kind: .fat32, totalSectors: 70_000)
        builder.root = [Item("GRUB", dir: [Item("GRUB.CFG", text: "set VENTOY_VERSION=\"1.1.18\"\n")])]
        let data = builder.build()
        let volume = try XCTUnwrap(FATVolume(read: RecordingImageReader(data).reader))
        XCTAssertEqual(volume.kind, .fat32)
        XCTAssertEqual(volume.volumeLabel, "VTOYEFI")
        XCTAssertEqual(version(data), version118)
    }

    func testFourKilobyteSectors() {
        let builder = FATImageBuilder(kind: .fat16, totalSectors: 8192, sectorsPerCluster: 1, bytesPerSector: 4096,
                                      label: "VTOYEFI")
        // 4096-byte sectors with one sector a cluster: ~8000 clusters, so FAT16.
        builder.root = [Item("GRUB", dir: [Item("GRUB.CFG", text: "set VENTOY_VERSION=\"1.1.17\"\n")])]
        XCTAssertEqual(version(builder.build()), VentoyVersion("1.1.17"))
    }

    func testMultiSectorClusters() {
        let builder = FATImageBuilder(kind: .fat16, totalSectors: 65536, sectorsPerCluster: 4)
        let text = FATImageBuilder.grubConfig(version: "1.1.13", paddingBytes: 30_000)
        builder.root = [Item("GRUB", dir: [Item("GRUB.CFG", text: text, scatter: true)])]
        XCTAssertEqual(version(builder.build()), VentoyVersion("1.1.13"))
    }

    // MARK: - Directory handling

    func testLongNameEntriesAreSkipped() {
        let builder = FATImageBuilder(kind: .fat16, totalSectors: 16384)
        builder.root = [
            Item("OTHER", dir: [], long: "a-rather-long-directory-name-that-spans-three-pieces"),
            Item("GRUB", dir: [
                Item("CHECKSUM.CFG", text: "x", long: "checksum-with-a-long-name.cfg"),
                Item("GRUB.CFG", text: "set VENTOY_VERSION=\"1.1.18\"\n", long: "grub.cfg"),
            ], long: "grub"),
        ]
        XCTAssertEqual(version(builder.build(), sizeLimit: nil), version118)
    }

    func testDeletedEntryIsNotMatched() {
        let builder = FATImageBuilder(kind: .fat16, totalSectors: 16384)
        var stale = Item("GRUB", dir: [Item("GRUB.CFG", text: "set VENTOY_VERSION=\"0.9.9\"\n")])
        stale.deleted = true
        builder.root = [stale, Item("GRUB", dir: [Item("GRUB.CFG", text: "set VENTOY_VERSION=\"1.1.18\"\n")])]
        XCTAssertEqual(version(builder.build()), version118)
    }

    func testAFileNamedGrubIsNotTheDirectory() {
        let builder = FATImageBuilder(kind: .fat16, totalSectors: 16384)
        builder.root = [Item("GRUB", text: "set VENTOY_VERSION=\"1.1.18\"\n")]
        XCTAssertNil(version(builder.build()))
    }

    func testGrubCfgThatIsADirectoryIsRefused() {
        let builder = FATImageBuilder(kind: .fat16, totalSectors: 16384)
        builder.root = [Item("GRUB", dir: [Item("GRUB.CFG", dir: [])])]
        XCTAssertNil(version(builder.build()))
    }

    func testMissingGrubOrConfig() {
        let noGrub = FATImageBuilder(kind: .fat16, totalSectors: 16384)
        noGrub.root = [Item("EFI", dir: [])]
        XCTAssertNil(version(noGrub.build()))
        let noConfig = FATImageBuilder(kind: .fat16, totalSectors: 16384)
        noConfig.root = [Item("GRUB", dir: [Item("OTHER.CFG", text: "x")])]
        XCTAssertNil(version(noConfig.build()))
    }

    func testLowercaseShortNameStillMatches() {
        let builder = FATImageBuilder(kind: .fat16, totalSectors: 16384)
        builder.root = [Item("grub", dir: [Item("grub.cfg", text: "set VENTOY_VERSION=\"1.1.18\"\n")])]
        XCTAssertEqual(version(builder.build()), version118)
    }

    // MARK: - Label

    func testRefusesAVolumeLabelledSomethingElse() {
        let builder = FATImageBuilder.ventoyLike(
            grubConfig: FATImageBuilder.grubConfig(version: "1.1.18", paddingBytes: 100), label: "BOOTCAMP")
        XCTAssertNil(version(builder.build()))
    }

    func testAcceptsAMixedCaseLabel() {
        let builder = FATImageBuilder.ventoyLike(
            grubConfig: FATImageBuilder.grubConfig(version: "1.1.18", paddingBytes: 100), label: "vtoyefi")
        XCTAssertEqual(version(builder.build()), version118)
    }

    // MARK: - Malformed input never crashes or loops

    func testEmptyOrShortInput() {
        XCTAssertNil(VentoyEFIImage.version(read: { _, _ in nil }))
        XCTAssertNil(VentoyEFIImage.version(read: { _, length in Data(count: length - 1) }))
        XCTAssertNil(VentoyEFIImage.version(read: { _, length in Data(count: length + 1) }))
        XCTAssertNil(version(Data(count: 512)))
        XCTAssertNil(version(Data(repeating: 0xFF, count: 4096)))
    }

    func testBootSectorFieldsOutOfRange() {
        let (_, good) = ventoyImage(padding: 100)
        func mutated(_ change: (inout Data) -> Void) -> Data { var copy = good; change(&copy); return copy }
        let cases: [(String, Data)] = [
            ("no signature", mutated { $0[510] = 0 }),
            ("bytes per sector 0", mutated { $0[11] = 0; $0[12] = 0 }),
            ("bytes per sector 513", mutated { $0[11] = 0x01; $0[12] = 0x02 }),
            ("sectors per cluster 0", mutated { $0[13] = 0 }),
            ("sectors per cluster 3", mutated { $0[13] = 3 }),
            ("sectors per cluster 255", mutated { $0[13] = 255 }),
            ("no reserved sectors", mutated { $0[14] = 0; $0[15] = 0 }),
            ("no FATs", mutated { $0[16] = 0 }),
            ("seven FATs", mutated { $0[16] = 7 }),
            ("no root entries on FAT16", mutated { $0[17] = 0; $0[18] = 0 }),
            ("zero FAT size", mutated { $0[22] = 0; $0[23] = 0 }),
            ("tiny FAT size", mutated { $0[22] = 1; $0[23] = 0 }),
            ("zero total sectors", mutated { for i in 19...20 { $0[i] = 0 }; for i in 32...35 { $0[i] = 0 } }),
            ("FAT eats the volume", mutated { $0[22] = 0xFF; $0[23] = 0xFF }),
            ("claims 2 TB", mutated { $0[19] = 0; $0[20] = 0; for i in 32...35 { $0[i] = 0xFF } }),
        ]
        for (name, data) in cases {
            XCTAssertNil(version(data), name)
        }
    }

    func testVolumeLargerThanThePartitionIsRefused() {
        let (_, data) = ventoyImage(padding: 100)
        XCTAssertNotNil(version(data, sizeLimit: UInt64(data.count)))
        XCTAssertNil(version(data, sizeLimit: UInt64(data.count) - 512))
    }

    func testClusterChainLoopInTheGrubFile() {
        let (builder, good) = ventoyImage(padding: 20_000)
        // grub dir is cluster 2; grub.cfg starts at 3 and is scattered: 3, 5, 7...
        var data = good
        builder.setFATEntry(5, to: 3, in: &data)        // 3 → 5 → 3
        XCTAssertNil(version(data))
    }

    func testClusterChainLoopInADirectory() {
        let (builder, good) = ventoyImage(padding: 100)
        var data = good
        builder.setFATEntry(2, to: 2, in: &data)        // the grub directory's chain loops on itself
        // A directory whose chain loops is malformed even where the entry sits early in it.
        XCTAssertNil(version(data))
        // And when the wanted entry is absent, the scan must not run on forever either.
        let at = builder.clusterOffset(2)
        for byte in 0..<512 { data[at + byte] = 0x41 }      // entries with other names, no end marker
        let reader = RecordingImageReader(data)
        XCTAssertNil(VentoyEFIImage.version(read: reader.reader))
        XCTAssertLessThan(reader.requests.count, 100)
    }

    func testChainPointingOutsideTheVolume() {
        let (builder, good) = ventoyImage(padding: 20_000)
        for target: UInt32 in [0, 1, 0xFFF7, 0xFFF0, 0xFFEF, 65_000] {
            var data = good
            builder.setFATEntry(3, to: target, in: &data)
            XCTAssertNil(version(data), "next = \(target)")
        }
    }

    func testBadClusterMarkerInTheChain() {
        let (builder, good) = ventoyImage(padding: 20_000)
        var data = good
        builder.setFATEntry(7, to: 0xFFF7, in: &data)
        XCTAssertNil(version(data))
    }

    func testChainEndingBeforeTheFileSize() {
        let (builder, good) = ventoyImage(padding: 20_000)
        var data = good
        builder.setFATEntry(7, to: 0xFFFF, in: &data)   // chain ends early, size says more
        XCTAssertNil(version(data))
    }

    func testHugeFileSizeInTheDirectoryEntry() throws {
        let (builder, good) = ventoyImage(padding: 100)
        let grubDir = builder.clusterOffset(2)
        let entry = try XCTUnwrap(builder.entryOffset(named: "GRUB.CFG", inDirectoryAt: grubDir, in: good))
        for size: UInt32 in [0xFFFF_FFFF, 0x8000_0000, UInt32(VentoyEFIImage.maximumConfigBytes) + 1, 0] {
            var data = good
            for shift in 0..<4 { data[entry + 28 + shift] = UInt8((size >> (8 * UInt32(shift))) & 0xFF) }
            let reader = RecordingImageReader(data)
            XCTAssertNil(VentoyEFIImage.version(read: reader.reader), "size \(size)")
            XCTAssertLessThan(reader.bytesRequested, 2 * 1024 * 1024, "size \(size)")
        }
    }

    func testStartClusterOutOfRange() throws {
        let (builder, good) = ventoyImage(padding: 100)
        let grubDir = builder.clusterOffset(2)
        let entry = try XCTUnwrap(builder.entryOffset(named: "GRUB.CFG", inDirectoryAt: grubDir, in: good))
        for cluster: UInt32 in [0, 1, 0xFFFF, 0xFFF8, 66_000] {
            var data = good
            data[entry + 26] = UInt8(cluster & 0xFF); data[entry + 27] = UInt8((cluster >> 8) & 0xFF)
            XCTAssertNil(version(data), "cluster \(cluster)")
        }
        // And the directory's own start cluster, in the root.
        let root = try XCTUnwrap(builder.entryOffset(named: "GRUB", inDirectoryAt: builder.fixedRootOffset, in: good))
        for cluster: UInt32 in [0, 1, 0xFFFF, 0xFFF9] {
            var data = good
            data[root + 26] = UInt8(cluster & 0xFF); data[root + 27] = UInt8((cluster >> 8) & 0xFF)
            XCTAssertNil(version(data), "directory cluster \(cluster)")
        }
    }

    func testRootDirectoryWithoutAnEndMarkerIsBounded() {
        // A full root of non-matching entries: scanning ends at the root's size.
        let (builder, good) = ventoyImage(padding: 100)
        var data = good
        for index in 0..<512 {
            let at = builder.fixedRootOffset + index * 32
            for byte in 0..<32 { data[at + byte] = 0 }
            data[at] = 0x41; data[at + 11] = 0x20
        }
        let reader = RecordingImageReader(data)
        XCTAssertNil(VentoyEFIImage.version(read: reader.reader))
        XCTAssertLessThan(reader.bytesRequested, 64 * 1024)
    }

    func testFAT32RootChainLoopIsBounded() {
        let builder = FATImageBuilder(kind: .fat32, totalSectors: 70_000)
        builder.root = [Item("EFI", dir: [])]
        var data = builder.build()
        // Root is cluster 2: fill it with non-matching entries and point it at itself.
        let rootOffset = builder.clusterOffset(2)
        for index in 0..<16 {
            let at = rootOffset + index * 32
            for byte in 0..<32 { data[at + byte] = 0 }
            data[at] = 0x41; data[at + 11] = 0x20
        }
        builder.setFATEntry(2, to: 2, in: &data)
        let reader = RecordingImageReader(data)
        XCTAssertNil(VentoyEFIImage.version(read: reader.reader))
        XCTAssertLessThan(reader.bytesRequested, 1024 * 1024)
    }

    func testReaderThatFailsMidWay() {
        let (_, data) = ventoyImage(padding: 20_000)
        for failAt in 1...12 {
            var calls = 0
            let reader = RecordingImageReader(data)
            let result = VentoyEFIImage.version(read: { offset, length in
                calls += 1
                return calls >= failAt ? nil : reader.read(offset, length)
            })
            XCTAssertNil(result, "failing from call \(failAt)")
        }
    }

    func testRandomCorruptionNeverCrashesOrRunsAway() {
        let (_, good) = ventoyImage(padding: 6_000)
        var generator = SplitMix(seed: 0x56454E544F59)
        var recognised = 0
        for _ in 0..<400 {
            var data = good
            // Break up to 12 bytes within the structures the parser reads.
            for _ in 0..<(1 + Int(generator.next() % 12)) {
                let area = generator.next() % 4
                let position: Int
                switch area {
                case 0: position = Int(generator.next() % 512)                          // boot sector
                case 1: position = 512 + Int(generator.next() % (254 * 512))            // FAT
                case 2: position = (1 + 2 * 254) * 512 + Int(generator.next() % (512 * 32))  // root
                default: position = (1 + 2 * 254 + 32) * 512 + Int(generator.next() % (40 * 512))
                }
                data[position] = UInt8(truncatingIfNeeded: generator.next())
            }
            let reader = RecordingImageReader(data)
            if VentoyEFIImage.version(read: reader.reader, sizeLimit: UInt64(data.count)) != nil { recognised += 1 }
            XCTAssertLessThan(reader.bytesRequested, 4 * 1024 * 1024)
            XCTAssertLessThan(reader.requests.count, 20_000)
        }
        // Most single-byte corruptions miss the bytes that matter, so the
        // parser is exercised on both good and bad images.
        XCTAssertGreaterThan(recognised, 50)
    }

    func testRandomBytesNeverCrash() {
        var generator = SplitMix(seed: 42)
        for _ in 0..<200 {
            var bytes = [UInt8](repeating: 0, count: 4096 * 4)
            for index in bytes.indices { bytes[index] = UInt8(truncatingIfNeeded: generator.next()) }
            bytes[510] = 0x55; bytes[511] = 0xAA
            let reader = RecordingImageReader(Data(bytes))
            _ = VentoyEFIImage.version(read: reader.reader)
        }
    }

    // MARK: - Ventoy's own image (fixture)

    /// The reads a parse of `ventoy.disk.img` from Ventoy 1.1.18's release
    /// tarball (sha256 d86ff9de63d94c8b8f1f6b14d23c55af4b88e8207bf2893890892a6a97b1ad54)
    /// makes, as offset/length/bytes records: only those extents are kept, so
    /// the fixture is about 125 KB rather than 32 MB. See Fixtures/README-vtoyefi.md.
    func testParsesVentoyOwnImageExtents() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "Fixtures/vtoyefi-1.1.18.extents",
                                                  withExtension: nil))
        let extents = try SparseExtents(Data(contentsOf: url))
        XCTAssertLessThan(extents.storedBytes, 200 * 1024)
        var requested = 0
        let result = VentoyEFIImage.version(read: { offset, length in
            requested += length
            return extents.read(offset, length)
        }, sizeLimit: 32 * 1024 * 1024)
        XCTAssertEqual(result, version118)
        XCTAssertLessThan(requested, 256 * 1024)
    }

    func testOwnImageThroughTheAlignedReaderStaysAligned() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "Fixtures/vtoyefi-1.1.18.extents",
                                                  withExtension: nil))
        let extents = try SparseExtents(Data(contentsOf: url))
        var deviceReads: [(UInt64, Int)] = []
        let aligned = AlignedBlockReader(sizeBytes: 32 * 1024 * 1024, maximumBytes: 1 << 20) { offset, length in
            deviceReads.append((offset, length))
            return extents.read(offset, length)
        }
        XCTAssertEqual(VentoyEFIImage.version(read: { aligned.read(offset: $0, length: $1) },
                                              sizeLimit: 32 * 1024 * 1024), version118)
        XCTAssertFalse(deviceReads.isEmpty)
        for (offset, length) in deviceReads {
            XCTAssertEqual(offset % 512, 0)
            XCTAssertEqual(length % 512, 0)
        }
        XCTAssertLessThanOrEqual(aligned.bytesRead, 1 << 20)
    }
}

// MARK: - Helpers

extension FATImageBuilder.Item {
    init(_ name: String, dir children: [FATImageBuilder.Item], long: String? = nil) {
        self.init(name: name, node: .directory(children), longName: long)
    }

    init(_ name: String, text: String, long: String? = nil, scatter: Bool = false) {
        self.init(name: name, node: .file(Data(text.utf8), scatter: scatter), longName: long)
    }
}

private typealias Item = FATImageBuilder.Item

/// A deterministic generator, so a failing corruption can be reproduced.
struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// `offset(u64 LE) length(u32 LE) bytes` records; reading outside them fails.
struct SparseExtents {
    private var extents: [(offset: UInt64, data: Data)] = []
    var storedBytes: Int { extents.reduce(0) { $0 + $1.data.count } }

    init(_ file: Data) throws {
        var position = 0
        let bytes = [UInt8](file)
        while position < bytes.count {
            guard position + 12 <= bytes.count else { throw CocoaError(.fileReadCorruptFile) }
            var offset: UInt64 = 0
            for i in 0..<8 { offset |= UInt64(bytes[position + i]) << (8 * UInt64(i)) }
            var length = 0
            for i in 0..<4 { length |= Int(bytes[position + 8 + i]) << (8 * i) }
            position += 12
            guard position + length <= bytes.count else { throw CocoaError(.fileReadCorruptFile) }
            extents.append((offset, Data(bytes[position..<(position + length)])))
            position += length
        }
    }

    func read(_ offset: UInt64, _ length: Int) -> Data? {
        guard let extent = extents.first(where: {
            offset >= $0.offset && offset + UInt64(length) <= $0.offset + UInt64($0.data.count)
        }) else { return nil }
        let start = Int(offset - extent.offset)
        return extent.data.subdata(in: start..<(start + length))
    }
}

// MARK: - The aligned device reader

final class AlignedBlockReaderTests: XCTestCase {
    private func makeDevice(size: Int = 1 << 20) -> (Data, () -> [(UInt64, Int)], FATByteReader) {
        var data = Data(count: size)
        for index in 0..<size { data[index] = UInt8(truncatingIfNeeded: index &* 31 &+ index >> 8) }
        var log: [(UInt64, Int)] = []
        let reader: FATByteReader = { offset, length in
            log.append((offset, length))
            guard offset + UInt64(length) <= UInt64(data.count) else { return nil }
            return data.subdata(in: Int(offset)..<(Int(offset) + length))
        }
        return (data, { log }, reader)
    }

    func testEveryDeviceReadIsAlignedAndTheBytesAreRight() {
        let (data, log, device) = makeDevice()
        let aligned = AlignedBlockReader(sizeBytes: UInt64(data.count), maximumBytes: 1 << 20, readBlocks: device)
        for (offset, length) in [(0, 512), (3, 5), (4090, 20), (8190, 3), (100_000, 9_000), (17, 1)] {
            XCTAssertEqual(aligned.read(offset: UInt64(offset), length: length),
                           data.subdata(in: offset..<(offset + length)), "\(offset)+\(length)")
        }
        XCTAssertFalse(log().isEmpty)
        for (offset, length) in log() {
            XCTAssertEqual(offset % 512, 0)
            XCTAssertEqual(length % 512, 0)
            XCTAssertEqual(offset % 4096, 0)
        }
    }

    func testBlocksAreReadOnce() {
        let (data, log, device) = makeDevice()
        let aligned = AlignedBlockReader(sizeBytes: UInt64(data.count), maximumBytes: 1 << 20, readBlocks: device)
        _ = aligned.read(offset: 10, length: 20)
        let afterFirst = log().count
        _ = aligned.read(offset: 100, length: 50)
        _ = aligned.read(offset: 4000, length: 200)  // crosses into block 1
        XCTAssertEqual(log().count, afterFirst + 1)
        XCTAssertEqual(aligned.bytesRead, 8192)
    }

    func testTheTotalBudgetIsAHardCap() {
        let (data, log, device) = makeDevice()
        let aligned = AlignedBlockReader(sizeBytes: UInt64(data.count), maximumBytes: 16 * 1024, readBlocks: device)
        XCTAssertNotNil(aligned.read(offset: 0, length: 12_288))
        XCTAssertNil(aligned.read(offset: 500_000, length: 8_192))         // would be 8 KB more: over
        XCTAssertNotNil(aligned.read(offset: 12_288, length: 4_096))       // exactly to the cap
        XCTAssertNil(aligned.read(offset: 20_480, length: 1))
        XCTAssertLessThanOrEqual(aligned.bytesRead, 16 * 1024)
        XCTAssertEqual(log().reduce(0) { $0 + $1.1 }, aligned.bytesRead)
    }

    func testNothingPastThePartition() {
        let (data, log, device) = makeDevice()
        let aligned = AlignedBlockReader(sizeBytes: 10_000, maximumBytes: 1 << 20, readBlocks: device)
        XCTAssertNil(aligned.read(offset: 10_000, length: 1))
        XCTAssertNil(aligned.read(offset: 9_000, length: 2_000))
        XCTAssertNil(aligned.read(offset: UInt64.max - 4, length: 100))
        XCTAssertNil(aligned.read(offset: 0, length: 0))
        XCTAssertNil(aligned.read(offset: 0, length: -1))
        XCTAssertNil(aligned.read(offset: 0, length: 100 << 20))
        XCTAssertTrue(log().isEmpty)
        // The tail: 10 000 bytes is not a multiple of 512; reads stop at the last whole sector.
        XCTAssertEqual(aligned.read(offset: 9_000, length: 500), data.subdata(in: 9_000..<9_500))
        for (offset, length) in log() { XCTAssertLessThanOrEqual(offset + UInt64(length), 9_728) }
        XCTAssertNil(aligned.read(offset: 9_700, length: 300))
    }

    func testAShortOrFailedDeviceReadIsNil() {
        let aligned = AlignedBlockReader(sizeBytes: 1 << 20, maximumBytes: 1 << 20) { _, length in Data(count: length - 512) }
        XCTAssertNil(aligned.read(offset: 0, length: 16))
        let failing = AlignedBlockReader(sizeBytes: 1 << 20, maximumBytes: 1 << 20) { _, _ in nil }
        XCTAssertNil(failing.read(offset: 0, length: 16))
    }
}
