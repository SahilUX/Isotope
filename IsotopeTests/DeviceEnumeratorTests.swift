import DiskArbitration
import IsotopeCore
import XCTest
@testable import Isotope

/// The separable half of `DeviceEnumerator`: turning a DiskArbitration
/// description into a `FlashDevice`, and deriving whole-disk names from device
/// nodes. No device is touched, and nothing here enumerates real hardware.
final class DeviceEnumeratorTests: XCTestCase {
    // MARK: - Device nodes

    func testWholeDiskNameFromEveryShapeOfDeviceNode() {
        let cases: [(String, String?)] = [
            ("/dev/disk4", "disk4"),
            ("/dev/disk4s1", "disk4"),
            ("/dev/rdisk4s1s2", "disk4"),      // APFS synthesised volume
            ("disk12s3", "disk12"),
            ("/dev/disk0s2", "disk0"),
            ("map -hosts", nil),               // network mount
            ("/dev/diskX", nil),
            ("", nil),
        ]
        for (node, expected) in cases {
            XCTAssertEqual(DeviceEnumerator.wholeDiskName(forDeviceNode: node), expected, node)
        }
    }

    func testRawDevicePathIsTheCharacterDevice() {
        XCTAssertEqual(DeviceEnumerator.rawDevicePath(bsdName: "disk4"), "/dev/rdisk4")
        // Idempotent if a caller ever passes the raw name already.
        XCTAssertEqual(DeviceEnumerator.rawDevicePath(bsdName: "rdisk4"), "/dev/rdisk4")
    }

    func testDisplayNameFallsBackWhenVendorAndModelAreBlank() {
        XCTAssertEqual(DeviceEnumerator.displayName(vendor: " SanDisk ", model: "Cruzer Blade ",
                                                    bsdName: "disk4"),
                       "SanDisk Cruzer Blade")
        XCTAssertEqual(DeviceEnumerator.displayName(vendor: nil, model: "Ultra", bsdName: "disk4"),
                       "Ultra")
        XCTAssertEqual(DeviceEnumerator.displayName(vendor: "  ", model: nil, bsdName: "disk4"),
                       "disk4")
    }

    func testVolumesAreGroupedByTheirWholeDisk() {
        let volumes = [
            DeviceEnumerator.MountedVolume(name: "Macintosh HD", uuid: "A", deviceNode: "/dev/disk3s1s1"),
            DeviceEnumerator.MountedVolume(name: "VENTOY", uuid: "B", deviceNode: "/dev/disk4s1"),
            DeviceEnumerator.MountedVolume(name: "VTOYEFI", uuid: "C", deviceNode: "/dev/disk4s2"),
            DeviceEnumerator.MountedVolume(name: "Server", uuid: nil, deviceNode: "//nas/share"),
        ]
        let grouped = DeviceEnumerator.groupByWholeDisk(volumes)
        XCTAssertEqual(grouped["disk4"]?.compactMap(\.name), ["VENTOY", "VTOYEFI"])
        XCTAssertEqual(grouped["disk3"]?.count, 1)
        XCTAssertNil(grouped[""])                       // the network mount is dropped
    }

    // MARK: - Description → FlashDevice

    private func description(internalDevice: Bool = false, removable: Bool = true,
                             ejectable: Bool = false, protocolName: String = "USB",
                             whole: Bool = true, size: Int64 = 32 << 30) -> [String: Any] {
        [
            kDADiskDescriptionDeviceVendorKey as String: "SanDisk ",
            kDADiskDescriptionDeviceModelKey as String: "Cruzer Blade",
            kDADiskDescriptionDeviceInternalKey as String: internalDevice,
            kDADiskDescriptionMediaRemovableKey as String: removable,
            kDADiskDescriptionMediaEjectableKey as String: ejectable,
            kDADiskDescriptionDeviceProtocolKey as String: protocolName,
            kDADiskDescriptionMediaWholeKey as String: whole,
            kDADiskDescriptionMediaSizeKey as String: NSNumber(value: size),
        ]
    }

