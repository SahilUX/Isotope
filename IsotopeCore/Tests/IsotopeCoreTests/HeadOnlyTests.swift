import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import IsotopeCore

final class HeadOnlyTests: XCTestCase {
    /// Refuses HEAD and remembers every method it was asked with.
    private final class RefusesHead: URLProtocol {
        nonisolated(unsafe) static var methods: [String] = []
        static let lock = NSLock()

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let method = request.httpMethod ?? ""
            Self.lock.lock()
            Self.methods.append(method)
            Self.lock.unlock()
            let response = HTTPURLResponse(url: request.url!, statusCode: method == "HEAD" ? 405 : 200,
                                           httpVersion: "HTTP/1.1", headerFields: [:])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    func testARefusedHeadIsNotFollowedByAGet() async throws {
        RefusesHead.methods = []
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RefusesHead.self]
        let client = URLSessionHTTPClient(session: URLSession(configuration: configuration), timeout: 5)
        let url = URL(string: "https://example.test/a.iso")!

        let refused = try await client.headOnly(for: url)
        XCTAssertEqual(refused.statusCode, 405)
        XCTAssertEqual(RefusesHead.methods, ["HEAD"])

        _ = try await client.head(for: url)
        XCTAssertEqual(RefusesHead.methods, ["HEAD", "HEAD", "GET"])
    }

    func testTheResourceSizeIsNeverAPartsSize() {
        func size(_ headers: [String: String]) -> Int64? {
            HTTPResponse(url: URL(string: "https://example.test/a.iso")!, statusCode: 206,
                         headers: headers).resourceSizeBytes
        }
        XCTAssertEqual(size(["Content-Length": "4096"]), 4096)
        XCTAssertEqual(size(["Content-Length": "1", "Content-Range": "bytes 0-0/4096"]), 4096)
        XCTAssertNil(size(["Content-Length": "1", "Content-Range": "bytes 0-0/*"]))
        XCTAssertNil(size([:]))
    }
}
