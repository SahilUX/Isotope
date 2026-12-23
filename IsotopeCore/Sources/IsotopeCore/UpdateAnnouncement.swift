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
        // The same lookup failing can name an older release than the one told.
        let toldNewer = announced.contains { id in
            guard id.hasPrefix("\(key.description)@"),
                  let raw = id.dropFirst(key.description.count + 1).split(separator: "#").first,
                  let told = VersionToken.parse(String(raw)) else { return false }
            return sameKind(told, release.version) && told > release.version
        }
        if toldNewer { return .alreadyTold }

        let bare = "\(key.description)@\(release.version.raw)"
        let revisions = announced.compactMap { id in
            id.hasPrefix(bare + "#") ? Int(id.dropFirst(bare.count + 1)) : nil
        }
        guard let revision = release.mediaRevision else {
            return announced.contains(bare) || !revisions.isEmpty ? .alreadyTold : .news
        }
        if revisions.contains(where: { $0 >= revision }) { return .alreadyTold }
        guard revisions.isEmpty, announced.contains(bare) else { return .news }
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
