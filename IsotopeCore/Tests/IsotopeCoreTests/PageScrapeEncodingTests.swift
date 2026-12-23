import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import IsotopeCore

/// CentOS Stream's mirror sits behind a CDN that caches one copy of each
/// directory listing per `Accept-Encoding`. URLSession's default (`gzip`) got a
/// stale copy that listed an ISO the mirror had already removed, so the
/// page-scrape fetches ask for `identity`. Checksum sidecars and everything
/// else keep the client's defaults.
final class PageScrapeEncodingTests: XCTestCase {
    private let rootIndex = #"<html><a href="9-stream/">9-stream/</a> <a href="10-stream/">10-stream/</a></html>"#
    private let listing = """
    <html><pre>
    <a href="CentOS-Stream-10-20261207.0-x86_64-boot.iso">old</a>
    <a href="CentOS-Stream-10-20261215.0-x86_64-boot.iso">new</a>
    <a href="CentOS-Stream-10-20261215.0-x86_64-boot.iso.SHA256SUM">sum</a>
    </pre></html>
    """
    private let sha = String(repeating: "c", count: 64)

    private func centosBoot() throws -> ProviderConfig {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Isotope/Resources/catalog.json")
        let catalog = try JSONStore.loadJSON([CatalogEntry].self, from: try Data(contentsOf: url))
        let entry = try XCTUnwrap(catalog.first { $0.id == "centos-stream" })
        return try XCTUnwrap(entry.channels.first { $0.id == "boot" }).provider
    }

    /// Records the headers of every request, then answers from a table.
    private final class RecordingClient: HTTPClient, @unchecked Sendable {
        private let lock = NSLock()
        private(set) var requests: [(url: String, headers: [String: String])] = []
        let pages: [String: String]

        init(pages: [String: String]) { self.pages = pages }

        private func record(_ url: URL, _ headers: [String: String]) {
            lock.lock(); defer { lock.unlock() }
            requests.append((url.absoluteString, headers))
        }

        func data(from url: URL, headers: [String: String]) async throws -> HTTPResponse {
            record(url, headers)
            guard let page = pages[url.absoluteString] else {
                return HTTPResponse(url: url, statusCode: 404)
            }
            return HTTPResponse(url: url, statusCode: 200, body: Data(page.utf8))
        }

        func head(for url: URL, headers: [String: String]) async throws -> HTTPResponse {
            try await data(from: url, headers: headers)
        }
    }

    func testIndexAndListingAskForIdentityButTheChecksumSidecarDoesNot() async throws {
        let isoDir = "https://mirror.stream.centos.org/10-stream/BaseOS/x86_64/iso/"
        let client = RecordingClient(pages: [
            "https://mirror.stream.centos.org/": rootIndex,
            isoDir: listing,
            isoDir + "CentOS-Stream-10-20261215.0-x86_64-boot.iso.SHA256SUM":
                "\(sha)  CentOS-Stream-10-20261215.0-x86_64-boot.iso\n",
        ])

        let release = try await PageScrapeProvider(http: client).fetchLatest(config: try centosBoot())

        XCTAssertEqual(release.version.raw, "10-20261215.0")
        XCTAssertEqual(release.sha256, sha)
        let byURL = Dictionary(uniqueKeysWithValues: client.requests.map { ($0.url, $0.headers) })
        XCTAssertEqual(client.requests.count, 3)
        XCTAssertEqual(byURL["https://mirror.stream.centos.org/"], ["Accept-Encoding": "identity"])
        XCTAssertEqual(byURL[isoDir], ["Accept-Encoding": "identity"])
        XCTAssertEqual(byURL[isoDir + "CentOS-Stream-10-20261215.0-x86_64-boot.iso.SHA256SUM"], [:])
    }

    /// Other mechanisms are untouched: no header they did not already send.
    func testChecksumFileProviderSendsNoEncodingOverride() async throws {
        let url = "https://sums.example/SHA256SUMS"
        let client = RecordingClient(pages: [
            url: "\(sha)  tool-1.2.3-amd64.iso\n",
        ])
        let config = ProviderConfig.checksumFile(url: URL(string: url)!,
                                                 filePattern: #"tool-(\d+\.\d+\.\d+)-amd64\.iso$"#)
        _ = try? await ChecksumFileProvider(http: client).fetchLatest(config: config)

        XCTAssertFalse(client.requests.isEmpty)
        XCTAssertTrue(client.requests.allSatisfy { $0.headers.isEmpty })
    }

    // MARK: - The real client sets the header on the URLRequest

    /// Answers every request offline and remembers the headers the client set on the
    /// request. A URLProtocol stub sees only those, not headers CFNetwork adds later.
    private final class StubProtocol: URLProtocol {
        nonisolated(unsafe) static var pages: [String: String] = [:]
        nonisolated(unsafe) static var seen: [(url: String, acceptEncoding: String?)] = []
        private static let lock = NSLock()

        static func reset(pages: [String: String]) {
            lock.lock(); defer { lock.unlock() }
            self.pages = pages; seen = []
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let url = request.url!
            Self.lock.lock()
            Self.seen.append((url.absoluteString, request.value(forHTTPHeaderField: "Accept-Encoding")))
            let page = Self.pages[url.absoluteString]
            Self.lock.unlock()
            let response = HTTPURLResponse(url: url, statusCode: page == nil ? 404 : 200,
                                           httpVersion: "HTTP/1.1", headerFields: [:])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data((page ?? "").utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    func testURLSessionClientSendsIdentityOnTheListingRequests() async throws {
        let isoDir = "https://mirror.stream.centos.org/10-stream/BaseOS/x86_64/iso/"
        StubProtocol.reset(pages: ["https://mirror.stream.centos.org/": rootIndex, isoDir: listing])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        let client = URLSessionHTTPClient(session: URLSession(configuration: configuration), timeout: 5)

        let release = try await PageScrapeProvider(http: client).fetchLatest(config: try centosBoot())

        XCTAssertEqual(release.version.raw, "10-20261215.0")
        let listingRequests = StubProtocol.seen.filter { $0.url == "https://mirror.stream.centos.org/" || $0.url == isoDir }
        XCTAssertEqual(listingRequests.count, 2)
        XCTAssertTrue(listingRequests.allSatisfy { $0.acceptEncoding == "identity" }, "\(listingRequests)")
        // The (missing) sidecar request is a plain request: no override.
        let sidecar = StubProtocol.seen.filter { $0.url.hasSuffix(".SHA256SUM") }
        XCTAssertEqual(sidecar.count, 1)
        XCTAssertNotEqual(sidecar.first?.acceptEncoding, "identity")
    }
}
