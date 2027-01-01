import Foundation

/// JSON persistence for the app's small, human-readable state files (PRD N6).
public enum JSONStore {
    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    /// Nil only when there is no such file. Any other failure is thrown: in a
    /// folder that can't be searched, `fileExists` says false for every file.
    private static func contents(of url: URL) throws -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    /// Loads `T` from `url`. Returns nil when the file does not exist; throws on
    /// malformed content so corruption is visible rather than silently reset.
    public static func load<T: Decodable>(_ type: T.Type, from url: URL) throws -> T? {
        guard let data = try contents(of: url), !data.isEmpty else { return nil }
        return try makeDecoder().decode(T.self, from: data)
    }

    public static func load<T: Decodable>(_ type: T.Type, from url: URL, default fallback: T) -> T {
        ((try? load(type, from: url)) ?? nil) ?? fallback
    }

    /// Atomic write: encodes, creates the parent directory if needed, writes via
    /// a temp file + rename so a crash never leaves a truncated state file.
    public static func save<T: Encodable>(_ value: T, to url: URL) throws {
        let data = try makeEncoder().encode(value)
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: url, options: [.atomic])
    }

    /// Copies a file that could not be read to a free name beside it
    /// ("drives.unreadable.json"), so its contents survive the next save. Nil
    /// when the file is gone.
    @discardableResult
    public static func keepUnreadable(_ url: URL) throws -> URL? {
        guard try contents(of: url) != nil else { return nil }
        let copy = freeUnreadableName(for: url)
        try FileManager.default.copyItem(at: url, to: copy)
        return copy
    }

    private static func freeUnreadableName(for url: URL) -> URL {
        let folder = url.deletingLastPathComponent()
        let stem = url.deletingPathExtension().lastPathComponent
        var number = 1
        while true {
            let suffix = number == 1 ? "" : "-\(number)"
            let copy = folder.appendingPathComponent("\(stem).unreadable\(suffix).\(url.pathExtension)")
            if !FileManager.default.fileExists(atPath: copy.path) { return copy }
            number += 1
        }
    }

    /// For files that can be built again: nil when the file is missing or cannot
    /// be read. In that case it is moved aside, so the next launch starts clean.
    public static func loadKeepingUnreadable<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        (try? loadMovingUnreadable(type, from: url)) ?? nil
    }

    /// The same, but throws when the unreadable file could not be moved aside
    /// either. It is then still in the way of the next save.
    public static func loadMovingUnreadable<T: Decodable>(_ type: T.Type, from url: URL) throws -> T? {
        do {
            return try load(type, from: url)
        } catch {
            try FileManager.default.moveItem(at: url, to: freeUnreadableName(for: url))
            return nil
        }
    }

    public static func loadJSON<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try makeDecoder().decode(T.self, from: data)
    }
}

/// The set of state files under `Application Support/Isotope/` (DESIGN §3).
public struct StoreLocations: Sendable {
    public let root: URL

    public init(root: URL) { self.root = root }

    public var drives: URL { root.appendingPathComponent("drives.json") }
    public var customSources: URL { root.appendingPathComponent("custom-sources.json") }
    public var releaseCache: URL { root.appendingPathComponent("release-cache.json") }
    public var history: URL { root.appendingPathComponent("history.json") }

    public func ensureDirectoryExists() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
}
