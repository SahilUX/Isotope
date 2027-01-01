import DiskArbitration
import Foundation
import IOKit
import IOKit.storage
import IsotopeCore

/// One physical device as the registration list and the flash pipeline see it
/// (DESIGN §9). Built from a DiskArbitration description plus the IOKit USB
/// properties of the media's parent device.
struct FlashDevice: Identifiable, Hashable, Sendable {
    /// Whole disk only ("disk4"); slices never appear in this list.
    var bsdName: String
    /// "SanDisk Cruzer Blade" — vendor + model, falling back to the BSD name.
    var displayName: String
    var sizeBytes: Int64
    var isWholeDisk: Bool
    var isExternal: Bool
    var isRemovableOrEjectable: Bool
    var isUSB: Bool
    /// Resolved from the volume that backs `/`, never inferred from "internal".
    var isBootDisk: Bool
    /// False when the disks macOS runs from could not all be found (PRD F91).
    var isBootDiskKnown: Bool = true
    var hardwareID: HardwareID?
    /// Volume labels currently mounted from this device, for the picker
    /// ("SANDISK · Ubuntu 24.04 amd64").
    var volumeNames: [String]
    /// Volume UUIDs currently mounted from this device; after a flash the first
    /// one is recorded on the drive for display (PRD F27).
    var volumeUUIDs: [String]
    /// PRD F44: where those volumes are mounted, so the content probe has
    /// somewhere to read from. Defaulted and last so the parameter exists only
    /// for the code that needs it.
    var volumeMountPoints: [URL] = []
    /// PRD F91: mounted volumes whose disk could not be followed down to its
    /// hardware, so they may be stored on this device. The same for every device.
    var untracedMountPoints: [URL] = []
    /// PRD F74: volume names of every partition DiskArbitration knows on this
    /// device, mounted or not. `volumeNames` lists only what is mounted, and
    /// macOS normally never mounts a Ventoy stick's EFI partition, so the
    /// Ventoy layout is read from here as well. Defaulted and last, like
    /// `volumeMountPoints`.
    var partitionLabels: [String] = []
    /// PRD F74: the device's partitions with their types and sizes, for the
    /// structural half of the Ventoy check (DiskArbitration names no EFI-type
    /// partition, so "VTOYEFI" is never seen on a real stick).
    var partitions: [PartitionInfo] = []
    /// False when a partition the system lists could not be described, or the
    /// list itself could not be read: a Ventoy layout cannot then be ruled out,
    /// and the engine's write-time check refuses rather than guess.
    var partitionsReadable: Bool = true
    /// True when the partition scan actually ran for this device. A scan that
    /// ran, read everything and found no partitions at all is evidence (a blank
    /// device); a device that was never scanned says nothing.
    var partitionsScanned: Bool = false
    /// See `FlashDeviceDescription.registryID`. Never stored.
    var registryID: UInt64?

    var id: String { bsdName }

    /// Whether the labels or the partition layout say this is a Ventoy drive.
    var looksLikeVentoy: Bool {
        VentoyLayout.looksLikeVentoy(volumeLabels: allVolumeLabels, partitions: partitions,
                                     deviceSizeBytes: sizeBytes)
    }

    /// Whether the partition scan is worth doing: a device that already fails
    /// the external, removable, USB or boot-disk gates is refused for that
    /// reason, so internal volumes and disk images are never queried.
    var qualifiesForPartitionScan: Bool {
        isWholeDisk && isExternal && isRemovableOrEjectable && isUSB && !isBootDisk
    }

    /// Every label the device is known by: mounted volumes first, then the
    /// partitions DiskArbitration names without mounting them.
    var allVolumeLabels: [String] {
        volumeNames + partitionLabels.filter { !volumeNames.contains($0) }
    }

    /// The raw character device the write goes to. `rdiskN` rather than `diskN`:
    /// unbuffered, and an order of magnitude faster for a full-device write.
    var rawDevicePath: String { DeviceEnumerator.rawDevicePath(bsdName: bsdName) }
    var blockDevicePath: String { "/dev/\(bsdName)" }

