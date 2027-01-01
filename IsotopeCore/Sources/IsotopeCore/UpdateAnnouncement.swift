import Foundation

/// PRD F80: one update worth telling the user about — a newer release than what
/// is recorded on a drive — and the identity under which it is remembered so it
/// is announced only once per drive.
public struct UpdateAnnouncement: Equatable, Sendable {
    public var assignment: Assignment
    public var release: Release
    /// What `ManagedDrive.announcedReleases` stores.
    public var id: String

    /// The media revision is part of the identity because a reissue is a new
    /// download; the Windows servicing build is not, or every monthly build
    /// would announce the same media again.
    public static func id(for key: ReleaseKey, release: Release) -> String {
        let revision = release.mediaRevision.map { "#\($0)" } ?? ""
        return "\(key.description)@\(release.version.raw)\(revision)"
    }

    private enum Verdict {
        case news
        case alreadyTold
        /// Nothing to say, but the id is remembered: the first revision seen
        /// for a version announced without one, against which a reissue is new.
        case quietBaseline
    }

    /// The revision comes from a best-effort lookup, so nil means unknown, not
    /// a different issue of the media.
    private static func verdict(on release: Release, for key: ReleaseKey,
                                installed: InstalledISO, among announced: Set<String>) -> Verdict {
        let prefix = "\(key.description)@"
        let told = announced.filter { $0.hasPrefix(prefix) }.map { id -> (raw: String, revision: Int?) in
            let parts = id.dropFirst(prefix.count).split(separator: "#").map(String.init)
            return (parts.first ?? "", parts.count > 1 ? Int(parts[1]) : nil)
        }
        // The same lookup failing can name an older release than the one told.
        let toldNewer = told.contains { id in
            guard let version = VersionToken.parse(id.raw) else { return false }
            return sameKind(version, release.version) && version > release.version
        }
        if toldNewer { return .alreadyTold }

        // A source can respell 24.04 as 24.04.0. Both sides are parsed from their
        // text, because a change date also has a time that the text leaves out.
        let raw = release.version.raw, version = VersionToken.parse(raw)
        let same = told.filter { $0.raw == raw || (version != nil && VersionToken.parse($0.raw) == version) }
        guard !same.isEmpty else { return .news }
        guard let revision = release.mediaRevision else { return .alreadyTold }
        let revisions = same.compactMap(\.revision)
        if revisions.contains(where: { $0 >= revision }) { return .alreadyTold }
        guard revisions.isEmpty else { return .news }
        // Told of this version without its revision: news only to a drive that
        // holds this very version in an older issue.
        let holdsOlderIssue = installed.version == release.version
            && installed.mediaRevision.map { $0 < revision } == true
        return holdsOlderIssue ? .news : .quietBaseline
    }

    private static func sameKind(_ a: VersionToken, _ b: VersionToken) -> Bool {
        switch (a, b) {
        case (.semantic, .semantic), (.date, .date), (.windowsRelease, .windowsRelease): return true
        default: return false
        }
    }

    /// Every update recorded for `drive` that has not been announced. Judged
    /// from the drive's record alone, so it works whether or not the drive is
    /// plugged in. Pinned, never-installed, unrecognised and build-behind
    /// assignments are not updates, and a half-flashed stick announces nothing.
    public static func unannounced(on drive: ManagedDrive,
                                   releases: [String: Release]) -> [UpdateAnnouncement] {
        judged(on: drive, releases: releases, as: .news)
    }

    /// Ids to remember without telling anyone.
    public static func quietBaselines(on drive: ManagedDrive,
                                      releases: [String: Release]) -> [UpdateAnnouncement] {
        judged(on: drive, releases: releases, as: .quietBaseline)
    }

    private static func judged(on drive: ManagedDrive, releases: [String: Release],
                               as wanted: Verdict) -> [UpdateAnnouncement] {
        guard drive.flashFailure == nil else { return [] }
        let announced = Set(drive.announcedReleases ?? [])
        return drive.assignments.compactMap { assignment in
            guard let installed = assignment.installed,
                  let release = releases[assignment.releaseKey.description],
                  Staleness.evaluate(assignment: assignment, latest: release) == .stale,
                  verdict(on: release, for: assignment.releaseKey,
                          installed: installed, among: announced) == wanted
            else { return nil }
            let id = Self.id(for: assignment.releaseKey, release: release)
            return UpdateAnnouncement(assignment: assignment, release: release, id: id)
        }
    }
}
