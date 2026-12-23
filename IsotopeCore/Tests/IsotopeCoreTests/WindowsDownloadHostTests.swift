import XCTest
@testable import IsotopeCore

/// PRD F49: a browserless Windows download link is used only when it is
/// `https` on one of Microsoft's download hosts. Windows media has no published
/// checksum (F21), so the host is what says the file came from Microsoft.
final class WindowsDownloadHostTests: XCTestCase {
    private let api = URL(string: "https://www.microsoft.com/software-download-connector/api")!

    private func link(_ text: String) -> URL { URL(string: text)! }

    func testMicrosoftsDownloadHostIsAllowedByDefault() {
        let catalog = WindowsMediaCatalog(url: api, productEditionID: "3813")
        XCTAssertNil(catalog.downloadHosts)
        XCTAssertEqual(catalog.allowedDownloadHosts, WindowsMediaCatalog.defaultDownloadHosts)
        XCTAssertTrue(catalog.allowsDownloadLink(link(
            "https://software.download.prss.microsoft.com/dbazure/Win11_25H2_English_x64v2.iso?t=abc")))
        XCTAssertTrue(catalog.allowsDownloadLink(link(
            "https://SOFTWARE.Download.PRSS.microsoft.com/db/Win11_25H2_English_x64.iso")))
        XCTAssertTrue(catalog.allowsDownloadLink(link(
            "https://software-download.microsoft.com/db/Win10_22H2_English_x64.iso")))
    }

    func testASubdomainOfAnAllowedHostIsAllowed() {
        let catalog = WindowsMediaCatalog(url: api, productEditionID: "3813")
        XCTAssertTrue(catalog.allowsDownloadLink(link(
            "https://eu.software.download.prss.microsoft.com/x/Win11_25H2_English_x64.iso")))
    }

    func testLookAlikeHostsAreRefused() {
        let catalog = WindowsMediaCatalog(url: api, productEditionID: "3813")
        for text in [
            "https://software.download.prss.microsoft.com.evil.example/x/Win11_25H2_English_x64.iso",
            "https://evilmicrosoft.com/x/Win11_25H2_English_x64.iso",
            "https://evilsoftware.download.prss.microsoft.com/x/Win11_25H2_English_x64.iso",
            "https://prss.microsoft.com/x/Win11_25H2_English_x64.iso",
            "https://microsoft.com/x/Win11_25H2_English_x64.iso",
            "https://software.download.prss.microsoft.com@evil.example/x/Win11_25H2_English_x64.iso",
            "https://evil.example/software.download.prss.microsoft.com/Win11_25H2_English_x64.iso",
        ] {
            XCTAssertFalse(catalog.allowsDownloadLink(link(text)), text)
        }
    }

    func testOnlyHTTPSIsAllowed() {
        let catalog = WindowsMediaCatalog(url: api, productEditionID: "3813")
        XCTAssertFalse(catalog.allowsDownloadLink(link(
            "http://software.download.prss.microsoft.com/x/Win11_25H2_English_x64.iso")))
        XCTAssertFalse(catalog.allowsDownloadLink(link(
            "ftp://software.download.prss.microsoft.com/x/Win11_25H2_English_x64.iso")))
    }

    func testTheCatalogsOwnListReplacesTheDefault() {
        let catalog = WindowsMediaCatalog(url: api, productEditionID: "3813",
                                          downloadHosts: [" Downloads.Example.COM "])
        XCTAssertEqual(catalog.allowedDownloadHosts, ["downloads.example.com"])
        XCTAssertTrue(catalog.allowsDownloadLink(link("https://downloads.example.com/a.iso")))
        XCTAssertFalse(catalog.allowsDownloadLink(link(
            "https://software.download.prss.microsoft.com/x/Win11_25H2_English_x64.iso")))
    }

    func testAnEmptyListFallsBackToTheDefault() {
        let catalog = WindowsMediaCatalog(url: api, productEditionID: "3813", downloadHosts: ["", "  "])
        XCTAssertEqual(catalog.allowedDownloadHosts, WindowsMediaCatalog.defaultDownloadHosts)
    }

    /// The provider block exactly as catalog.json carried it before
    /// `downloadHosts` existed (0.2.24).
    func testAnOldCatalogWithoutTheFieldStillDecodesAndUsesTheDefault() throws {
        let old = Data("""
        {"mechanism":"windowsManual",
         "infoURL":"https://www.microsoft.com/software-download/windows11",
         "downloadPage":"https://www.microsoft.com/software-download/windows11",
         "versionPattern":"\\\\bVersion (\\\\d{2}H\\\\d)\\\\b",
         "mediaCatalog":{"url":"https://www.microsoft.com/software-download-connector/api",
                         "productEditionID":"3813","language":"English","profile":"606624d44113"}}
        """.utf8)
        let provider = try JSONDecoder().decode(ProviderConfig.self, from: old)
        guard case .windowsManual(_, _, _, _, _, _, let media) = provider else {
            return XCTFail("expected windowsManual, got \(provider)")
        }
        let catalog = try XCTUnwrap(media)
        XCTAssertNil(catalog.downloadHosts)
        XCTAssertEqual(catalog.allowedDownloadHosts, WindowsMediaCatalog.defaultDownloadHosts)
        XCTAssertTrue(catalog.allowsDownloadLink(link(
            "https://software.download.prss.microsoft.com/x/Win11_25H2_English_x64.iso")))

        // Encoding an entry that never had the field does not invent one.
        let reencoded = try JSONEncoder().encode(catalog)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: reencoded) as? [String: Any])
        XCTAssertNil(object["downloadHosts"])
    }

    func testTheFieldRoundTrips() throws {
        let catalog = WindowsMediaCatalog(url: api, productEditionID: "3813",
                                          downloadHosts: ["software.download.prss.microsoft.com"])
        let decoded = try JSONDecoder().decode(WindowsMediaCatalog.self,
                                               from: try JSONEncoder().encode(catalog))
        XCTAssertEqual(decoded, catalog)
    }

    func testTheBundledWindowsEntriesNameMicrosoftsDownloadHost() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // IsotopeCoreTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // IsotopeCore
            .deletingLastPathComponent()   // repo root
            .appendingPathComponent("Isotope/Resources/catalog.json")
        let entries = try JSONStore.loadJSON([CatalogEntry].self, from: try Data(contentsOf: url))
        for id in ["windows-11", "windows-10"] {
            let entry = try XCTUnwrap(entries.first { $0.id == id }, id)
            for channel in entry.channels {
                guard case .windowsManual(_, _, _, _, _, _, let media) = channel.provider,
                      let media else { return XCTFail("\(id) has no mediaCatalog") }
                XCTAssertTrue(media.downloadHosts?.contains("software.download.prss.microsoft.com") == true, id)
            }
        }
    }
}
