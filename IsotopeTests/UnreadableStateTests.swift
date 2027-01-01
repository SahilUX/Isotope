import IsotopeCore
import XCTest
@testable import Isotope

/// PRD F90: a state file that cannot be read costs neither the other files nor itself.
@MainActor
final class UnreadableStateTests: XCTestCase {
    private var root: URL!
    private var locations: StoreLocations!
    private let damaged = Data("{ not json".utf8)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("IsotopeAppTests-\(UUID().uuidString)")
        locations = StoreLocations(root: root)
        try JSONStore.save([drive("Kept")], to: locations.drives)
        try JSONStore.save([event("Kept")], to: locations.history)
        try JSONStore.save([key.description: release], to: locations.releaseCache)
        try JSONStore.save([source("kept")], to: locations.customSources)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private let key = ReleaseKey(entryID: "ubuntu-desktop", channelID: "lts")
    private let release = Release(version: VersionToken.parse("24.04.3")!, fileName: "ubuntu.iso")

    private func drive(_ name: String) -> ManagedDrive {
        ManagedDrive(volumeUUID: name, displayName: name, bookmark: Data())
    }

    private func event(_ name: String) -> HistoryEvent {
        HistoryEvent(driveName: name, entryID: "", channelID: "", fileName: "", outcome: .succeeded)
    }

    private func source(_ id: String) -> CatalogEntry {
        CatalogEntry(id: id, name: id, kind: .linux, channels: [], isBuiltIn: false)
    }

    private func loadedStore() async -> AppStore {
        let store = AppStore(locations: locations, catalogResourceURL: nil)
        await store.loadAtLaunch()
        return store
    }

    private func keptCopies(of name: String) throws -> [Data] {
        try FileManager.default.contentsOfDirectory(atPath: root.path)
            .filter { $0.hasPrefix("\(name).unreadable") }
            .map { try Data(contentsOf: root.appendingPathComponent($0)) }
    }

    func testDamagedCustomSourcesDoNotCostTheDrives() async throws {
        try damaged.write(to: locations.customSources)
        let store = await loadedStore()

        XCTAssertEqual(store.drives.map(\.displayName), ["Kept"])
        XCTAssertEqual(store.history.map(\.driveName), ["Kept"])
        XCTAssertEqual(store.releases.count, 1)

        store.addDrive(drive("New"))
        let saved = try JSONStore.load([ManagedDrive].self, from: locations.drives)
        XCTAssertEqual(saved?.map(\.displayName), ["Kept", "New"])
        XCTAssertEqual(try Data(contentsOf: locations.customSources), damaged, "nothing changed the sources")
    }

    func testDamagedReleaseCacheDoesNotCostTheHistory() async throws {
        try damaged.write(to: locations.releaseCache)
        let store = await loadedStore()
        store.appendHistory(event("New"))
        let saved = try JSONStore.load([HistoryEvent].self, from: locations.history)
        XCTAssertEqual(saved?.map(\.driveName), ["New", "Kept"])
    }

    func testDamagedDrivesAreKeptWhenANewListIsSaved() async throws {
        try damaged.write(to: locations.drives)
        let store = await loadedStore()
        XCTAssertEqual(store.lastLoadError?.contains("drives.json"), true, store.lastLoadError ?? "no message")

        store.addDrive(drive("New"))
        store.addDrive(drive("Newer"))
        XCTAssertEqual(try keptCopies(of: "drives"), [damaged])
        XCTAssertEqual(store.lastLoadError?.contains("drives.unreadable.json"), true, store.lastLoadError ?? "no message")
        let reloaded = await loadedStore()
        XCTAssertEqual(reloaded.drives.map(\.displayName), ["New", "Newer"])
        XCTAssertNil(reloaded.lastLoadError)
    }

    func testEveryDamagedFileIsNamed() async throws {
        try damaged.write(to: locations.drives)
        try damaged.write(to: locations.history)
        let message = await loadedStore().lastLoadError ?? ""
        XCTAssertTrue(message.contains("drives.json") && message.contains("history.json"), message)
    }

    func testAMissingCatalogIsStillReportedAfterTheStateLoads() async {
        let store = AppStore(locations: locations, catalogResourceURL: root.appendingPathComponent("none.json"))
        await store.loadAtLaunch()
        XCTAssertNotNil(store.lastLoadError)
        XCTAssertEqual(store.drives.count, 1)
    }