    /// What the safety gates evaluate (IsotopeCore, pure).
    func gateDescription(isAttached: Bool = true) -> FlashDeviceDescription {
        FlashDeviceDescription(bsdName: bsdName, displayName: displayName, sizeBytes: sizeBytes,
                               isAttached: isAttached, isWholeDisk: isWholeDisk,
                               isExternal: isExternal, isRemovableOrEjectable: isRemovableOrEjectable,
                               isUSB: isUSB, isBootDisk: isBootDisk,
                               isBootDiskKnown: isBootDiskKnown,
                               volumeLabels: allVolumeLabels,
                               partitionsReadable: partitionsReadable,
                               partitions: partitions,
                               hardwareID: hardwareID,
                               registryID: registryID)
    }

    var isEligibleForRegistration: Bool {
        FlashSafetyGate.isEligibleForRegistration(gateDescription())
    }

    /// "32 GB · SANDISK" for the device picker.
    var subtitle: String {
        var parts = [ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)]
        if !volumeNames.isEmpty { parts.append(volumeNames.joined(separator: ", ")) }
        parts.append(bsdName)
        return parts.joined(separator: " · ")
    }
}

/// Enumerates external USB whole disks and watches them come and go
/// (DESIGN §9). DiskArbitration is used for the descriptions and the
/// appear/disappear callbacks; IOKit supplies the USB vendor/product/serial that
/// DiskArbitration does not publish.
///
/// The parsing — turning a description dictionary into a `FlashDevice`, deriving
/// a whole-disk name from a device node — is factored into static functions so
/// it is unit-testable without any hardware.
@MainActor
final class DeviceEnumerator {
    private var session: DASession?
    private var onChange: (() -> Void)?

    // MARK: - Lifecycle

