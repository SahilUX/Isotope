import DiskArbitration
import Darwin
import Foundation
import IsotopeCore
import os

/// Reads which Ventoy release is installed on a connected Ventoy drive, on
/// demand (PRD F76, DESIGN §23).
///
/// Ventoy keeps its version on partition 2, the 32 MB VTOYEFI partition, in
/// `/grub/grub.cfg`. macOS never mounts that partition and a plain user cannot
/// open its device node (`root:operator`, mode 0640), so Isotope does not mount
/// anything: it asks `authopen` for a **read-only** descriptor on
/// `/dev/rdiskNs2` (one administrator prompt, as for a flash), reads a few
/// 4 KiB blocks through `AlignedBlockReader`, walks the FAT in IsotopeCore and
/// closes the descriptor. Every failure is `.unknown(reason)`: the version is a
/// nicety, and a read that cannot be done safely is not done.
protocol VentoyVersionProbing: Sendable {
    /// Blocking: it may sit in the administrator prompt. The store runs it on
    /// its own queue, never on the main actor or Swift's shared task threads.
    /// `gate` is how the reader keeps the rest of Isotope off the disk while
    /// the descriptor is open.
    func readVersion(volumeURL: URL, expected: VentoyExpectedIdentity, gate: VentoyReadGate) -> VentoyVersionReading
}

/// The disk the reader found, as DiskArbitration and IOKit describe it right now
/// (not the store's cached device list): what the store needs to recognise the
/// same stick again after a replug.
struct VentoyHeldDisk: Equatable, Sendable {
    var bsdName: String
    var hardwareID: HardwareID?
    var sizeBytes: Int64?
}

/// The reader's one call back to the store (PRD F76, DESIGN §23). The store
/// reserves the physical disk before the reader starts, and keeps it through the
/// administrator prompt, the open, the read and the close, releasing it when the
/// reader returns. The reader tells the store which disk it found, before
/// anything is opened, so the store can check that disk's own state.
struct VentoyReadGate: Sendable {
    /// Called once the reader knows the disk and has accepted the partition,
    /// before `authopen` is launched. Re-checks, on the main actor, that the
    /// drive is still connected and idle, that nothing is being admitted on that
    /// disk and that no other read holds it; returns nil to go on, or why not
    /// (then nothing is opened).
    var begin: @Sendable (_ disk: VentoyHeldDisk) -> String?

    /// No reservation: for a reader used outside the store.
    static let none = VentoyReadGate(begin: { _ in nil })
}

/// What the store knows about the drive before the read starts.
struct VentoyExpectedIdentity: Equatable, Sendable {
    /// The registered data volume's UUID.
    var volumeUUID: String
}

// MARK: - Describing the disk

/// A whole disk's DiskArbitration media identity. A BSD name alone is not an
/// identity: macOS hands "disk4" to the next disk that appears.
struct VentoyDiskIdentity: Equatable, Sendable {
    var bsdName: String
    var mediaUUID: String?
    /// The IOKit registry path of the media (`DAMediaPath`).
    var mediaPath: String?
    /// The IOKit registry path of the device (`DADevicePath`).
    var devicePath: String?
    var hardwareID: HardwareID?
}

/// One look at the drive as DiskArbitration describes it right now: the data
/// volume at the URL, its whole disk and that disk's partition 2.
struct VentoyDiskSnapshot: Equatable, Sendable {
    /// "disk4s1".
    var dataPartitionBSDName: String
    var dataVolumeUUID: String?
    var wholeDisk: VentoyDiskIdentity
    var partition: VentoyEFIPartitionCandidate

    /// The same volume, disk and partition as `other`.
    func isSameDevice(as other: VentoyDiskSnapshot) -> Bool {
        dataPartitionBSDName == other.dataPartitionBSDName
            && dataVolumeUUID?.uppercased() == other.dataVolumeUUID?.uppercased()
            && wholeDisk == other.wholeDisk
            && partition == other.partition
    }
}

/// The DiskArbitration half, injectable so tests never touch a real disk.
protocol VentoyDiskInspecting: Sendable {
    /// A fresh description, or nil when the volume, its disk or partition 2
    /// cannot be described.
    func snapshot(forVolumeAt url: URL) -> VentoyDiskSnapshot?
}

// MARK: - Opening the partition

/// An open, read-only handle on one raw partition.
protocol VentoyReadOnlyPartition: AnyObject {
    /// Exactly `length` bytes at `offset`, or nil. The caller passes sector
    /// aligned values.
    func read(offset: UInt64, length: Int) -> Data?
    func close()
}

/// The privileged half, injectable so tests never open a device.
protocol VentoyPartitionOpening: Sendable {
    /// Opens `/dev/r<partitionBSDName>` for reading. **There is no access-mode
    /// parameter**: nothing that goes through this protocol can ask for write
    /// access (PRD F76). May show the administrator prompt and block on it.
    func openReadOnly(partitionBSDName: String) throws -> VentoyReadOnlyPartition
}

enum VentoyOpenError: LocalizedError, Equatable {
    case notAPartitionName(String)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .notAPartitionName(let name): return "“\(name)” is not a partition Isotope reads."
        case .failed(let message): return message
        }
    }
}

