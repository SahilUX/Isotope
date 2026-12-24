import Foundation
import IsotopeCore
import XCTest
@testable import Isotope

/// One Ventoy drive in a temporary folder, for changing something in the middle
/// of an update. The scan, the copy and the clean-up of `.part` files are real,
/// and an update starts from its confirmation plan, as in the app.
///
/// A system called `a` has `a-1.iso` as its old ISO and `a-2.iso` as its release.
@MainActor
final class MidUpdateDrive {
    static let isoSize = 64 * 1024

    let root: URL
    let store: AppStore
    let provider: StagedISOProvider
    let writer = FakeDriveWriter()
    let engine: UpdateEngine
    let monitor: DriveMonitor
    let driveID: UUID
    /// How often the clean-up of `.part` files ran.
    private(set) var cleanUps = 0
    private let defaultsName = "IsotopeMidUpdate-\(UUID().uuidString)"

    var volume: URL { root.appendingPathComponent("VENTOY", isDirectory: true) }

    init() async throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(defaultsName)
        let volume = root.appendingPathComponent("VENTOY", isDirectory: true)
        try FileManager.default.createDirectory(at: volume, withIntermediateDirectories: true)
        let info = Self.info(volume)
        store = AppStore(locations: StoreLocations(root: root.appendingPathComponent("state")),
                         catalogResourceURL: nil,
                         settings: AppSettings(defaults: UserDefaults(suiteName: defaultsName)!))
        store.driveProbe = DriveProbe(
            info: { _ in info },
            bookmark: { Data($0.path.utf8) },
            listISOs: { _, folder in
                let folder = DriveAccess.isoFolderURL(volume: volume, isoFolder: folder)
                return DriveScan.isoFileNames(in: (try? DriveAccess.fileNames(inFolder: folder)) ?? [])
            },
            isoSizes: { _, _ in [:] })
        // Or a hand-downloaded ISO would go to the Trash of whoever runs the tests.
        store.settings.trashManualSourceAfterPlacement = false
        store.notifications = RecordingNotificationService()
        await store.loadAtLaunch()
        driveID = try store.registerDrive(at: volume).id
        provider = StagedISOProvider(folder: root.appendingPathComponent("cache"), fileSize: Self.isoSize)
        engine = UpdateEngine(store: store, downloads: provider, drives: writer)
        store.updateEngine = engine
        monitor = DriveMonitor(store: store)
        monitor.removePartFiles = { [weak self] drive in
            self?.cleanUps += 1
            PartFileCleanup.run(volume: volume, isoFolder: drive.isoFolder)
        }
    }

    func tearDown() {
        monitor.stop()
        UserDefaults.standard.removePersistentDomain(forName: defaultsName)
        try? FileManager.default.removeItem(at: root)
    }

    private static func info(_ volume: URL) -> VolumeInfo {
        VolumeInfo(url: volume, volumeUUID: "UUID-A", name: "VENTOY", capacityBytes: 64 << 30,
                   availableBytes: 64 << 30, isReadOnly: false, isRemovable: true)
    }

    var drive: ManagedDrive { store.drive(id: driveID)! }

    func assignment(_ id: UUID) -> Assignment? { drive.assignments.first { $0.id == id } }

    func operation(_ assignmentID: UUID) -> UpdateOperationState? {
        store.operations.first { $0.assignmentID == assignmentID }
    }

    func files(in folder: String = "") throws -> [String] {
        let url = DriveAccess.isoFolderURL(volume: volume, isoFolder: folder)
        return try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey])
            .filter { try $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory != true }
            .map(\.lastPathComponent).sorted()
    }

    func size(_ path: String) -> Int64 { TestFiles.size(volume.appendingPathComponent(path)) }

    /// Tracks `name`, whose old ISO is already on the drive when `old` names one.
    func track(_ name: String, old: String? = nil, size: Int = 16) throws -> UUID {
        store.addCustomEntry(CatalogEntry(id: name, name: name, kind: .linux, channels: [
            Channel(id: "main", name: "main", provider: .checksumFile(
                url: URL(string: "https://example.test/SHA256SUMS")!, filePattern: name + #"-(\d+)\.iso"#))
        ], isBuiltIn: false))
        store.setRelease(Release(version: .parse("2")!, isoURL: URL(string: "https://example.test/\(name)-2.iso"),
                                 fileName: "\(name)-2.iso", sha256: nil, sizeBytes: Int64(Self.isoSize)),
                         for: ReleaseKey(entryID: name, channelID: "main"))
        if let old { try TestFiles.write(volume.appendingPathComponent(old), size: size) }
        let id = try XCTUnwrap(store.addAssignment(entryID: name, channelID: "main", to: driveID)).id
        XCTAssertEqual(assignment(id)?.installed?.fileName, old)
        return id
    }

    /// What pressing Update in the confirmation does.
    func confirm(_ assignmentID: UUID, keepingOldAsPinned keeps: Bool = false) async {
        var plan = store.updatePlan(driveID: driveID, assignmentIDs: [assignmentID])
        for index in plan.items.indices { plan.items[index].keepReplacedAsPinned = keeps }
        XCTAssertEqual(plan.automatableItems.count, 1)
        store.startUpdates(plan)
        await waitUntil { self.operation(assignmentID) != nil }
    }

    /// The Rescan button, and what a mount does.
    func rescan() { monitor.connect(drive: drive, info: Self.info(volume)) }

    func finish() async { await engine.drain() }

    /// Runs `body` while the `.part` file of a copy is on the drive.
    func whileCopying(_ assignmentID: UUID, to folder: String = "", _ body: () throws -> Void) async throws {
        let deadline = Date().addingTimeInterval(5)
        while operation(assignmentID)?.phase != .copying {
            guard Date() < deadline else { return XCTFail("the copy never started") }
            await Task.yield()
        }
        // The engine needs the main actor to go on after the copy, so from here
        // the `.part` file stays until `body` is done.
        let part = DownloadArtifact.partFileName(for: try XCTUnwrap(operation(assignmentID)).fileName)
        try holdMainActor(until: deadline) { try files(in: folder).contains(part) }
        try body()
    }

    private func holdMainActor(until deadline: Date, _ condition: () throws -> Bool) throws {
        while try !condition() {
            guard Date() < deadline else { return XCTFail("no part file appeared") }
            Thread.sleep(forTimeInterval: 0.001)
        }
    }
}