    /// `onChange` fires on the main queue whenever a disk appears or disappears;
    /// the caller re-enumerates (the list is short, so a diff is not worth it).
    func start(onChange: @escaping () -> Void) {
        guard session == nil, let session = DASessionCreate(kCFAllocatorDefault) else { return }
        self.session = session
        self.onChange = onChange
        let context = Unmanaged.passUnretained(self).toOpaque()
        DARegisterDiskAppearedCallback(session, nil, { _, context in
            DeviceEnumerator.deliverChange(context)
        }, context)
        DARegisterDiskDisappearedCallback(session, nil, { _, context in
            DeviceEnumerator.deliverChange(context)
        }, context)
        DASessionScheduleWithRunLoop(session, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
    }

    /// Unscheduling the session is what stops the callbacks; the registrations
    /// die with the session itself, so there is no `DAUnregisterCallback` dance
    /// (which would need the callback back as a raw pointer).
    func stop() {
        guard let session else { return }
        DASessionUnscheduleFromRunLoop(session, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        self.session = nil
        onChange = nil
    }

    /// The C callbacks land on the main run loop (that is where the session is
    /// scheduled), so the hop is an assertion rather than a dispatch.
    nonisolated private static func deliverChange(_ context: UnsafeMutableRawPointer?) {
        guard let context else { return }
        let enumerator = Unmanaged<DeviceEnumerator>.fromOpaque(context).takeUnretainedValue()
        MainActor.assumeIsolated { enumerator.onChange?() }
    }

    // MARK: - Enumeration

    /// Every external, removable, USB whole disk currently attached — the
    /// candidate list for registration (PRD F28) and the source of truth the
    /// flash pipeline re-checks against.
    ///
    /// `nonisolated`: enumeration reads the IOKit/DiskArbitration registries and
    /// touches none of this object's state, so the flash pipeline can re-check
    /// its device from inside its actor without hopping to the main actor.
    nonisolated func devices() -> [FlashDevice] {
        allWholeDisks().filter(\.isEligibleForRegistration)
    }

    /// Unfiltered: used by the flash pipeline, which must be able to *see* an
    /// ineligible device in order to refuse it with the specific reason.
    nonisolated func allWholeDisks() -> [FlashDevice] {
        // A fresh session rather than the callback one: this runs off the main
        // actor and a `DASession` is cheap to create.
        guard let session = DASessionCreate(kCFAllocatorDefault) else { return [] }
        let boot = Self.bootDiskNames(session: session)
        let mounted = Self.mountedVolumes()
        let traces = Dictionary(Set(mounted.compactMap { Self.wholeDiskName(forDeviceNode: $0.deviceNode) })
            .map { ($0, Self.physicalDisks(below: $0)) }, uniquingKeysWith: { first, _ in first })
        let volumes = Self.groupByWholeDisk(mounted, storedOn: { traces[$0] ?? nil })
        let untraced = Self.untracedMountPoints(mounted, storedOn: { traces[$0] ?? nil })
        // The busy state is read on both sides of the slice listing (see
        // `settledSnapshot`): a whole disk that was idle before and after, and is
        // the same media, cannot have been publishing slices that the listing missed.
        let snapshot = Self.settledSnapshot(listMedia: Self.wholeDiskMedia, listSlices: Self.sliceBSDNames)
        let sliceNames = snapshot.slices
        return snapshot.disks.compactMap { (bsdName, busy, registryID) in
            guard let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsdName),
                  let description = DADiskCopyDescription(disk) as? [String: Any] else { return nil }
            var device = Self.makeDevice(bsdName: bsdName,
                                         description: description,
                                         hardwareID: Self.hardwareID(bsdName: bsdName),
                                         bootDiskNames: boot,
                                         volumes: volumes[bsdName] ?? [],
                                         storedOn: Self.physicalDisks(below: bsdName))
            device.untracedMountPoints = untraced
            device.registryID = registryID
            if device.qualifiesForPartitionScan {
                let slices = sliceNames?.filter { Self.wholeDiskName(forDeviceNode: $0.bsdName) == bsdName }
                    .map { slice in
                        (bsdName: slice.bsdName, base: slice.base,
                         description: DADiskCreateFromBSDName(kCFAllocatorDefault, session, slice.bsdName)
                            .flatMap { DADiskCopyDescription($0) as? [String: Any] })
                    }
                let scan = Self.partitionScan(wholeDisk: bsdName, slices: slices, wholeDiskBusy: busy)
                device.partitionLabels = scan.labels
                device.partitions = scan.partitions
                device.partitionsReadable = scan.complete
                device.partitionsScanned = true
            }
            return device
        }
        .sorted { $0.bsdName.localizedStandardCompare($1.bsdName) == .orderedAscending }
    }

    /// The device a registered flashed drive is currently attached at, matched
    /// by hardware identity (PRD F27) — BSD names are reassigned freely, so the
    /// stored `lastBSDName` is never trusted as identity.
    nonisolated func device(matching drive: ManagedDrive, in devices: [FlashDevice]) -> FlashDevice? {
        Self.device(matching: drive, in: devices)
    }

    nonisolated static func device(matching drive: ManagedDrive, in devices: [FlashDevice]) -> FlashDevice? {
        guard let hardware = drive.hardwareID else { return nil }
        return devices.first { candidate in
            guard let candidateID = candidate.hardwareID else { return false }
            return hardware.matches(candidateID,
                                    sizeBytes: drive.capacityBytes,
                                    candidateSizeBytes: candidate.sizeBytes)
        }
    }

    /// Fresh description of one device, for the flash-time gate re-check.
    nonisolated func description(forBSDName bsdName: String) -> FlashDeviceDescription? {
        allWholeDisks().first { $0.bsdName == bsdName }?.gateDescription()
    }

    // MARK: - Parsing (pure, unit-tested)

    nonisolated static func rawDevicePath(bsdName: String) -> String {
        "/dev/r\(bsdName.hasPrefix("r") ? String(bsdName.dropFirst()) : bsdName)"
    }

    /// "/dev/disk4s1" → "disk4"; "/dev/rdisk4s1s2" → "disk4"; "disk4" → "disk4".
    /// Anything that is not a `disk…` node (a network mount, a synthesised
    /// path) returns nil rather than a guess.
    nonisolated static func wholeDiskName(forDeviceNode node: String) -> String? {
        var name = node
        if let slash = name.lastIndex(of: "/") { name = String(name[name.index(after: slash)...]) }
        if name.hasPrefix("r") { name = String(name.dropFirst()) }
        guard name.hasPrefix("disk") else { return nil }
        let digits = name.dropFirst(4).prefix { $0.isNumber }
        guard !digits.isEmpty else { return nil }
        return "disk\(digits)"
    }

    /// Vendor and model come back space-padded from DiskArbitration, and either
    /// may be blank on a no-name stick.
    nonisolated static func displayName(vendor: String?, model: String?, bsdName: String) -> String {
        let parts = [vendor, model]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? bsdName : parts.joined(separator: " ")
    }

    /// Builds a `FlashDevice` from a DiskArbitration description dictionary.
    /// Split out from the CoreFoundation plumbing so a test can hand it a
    /// dictionary and assert the result. `bootDiskNames` nil: could not be told.
    nonisolated static func makeDevice(bsdName: String, description: [String: Any],
                           hardwareID: HardwareID?, bootDiskNames: Set<String>?,
                           volumes: [MountedVolume],
                           storedOn: Set<String>? = nil,
                           partitionLabels: [String] = [],
                           partitions: [PartitionInfo] = [],
                           partitionsReadable: Bool = true) -> FlashDevice {
        let vendor = description[kDADiskDescriptionDeviceVendorKey as String] as? String
        let model = description[kDADiskDescriptionDeviceModelKey as String] as? String
        let removable = (description[kDADiskDescriptionMediaRemovableKey as String] as? Bool) ?? false
        let ejectable = (description[kDADiskDescriptionMediaEjectableKey as String] as? Bool) ?? false
        let internalDevice = (description[kDADiskDescriptionDeviceInternalKey as String] as? Bool) ?? true
        let protocolName = (description[kDADiskDescriptionDeviceProtocolKey as String] as? String) ?? ""
        let size = (description[kDADiskDescriptionMediaSizeKey as String] as? NSNumber)?.int64Value ?? 0
        let whole = (description[kDADiskDescriptionMediaWholeKey as String] as? Bool) ?? false
        return FlashDevice(bsdName: bsdName,
                           displayName: displayName(vendor: vendor, model: model, bsdName: bsdName),
                           sizeBytes: size,
                           // An APFS container has a whole disk of its own, but is
                           // not a device: it is stored on another one.
                           isWholeDisk: whole && (storedOn ?? []).isSubset(of: [bsdName]),
                           isExternal: !internalDevice,
                           isRemovableOrEjectable: removable || ejectable,
                           isUSB: protocolName.caseInsensitiveCompare("USB") == .orderedSame,
                           isBootDisk: bootDiskNames?.contains(bsdName) == true,
                           isBootDiskKnown: bootDiskNames != nil,
                           hardwareID: hardwareID,
                           volumeNames: volumes.compactMap(\.name),
                           volumeUUIDs: volumes.compactMap(\.uuid),
                           volumeMountPoints: volumes.compactMap(\.url),
                           partitionLabels: partitionLabels,
                           partitions: partitions,
                           partitionsReadable: partitionsReadable)
    }

    /// The volume name DiskArbitration reports for one partition's description,
    /// whether or not it is mounted. Nil for a partition with no recognised
    /// filesystem or no name. Split out so a test can hand it a dictionary.
    nonisolated static func partitionLabel(from description: [String: Any]) -> String? {
        guard let name = description[kDADiskDescriptionVolumeNameKey as String] as? String
        else { return nil }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// What reading one whole disk's partitions produced.
    struct PartitionScan: Equatable {
        var labels: [String] = []
        var partitions: [PartitionInfo] = []
        /// False when the slice list could not be read at all, or a listed
        /// slice could not be described.
        var complete = true
    }

    /// One whole-disk IOMedia as `wholeDiskMedia` reads it: its BSD name, whether
    /// it was busy, and the registry entry that identifies *this* media (a BSD
    /// name can be reused by a different device).
    struct WholeDiskMedia: Equatable {
        var bsdName: String
        var busy: Bool
        var registryID: UInt64
    }

    /// Reads the whole disks, then the slices, then the whole disks again, and
    /// reports each whole disk as busy unless it was idle both times and was the
    /// same media both times. Reading the busy state only after the slice listing
    /// would call a disk settled that published a slice in between: the listing
    /// is stale and the state is not. The sources are parameters so a test can
    /// publish something between the reads.
    nonisolated static func settledSnapshot(listMedia: () -> [WholeDiskMedia],
                                            listSlices: () -> [(bsdName: String, base: Int64?)]?)
        -> (disks: [(bsdName: String, busy: Bool, registryID: UInt64)], slices: [(bsdName: String, base: Int64?)]?) {
        let before = listMedia()
        let slices = listSlices()
        let after = listMedia()
        let earlier = Dictionary(before.map { ($0.bsdName, $0) }, uniquingKeysWith: { first, _ in first })
        let disks = after.map { now -> (bsdName: String, busy: Bool, registryID: UInt64) in
            guard let then = earlier[now.bsdName] else { return (now.bsdName, true, now.registryID) }
            let settled = !then.busy && !now.busy && then.registryID == now.registryID
            return (now.bsdName, !settled, now.registryID)
        }
        return (disks, slices)
    }

    /// Builds the scan for one whole disk from its slices' descriptions.
    ///
    /// The scan is complete only when the whole disk has *settled* and every
    /// partition can be placed and typed:
    /// - `wholeDiskBusy`: the whole disk's IOMedia reports a busy state while its
    ///   partitions are still being probed and published (measured on disk
    ///   images: 1–2 for a few milliseconds after the whole disk appears, 0
    ///   afterwards, also while a volume on it is mounted), and a disk read in
    ///   that window may be missing slices, the Ventoy EFI partition among them;
    /// - a listing that failed (`slices` nil), or a slice without a description,
    ///   an offset, a size or a content type, cannot be judged.
    /// A disk that is idle and lists no partitions is blank, whatever partition
    /// scheme it reports, and that is a complete scan: it cannot be Ventoy. A
    /// described partition with no name is fine. Split out so a test can hand it
    /// dictionaries.
    nonisolated static func partitionScan(wholeDisk: String,
                                          slices: [(bsdName: String, base: Int64?, description: [String: Any]?)]?,
                                          wholeDiskBusy: Bool = false)
        -> PartitionScan {
        guard let slices else { return PartitionScan(complete: false) }
        var scan = PartitionScan()
        if wholeDiskBusy { scan.complete = false }
        for slice in slices {
            guard wholeDiskName(forDeviceNode: slice.bsdName) == wholeDisk, slice.bsdName != wholeDisk
            else { continue }
            guard let description = slice.description, slice.base != nil,
                  let size = (description[kDADiskDescriptionMediaSizeKey as String] as? NSNumber)?.int64Value,
                  let contentType = description[kDADiskDescriptionMediaContentKey as String] as? String else {
                scan.complete = false
                // What was read is kept: a name is still evidence.
                if let description = slice.description, let label = partitionLabel(from: description),
                   !scan.labels.contains(label) { scan.labels.append(label) }
                continue
            }
            let label = partitionLabel(from: description)
            if let label, !scan.labels.contains(label) { scan.labels.append(label) }
            if let index = sliceIndex(of: slice.bsdName) {
                scan.partitions.append(PartitionInfo(index: index, sizeBytes: size, contentType: contentType,
                                                     volumeName: label, startBytes: slice.base))
            }
        }
        scan.partitions.sort { $0.index < $1.index }
        return scan
    }

    /// 2 for "disk4s2"; nil for anything that is not a direct slice of a whole
    /// disk ("disk4s1s2", "disk4").
    nonisolated static func sliceIndex(of bsdName: String) -> Int? {
        let name = bsdName.hasPrefix("r") ? String(bsdName.dropFirst()) : bsdName
        guard name.hasPrefix("disk") else { return nil }
        let parts = name.dropFirst(4).split(separator: "s", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].allSatisfy(\.isNumber), !parts[0].isEmpty,
              parts[1].allSatisfy(\.isNumber), !parts[1].isEmpty else { return nil }
        return Int(parts[1])
    }

    /// A volume currently mounted from some whole disk.
    struct MountedVolume: Hashable, Sendable {
        var name: String?
        var uuid: String?
        var deviceNode: String
        /// Mount point, for the PRD F44 content probe. Defaulted so the existing
        /// callers and their tests keep reading as before.
        var url: URL?
    }

    /// Groups the mounted volumes by the whole disks backing them, so the picker
    /// can show "32 GB · UBUNTU 24.04". A volume in an APFS container is listed
    /// under the container's disk and under the one that stores it (PRD F91).
    nonisolated static func groupByWholeDisk(_ volumes: [MountedVolume],
                                             storedOn: (String) -> Set<String>? = { [$0] })
        -> [String: [MountedVolume]] {
        var groups: [String: [MountedVolume]] = [:]
        for volume in volumes {
            guard let own = wholeDiskName(forDeviceNode: volume.deviceNode) else { continue }
            for disk in (storedOn(own) ?? []).union([own]) { groups[disk, default: []].append(volume) }
        }
        return groups
    }

    /// Volumes on a disk of this Mac whose hardware is not known. A network
    /// volume is on no disk, so it is not one of them.
    nonisolated static func untracedMountPoints(_ volumes: [MountedVolume],
                                                storedOn: (String) -> Set<String>?) -> [URL] {
        volumes.filter { wholeDiskName(forDeviceNode: $0.deviceNode).map { storedOn($0) == nil } == true }
            .compactMap(\.url)
    }

    // MARK: - CoreFoundation / IOKit plumbing

    nonisolated private static func mountedVolumes() -> [MountedVolume] {
        let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: [.volumeNameKey, .volumeUUIDStringKey],
            options: []) ?? []
        return urls.compactMap { url -> MountedVolume? in
            guard let node = deviceNode(forVolumeAt: url) else { return nil }
            let values = try? url.resourceValues(forKeys: [.volumeNameKey, .volumeUUIDStringKey])
            return MountedVolume(name: values?.volumeName, uuid: values?.volumeUUIDString,
                                 deviceNode: node, url: url)
        }
    }

    /// BSD names of the partitions ("disk4s1", "disk4s2", …) from the IOKit
    /// media registry, each with its byte offset from the start of the device
    /// (the media's "Base" property, which DiskArbitration does not report).
    /// Nil when the registry could not be queried, which is not the same as a
    /// disk with no partitions.
    nonisolated private static func sliceBSDNames() -> [(bsdName: String, base: Int64?)]? {
        guard let matching = IOServiceMatching(kIOMediaClass) as NSMutableDictionary? else { return nil }
        matching[kIOMediaWholeKey] = false
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS
        else { return nil }
        defer { IOObjectRelease(iterator) }
        var slices: [(bsdName: String, base: Int64?)] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let name = IORegistryEntryCreateCFProperty(service, kIOBSDNameKey as CFString,
                                                             kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String else { continue }
            let base = (IORegistryEntryCreateCFProperty(service, "Base" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? NSNumber)?.int64Value
            slices.append((name, base))
        }
        return slices.sorted { $0.bsdName.localizedStandardCompare($1.bsdName) == .orderedAscending }
    }

    /// `statfs.f_mntfromname`, e.g. "/dev/disk4s1".
    nonisolated static func deviceNode(forVolumeAt url: URL) -> String? {
        var buffer = statfs()
        guard statfs(url.path, &buffer) == 0 else { return nil }
        return withUnsafePointer(to: buffer.f_mntfromname) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
    }

    /// The disks macOS itself is running from — never flashable: the boot
    /// volumes' own whole disks and, below an APFS container, the physical disks
    /// it is stored on (PRD F91). Nil when one of them could not be followed down
    /// to its hardware.
    ///
    /// "Internal" is *also* gated on separately: neither check is trusted alone.
    nonisolated static func bootDiskNames(session: DASession) -> Set<String>? {
        bootDiskNames(of: ["/", "/System/Volumes/Data"].map { path in
            let volume = URL(fileURLWithPath: path, isDirectory: true)
            var names: Set<String> = []
            if let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, volume as CFURL) {
                if let whole = DADiskCopyWholeDisk(disk), let name = DADiskGetBSDName(whole) {
                    names.insert(String(cString: name))
                } else if let name = DADiskGetBSDName(disk),
                          let derived = wholeDiskName(forDeviceNode: String(cString: name)) {
                    names.insert(derived)
                }
            }
            // Belt and braces: the same answer via statfs, in case DA declines.
            if let node = deviceNode(forVolumeAt: volume), let derived = wholeDiskName(forDeviceNode: node) {
                names.insert(derived)
            }
            return names
        }, storedOn: physicalDisks)
    }

    /// `volumes`: each boot volume's own whole disks. Split out so a test can
    /// hand it a made-up Mac.
    nonisolated static func bootDiskNames(of volumes: [Set<String>],
                                          storedOn: (String) -> Set<String>?) -> Set<String>? {
        var names: Set<String> = []
        for volume in volumes {
            guard !volume.isEmpty else { return nil }
            for disk in volume {
                guard let below = storedOn(disk) else { return nil }
                names.formUnion(below)
                names.insert(disk)
            }
        }
        return names
    }

    /// Every whole disk between `wholeDisk` and its hardware, itself included.
    nonisolated private static func physicalDisks(below wholeDisk: String) -> Set<String>? {
        guard let matching = IOBSDNameMatching(kIOMainPortDefault, 0, wholeDisk) else { return nil }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != 0 else { return nil }
        return StorageTree.wholeDisks(from: RegistryEntry(owning: service)) { $0.node }
    }

    /// Releases its registry object when it goes.
    private final class RegistryEntry {
        let object: io_registry_entry_t
        init(owning object: io_registry_entry_t) { self.object = object }
        deinit { IOObjectRelease(object) }

        var node: StorageNode<RegistryEntry>? {
            var id: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(object, &id) == KERN_SUCCESS else { return nil }
            // Every disk with hardware of its own hangs off a block storage
            // driver; an APFS container's disk hangs off the container scheme.
            if IOObjectConformsTo(object, "IOBlockStorageDriver") != 0 {
                return StorageNode(id: id, isHardware: true)
            }
            var iterator: io_iterator_t = 0
            guard IORegistryEntryGetParentIterator(object, kIOServicePlane, &iterator) == KERN_SUCCESS
            else { return nil }
            defer { IOObjectRelease(iterator) }
            var parents: [RegistryEntry] = []
            while case let parent = IOIteratorNext(iterator), parent != 0 {
                parents.append(RegistryEntry(owning: parent))
            }
            var wholeDisk: String?
            if IOObjectConformsTo(object, kIOMediaClass) != 0 {
                guard let isWhole = property(kIOMediaWholeKey) as? Bool else { return nil }
                if isWhole {
                    guard let name = property(kIOBSDNameKey) as? String else { return nil }
                    wholeDisk = name
                }
            }
            return StorageNode(id: id, wholeDisk: wholeDisk, parents: parents)
        }

        private func property(_ key: String) -> Any? {
            IORegistryEntryCreateCFProperty(object, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        }
    }

    /// Whole-disk BSD names from the IOKit media registry ("disk0", "disk4", …).
    nonisolated private static func wholeDiskMedia() -> [WholeDiskMedia] {
        guard let matching = IOServiceMatching(kIOMediaClass) as NSMutableDictionary? else { return [] }
        matching[kIOMediaWholeKey] = true
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS
        else { return [] }
        defer { IOObjectRelease(iterator) }
        var media: [WholeDiskMedia] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let name = IORegistryEntryCreateCFProperty(service, kIOBSDNameKey as CFString,
                                                             kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String else { continue }
            // PRD F74: still busy (its partitions are being probed or published)
            // means the partition list may be incomplete. If the state cannot be
            // read, assume the worse.
            var busyCount: UInt32 = 0
            let busy = IOServiceGetBusyState(service, &busyCount) != KERN_SUCCESS || busyCount > 0
            var registryID: UInt64 = 0
            _ = IORegistryEntryGetRegistryEntryID(service, &registryID)
            media.append(WholeDiskMedia(bsdName: name, busy: busy, registryID: registryID))
        }
        return media
    }

    /// USB vendor/product/serial for the media's parent device (PRD F27).
    /// `kIORegistryIterateParents` walks up the service plane until it finds the
    /// USB device that owns this media, so no assumption about tree depth.
    nonisolated static func hardwareID(bsdName: String) -> HardwareID? {
        guard let matching = IOBSDNameMatching(kIOMainPortDefault, 0, bsdName) else { return nil }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let vendor = parentProperty(service, "idVendor") as? NSNumber,
              let product = parentProperty(service, "idProduct") as? NSNumber else { return nil }
        return HardwareID(vendorID: vendor.intValue,
                          productID: product.intValue,
                          serialNumber: parentProperty(service, "USB Serial Number") as? String,
                          vendorName: parentProperty(service, "USB Vendor Name") as? String,
                          productName: parentProperty(service, "USB Product Name") as? String)
    }

    nonisolated private static func parentProperty(_ service: io_service_t, _ key: String) -> Any? {
        IORegistryEntrySearchCFProperty(service, kIOServicePlane, key as CFString, kCFAllocatorDefault,
                                        IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents))
    }
}