    func testAnExternalUSBStickBecomesAnEligibleDevice() {
        let device = DeviceEnumerator.makeDevice(
            bsdName: "disk4", description: description(),
            hardwareID: HardwareID(vendorID: 0x0781, productID: 0x5583, serialNumber: "S1"),
            bootDiskNames: ["disk3"],
            volumes: [DeviceEnumerator.MountedVolume(name: "UNTITLED", uuid: "VOL-1",
                                                     deviceNode: "/dev/disk4s1")])

        XCTAssertEqual(device.displayName, "SanDisk Cruzer Blade")
        XCTAssertEqual(device.sizeBytes, 32 << 30)
        XCTAssertTrue(device.isExternal)
        XCTAssertTrue(device.isUSB)
        XCTAssertTrue(device.isRemovableOrEjectable)
        XCTAssertFalse(device.isBootDisk)
        XCTAssertEqual(device.volumeNames, ["UNTITLED"])
        XCTAssertEqual(device.volumeUUIDs, ["VOL-1"])
        XCTAssertEqual(device.blockDevicePath, "/dev/disk4")
        XCTAssertEqual(device.rawDevicePath, "/dev/rdisk4")
        XCTAssertTrue(device.isEligibleForRegistration)
    }

    /// PRD F74: the mounted labels travel into the gate description, so the
    /// flash-time re-check sees the Ventoy layout a fresh enumeration finds.
    func testAVentoyStickIsListedButItsGateDescriptionRefusesAWrite() {
        let device = DeviceEnumerator.makeDevice(
            bsdName: "disk4", description: description(),
            hardwareID: HardwareID(vendorID: 0x0781, productID: 0x5583, serialNumber: "S1"),
            bootDiskNames: ["disk3"],
            volumes: [DeviceEnumerator.MountedVolume(name: "Ventoy", uuid: "VOL-1", deviceNode: "/dev/disk4s1"),
                      DeviceEnumerator.MountedVolume(name: "VTOYEFI", uuid: "VOL-2", deviceNode: "/dev/disk4s2")])

        XCTAssertTrue(device.isEligibleForRegistration)
        XCTAssertEqual(device.gateDescription().volumeLabels, ["Ventoy", "VTOYEFI"])
        XCTAssertEqual(FlashSafetyGate.evaluate(device: device.gateDescription(), isoSizeBytes: nil),
                       .ventoyLayout(deviceName: "SanDisk Cruzer Blade"))
    }

    /// PRD F74. What `DADiskCopyDescription` actually returned for a Ventoy-shaped
    /// MBR image attached with `-nomount` (measured): the FAT data slice is
    /// named, the 0xEF slice has no name, no kind and `Mountable` false.
    private func ventoyShapedSlices() -> [(bsdName: String, base: Int64?, description: [String: Any]?)] {
        let device: Int64 = 32 << 30
        return [(bsdName: "disk4s1", base: 1 << 20,
                 description: [kDADiskDescriptionVolumeNameKey as String: "Ventoy",
                               kDADiskDescriptionMediaContentKey as String: "Windows_FAT_32",
                               kDADiskDescriptionMediaSizeKey as String: NSNumber(value: device - (33 << 20))]),
                (bsdName: "disk4s2", base: device - (32 << 20),
                 description: [kDADiskDescriptionMediaContentKey as String: "0xEF",
                               kDADiskDescriptionMediaSizeKey as String: NSNumber(value: Int64(32 << 20))])]
    }

    func testThePartitionScanReadsTypesAndSizesAndNamesWhatIsNamed() {
        let scan = DeviceEnumerator.partitionScan(wholeDisk: "disk4", slices: ventoyShapedSlices())
        XCTAssertTrue(scan.complete)
        XCTAssertEqual(scan.labels, ["Ventoy"])
        XCTAssertEqual(scan.partitions, [
            PartitionInfo(index: 1, sizeBytes: (32 << 30) - (33 << 20), contentType: "Windows_FAT_32",
                          volumeName: "Ventoy", startBytes: 1 << 20),
            PartitionInfo(index: 2, sizeBytes: 32 << 20, contentType: "0xEF", volumeName: nil,
                          startBytes: (32 << 30) - (32 << 20)),
        ])
        XCTAssertTrue(VentoyLayout.looksLikeVentoy(partitions: scan.partitions, deviceSizeBytes: 32 << 30))
    }

