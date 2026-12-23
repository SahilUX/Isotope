import Foundation

/// What the user agreed to when they confirmed an update (PRD F86).
public struct ConfirmedUpdate: Hashable, Sendable {
    /// The cache key of the file to download.
    public var cacheKey: String
    /// Without a checksum the key is only the address, which can later serve
    /// another file.
    public var hasChecksum: Bool
    public var version: String
    /// The ISO that was on the drive for this assignment. Nil for an addition.
    public var installedFileName: String?
    public var keepsOldVersions: Bool
    /// "Keep current version on the drive as a pinned copy" was ticked.
    public var keepsReplacedAsPinned: Bool
    public var isoFolder: String

    public init(cacheKey: String, hasChecksum: Bool, version: String, installedFileName: String?,
                keepsOldVersions: Bool, keepsReplacedAsPinned: Bool = false, isoFolder: String) {
        self.cacheKey = cacheKey
        self.hasChecksum = hasChecksum
        self.version = version
        self.installedFileName = installedFileName
        self.keepsOldVersions = keepsOldVersions
        self.keepsReplacedAsPinned = keepsReplacedAsPinned
        self.isoFolder = isoFolder
    }

    /// The ISO that may be deleted.
    public var replacesFileName: String? {
        keepsOldVersions || keepsReplacedAsPinned ? nil : installedFileName
    }
}

/// PRD F86: whether a download that stopped early may go on without asking.
/// Only if it is still the update the user confirmed.
public enum ResumeCheck {
    /// The assignment and its drive as they are now.
    public struct Current: Sendable {
        public var isFlashed: Bool
        public var isPinned: Bool
        public var isConnected: Bool
        public var isReadOnly: Bool
        public var needsManualDownload: Bool
        /// Another assignment holds a different ISO under the new one's name.
        public var newNameHolder: NameHolder?
        /// What confirming now would agree to, except the keep-as-pinned
        /// choice. Nil when no release is known.
        public var update: ConfirmedUpdate?

        public init(isFlashed: Bool = false, isPinned: Bool = false, isConnected: Bool = true,
                    isReadOnly: Bool = false, needsManualDownload: Bool = false,
                    newNameHolder: NameHolder? = nil, update: ConfirmedUpdate?) {
            self.isFlashed = isFlashed
            self.isPinned = isPinned
            self.isConnected = isConnected
            self.isReadOnly = isReadOnly
            self.needsManualDownload = needsManualDownload
            self.newNameHolder = newNameHolder
            self.update = update
        }
    }

    public enum NameHolder: Sendable {
        case tracked
        /// Never replaced, whatever is confirmed (PRD F33).
        case keptAsIs
    }

    public enum Outcome: Equatable, Sendable {
        case goAhead
        /// The update has to be confirmed again first.
        case confirm(Change)
        /// Confirming would not help, or has to happen elsewhere.
        case unavailable(Obstacle)
    }

    public enum Change: CaseIterable, Sendable {
        case notRecorded, release, installedISO, driveSettings, newNameTaken
    }

    public enum Obstacle: CaseIterable, Sendable {
        case notRegistered, flashedDrive, pinned, noRelease, manualDownload, disconnected, readOnly, newNameKeptAsIs
    }

    /// `current` is nil when the drive or the assignment is gone.
    public static func outcome(confirmed: ConfirmedUpdate?, current: Current?) -> Outcome {
        guard let current else { return .unavailable(.notRegistered) }
        if current.isFlashed { return .unavailable(.flashedDrive) }
        if current.isPinned { return .unavailable(.pinned) }
        if current.needsManualDownload { return .unavailable(.manualDownload) }
        guard let update = current.update else { return .unavailable(.noRelease) }
        guard current.isConnected else { return .unavailable(.disconnected) }
        guard !current.isReadOnly else { return .unavailable(.readOnly) }
        if current.newNameHolder == .keptAsIs { return .unavailable(.newNameKeptAsIs) }

        guard let confirmed else { return .confirm(.notRecorded) }
        guard confirmed.cacheKey == update.cacheKey,
              confirmed.hasChecksum || confirmed.version == update.version else { return .confirm(.release) }
        // exFAT ignores case.
        guard confirmed.installedFileName?.lowercased() == update.installedFileName?.lowercased() else {
            return .confirm(.installedISO)
        }
        guard confirmed.keepsOldVersions == update.keepsOldVersions,
              confirmed.isoFolder == update.isoFolder else { return .confirm(.driveSettings) }
        return current.newNameHolder == nil ? .goAhead : .confirm(.newNameTaken)
    }
}
