import XCTest
@testable import IsotopeCore

/// The name decides which file is deleted, so every doubt has to end in nil.
final class ResumeDataTests: XCTestCase {
    private let partial = "CFNetworkDownload_aB3xYz.tmp"

    private func fields(_ name: Any?) -> [String: Any] {
        var fields: [String: Any] = [
            "NSURLSessionDownloadURL": "https://origin.test/a.iso",
            "NSURLSessionResumeBytesReceived": 41_943_040,
            "NSURLSessionResumeCurrentRequest": Data("request".utf8),
            "NSURLSessionResumeEntityTag": "\"abc\"",
            "NSURLSessionResumeInfoVersion": 2
        ]
        fields["NSURLSessionResumeInfoTempFileName"] = name
        return fields
    }

    private func plist(_ object: Any, _ format: PropertyListSerialization.PropertyListFormat = .binary) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: object, format: format, options: 0)
    }

    private func archive(_ object: Any, key: String = "NSKeyedArchiveRootObjectKey") -> Data {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        archiver.encode(object, forKey: key)
        archiver.finishEncoding()
        return archiver.encodedData
    }

    private func bridged(_ fields: [String: Any]) -> NSMutableDictionary {
        let result = NSMutableDictionary()
        for (key, value) in fields {
            switch value {
            case let value as String: result[NSString(string: key)] = NSString(string: value)
            case let value as Int: result[NSString(string: key)] = NSNumber(value: value)
            case let value as Data: result[NSString(string: key)] = NSData(data: value)
            default: XCTFail("\(key) has no archived form")
            }
        }
        return result
    }

    // MARK: - The two known forms

    func testReadsTheNameFromAPropertyList() throws {
        XCTAssertEqual(ResumeData.partialFileName(in: try plist(fields(partial))), partial)
    }

    func testReadsTheNameFromAKeyedArchive() {
        let object = bridged(fields(partial))
        XCTAssertEqual(ResumeData.partialFileName(in: archive(object)), partial)
        XCTAssertEqual(ResumeData.partialFileName(in: archive(object, key: NSKeyedArchiveRootObjectKey)), partial)
    }

    // MARK: - Everything else

    func testNamesThatAreNotExactlyAPartialFileAreRefused() throws {
        let hostile = [
            "", ".tmp", "CFNetworkDownload_.tmp", "CFNetworkDownload_aB3xYz", "CFNetworkDownload_aB3xYz.tmp ",
            "CFNetworkDownload_aB3xYz.tmp\n", "CFNetworkDownload_aB3xYz.tmp\0", " CFNetworkDownload_aB3xYz.tmp",
            "cfnetworkdownload_aB3xYz.tmp", "CFNetworkDownload_aB3xYz.TMP", "CFNetworkDownload_aB3xYz.iso",
            "../CFNetworkDownload_aB3xYz.tmp", "/tmp/CFNetworkDownload_aB3xYz.tmp",
            "CFNetworkDownload_../../a.tmp", "CFNetworkDownload_a/b.tmp", "CFNetworkDownload_a:b.tmp",
            "CFNetworkDownload_a.b.tmp", "CFNetworkDownload_a*.tmp", "CFNetworkDownload_a_b.tmp",
            "CFNetworkDownload_\u{e9}.tmp", "CFNetworkDownload_\u{0661}.tmp",
            "CFNetworkDownload_a\u{301}.tmp", "drives.json",
            "CFNetworkDownload_" + String(repeating: "a", count: 200) + ".tmp"
        ]
        for name in hostile {
            XCTAssertNil(ResumeData.partialFileName(in: try plist(fields(name))), name.debugDescription)
            XCTAssertNil(ResumeData.partialFileName(in: archive(bridged(fields(name)))), name.debugDescription)
        }
    }

    func testANameOfAnotherTypeOrInAnotherPlaceIsRefused() throws {
        for value: Any? in [nil, 7, Data(partial.utf8), [partial], ["name": partial]] {
            XCTAssertNil(ResumeData.partialFileName(in: try plist(fields(value))))
        }
        XCTAssertNil(ResumeData.partialFileName(in: try plist([partial])))
        XCTAssertNil(ResumeData.partialFileName(in: try plist(["outer": fields(partial)])))
        XCTAssertNil(ResumeData.partialFileName(in: try plist(["NSURLSessionResumeInfoLocalPath": "/tmp/\(partial)"])))
    }

    func testOtherArchivesAreRefused() throws {
        XCTAssertNil(ResumeData.partialFileName(in: archive(bridged(fields(partial)), key: "other")))
        XCTAssertNil(ResumeData.partialFileName(in: archive(NSString(string: partial))))
        // Claims to be an archive, and has the name where a plain list has it.
        var fake = fields(partial)
        fake["$archiver"] = "NSKeyedArchiver"
        XCTAssertNil(ResumeData.partialFileName(in: try plist(fake)))
    }

    func testDataInAnotherFormatIsRefused() throws {
        XCTAssertNil(ResumeData.partialFileName(in: Data()))
        XCTAssertNil(ResumeData.partialFileName(in: Data("bplist00".utf8)))
        XCTAssertNil(ResumeData.partialFileName(in: Data(partial.utf8)))
        XCTAssertNil(ResumeData.partialFileName(in: try plist(fields(partial), .xml)))
        XCTAssertNil(ResumeData.partialFileName(
            in: Data("{ NSURLSessionResumeInfoTempFileName = \"\(partial)\"; }".utf8)))
        var large = fields(partial)
        large["NSURLSessionResumeCurrentRequest"] = Data(count: 2 << 20)
        XCTAssertNil(ResumeData.partialFileName(in: try plist(large)))
    }

    func testCutShortDataIsRefused() throws {
        for data in [try plist(fields(partial)), archive(bridged(fields(partial)))] {
            for length in stride(from: 0, to: data.count, by: 7) {
                XCTAssertNil(ResumeData.partialFileName(in: data.prefix(length)))
            }
        }
    }
}