    func testAnEFIPartitionWithNoNameIsNotAnIncompleteScan() {
        // Described but unnamed is the normal state of an EFI partition.
        let scan = DeviceEnumerator.partitionScan(wholeDisk: "disk4", slices: ventoyShapedSlices())
        XCTAssertTrue(scan.complete)
    }

    func testAScanFailsClosedWhenAPartitionCannotBeDescribedOrTheListFailed() {
        var slices = ventoyShapedSlices()
        slices[1].description = nil
        let missing = DeviceEnumerator.partitionScan(wholeDisk: "disk4", slices: slices)
        XCTAssertFalse(missing.complete)
        XCTAssertEqual(missing.labels, ["Ventoy"], "what was read is kept")

        XCTAssertFalse(DeviceEnumerator.partitionScan(wholeDisk: "disk4", slices: nil).complete)
        // A partition whose offset could not be read cannot be placed in the layout.
        var noBase = ventoyShapedSlices()
        noBase[1].base = nil
        XCTAssertFalse(DeviceEnumerator.partitionScan(wholeDisk: "disk4", slices: noBase).complete)
        // A disk with no partitions at all is complete: nothing was left unread.
        XCTAssertTrue(DeviceEnumerator.partitionScan(wholeDisk: "disk4", slices: []).complete)
    }

    /// Measured on disk images, `IOServiceGetBusyState` of the whole-disk media is
    /// 1–2 for a few milliseconds while its partitions are probed and published
    /// and 0 afterwards (mounted or not). An idle disk that lists no partitions
    /// is blank whatever scheme it reports (an empty GPT reports its scheme with
    /// no slices and is idle), and that is a complete scan. A busy disk is not.
    func testASettledEmptyDiskIsBlankAndComplete() {
        let blank = DeviceEnumerator.partitionScan(wholeDisk: "disk4", slices: [], wholeDiskBusy: false)
        XCTAssertTrue(blank.complete)
        XCTAssertTrue(blank.partitions.isEmpty)
        XCTAssertTrue(blank.labels.isEmpty)
    }

    func testABusyDiskIsIncompleteWhateverItHasListedSoFar() {
        XCTAssertFalse(DeviceEnumerator.partitionScan(wholeDisk: "disk4", slices: [], wholeDiskBusy: true).complete)
        // Only the data slice has appeared; the EFI slice is still being published.
        let first = Array(ventoyShapedSlices().prefix(1))
        let partial = DeviceEnumerator.partitionScan(wholeDisk: "disk4", slices: first, wholeDiskBusy: true)
        XCTAssertFalse(partial.complete)
        XCTAssertEqual(partial.labels, ["Ventoy"], "what was read is kept")
        // Once idle, the same slices are a complete scan (of a non-Ventoy layout by structure).
        let settled = DeviceEnumerator.partitionScan(wholeDisk: "disk4", slices: first, wholeDiskBusy: false)
        XCTAssertTrue(settled.complete)
        XCTAssertFalse(VentoyLayout.looksLikeVentoy(partitions: settled.partitions, deviceSizeBytes: 32 << 30))
    }

    // MARK: - Busy state on both sides of the listing (PRD F74)

    private typealias Media = DeviceEnumerator.WholeDiskMedia

    private func busy(in snapshot: (disks: [(bsdName: String, busy: Bool, registryID: UInt64)], slices: [(bsdName: String, base: Int64?)]?),
                      _ name: String = "disk4") -> Bool? {
        snapshot.disks.first { $0.bsdName == name }?.busy
    }

    func testADiskThatStaysIdleAndTheSameIsSettled() {
        let media = [Media(bsdName: "disk4", busy: false, registryID: 7)]
        let snapshot = DeviceEnumerator.settledSnapshot(listMedia: { media }, listSlices: { [("disk4s1", 0)] })
        XCTAssertEqual(busy(in: snapshot), false)
        XCTAssertEqual(snapshot.disks.map(\.registryID), [7])
        XCTAssertEqual(snapshot.slices?.count, 1)
    }

