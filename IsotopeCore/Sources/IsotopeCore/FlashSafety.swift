import Foundation

/// Everything the safety gates need to know about a physical device, gathered by
/// the app's `DeviceEnumerator` and evaluated here so the decision itself is
/// pure, table-tested logic with no DiskArbitration in sight (DESIGN §9).
public struct FlashDeviceDescription: Hashable, Sendable {
    /// "disk4" — the whole disk, never a slice.
    public var bsdName: String
    /// What the confirmation dialog calls this stick.
    public var displayName: String
    public var sizeBytes: Int64
    public var isAttached: Bool
    public var isWholeDisk: Bool
    public var isExternal: Bool
    public var isRemovableOrEjectable: Bool
    public var isUSB: Bool
    /// True when this whole disk backs `/` (or the system's data volume),
    /// directly or through an APFS container stored on it. Determined by
    /// resolving the boot volume down to the hardware, never inferred from
    /// "internal" alone.
    public var isBootDisk: Bool
    /// False when the disks macOS runs from could not all be found, so this
    /// device could be one of them (PRD F91).
    public var isBootDiskKnown: Bool
    /// Names of the device's partitions, mounted or not (PRD F74): a Ventoy
    /// stick's EFI partition is normally never mounted, and the gate has to see
    /// it. Empty when the device reports none — silence says nothing about the
    /// contents.
    public var volumeLabels: [String]
    /// False when the device's partitions could not all be read (PRD F74): a
    /// partition the system lists but cannot describe yet might be the Ventoy
    /// one, so the gate refuses rather than guess from the names it did get.
    public var partitionsReadable: Bool
    /// The device's partitions with their types and sizes (PRD F74), for the
    /// structural half of the Ventoy check. Empty when none were read.
    public var partitions: [PartitionInfo]
    /// The USB identity of the device as enumerated now (PRD F27), so a gate
    /// evaluated at write time can tell that the stick behind a BSD name is
    /// still the one the user confirmed. Nil when it could not be read.
    public var hardwareID: HardwareID?
    /// The registry entry of the whole-disk media: one number for as long as the
    /// device stays attached, another one each time it is attached again. Nil
    /// or 0 when it could not be read.
    public var registryID: UInt64?

    public init(bsdName: String, displayName: String, sizeBytes: Int64,
                isAttached: Bool = true, isWholeDisk: Bool = true, isExternal: Bool = true,
                isRemovableOrEjectable: Bool = true, isUSB: Bool = true, isBootDisk: Bool = false,
                isBootDiskKnown: Bool = true,
                volumeLabels: [String] = [], partitionsReadable: Bool = true,
                partitions: [PartitionInfo] = [], hardwareID: HardwareID? = nil,
                registryID: UInt64? = nil) {
        self.bsdName = bsdName
        self.displayName = displayName
        self.sizeBytes = sizeBytes
        self.isAttached = isAttached
        self.isWholeDisk = isWholeDisk
        self.isExternal = isExternal
        self.isRemovableOrEjectable = isRemovableOrEjectable
        self.isUSB = isUSB
        self.isBootDisk = isBootDisk
        self.isBootDiskKnown = isBootDiskKnown
        self.volumeLabels = volumeLabels
        self.partitionsReadable = partitionsReadable
        self.partitions = partitions
        self.hardwareID = hardwareID
        self.registryID = registryID
    }

    /// Whether `now` is the attachment that was `confirmed`. Two identical
    /// sticks can report the same identity, and only this tells them apart.
    public static func isSameAttachment(confirmed: UInt64?, now: UInt64?) -> Bool {
        guard let confirmed, confirmed != 0 else { return false }
        return now == confirmed
    }

    /// The same partitions in the same places. Names are left out: they can be
    /// read only some of the time.
    public func hasSameLayout(as other: FlashDeviceDescription) -> Bool {
        func layout(_ partitions: [PartitionInfo]) -> [PartitionInfo] {
            partitions.map { partition in
                var unnamed = partition
                unnamed.volumeName = nil
                return unnamed
            }
        }
        return layout(partitions) == layout(other.partitions)
    }
}

/// Why a device may not be flashed (PRD F31: always the *specific* reason).
public enum FlashGateFailure: Hashable, Sendable {
    case bootDisk(deviceName: String)
    /// PRD F91: it could not be determined which disks macOS is running from.
    case bootDiskUnknown(deviceName: String)
    case notAttached(deviceName: String)
    case notWholeDisk(bsdName: String)
    case notExternal(deviceName: String)
    case notRemovable(deviceName: String)
    case notUSB(deviceName: String)
    /// PRD F74: the device carries a Ventoy layout. Flashing a whole image
    /// would erase the Ventoy install and every ISO and file on its data volume.
    case ventoyLayout(deviceName: String)
    /// PRD F74: not every partition of the device could be read, so a Ventoy
    /// layout cannot be ruled out. Transient; trying again normally clears it.
    case partitionsUnreadable(deviceName: String)
    case tooSmall(deviceName: String, deviceBytes: Int64, requiredBytes: Int64)

