import Foundation

/// One entry on the way from a disk down to the hardware it is stored on.
public struct StorageNode<Entry> {
    public var id: UInt64
    /// "disk4" when this entry is a whole disk.
    public var wholeDisk: String?
    /// The physical drive itself: nothing below it matters.
    public var isHardware: Bool
    public var parents: [Entry]

    public init(id: UInt64, wholeDisk: String? = nil, isHardware: Bool = false, parents: [Entry] = []) {
        self.id = id
        self.wholeDisk = wholeDisk
        self.isHardware = isHardware
        self.parents = parents
    }
}

/// PRD F91. An APFS container shows up as a disk of its own ("disk5") beside the
/// disk it is stored on ("disk4"), so a volume's own whole disk is not the whole
/// answer to "which device would lose this volume?".
public enum StorageTree {
    /// Every whole disk from `start` down to the hardware, `start`'s own
    /// included. Nil when any path ends before the hardware or cannot be read:
    /// a disk could then be missing.
    public static func wholeDisks<Entry>(from start: Entry,
                                         describe: (Entry) -> StorageNode<Entry>?) -> Set<String>? {
        var disks: Set<String> = []
        var seen: Set<UInt64> = []
        var pending = [start]
        while let entry = pending.popLast() {
            guard let node = describe(entry) else { return nil }
            guard seen.insert(node.id).inserted else { continue }
            if let disk = node.wholeDisk { disks.insert(disk) }
            if node.isHardware { continue }
            guard !node.parents.isEmpty else { return nil }
            pending += node.parents
        }
        return disks
    }
}