    /// A slice published between the two reads: the listing was taken first, so it
    /// is stale, and only a busy state read *after* it can say so.
    func testAPublicationBetweenTheReadsMakesTheDiskBusy() {
        var state = Media(bsdName: "disk4", busy: false, registryID: 7)
        let snapshot = DeviceEnumerator.settledSnapshot(
            listMedia: { [state] },
            listSlices: {
                let listed: [(bsdName: String, base: Int64?)] = [("disk4s1", 0)]
                state.busy = true            // the EFI slice is being published right now
                return listed
            })
        XCTAssertEqual(busy(in: snapshot), true)
        // And the scan that follows is incomplete, whatever the listing holds.
        XCTAssertFalse(DeviceEnumerator.partitionScan(wholeDisk: "disk4", slices: [],
                                                      wholeDiskBusy: busy(in: snapshot) ?? true).complete)
    }

    func testADiskThatWasBusyBeforeTheListingIsBusy() {
        var state = Media(bsdName: "disk4", busy: true, registryID: 7)
        let snapshot = DeviceEnumerator.settledSnapshot(
            listMedia: { [state] }, listSlices: { state.busy = false; return [] })
        XCTAssertEqual(busy(in: snapshot), true)
    }

    func testADiskThatAppearedDuringTheListingIsBusy() {
        var present = false
        let snapshot = DeviceEnumerator.settledSnapshot(
            listMedia: { present ? [Media(bsdName: "disk4", busy: false, registryID: 7)] : [] },
            listSlices: { present = true; return [] })
        XCTAssertEqual(busy(in: snapshot), true)
    }

    func testADifferentMediaBehindTheSameNameIsNotSettled() {
        var registryID: UInt64 = 7
        let snapshot = DeviceEnumerator.settledSnapshot(
            listMedia: { [Media(bsdName: "disk4", busy: false, registryID: registryID)] },
            listSlices: { registryID = 8; return [] })
        XCTAssertEqual(busy(in: snapshot), true)
    }

    func testEachDiskIsJudgedOnItsOwn() {
        var other = Media(bsdName: "disk9", busy: false, registryID: 9)
        let snapshot = DeviceEnumerator.settledSnapshot(
            listMedia: { [Media(bsdName: "disk4", busy: false, registryID: 7), other] },
            listSlices: { other.busy = true; return [] })
        XCTAssertEqual(busy(in: snapshot, "disk4"), false)
        XCTAssertEqual(busy(in: snapshot, "disk9"), true)
    }

    func testASliceMissingAnyFieldKeepsTheScanIncomplete() {
        for missing in [kDADiskDescriptionMediaSizeKey, kDADiskDescriptionMediaContentKey] {
            var slices = ventoyShapedSlices()
            slices[1].description?.removeValue(forKey: missing as String)
            XCTAssertFalse(DeviceEnumerator.partitionScan(wholeDisk: "disk4", slices: slices).complete,
                           "\(missing)")
        }
    }

    private func whole(_ name: String) -> [String: Any] {
        [kDADiskDescriptionVolumeNameKey as String: name,
         kDADiskDescriptionMediaContentKey as String: "Windows_FAT_32",
         kDADiskDescriptionMediaSizeKey as String: NSNumber(value: Int64(1 << 20))]
    }

    func testAScanOnlyCountsTheDisksOwnSlices() {
        let slices: [(bsdName: String, base: Int64?, description: [String: Any]?)] = [
            (bsdName: "disk40s1", base: 0, description: [kDADiskDescriptionVolumeNameKey as String: "OTHER"]),
            (bsdName: "disk5s1", base: 0, description: nil),
            (bsdName: "disk4", base: 0, description: [kDADiskDescriptionVolumeNameKey as String: "whole"]),
            (bsdName: "disk4s1s2", base: 0, description: whole("nested")),
            (bsdName: "disk4s3", base: 4096, description: whole("Mine")),
        ]
        let scan = DeviceEnumerator.partitionScan(wholeDisk: "disk4", slices: slices)
        XCTAssertTrue(scan.complete)
        XCTAssertEqual(scan.labels, ["nested", "Mine"])
        XCTAssertEqual(scan.partitions.map(\.index), [3])
    }