/// `authopen` for the descriptor, `pread` for the bytes.
struct LiveVentoyPartitionOpener: VentoyPartitionOpening {
    /// Takes the device path and the prompt timeout. Defaults to the real
    /// `authopen`; a test hands in a closure that returns a descriptor for a
    /// temporary file, or one that never answers.
    var authopen: @Sendable (String, TimeInterval) throws -> Int32 = {
        try AuthopenClient.openReadOnly(devicePath: $0, timeout: $1)
    }
    /// How long to wait for the administrator prompt to be answered.
    var promptTimeout: TimeInterval = AuthopenClient.readOnlyPromptTimeout

    /// "disk4s2" and nothing else: a whole disk, a different slice shape or a
    /// path never reaches `authopen`.
    static func devicePath(forPartition name: String) -> String? {
        guard name.range(of: #"^disk[0-9]{1,4}s[0-9]{1,3}\z"#, options: .regularExpression) != nil else { return nil }
        return "/dev/r\(name)"
    }

    func openReadOnly(partitionBSDName: String) throws -> VentoyReadOnlyPartition {
        guard let path = Self.devicePath(forPartition: partitionBSDName) else {
            throw VentoyOpenError.notAPartitionName(partitionBSDName)
        }
        do {
            return RawPartitionHandle(descriptor: try authopen(path, promptTimeout))
        } catch let error as AuthopenError {
            // AuthopenError's own texts talk about writing; this is a read.
            switch error {
            case .authorizationCancelled:
                throw VentoyOpenError.failed("Isotope was not given permission to read the partition.")
            case .toolMissing:
                throw VentoyOpenError.failed("macOS's /usr/libexec/authopen is missing, so Isotope cannot read the partition.")
            case .invalidDevicePath(let path):
                throw VentoyOpenError.failed("“\(path)” is not a partition Isotope can read.")
            case .spawnFailed(let message):
                throw VentoyOpenError.failed("Isotope could not ask macOS for read access to the partition: \(message)")
            case .noDescriptorReceived:
                throw VentoyOpenError.failed("macOS handed Isotope no handle for the partition. Try again.")
            case .notReadOnly:
                throw VentoyOpenError.failed("macOS handed Isotope a partition handle that could write, so Isotope closed it unused.")
            case .timedOut:
                throw VentoyOpenError.failed("The administrator prompt was not answered in time, so Isotope stopped waiting. Nothing was read; press Check Ventoy version to try again.")
            }
        }
    }
}

/// A read-only raw descriptor. `pread` only; closed on `close()` or deinit.
final class RawPartitionHandle: VentoyReadOnlyPartition, @unchecked Sendable {
    private let lock = NSLock()
    private var descriptor: Int32

    init(descriptor: Int32) { self.descriptor = descriptor }
    deinit { close() }

    func read(offset: UInt64, length: Int) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard descriptor >= 0, length > 0, length <= 4 << 20, offset <= UInt64(Int64.max) else { return nil }
        var buffer = [UInt8](repeating: 0, count: length)
        var done = 0
        while done < length {
            let count = buffer.withUnsafeMutableBytes {
                pread(descriptor, $0.baseAddress! + done, length - done, off_t(offset) + off_t(done))
            }
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if count == 0 { return nil }     // end of the device before `length`
            done += count
        }
        return Data(buffer)
    }

    /// True once `close()` has run.
    var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return descriptor < 0
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        guard descriptor >= 0 else { return }
        Darwin.close(descriptor)
        descriptor = -1
    }
}

// MARK: - The reader

struct VentoyVersionReader: VentoyVersionProbing {
    /// Never more than this is read from the device in total: the boot sector,
    /// a few FAT blocks, the root and `grub` directories and the first part of
    /// `grub.cfg` come to about 124 KB of the partition's 32 MB.
    static let maximumBytesRead = 1 << 20
    static let log = Logger(subsystem: "Isotope", category: "VentoyVersion")

    var disks: VentoyDiskInspecting = LiveVentoyDiskInspector()
    var opener: VentoyPartitionOpening = LiveVentoyPartitionOpener()

