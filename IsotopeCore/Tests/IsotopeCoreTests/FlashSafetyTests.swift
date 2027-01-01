import XCTest
@testable import IsotopeCore

/// PRD F29/F31 safety gates. The whole point of keeping this logic pure is that
/// every refusal can be asserted here, with no device anywhere near the test.
final class FlashSafetyTests: XCTestCase {
    private func device(_ mutate: (inout FlashDeviceDescription) -> Void = { _ in })
        -> FlashDeviceDescription {
        var description = FlashDeviceDescription(bsdName: "disk4", displayName: "SanDisk Cruzer Blade",
                                                 sizeBytes: 32 << 30)
        mutate(&description)
        return description
    }

    func testAWellBehavedExternalUSBStickPasses() {
        XCTAssertNil(FlashSafetyGate.evaluate(device: device(), isoSizeBytes: 4 << 30))
        XCTAssertTrue(FlashSafetyGate.isEligibleForRegistration(device()))
    }

    func testEachGateReportsItsOwnReason() {
        let iso: Int64 = 4 << 30
        let cases: [(name: String, device: FlashDeviceDescription, expected: FlashGateFailure)] = [
            ("boot disk", device { $0.isBootDisk = true },
             .bootDisk(deviceName: "SanDisk Cruzer Blade")),
            ("boot disk unknown", device { $0.isBootDiskKnown = false },
             .bootDiskUnknown(deviceName: "SanDisk Cruzer Blade")),
            ("detached", device { $0.isAttached = false },
             .notAttached(deviceName: "SanDisk Cruzer Blade")),
            ("slice", device { $0.isWholeDisk = false; $0.bsdName = "disk4s1" },
             .notWholeDisk(bsdName: "disk4s1")),
            ("internal", device { $0.isExternal = false },
             .notExternal(deviceName: "SanDisk Cruzer Blade")),
            ("fixed", device { $0.isRemovableOrEjectable = false },
             .notRemovable(deviceName: "SanDisk Cruzer Blade")),
            ("thunderbolt", device { $0.isUSB = false },
             .notUSB(deviceName: "SanDisk Cruzer Blade")),
            ("too small", device { $0.sizeBytes = 2 << 30 },
             .tooSmall(deviceName: "SanDisk Cruzer Blade", deviceBytes: 2 << 30, requiredBytes: iso)),
        ]
        for testCase in cases {
            XCTAssertEqual(FlashSafetyGate.evaluate(device: testCase.device, isoSizeBytes: iso),
                           testCase.expected, testCase.name)
            XCTAssertFalse(testCase.expected.reason.isEmpty, testCase.name)
        }
    }

    /// The boot disk is the mistake that costs a Mac, so it is reported first
    /// even when the device is also detached, internal and too small.
    func testTheBootDiskIsReportedBeforeAnythingElse() {
        let worst = device {
            $0.isBootDisk = true
            $0.isAttached = false
            $0.isExternal = false
            $0.isUSB = false
            $0.sizeBytes = 1
        }
        XCTAssertEqual(FlashSafetyGate.evaluate(device: worst, isoSizeBytes: 4 << 30),
                       .bootDisk(deviceName: "SanDisk Cruzer Blade"))
        XCTAssertFalse(FlashSafetyGate.isEligibleForRegistration(worst))
    }

    /// Listed, so the refusal can give the reason instead of the stick vanishing.
    func testAnUnknownBootDiskHidesNothingAndRefusesEveryWrite() {
        let device = device { $0.isBootDiskKnown = false }
        XCTAssertTrue(FlashSafetyGate.isEligibleForRegistration(device))
        XCTAssertNotNil(FlashSafetyGate.evaluate(device: device, isoSizeBytes: nil))
    }

    func testExactlyISOSizedDevicePasses() {
        let exact = device { $0.sizeBytes = 4 << 30 }
        XCTAssertNil(FlashSafetyGate.evaluate(device: exact, isoSizeBytes: 4 << 30))
    }

    /// Registration happens before an image is chosen, so the size gate has to
    /// be skippable without weakening any other gate.
    func testRegistrationEligibilitySkipsOnlyTheSizeGate() {
        let tiny = device { $0.sizeBytes = 1 }
        XCTAssertNil(FlashSafetyGate.evaluate(device: tiny, isoSizeBytes: nil))
        XCTAssertTrue(FlashSafetyGate.isEligibleForRegistration(tiny))
        XCTAssertFalse(FlashSafetyGate.isEligibleForRegistration(device { $0.isBootDisk = true }))
    }

    // MARK: - PRD F74: a Ventoy layout is never flashed

    func testAVentoyLayoutIsRefusedWithItsOwnReason() {
        for labels in [["Ventoy", "VTOYEFI"], ["Ventoy"], ["VTOYEFI"], ["ventoy"]] {
            let ventoy = device { $0.volumeLabels = labels }
            XCTAssertEqual(FlashSafetyGate.evaluate(device: ventoy, isoSizeBytes: 4 << 30),
                           .ventoyLayout(deviceName: "SanDisk Cruzer Blade"), "\(labels)")
            // No size known yet (the registration path): still refused.
            XCTAssertEqual(FlashSafetyGate.evaluate(device: ventoy, isoSizeBytes: nil),
                           .ventoyLayout(deviceName: "SanDisk Cruzer Blade"), "\(labels)")
        }
        XCTAssertTrue(FlashGateFailure.ventoyLayout(deviceName: "X").reason.contains("Ventoy"))
    }