    func testSliceIndex() {
        XCTAssertEqual(DeviceEnumerator.sliceIndex(of: "disk4s2"), 2)
        XCTAssertEqual(DeviceEnumerator.sliceIndex(of: "rdisk12s10"), 10)
        XCTAssertNil(DeviceEnumerator.sliceIndex(of: "disk4"))
        XCTAssertNil(DeviceEnumerator.sliceIndex(of: "disk4s1s2"))
        XCTAssertNil(DeviceEnumerator.sliceIndex(of: "disk4s"))
        XCTAssertNil(DeviceEnumerator.sliceIndex(of: "volume"))
    }

    func testOnlyDevicesThatPassTheCheapGatesAreScanned() {
        func device(_ mutate: (inout FlashDevice) -> Void) -> FlashDevice {
            var base = DeviceEnumerator.makeDevice(bsdName: "disk4", description: description(),
                                                   hardwareID: nil, bootDiskNames: [], volumes: [])
            mutate(&base)
            return base
        }
        XCTAssertTrue(device { _ in }.qualifiesForPartitionScan)
        XCTAssertFalse(device { $0.isBootDisk = true }.qualifiesForPartitionScan)
        XCTAssertFalse(device { $0.isExternal = false }.qualifiesForPartitionScan)
        XCTAssertFalse(device { $0.isUSB = false }.qualifiesForPartitionScan)
        XCTAssertFalse(device { $0.isRemovableOrEjectable = false }.qualifiesForPartitionScan)
        XCTAssertFalse(device { $0.isWholeDisk = false }.qualifiesForPartitionScan)
    }

    func testAnUnreadableScanReachesTheGateAsARetryRefusal() {
        let device = DeviceEnumerator.makeDevice(
            bsdName: "disk4", description: description(), hardwareID: nil, bootDiskNames: [],
            volumes: [], partitionsReadable: false)
        XCTAssertTrue(device.isEligibleForRegistration)
        XCTAssertEqual(FlashSafetyGate.evaluate(device: device.gateDescription(), isoSizeBytes: nil),
                       .partitionsUnreadable(deviceName: "SanDisk Cruzer Blade"))
    }

    func testAnUnmountedVentoyStickIsRefusedByItsGateDescription() {
        let device = DeviceEnumerator.makeDevice(
            bsdName: "disk4", description: description(),
            hardwareID: HardwareID(vendorID: 0x0781, productID: 0x5583, serialNumber: "S1"),
            bootDiskNames: ["disk3"], volumes: [],
            partitionLabels: ["Ventoy", "VTOYEFI"])

        XCTAssertTrue(device.volumeNames.isEmpty)
        XCTAssertEqual(device.allVolumeLabels, ["Ventoy", "VTOYEFI"])
        XCTAssertEqual(FlashSafetyGate.evaluate(device: device.gateDescription(), isoSizeBytes: nil),
                       .ventoyLayout(deviceName: "SanDisk Cruzer Blade"))
    }

    /// The case the measurements make likely on a real stick: no EFI name, the
    /// data volume renamed, only the layout gives it away.
    func testARenamedVentoyStickIsRecognisedByItsLayoutAlone() {
        var slices = ventoyShapedSlices()
        slices[0].description?[kDADiskDescriptionVolumeNameKey as String] = "MyISOs"
        let scan = DeviceEnumerator.partitionScan(wholeDisk: "disk4", slices: slices)
        let device = DeviceEnumerator.makeDevice(
            bsdName: "disk4", description: description(), hardwareID: nil, bootDiskNames: [], volumes: [],
            partitionLabels: scan.labels, partitions: scan.partitions, partitionsReadable: scan.complete)
        XCTAssertFalse(VentoyLayout.looksLikeVentoy(volumeLabels: device.allVolumeLabels))
        XCTAssertTrue(device.looksLikeVentoy)
        XCTAssertEqual(FlashSafetyGate.evaluate(device: device.gateDescription(), isoSizeBytes: nil),
                       .ventoyLayout(deviceName: "SanDisk Cruzer Blade"))
    }