    func readVersion(volumeURL: URL, expected: VentoyExpectedIdentity,
                     gate: VentoyReadGate) -> VentoyVersionReading {
        // 1. Which partition, and is it the right one?
        guard let before = disks.snapshot(forVolumeAt: volumeURL) else {
            return unknown("Isotope could not describe the drive's disk.")
        }
        guard before.dataVolumeUUID?.uppercased() == expected.volumeUUID.uppercased() else {
            return unknown("The volume is not the one this drive was registered with.")
        }
        if let refusal = VentoyEFIPartitionRule.refusal(for: before.partition) {
            return unknown("Not read: \(refusal).")
        }

        // 2. The store checks this disk's own state and keeps it reserved from
        // here until this function returns, prompt included.
        let held = VentoyHeldDisk(bsdName: before.wholeDisk.bsdName, hardwareID: before.wholeDisk.hardwareID,
                                  sizeBytes: before.partition.disk.sizeBytes)
        if let busy = gate.begin(held) { return unknown(busy) }

        // 3. Open it read-only: the one administrator prompt. The descriptor is
        // closed as soon as the bytes are in, whatever happens.
        let partition: VentoyReadOnlyPartition
        do {
            partition = try opener.openReadOnly(partitionBSDName: before.partition.partitionBSDName)
        } catch {
            return unknown(error.localizedDescription)
        }
        defer { partition.close() }

        // The prompt can sit open for minutes: make sure it is still the same drive.
        guard let during = disks.snapshot(forVolumeAt: volumeURL), during.isSameDevice(as: before) else {
            return unknown("The drive changed while Isotope waited for permission. Nothing was read.")
        }

        // 4. Read and parse.
        let size = UInt64(before.partition.sizeBytes)
        let aligned = AlignedBlockReader(sizeBytes: size, maximumBytes: Self.maximumBytesRead) {
            partition.read(offset: $0, length: $1)
        }
        let version = VentoyEFIImage.version(read: { aligned.read(offset: $0, length: $1) }, sizeLimit: size)
        partition.close()
        Self.log.info("read \(aligned.bytesRead) bytes, version \(version?.description ?? "none", privacy: .public)")

        // 5. And again after: a result for a drive that was swapped is not a result.
        guard let after = disks.snapshot(forVolumeAt: volumeURL), after.isSameDevice(as: before) else {
            return unknown("The drive changed while Isotope read it. Nothing was kept.")
        }
        guard let version else {
            return unknown("The VTOYEFI partition did not hold a Ventoy version Isotope could read.")
        }
        return .known(version)
    }

    private func unknown(_ reason: String) -> VentoyVersionReading { .unknown(reason) }
}

/// The disabled reader used under XCTest: reading a real device is never
/// something a test host should do by accident.
struct DisabledVentoyVersionReader: VentoyVersionProbing {
    func readVersion(volumeURL: URL, expected: VentoyExpectedIdentity, gate: VentoyReadGate) -> VentoyVersionReading {
        .unknown("Reading the Ventoy version is disabled in this run.")
    }
}

// MARK: - DiskArbitration

struct LiveVentoyDiskInspector: VentoyDiskInspecting {
    func snapshot(forVolumeAt url: URL) -> VentoyDiskSnapshot? {
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let data = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL),
              let dataName = DADiskGetBSDName(data),
              let dataDescription = DADiskCopyDescription(data) as? [String: Any],
              let whole = DADiskCopyWholeDisk(data),
              let wholeName = DADiskGetBSDName(whole),
              let wholeDescription = DADiskCopyDescription(whole) as? [String: Any]
        else { return nil }
        let wholeBSDName = String(cString: wholeName)
        let partitionName = "\(wholeBSDName)s2"
        guard let partition = DADiskCreateFromBSDName(kCFAllocatorDefault, session, partitionName),
              let description = DADiskCopyDescription(partition) as? [String: Any],
              let parent = DADiskCopyWholeDisk(partition),
              let parentName = DADiskGetBSDName(parent)
        else { return nil }
        let device = DeviceEnumerator.makeDevice(
            bsdName: wholeBSDName, description: wholeDescription, hardwareID: nil,
            bootDiskNames: DeviceEnumerator.bootDiskNames(session: session), volumes: [])
        let size = (description[kDADiskDescriptionMediaSizeKey as String] as? NSNumber)?.int64Value ?? 0
        let content = description[kDADiskDescriptionMediaContentKey as String] as? String
        let volumeName = description[kDADiskDescriptionVolumeNameKey as String] as? String
        let identity = VentoyDiskIdentity(
            bsdName: wholeBSDName,
            mediaUUID: Self.uuidString(wholeDescription[kDADiskDescriptionMediaUUIDKey as String]),
            mediaPath: wholeDescription[kDADiskDescriptionMediaPathKey as String] as? String,
            devicePath: wholeDescription[kDADiskDescriptionDevicePathKey as String] as? String,
            hardwareID: DeviceEnumerator.hardwareID(bsdName: wholeBSDName))
        return VentoyDiskSnapshot(
            dataPartitionBSDName: String(cString: dataName),
            dataVolumeUUID: Self.uuidString(dataDescription[kDADiskDescriptionVolumeUUIDKey as String]),
            wholeDisk: identity,
            partition: VentoyEFIPartitionCandidate(
                dataWholeDisk: wholeBSDName, partitionBSDName: partitionName,
                partitionWholeDisk: String(cString: parentName), sizeBytes: size, content: content,
                disk: device.gateDescription(),
                dataPartitionBSDName: String(cString: dataName), volumeName: volumeName))
    }

    /// DiskArbitration hands UUIDs back as `CFUUID`.
    static func uuidString(_ value: Any?) -> String? {
        guard let value else { return nil }
        let object = value as CFTypeRef
        guard CFGetTypeID(object) == CFUUIDGetTypeID() else { return nil }
        let uuid = unsafeBitCast(object, to: CFUUID.self)
        return CFUUIDCreateString(kCFAllocatorDefault, uuid) as String?
    }
}