    /// When the unreadable file cannot be kept, it is not replaced either.
    func testNothingIsSavedOverAFileThatCannotBeKept() async throws {
        try damaged.write(to: locations.drives)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locations.drives.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: locations.drives.path) }
        try XCTSkipIf(FileManager.default.isReadableFile(atPath: locations.drives.path), "running as root")
        let store = await loadedStore()
        store.addDrive(drive("New"))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: locations.drives.path)
        XCTAssertEqual(try Data(contentsOf: locations.drives), damaged)
        XCTAssertEqual(store.drives.count, 1, "it still works for this session")

        // Now it can be kept, and later saves do not take that message away.
        store.addDrive(drive("Newer"))
        store.addDrive(drive("Newest"))
        XCTAssertEqual(try keptCopies(of: "drives"), [damaged])
        let message = store.lastLoadError ?? ""
        XCTAssertTrue(message.contains("drives.unreadable.json") && !message.contains("Could not save"), message)
    }

    /// A folder that can't be searched does not mean that there are no drives.
    func testAClosedStateFolderDoesNotCostTheDrives() async throws {
        let original = try Data(contentsOf: locations.drives)
        func setMode(_ mode: Int) throws {
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: root.path)
        }
        try setMode(0o600)
        defer { try? setMode(0o700) }
        try XCTSkipIf(FileManager.default.fileExists(atPath: locations.drives.path), "running as root")
        let store = await loadedStore()
        XCTAssertEqual(store.drives, [])
        XCTAssertEqual(store.lastLoadError?.contains("drives.json"), true, store.lastLoadError ?? "no message")

        store.addDrive(drive("New"))
        try setMode(0o700)
        XCTAssertEqual(try Data(contentsOf: locations.drives), original)
        store.addDrive(drive("Newer"))
        XCTAssertEqual(try keptCopies(of: "drives"), [original])
        XCTAssertEqual(try JSONStore.load([ManagedDrive].self, from: locations.drives)?.map(\.displayName), ["New", "Newer"])
    }

    func testANewFileIsNotTakenForTheUnreadableOneItReplaced() async throws {
        try damaged.write(to: locations.drives)
        let store = await loadedStore()
        try FileManager.default.removeItem(at: locations.drives)
        store.addDrive(drive("New"))
        store.addDrive(drive("Newer"))
        XCTAssertEqual(try keptCopies(of: "drives"), [])
        XCTAssertNil(store.lastLoadError)
    }

    /// The same for the list of interrupted downloads.
    func testAClosedCacheFolderDoesNotCostTheInterruptedDownloads() async throws {
        let caches = CacheLocations(root: root.appendingPathComponent("caches"))
        try caches.ensureDirectoriesExist()
        func record(_ name: String) -> InterruptedDownload {
            InterruptedDownload(id: name, sourceURL: URL(string: "https://origin.test/\(name)")!, fileName: name, bytesDownloaded: 1)
        }
        try JSONStore.save([record("old.iso")], to: caches.resumeManifest)
        let original = try Data(contentsOf: caches.resumeManifest)
        func setMode(_ mode: Int, _ url: URL) throws {
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        }
        func kept() throws -> [Data] {
            try FileManager.default.contentsOfDirectory(atPath: caches.resume.path).filter { $0.contains("unreadable") }
                .map { try Data(contentsOf: caches.resume.appendingPathComponent($0)) }
        }
        try setMode(0o600, caches.resume)
        defer { try? setMode(0o700, caches.resume) }
        try XCTSkipIf(FileManager.default.fileExists(atPath: caches.resumeManifest.path), "running as root")
        let transport = ScriptedTransport(folder: root)
        transport.script("new.iso", [.lose(at: 1 << 20, code: NSURLErrorCannotWriteToFile)])
        transport.script("newer.iso", [.lose(at: 1 << 20, code: NSURLErrorCannotWriteToFile)])
        let manager = DownloadManager(cache: ISOCache(locations: caches), locations: caches, hashing: CryptoKitHashing(),
                                      transport: transport, partialFiles: PartialFiles(folder: root),
                                      reconnectWait: { _ in }, probesMirrors: false)
        func download(_ name: String) async {
            _ = try? await manager.ensureLocalISO(ISORequest(sourceURL: record(name).sourceURL, fileName: name)) { _, _ in }
        }
        try setMode(0o700, caches.resume)
        // It can't be kept yet, so it is not replaced.
        try setMode(0o000, caches.resumeManifest)
        await download("new.iso")
        try setMode(0o600, caches.resumeManifest)
        XCTAssertEqual(try Data(contentsOf: caches.resumeManifest), original)

        await download("newer.iso")
        XCTAssertEqual(try kept(), [original])
        let saved = try JSONStore.load([InterruptedDownload].self, from: caches.resumeManifest) ?? []
        XCTAssertEqual(saved.map(\.fileName).sorted(), ["new.iso", "newer.iso"])
    }

    func testADamagedCacheIndexAndDownloadListAreKept() async throws {
        let caches = CacheLocations(root: root.appendingPathComponent("caches"))
        try caches.ensureDirectoriesExist()
        try damaged.write(to: caches.index)
        try damaged.write(to: caches.resumeManifest)
        for _ in 1...3 {
            _ = DownloadManager(cache: ISOCache(locations: caches), locations: caches, hashing: CryptoKitHashing())
        }
        XCTAssertEqual(try Data(contentsOf: caches.root.appendingPathComponent("cache-index.unreadable.json")), damaged)
        XCTAssertEqual(try Data(contentsOf: caches.resume.appendingPathComponent("interrupted.unreadable.json")), damaged)
        for folder in [caches.root, caches.resume] {
            let kept = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.contains("unreadable") }
            XCTAssertEqual(kept.count, 1, "one copy, however often the app starts")
        }
    }
}