    func testMountedAndUnmountedLabelsAreListedOnce() {
        var device = DeviceEnumerator.makeDevice(
            bsdName: "disk4", description: description(), hardwareID: nil, bootDiskNames: [],
            volumes: [DeviceEnumerator.MountedVolume(name: "Ventoy", uuid: "V", deviceNode: "/dev/disk4s1")],
            partitionLabels: ["Ventoy", "VTOYEFI"])
        XCTAssertEqual(device.allVolumeLabels, ["Ventoy", "VTOYEFI"])
        device.partitionLabels = []
        XCTAssertEqual(device.allVolumeLabels, ["Ventoy"])
    }

    /// PRD F91: macOS booted from an APFS container (disk5) on a USB SSD (disk4).
    func testAMacBootedFromAUSBDiskRefusesThatDisk() {
        let storedOn: (String) -> Set<String>? = { $0 == "disk5" ? ["disk5", "disk4"] : [$0] }
        let boot = DeviceEnumerator.bootDiskNames(of: [["disk5"], ["disk5"]], storedOn: storedOn)
        XCTAssertEqual(boot, ["disk4", "disk5"])
        func usb(_ name: String, boot: Set<String>?) -> FlashDevice {
            DeviceEnumerator.makeDevice(bsdName: name, description: description(), hardwareID: nil,
                                        bootDiskNames: boot, volumes: [])
        }
        XCTAssertFalse(usb("disk4", boot: boot).isEligibleForRegistration)
        XCTAssertNil(FlashSafetyGate.evaluate(device: usb("disk6", boot: boot).gateDescription(), isoSizeBytes: nil))
        // It can't tell: no disk is written to.
        for unknown in [DeviceEnumerator.bootDiskNames(of: [["disk5"], []], storedOn: storedOn),
                        DeviceEnumerator.bootDiskNames(of: [["disk5"]], storedOn: { _ in nil })] {
            XCTAssertNil(unknown)
            XCTAssertEqual(FlashSafetyGate.evaluate(device: usb("disk6", boot: unknown).gateDescription(),
                                                    isoSizeBytes: nil),
                           .bootDiskUnknown(deviceName: "SanDisk Cruzer Blade"))
        }
    }

    func testAContainersOwnDiskIsNotADevice() {
        func device(_ name: String, storedOn: Set<String>?) -> FlashDevice {
            DeviceEnumerator.makeDevice(bsdName: name, description: description(), hardwareID: nil,
                                        bootDiskNames: [], volumes: [], storedOn: storedOn)
        }
        XCTAssertFalse(device("disk5", storedOn: ["disk5", "disk4"]).isEligibleForRegistration)
        XCTAssertTrue(device("disk4", storedOn: ["disk4"]).isEligibleForRegistration)
        XCTAssertTrue(device("disk4", storedOn: nil).isEligibleForRegistration)
    }

    func testAVolumeInAContainerIsListedOnTheDiskThatStoresIt() {
        let volume = DeviceEnumerator.MountedVolume(name: "Backup", uuid: "B", deviceNode: "/dev/disk5s1")
        let groups = DeviceEnumerator.groupByWholeDisk([volume]) { $0 == "disk5" ? ["disk5", "disk4"] : nil }
        XCTAssertEqual(groups, ["disk4": [volume], "disk5": [volume]])
        XCTAssertEqual(DeviceEnumerator.groupByWholeDisk([volume]) { _ in nil }, ["disk5": [volume]])
    }

    func testTheBootDiskAndInternalDisksAreNeverEligible() {
        let boot = DeviceEnumerator.makeDevice(bsdName: "disk3", description: description(),
                                               hardwareID: nil, bootDiskNames: ["disk3"], volumes: [])
        XCTAssertTrue(boot.isBootDisk)
        XCTAssertFalse(boot.isEligibleForRegistration)

        let internalDisk = DeviceEnumerator.makeDevice(
            bsdName: "disk0", description: description(internalDevice: true, removable: false),
            hardwareID: nil, bootDiskNames: [], volumes: [])
        XCTAssertFalse(internalDisk.isExternal)
        XCTAssertFalse(internalDisk.isEligibleForRegistration)
    }

