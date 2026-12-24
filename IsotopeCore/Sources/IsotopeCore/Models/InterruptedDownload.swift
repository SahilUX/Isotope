import Foundation

/// A download that was paused, failed or cut short by a quit, together with
/// enough context to offer "Resume" on the next launch (PRD F19, DESIGN §6
/// "app quit mid-download"). The `URLSession` resume blob itself lives beside
/// this record as `<id>.resume`; this is the human-meaningful half.
public struct InterruptedDownload: Codable, Identifiable, Hashable, Sendable {
    /// The cache key of the artifact being fetched — also the resume file's stem.
    public var id: String
    public var sourceURL: URL
    /// The URL the transfer actually started from — a mirror, when one was
    /// picked. Resume data does not name its server, so this is how a download
    /// resumed after a relaunch still says where it came from. Nil in records
    /// written before it existed, and when the source is unknown.
    public var startedFromURL: URL?
    public var fileName: String
    public var sha256: String?
    public var expectedSizeBytes: Int64?
    public var bytesDownloaded: Int64
    /// What the download was for, so the resume offer can re-queue the update.
    public var driveID: UUID?
    public var driveName: String?
    public var entryID: String?
    public var channelID: String?
    public var assignmentID: UUID?
    /// The installed ISO the update was confirmed for, and the one it may
    /// delete. Nil in older records and for an addition.
    public var installedFileName: String?
    public var replacesFileName: String?
    /// The rest of what was confirmed (PRD F86). Nil in older records.
    public var confirmedVersion: String?
    public var keepsOldVersions: Bool?
    public var keepsReplacedAsPinned: Bool?
    public var isoFolder: String?
    public var interruptedAt: Date
    /// True when the user paused it deliberately rather than losing it to a
    /// crash, a network drop or a quit — the resume offer words itself differently.
    public var wasPaused: Bool

    public init(id: String, sourceURL: URL, fileName: String, sha256: String? = nil,
                expectedSizeBytes: Int64? = nil, bytesDownloaded: Int64 = 0,
                driveID: UUID? = nil, driveName: String? = nil, entryID: String? = nil,
                channelID: String? = nil, assignmentID: UUID? = nil,
                interruptedAt: Date = Date(), wasPaused: Bool = false,
                startedFromURL: URL? = nil, installedFileName: String? = nil,
                replacesFileName: String? = nil, confirmedVersion: String? = nil,
                keepsOldVersions: Bool? = nil, keepsReplacedAsPinned: Bool? = nil,
                isoFolder: String? = nil) {
        self.id = id
        self.sourceURL = sourceURL
        self.startedFromURL = startedFromURL
        self.fileName = fileName
        self.sha256 = sha256
        self.expectedSizeBytes = expectedSizeBytes
        self.bytesDownloaded = bytesDownloaded
        self.driveID = driveID
        self.driveName = driveName
        self.entryID = entryID
        self.channelID = channelID
        self.assignmentID = assignmentID
        self.installedFileName = installedFileName
        self.replacesFileName = replacesFileName
        self.confirmedVersion = confirmedVersion
        self.keepsOldVersions = keepsOldVersions
        self.keepsReplacedAsPinned = keepsReplacedAsPinned
        self.isoFolder = isoFolder
        self.interruptedAt = interruptedAt
        self.wasPaused = wasPaused
    }

    /// Nil when the record does not hold all of it.
    public var confirmed: ConfirmedUpdate? {
        guard let confirmedVersion, let keepsOldVersions, let keepsReplacedAsPinned, let isoFolder
        else { return nil }
        return ConfirmedUpdate(cacheKey: id, hasChecksum: sha256?.isEmpty == false, version: confirmedVersion,
                               installedFileName: installedFileName, keepsOldVersions: keepsOldVersions,
                               keepsReplacedAsPinned: keepsReplacedAsPinned, isoFolder: isoFolder)
    }

    /// The key today's build gives this download. Earlier builds left the version
    /// out of the key of one without a checksum.
    public var currentID: String {
        sha256?.isEmpty == false ? id
            : DownloadArtifact.cacheKey(sha256: nil, sourceURL: sourceURL, fileName: fileName,
                                        version: confirmedVersion)
    }

    /// Whether a request without a checksum, for `version` at this address, makes
    /// this download useless: it is of another version, or of an unknown one.
    public func isSuperseded(bySourceURL url: URL, fileName name: String, version: String) -> Bool {
        sha256?.isEmpty != false && sourceURL == url && fileName == name && confirmedVersion != version
    }

    /// Progress to show next to the resume offer, when the size is known.
    public var fractionCompleted: Double? {
        guard let expectedSizeBytes, expectedSizeBytes > 0 else { return nil }
        return min(1, max(0, Double(bytesDownloaded) / Double(expectedSizeBytes)))
    }
}