    func testOrdinaryLabelsAndSilenceAreNotAVentoyLayout() {
        for labels in [[], ["UNTITLED"], ["Ubuntu 24.04.4 LTS amd64"], ["3.3.3-37-amd64"],
                       ["Ventoy backup"], ["MyVentoy"]] {
            XCTAssertNil(FlashSafetyGate.evaluate(device: device { $0.volumeLabels = labels },
                                                  isoSizeBytes: 4 << 30), "\(labels)")
        }
    }

    /// The more dangerous mistakes are still reported first.
    func testOtherGatesOutrankTheVentoyLayout() {
        let both = device { $0.isBootDisk = true; $0.volumeLabels = ["Ventoy"] }
        XCTAssertEqual(FlashSafetyGate.evaluate(device: both, isoSizeBytes: nil),
                       .bootDisk(deviceName: "SanDisk Cruzer Blade"))
        let slice = device { $0.isUSB = false; $0.volumeLabels = ["Ventoy"] }
        XCTAssertEqual(FlashSafetyGate.evaluate(device: slice, isoSizeBytes: nil),
                       .notUSB(deviceName: "SanDisk Cruzer Blade"))
    }

    /// A Ventoy stick stays in the device list so a registered flashed drive
    /// that turned into one is still found and explained; only the write is
    /// refused.
    func testAVentoyStickStaysEligibleForTheListButNotForAWrite() {
        let ventoy = device { $0.volumeLabels = ["Ventoy", "VTOYEFI"] }
        XCTAssertTrue(FlashSafetyGate.isEligibleForRegistration(ventoy))
        XCTAssertNotNil(FlashSafetyGate.evaluate(device: ventoy, isoSizeBytes: nil))
        XCTAssertFalse(FlashSafetyGate.isEligibleForRegistration(
            device { $0.isBootDisk = true; $0.volumeLabels = ["Ventoy"] }))
    }

    // MARK: - PRD F74: unreadable partitions fail closed

    func testADeviceWhosePartitionsCouldNotAllBeReadIsRefusedWithARetryReason() {
        let unreadable = device { $0.partitionsReadable = false; $0.volumeLabels = ["UNTITLED"] }
        XCTAssertEqual(FlashSafetyGate.evaluate(device: unreadable, isoSizeBytes: 4 << 30),
                       .partitionsUnreadable(deviceName: "SanDisk Cruzer Blade"))
        XCTAssertTrue(FlashGateFailure.partitionsUnreadable(deviceName: "X").reason.contains("try again"))
        // A Ventoy name that *was* read is the more specific answer.
        let both = device { $0.partitionsReadable = false; $0.volumeLabels = ["VTOYEFI"] }
        XCTAssertEqual(FlashSafetyGate.evaluate(device: both, isoSizeBytes: nil),
                       .ventoyLayout(deviceName: "SanDisk Cruzer Blade"))
        // Stays in the list; only a write is refused.
        XCTAssertTrue(FlashSafetyGate.isEligibleForRegistration(unreadable))
    }

    func testAVentoyShapedPartitionTableIsRefusedEvenWithNoNames() {
        let mib: Int64 = 1024 * 1024
        let size: Int64 = 32 << 30
        let ventoy = device {
            $0.partitions = [PartitionInfo(index: 1, sizeBytes: size - 33 * mib, contentType: "Windows_FAT_32",
                                           startBytes: mib),
                             PartitionInfo(index: 2, sizeBytes: 32 * mib, contentType: "0xEF",
                                           startBytes: size - 32 * mib)]
        }
        XCTAssertTrue(ventoy.volumeLabels.isEmpty)
        XCTAssertEqual(FlashSafetyGate.evaluate(device: ventoy, isoSizeBytes: 4 << 30),
                       .ventoyLayout(deviceName: "SanDisk Cruzer Blade"))
        XCTAssertTrue(FlashSafetyGate.isEligibleForRegistration(ventoy))

        // The same partitions on a device twice the size are an image on a bigger stick.
        var bigger = ventoy
        bigger.sizeBytes = 64 << 30
        XCTAssertNil(FlashSafetyGate.evaluate(device: bigger, isoSizeBytes: 4 << 30))
    }

    func testAnAttachmentIsTheSameOnlyWhenItsNumberIsKnownAndEqual() {
        XCTAssertTrue(FlashDeviceDescription.isSameAttachment(confirmed: 41, now: 41))
        for (confirmed, now) in [(41, 42), (41, 0), (41, nil), (nil, 41), (nil, nil), (0, 0)] as [(UInt64?, UInt64?)] {
            XCTAssertFalse(FlashDeviceDescription.isSameAttachment(confirmed: confirmed, now: now))
        }
    }

    func testALayoutIsTheSameWhateverItsPartitionsAreCalled() {
        let one = device {
            $0.partitions = [PartitionInfo(index: 1, sizeBytes: 31 << 30, contentType: "Windows_NTFS", startBytes: 1 << 20)]
        }
        var other = one
        other.partitions[0].volumeName = "PHOTOS"
        XCTAssertTrue(one.hasSameLayout(as: other))
        other.partitions[0].startBytes = 2 << 20
        XCTAssertFalse(one.hasSameLayout(as: other))
        other.partitions = []
        XCTAssertFalse(one.hasSameLayout(as: other))
    }
}