    func testNonUSBAndNonWholeMediaAreNotEligible() {
        let thunderbolt = DeviceEnumerator.makeDevice(
            bsdName: "disk5", description: description(protocolName: "Thunderbolt"),
            hardwareID: nil, bootDiskNames: [], volumes: [])
        XCTAssertFalse(thunderbolt.isUSB)
        XCTAssertFalse(thunderbolt.isEligibleForRegistration)

        let slice = DeviceEnumerator.makeDevice(bsdName: "disk4s1",
                                                description: description(whole: false),
                                                hardwareID: nil, bootDiskNames: [], volumes: [])
        XCTAssertFalse(slice.isWholeDisk)
        XCTAssertFalse(slice.isEligibleForRegistration)
    }

    /// A missing key must never be read as "external and removable": the
    /// defaults have to fail closed.
    func testMissingKeysFailClosed() {
        let device = DeviceEnumerator.makeDevice(bsdName: "disk4", description: [:],
                                                 hardwareID: nil, bootDiskNames: [], volumes: [])
        XCTAssertFalse(device.isExternal)
        XCTAssertFalse(device.isRemovableOrEjectable)
        XCTAssertFalse(device.isUSB)
        XCTAssertFalse(device.isWholeDisk)
        XCTAssertEqual(device.sizeBytes, 0)
        XCTAssertEqual(device.displayName, "disk4")
        XCTAssertFalse(device.isEligibleForRegistration)
    }

    // MARK: - Matching a registration (PRD F27)

    func testDeviceMatchingUsesHardwareIdentityNotBSDName() {
        let drive = ManagedDrive(volumeUUID: "", displayName: "Stick", bookmark: Data(),
                                 capacityBytes: 32 << 30, kind: .flashed,
                                 hardwareID: HardwareID(vendorID: 1, productID: 2, serialNumber: "S1"),
                                 lastBSDName: "disk4")
        func candidate(bsdName: String, serial: String?, size: Int64 = 32 << 30) -> FlashDevice {
            FlashDevice(bsdName: bsdName, displayName: "Stick", sizeBytes: size, isWholeDisk: true,
                        isExternal: true, isRemovableOrEjectable: true, isUSB: true, isBootDisk: false,
                        hardwareID: HardwareID(vendorID: 1, productID: 2, serialNumber: serial),
                        volumeNames: [], volumeUUIDs: [])
        }
        // Same stick, different port → different BSD name, still a match.
        XCTAssertEqual(DeviceEnumerator.device(matching: drive,
                                               in: [candidate(bsdName: "disk9", serial: "S1")])?.bsdName,
                       "disk9")
        XCTAssertNil(DeviceEnumerator.device(matching: drive,
                                             in: [candidate(bsdName: "disk4", serial: "S2")]))
        // Weak identity (no serial on the candidate): capacity decides.
        XCTAssertNotNil(DeviceEnumerator.device(matching: drive,
                                                in: [candidate(bsdName: "disk4", serial: nil)]))
        XCTAssertNil(DeviceEnumerator.device(matching: drive,
                                             in: [candidate(bsdName: "disk4", serial: nil,
                                                            size: 64 << 30)]))
    }

    /// The boot volume must resolve to a real whole disk on this machine — a
    /// read-only sanity check on the one piece that cannot be faked.
    func testBootVolumeResolvesToAWholeDiskOnThisMachine() throws {
        let node = try XCTUnwrap(DeviceEnumerator.deviceNode(forVolumeAt: URL(fileURLWithPath: "/")))
        XCTAssertTrue(node.hasPrefix("/dev/disk"), node)
        let whole = try XCTUnwrap(DeviceEnumerator.wholeDiskName(forDeviceNode: node))
        let session = try XCTUnwrap(DASessionCreate(kCFAllocatorDefault))
        let boot = try XCTUnwrap(DeviceEnumerator.bootDiskNames(session: session),
                                 "the registry walk did not reach the hardware, so every flash would be refused")
        XCTAssertTrue(boot.contains(whole))
        // macOS starts from an APFS container, which is stored on another disk.
        XCTAssertGreaterThan(boot.count, 1, "\(boot)")
    }
}