    public var reason: String {
        switch self {
        case .bootDisk(let name):
            return "“\(name)” is the disk macOS is running from. Isotope will never write to it."
        case .bootDiskUnknown(let name):
            return "Isotope could not tell which disk macOS is running from, so it will not write to “\(name)”. Wait a moment and try again."
        case .notAttached(let name):
            return "“\(name)” is not attached any more. Plug the device back in and try again."
        case .notWholeDisk(let bsdName):
            return "\(bsdName) is a partition, not a whole device. Flashing writes the entire device, so only whole devices are eligible."
        case .notExternal(let name):
            return "“\(name)” reports as an internal disk. Isotope only flashes external devices."
        case .notRemovable(let name):
            return "“\(name)” is not removable or ejectable, so Isotope will not flash it."
        case .notUSB(let name):
            return "“\(name)” is not attached over USB. Isotope only flashes USB devices."
        case .ventoyLayout(let name):
            return "“\(name)” is set up as a Ventoy drive. Flashing an image would erase Ventoy and everything on it, so Isotope will not offer it. Register it as a Ventoy drive instead, or erase it in Disk Utility first if you really mean to reuse it."
        case .partitionsUnreadable(let name):
            return "Isotope could not read all of the partitions on “\(name)” yet, so it cannot tell whether it is a Ventoy drive. Wait a moment and try again. If it is already registered, Rescan on its drive page reads it again."
        case .tooSmall(let name, let deviceBytes, let requiredBytes):
            let have = ByteCountFormatter.string(fromByteCount: deviceBytes, countStyle: .file)
            let need = ByteCountFormatter.string(fromByteCount: requiredBytes, countStyle: .file)
            return "“\(name)” holds \(have), and this image needs \(need). Use a larger device."
        }
    }
}

/// PRD F29/F31. Evaluated at registration (to list eligible devices) and again
/// immediately before the write, because a device can be swapped, unplugged or
/// remounted between the two.
public enum FlashSafetyGate {
    /// Nil = every gate passed. The order is deliberate: the most dangerous
    /// mistake (the boot disk) is reported first, whatever else is also wrong.
    public static func evaluate(device: FlashDeviceDescription,
                                isoSizeBytes: Int64?) -> FlashGateFailure? {
        if device.isBootDisk { return .bootDisk(deviceName: device.displayName) }
        if !device.isAttached { return .notAttached(deviceName: device.displayName) }
        if !device.isWholeDisk { return .notWholeDisk(bsdName: device.bsdName) }
        if !device.isExternal { return .notExternal(deviceName: device.displayName) }
        if !device.isRemovableOrEjectable { return .notRemovable(deviceName: device.displayName) }
        if !device.isUSB { return .notUSB(deviceName: device.displayName) }
        if VentoyLayout.looksLikeVentoy(volumeLabels: device.volumeLabels,
                                        partitions: device.partitions,
                                        deviceSizeBytes: device.sizeBytes) {
            return .ventoyLayout(deviceName: device.displayName)
        }
        if !device.isBootDiskKnown { return .bootDiskUnknown(deviceName: device.displayName) }
        if !device.partitionsReadable { return .partitionsUnreadable(deviceName: device.displayName) }
        if let isoSizeBytes, isoSizeBytes > 0, device.sizeBytes < isoSizeBytes {
            return .tooSmall(deviceName: device.displayName,
                             deviceBytes: device.sizeBytes, requiredBytes: isoSizeBytes)
        }
        return nil
    }

    /// Eligibility for the registration list: identical gates minus the size
    /// one, which depends on an image that has not been chosen yet, and minus
    /// the ones for an unknown boot disk and a Ventoy layout, so that the refusal
    /// can say why. A Ventoy stick stays *visible* (an already
    /// registered flashed drive that turned into one must still be found, so
    /// the app can say what happened); `evaluate` is what refuses to write to it.
    public static func isEligibleForRegistration(_ device: FlashDeviceDescription) -> Bool {
        var visible = device
        visible.volumeLabels = []
        visible.partitions = []
        visible.partitionsReadable = true
        visible.isBootDiskKnown = true
        return evaluate(device: visible, isoSizeBytes: nil) == nil
    }
}
