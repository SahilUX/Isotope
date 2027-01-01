import IsotopeCore
import XCTest
@testable import Isotope

/// PRD F49: the opt-in attempt at fetching a Windows ISO without the browser.
///
/// No network here — the resolver's parsing is exercised against real response
/// shapes (including the rejection Microsoft actually returns), and the store
/// path is driven through an injected resolver.
@MainActor
final class WindowsAutoDownloadTests: XCTestCase {
    private var root: URL!
    private var defaultsName: String!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("IsotopeWinAutoTests-\(UUID().uuidString)")
        defaultsName = "IsotopeWinAutoTests-\(UUID().uuidString)"
    }

    override func tearDownWithError() throws {
        UserDefaults.standard.removePersistentDomain(forName: defaultsName)
        try? FileManager.default.removeItem(at: root)
    }

    private func settings() -> AppSettings {
        AppSettings(defaults: UserDefaults(suiteName: defaultsName)!)
    }

    // MARK: - The setting

    func testTheAttemptIsOffByDefault() {
        // Microsoft refuses it far more often than not; nobody should discover
        // that through a spinner they did not ask for.
        XCTAssertFalse(settings().attemptWindowsAutoDownload)
    }

    // MARK: - Parsing what comes back

    func testFindsTheISOLinkAndItsChecksumWhateverTheFieldsAreCalled() throws {
        // The field names have changed more than once; the shapes have not.
        let json = try JSONSerialization.jsonObject(with: Data("""
        {"ProductDownloadOptions":[
          {"Uri":"https://software.download.prss.microsoft.com/dbazure/Win11_25H2_English_x64v2.iso?t=abc",
           "Sha1":"0000000000000000000000000000000000000000",
           "Sha256":"9F2C1A5B3D4E6F708192A3B4C5D6E7F8091A2B3C4D5E6F708192A3B4C5D6E7F8",
           "DownloadType":0}],
         "Errors":null}
        """.utf8))
        let resolved = try XCTUnwrap(WindowsDownloadResolver.download(in: json))
        XCTAssertEqual(resolved.fileName, "Win11_25H2_English_x64v2.iso")
        XCTAssertEqual(resolved.url.host, "software.download.prss.microsoft.com")
        // Lower-cased, because that is how every other checksum in the app is
        // stored and compared.
        XCTAssertEqual(resolved.sha256, "9f2c1a5b3d4e6f708192a3b4c5d6e7f8091a2b3c4d5e6f708192a3b4c5d6e7f8")
    }

    func testTheRejectionMicrosoftActuallyReturnsYieldsNothing() throws {
        // Observed verbatim while testing this feature against the live service.
        let json = try JSONSerialization.jsonObject(with: Data("""
        {"Errors":[{"Key":"ErrorSettings.SentinelReject",
                    "Value":"Sentinel marked this request as rejected.","Type":8}]}
        """.utf8))
        XCTAssertNil(WindowsDownloadResolver.download(in: json))
    }

    func testALinkWithNoChecksumIsStillUsableButUnverified() throws {
        let json = try JSONSerialization.jsonObject(with: Data("""
        {"ProductDownloadOptions":[{"Uri":"https://software.download.prss.microsoft.com/x/Win11_25H2_English_x64.iso"}]}
        """.utf8))
        let resolved = try XCTUnwrap(WindowsDownloadResolver.download(in: json))
        XCTAssertNil(resolved.sha256)
    }

    func testNonISOLinksAreIgnored() throws {
        let json = try JSONSerialization.jsonObject(with: Data("""
        {"Links":[{"Uri":"https://www.microsoft.com/terms.html"},
                  {"Uri":"https://software.download.prss.microsoft.com/x/Win11_25H2_English_x64.iso"}]}
        """.utf8))
        XCTAssertEqual(try XCTUnwrap(WindowsDownloadResolver.download(in: json)).fileName,
                       "Win11_25H2_English_x64.iso")
    }

    func testPicksTheWantedLanguagesSKU() {
        let body = Data("""
        {"Skus":[{"Id":"20035","Language":"Arabic","ProductDisplayName":"Windows 11 25H2__V2"},
                 {"Id":"20046","Language":"English","ProductDisplayName":"Windows 11 25H2__V2"}]}
        """.utf8)
        XCTAssertEqual(WindowsDownloadResolver.skuID(inResponse: body, language: "English"), "20046")
        XCTAssertNil(WindowsDownloadResolver.skuID(inResponse: Data("{}".utf8), language: "English"))
    }

    // MARK: - Where the link points

    /// The catalog block as an old catalog carried it: no `downloadHosts`.
    private let mediaCatalog = WindowsMediaCatalog(
        url: URL(string: "https://www.microsoft.com/software-download-connector/api")!,
        productEditionID: "3813")

    private func linkResponse(_ uri: String) throws -> Any {
        try JSONSerialization.jsonObject(with: Data("""
        {"ProductDownloadOptions":[{"Uri":"\(uri)","DownloadType":0}],"Errors":null}
        """.utf8))
    }

    func testALinkOnMicrosoftsDownloadHostIsAccepted() throws {
        let json = try linkResponse(
            "https://software.download.prss.microsoft.com/dbazure/Win11_25H2_English_x64v2.iso?t=abc")
        let attempt = WindowsDownloadResolver.resolution(in: json, catalog: mediaCatalog)
        XCTAssertEqual(attempt.download?.url.host, "software.download.prss.microsoft.com")
        XCTAssertEqual(attempt.download?.fileName, "Win11_25H2_English_x64v2.iso")
    }

    func testALinkOnAnotherHostIsRefusedAndSaysWhichHost() throws {
        let json = try linkResponse("https://downloads.example.net/Win11_25H2_English_x64.iso")
        let attempt = WindowsDownloadResolver.resolution(in: json, catalog: mediaCatalog)
        guard case .declined(let reason) = attempt else { return XCTFail("expected .declined, got \(attempt)") }
        XCTAssertTrue(reason.hasPrefix(
            "Microsoft returned a download link on an unexpected host (downloads.example.net)"), reason)
    }

    func testLookAlikeHostsAreRefused() throws {
        for host in ["software.download.prss.microsoft.com.evil.example", "evilmicrosoft.com"] {
            let json = try linkResponse("https://\(host)/x/Win11_25H2_English_x64.iso")
            let attempt = WindowsDownloadResolver.resolution(in: json, catalog: mediaCatalog)
            guard case .declined(let reason) = attempt else { return XCTFail("\(host): got \(attempt)") }
            XCTAssertTrue(reason.contains("unexpected host (\(host))"), reason)
        }
    }

    func testAPlainHTTPLinkIsRefused() throws {
        let json = try linkResponse(
            "http://software.download.prss.microsoft.com/x/Win11_25H2_English_x64.iso")
        let attempt = WindowsDownloadResolver.resolution(in: json, catalog: mediaCatalog)
        guard case .declined(let reason) = attempt else { return XCTFail("expected .declined, got \(attempt)") }
        XCTAssertTrue(reason.contains("not HTTPS"), reason)
    }

    func testTheCatalogsHostListDecidesWhatIsAccepted() throws {
        var catalog = mediaCatalog
        catalog.downloadHosts = ["downloads.example.net"]
        let json = try linkResponse("https://cdn.downloads.example.net/Win11_25H2_English_x64.iso")
        XCTAssertNotNil(WindowsDownloadResolver.resolution(in: json, catalog: catalog).download)
        let microsoft = try linkResponse(
            "https://software.download.prss.microsoft.com/x/Win11_25H2_English_x64.iso")
        XCTAssertNil(WindowsDownloadResolver.resolution(in: microsoft, catalog: catalog).download)
    }

    func testARejectionIsStillReportedAsARefusal() throws {
        let json = try JSONSerialization.jsonObject(with: Data("""
        {"Errors":[{"Key":"ErrorSettings.SentinelReject",
                    "Value":"Sentinel marked this request as rejected.","Type":8}]}
        """.utf8))
        XCTAssertEqual(WindowsDownloadResolver.resolution(in: json, catalog: mediaCatalog),
                       .refused("Sentinel marked this request as rejected."))
    }

    // MARK: - Choosing among several links

    private let goodLink = "https://software.download.prss.microsoft.com/x/Win11_25H2_English_x64.iso"

    func testAnHTTPLinkBesideAGoodOneResolvesToTheGoodOne() throws {
        // One object, two links. Sorted, the http one comes first, which is
        // what used to sink the attempt.
        let digest = String(repeating: "b", count: 64)
        let json = try JSONSerialization.jsonObject(with: Data("""
        {"ProductDownloadOptions":[
          {"AltUri":"http://software.download.prss.microsoft.com/x/Win11_25H2_English_x64.iso",
           "Uri":"\(goodLink)", "Sha256":"\(digest)"}]}
        """.utf8))
        let attempt = WindowsDownloadResolver.resolution(in: json, catalog: mediaCatalog)
        XCTAssertEqual(attempt.download?.url.absoluteString, goodLink)
        XCTAssertEqual(attempt.download?.sha256, digest)
    }

    func testAnOffHostLinkBesideAGoodOneResolvesToTheGoodOne() throws {
        let json = try JSONSerialization.jsonObject(with: Data("""
        {"ProductDownloadOptions":[
          {"Uri":"https://downloads.example.net/Win11_25H2_English_x64.iso"},
          {"Uri":"\(goodLink)"}]}
        """.utf8))
        let attempt = WindowsDownloadResolver.resolution(in: json, catalog: mediaCatalog)
        XCTAssertEqual(attempt.download?.url.absoluteString, goodLink)
    }

    func testOnlyBadLinksFailWithTheFirstRefusedLinksReason() throws {
        let offHostFirst = try JSONSerialization.jsonObject(with: Data("""
        {"ProductDownloadOptions":[
          {"Uri":"https://downloads.example.net/Win11_25H2_English_x64.iso"},
          {"Uri":"http://software.download.prss.microsoft.com/x/Win11_25H2_English_x64.iso"}]}
        """.utf8))
        guard case .declined(let hostReason) = WindowsDownloadResolver.resolution(
            in: offHostFirst, catalog: mediaCatalog) else { return XCTFail("expected .declined") }
        XCTAssertTrue(hostReason.contains("unexpected host (downloads.example.net)"), hostReason)

        let httpFirst = try JSONSerialization.jsonObject(with: Data("""
        {"ProductDownloadOptions":[
          {"Uri":"http://software.download.prss.microsoft.com/x/Win11_25H2_English_x64.iso"},
          {"Uri":"https://downloads.example.net/Win11_25H2_English_x64.iso"}]}
        """.utf8))
        guard case .declined(let httpReason) = WindowsDownloadResolver.resolution(
            in: httpFirst, catalog: mediaCatalog) else { return XCTFail("expected .declined") }
        XCTAssertTrue(httpReason.contains("not HTTPS (software.download.prss.microsoft.com)"), httpReason)
    }

    // MARK: - The whole attempt, through a fake HTTP client

    func testTheAttemptRefusesAnOffHostLinkEndToEnd() async {
        // Every request is answered by the fake; nothing leaves the machine.
        let http = FakeMicrosoftHTTPClient(
            skuBody: #"{"Skus":[{"Id":"20046","Language":"English"}]}"#,
            linkBody: #"{"ProductDownloadOptions":[{"Uri":"https://downloads.example.net/Win11_25H2_English_x64.iso"}]}"#)
        let catalog = WindowsMediaCatalog(url: URL(string: "https://microsoft.invalid/api")!,
                                          productEditionID: "3813")
        let attempt = await WindowsDownloadResolver(http: http)
            .attempt(catalog: catalog, referer: URL(string: "https://microsoft.invalid/w11")!)
        guard case .declined(let reason) = attempt else { return XCTFail("expected .declined, got \(attempt)") }
        XCTAssertTrue(reason.contains("unexpected host (downloads.example.net)"), reason)
        XCTAssertTrue(http.requestedPaths.contains("/api/GetProductDownloadLinksBySku"), "\(http.requestedPaths)")
    }

    // MARK: - Through the store

    private func makeStore(autoDownload: Bool, resolver: WindowsDownloadResolving) async -> AppStore {
        let settings = settings()
        settings.attemptWindowsAutoDownload = autoDownload
        let store = AppStore(locations: StoreLocations(root: root), catalogResourceURL: nil,
                             settings: settings)
        store.windowsResolver = resolver
        await store.loadAtLaunch()
        store.addCustomEntry(CatalogEntry(
            id: "windows-11", name: "Windows 11", kind: .windows,
            channels: [Channel(id: "default", name: "Current release", provider: .windowsManual(
                infoURL: URL(string: "https://microsoft.invalid/w11")!,
                downloadPage: URL(string: "https://microsoft.invalid/w11")!,
                fileNamePattern: #"^Win11_(\d{2}H\d)_[A-Za-z]+_x64(?:_?v\d+)?\.iso$"#,
                mediaCatalog: WindowsMediaCatalog(
                    url: URL(string: "https://microsoft.invalid/api")!,
                    productEditionID: "3321")))],
            isBuiltIn: false))
        return store
    }

    private var item: UpdatePlanItem {
        UpdatePlanItem(id: UUID(), driveID: UUID(), driveName: "VENTOY", entryID: "windows-11",
                       channelID: "default", title: "Windows 11", fromVersion: "25H2",
                       toVersion: "25H2 v2", fileName: "", sizeBytes: nil, isVerifiable: false,
                       replacesFileName: nil, needsManualDownload: true,
                       release: Release(version: .parse("25H2")!, fileName: "", mediaRevision: 2),
                       installedFileName: "Win11_25H2_English_x64.iso",
                       driveKeepsOldVersions: false, keepReplacedAsPinned: false)
    }

    func testARefusalIsReportedInMicrosoftsOwnWords() async {
        // "How do I know if it is working?" — this is the answer: the refusal
        // is carried out of the resolver verbatim rather than swallowed.
        let resolver = FakeWindowsResolver(result: .refused("Sentinel marked this request as rejected."))
        let store = await makeStore(autoDownload: true, resolver: resolver)
        let attempt = await store.attemptWindowsDownload(for: item)
        XCTAssertEqual(attempt, .refused("Sentinel marked this request as rejected."))
        XCTAssertNil(attempt.download)
        XCTAssertEqual(resolver.calls, 1)
        // The hand-off page is still there, which is what the sheet falls back to.
        XCTAssertNotNil(store.manualDownloadPage(entryID: "windows-11", channelID: "default"))
    }

    func testTheTestButtonCanAskWithoutADriveOrAnAssignment() async {
        let resolver = FakeWindowsResolver(result: .refused("Sentinel marked this request as rejected."))
        let store = await makeStore(autoDownload: false, resolver: resolver)
        // Settings tests the mechanism, so it finds the channel itself — and it
        // works with the setting off, because that is what "does this work?"
        // means before you decide to turn it on.
        let channel = store.firstWindowsChannel
        XCTAssertEqual(channel?.entryID, "windows-11")
        let attempt = await store.attemptWindowsDownload(entryID: "windows-11", channelID: "default")
        XCTAssertEqual(attempt, .refused("Sentinel marked this request as rejected."))
        XCTAssertEqual(resolver.calls, 1)
    }

    func testASuccessfulResolveCarriesTheChecksumIntoTheRequest() async throws {
        let digest = String(repeating: "a", count: 64)
        let resolver = FakeWindowsResolver(resolved: .init(
            url: URL(string: "https://ms.invalid/Win11_25H2_English_x64v2.iso")!,
            fileName: "Win11_25H2_English_x64v2.iso", sha256: digest))
        let store = await makeStore(autoDownload: true, resolver: resolver)
        let attempt = await store.attemptWindowsDownload(for: item)
        let resolved = try XCTUnwrap(attempt.download)
        XCTAssertEqual(resolved.sha256, digest)
        XCTAssertEqual(resolver.lastCatalog?.productEditionID, "3321")

        // The release handed to the pipeline is a normal, verifiable one — the
        // point of insisting on the checksum that comes with the link.
        var release = item.release
        release.isoURL = resolved.url
        release.fileName = resolved.fileName
        release.sha256 = resolved.sha256
        XCTAssertTrue(release.isVerifiable)
        XCTAssertEqual(DownloadArtifact.placedFileName(for: release), "Win11_25H2_English_x64v2.iso")
    }

    /// PRD F49 / F21: the sheet says "checksum-verified" only when a SHA-256
    /// came with the link; without one it says the download is unverified.
    func testTheSheetSaysVerifiedOnlyWhenAChecksumCameWithTheLink() {
        let url = URL(string: "https://software.download.prss.microsoft.com/x/Win11_25H2_English_x64.iso")!
        let withDigest = WindowsResolvedDownload(url: url, fileName: "Win11_25H2_English_x64.iso",
                                                 sha256: String(repeating: "c", count: 64))
        XCTAssertEqual(WindowsManualSheet.AutoAttempt.started(for: withDigest),
                       .started(fileName: "Win11_25H2_English_x64.iso", verified: true))
        var withoutDigest = withDigest
        withoutDigest.sha256 = nil
        XCTAssertEqual(WindowsManualSheet.AutoAttempt.started(for: withoutDigest),
                       .started(fileName: "Win11_25H2_English_x64.iso", verified: false))
    }

    // MARK: - Confirmation before anything is downloaded or placed

    private let resolvedLink = WindowsResolvedDownload(
        url: URL(string: "https://software.download.prss.microsoft.com/x/Win11_25H2_English_x64.iso")!,
        fileName: "Win11_25H2_English_x64.iso", sha256: String(repeating: "d", count: 64))

    func testAResolvedLinkStartsNothingUntilTheUserConfirms() async {
        // AGENTS.md: updates always need explicit confirmation. A resolved link
        // replaces the ISO on the drive, so it waits for the user.
        let flow = WindowsAutoDownloadFlow()
        var started: [WindowsResolvedDownload] = []
        let link = resolvedLink
        await flow.run { .resolved(link) }
        XCTAssertEqual(flow.attempt, .awaitingConfirmation(link))
        XCTAssertTrue(started.isEmpty, "nothing may be enqueued before confirmation")

        flow.confirm { started.append($0); return nil }
        XCTAssertEqual(started, [link])
        XCTAssertEqual(flow.attempt, .started(fileName: link.fileName, verified: true))

        // A second press, or a second run, starts nothing more.
        flow.confirm { started.append($0); return nil }
        await flow.run { .resolved(link) }
        XCTAssertEqual(started.count, 1)
    }

    func testCancellingAtTheConfirmationStartsNothing() async {
        let flow = WindowsAutoDownloadFlow()
        var started: [WindowsResolvedDownload] = []
        var link = resolvedLink
        link.sha256 = nil
        await flow.run { .resolved(link) }
        flow.cancel()
        XCTAssertEqual(flow.attempt, .cancelled(fileName: link.fileName))
        // Confirm is no longer offered, and calling it anyway does nothing.
        flow.confirm { started.append($0); return nil }
        XCTAssertTrue(started.isEmpty)
    }

    func testARefusedOrDeclinedLinkNeverAsksAndStartsNothing() async {
        var started: [WindowsResolvedDownload] = []
        let refusedFlow = WindowsAutoDownloadFlow()
        await refusedFlow.run { .refused("Sentinel marked this request as rejected.") }
        XCTAssertEqual(refusedFlow.attempt, .refused("Sentinel marked this request as rejected."))
        refusedFlow.confirm { started.append($0); return nil }

        let declinedFlow = WindowsAutoDownloadFlow()
        await declinedFlow.run { .declined("unexpected host (downloads.example.net)") }
        XCTAssertEqual(declinedFlow.attempt, .failed("unexpected host (downloads.example.net)"))
        declinedFlow.confirm { started.append($0); return nil }
        XCTAssertTrue(started.isEmpty)
    }

    func testAnEntryWithNoConnectorConfigurationIsNeverAttempted() async {
        let resolver = FakeWindowsResolver(result: .refused("unused"))
        let settings = settings()
        settings.attemptWindowsAutoDownload = true
        let store = AppStore(locations: StoreLocations(root: root), catalogResourceURL: nil,
                             settings: settings)
        store.windowsResolver = resolver
        await store.loadAtLaunch()
        store.addCustomEntry(CatalogEntry(
            id: "windows-11", name: "Windows 11", kind: .windows,
            channels: [Channel(id: "default", name: "Current release", provider: .windowsManual(
                infoURL: URL(string: "https://microsoft.invalid/w11")!,
                downloadPage: URL(string: "https://microsoft.invalid/w11")!))],
            isBuiltIn: false))

        let attempt = await store.attemptWindowsDownload(for: item)
        // Says so, rather than failing silently the way a bare nil did.
        guard case .failed(let reason) = attempt else { return XCTFail("expected .failed, got \(attempt)") }
        XCTAssertTrue(reason.contains("no Microsoft download configuration"), reason)
        XCTAssertEqual(resolver.calls, 0)
        XCTAssertNil(store.firstWindowsChannel)
    }

    // MARK: - Reading the refusal

    func testMicrosoftsOwnMessageIsWhatGetsShown() throws {
        let json = try JSONSerialization.jsonObject(with: Data("""
        {"Errors":[{"Key":"ErrorSettings.SentinelReject",
                    "Value":"Sentinel marked this request as rejected.","Type":8}]}
        """.utf8))
        XCTAssertEqual(WindowsDownloadResolver.refusal(in: json),
                       "Sentinel marked this request as rejected.")
    }

    func testAnAnswerWithNeitherALinkNorAnErrorIsNoRefusal() throws {
        for (body, isRefusal) in [("{}", false), (#"{"Errors":null}"#, false), (#"{"Errors":[]}"#, false),
                                  (#"{"Errors":[{"Type":8}]}"#, true)] {
            let json = try JSONSerialization.jsonObject(with: Data(body.utf8))
            let message = "Microsoft answered without a download link."
            XCTAssertEqual(WindowsDownloadResolver.resolution(in: json, catalog: mediaCatalog),
                           isRefusal ? .refused(message) : .failed(message), body)
        }
    }

    func testARefusalWithNoMessageStillSaysSomething() throws {
        let json = try JSONSerialization.jsonObject(with: Data("{\"Errors\":null}".utf8))
        XCTAssertEqual(WindowsDownloadResolver.refusal(in: json),
                       "Microsoft answered without a download link.")
    }
}

private final class FakeWindowsResolver: WindowsDownloadResolving, @unchecked Sendable {
    private let lock = NSLock()
    private let result: WindowsDownloadAttempt
    private var _calls = 0
    private var _lastCatalog: WindowsMediaCatalog?

    init(result: WindowsDownloadAttempt) { self.result = result }

    convenience init(resolved: WindowsResolvedDownload) { self.init(result: .resolved(resolved)) }

    var calls: Int { lock.withLock { _calls } }
    var lastCatalog: WindowsMediaCatalog? { lock.withLock { _lastCatalog } }

    func attempt(catalog: WindowsMediaCatalog, referer: URL) async -> WindowsDownloadAttempt {
        lock.withLock {
            _calls += 1
            _lastCatalog = catalog
        }
        return result
    }
}

/// Answers the resolver's requests offline: the SKU list and the link response
/// for the fake `microsoft.invalid` catalog, and 404 for anything else.
private final class FakeMicrosoftHTTPClient: HTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    private let skuBody: String
    private let linkBody: String
    private var _requestedPaths: [String] = []

    init(skuBody: String, linkBody: String) {
        self.skuBody = skuBody
        self.linkBody = linkBody
    }

    var requestedPaths: [String] { lock.withLock { _requestedPaths } }

    func data(from url: URL, headers: [String: String]) async throws -> HTTPResponse {
        lock.withLock { _requestedPaths.append(url.path) }
        guard url.host == "microsoft.invalid" else { return HTTPResponse(url: url, statusCode: 404) }
        switch url.lastPathComponent {
        case "getskuinformationbyproductedition":
            return HTTPResponse(url: url, statusCode: 200, body: Data(skuBody.utf8))
        case "GetProductDownloadLinksBySku":
            return HTTPResponse(url: url, statusCode: 200, body: Data(linkBody.utf8))
        default:
            return HTTPResponse(url: url, statusCode: 404)
        }
    }

    func head(for url: URL, headers: [String: String]) async throws -> HTTPResponse {
        HTTPResponse(url: url, statusCode: 404)
    }
}
