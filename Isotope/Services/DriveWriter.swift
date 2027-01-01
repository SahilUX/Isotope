import Foundation
import IsotopeCore

/// A volume resolved from a stored bookmark, plus a rewritten bookmark when
/// macOS reported the old one stale (the caller re-persists it).
struct ResolvedVolume: Sendable {
    var url: URL
    var refreshedBookmark: Data?
}

/// The writing half of drive access, kept behind a protocol so `UpdateEngine`
/// can be driven against a temporary directory in tests — the copy itself still
/// runs for real, only the bookmark/volume metadata is faked (DESIGN §7).
protocol DriveWriting: Sendable {
    /// Resolves the bookmark, refreshing it when stale (`isStale` from
    /// `DriveAccess.resolveBookmark`).
    func resolveVolume(bookmark: Data) throws -> ResolvedVolume
    func volumeInfo(at url: URL) throws -> VolumeInfo
    /// Whether the volume mounted at `url` right now is the one with this UUID.
    func isVolume(_ uuid: String, at url: URL) -> Bool
    /// Gives a finished copy its name. With `replacing`, a file that has the name
    /// goes in the same step. A failure can still have taken that file on FAT.
    func move(_ part: URL, to destination: URL, replacing: Bool) throws
    /// Security scope must be held for the whole copy, so begin/end are separate.
    func beginAccess(_ url: URL) -> Bool
    func endAccess(_ url: URL)
}

struct LiveDriveWriter: DriveWriting {
    func resolveVolume(bookmark: Data) throws -> ResolvedVolume {
        let resolved = try DriveAccess.resolveBookmark(bookmark)
        guard resolved.isStale else { return ResolvedVolume(url: resolved.url) }
        // A stale bookmark still resolves; rewriting it now avoids losing access
        // after the next OS update or volume rename.
        let refreshed = try? DriveAccess.withAccess(to: resolved.url) { url in
            try DriveAccess.makeBookmark(for: url)
        }
        return ResolvedVolume(url: resolved.url, refreshedBookmark: refreshed)
    }

    func volumeInfo(at url: URL) throws -> VolumeInfo {
        try DriveAccess.volumeInfo(at: url)
    }

    func isVolume(_ uuid: String, at url: URL) -> Bool { DriveAccess.isVolume(uuid, at: url) }

    func move(_ part: URL, to destination: URL, replacing: Bool) throws {
        guard replacing else { return try FileManager.default.moveItem(at: part, to: destination) }
        guard rename(part.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    func beginAccess(_ url: URL) -> Bool { url.startAccessingSecurityScopedResource() }

    func endAccess(_ url: URL) { url.stopAccessingSecurityScopedResource() }
}
