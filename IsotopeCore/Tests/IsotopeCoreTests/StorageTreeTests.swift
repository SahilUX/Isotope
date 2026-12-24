import XCTest
@testable import IsotopeCore

/// PRD F91, on made-up registries.
final class StorageTreeTests: XCTestCase {
    private typealias Node = StorageNode<UInt64>

    private func disks(from start: UInt64, in nodes: [Node]) -> Set<String>? {
        let registry = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0) })
        return StorageTree.wholeDisks(from: start) { registry[$0] }
    }

    /// disk5 (APFS container) → its scheme → disk4s2 → partition scheme → disk4 → driver.
    private let external = [
        Node(id: 1, wholeDisk: "disk5", parents: [2]), Node(id: 2, parents: [3]), Node(id: 3, parents: [4]),
        Node(id: 4, parents: [5]), Node(id: 5, wholeDisk: "disk4", parents: [6]), Node(id: 6, isHardware: true),
    ]

    func testAContainerLeadsToTheDiskItIsStoredOn() {
        XCTAssertEqual(disks(from: 1, in: external), ["disk4", "disk5"])
        XCTAssertEqual(disks(from: 5, in: external), ["disk4"])
    }

    func testAContainerOnTwoDisksLeadsToBoth() {
        let fusion = [
            Node(id: 1, wholeDisk: "disk5", parents: [2, 3]),
            Node(id: 2, wholeDisk: "disk0", parents: [4]), Node(id: 3, wholeDisk: "disk4", parents: [5]),
            Node(id: 4, isHardware: true), Node(id: 5, isHardware: true),
        ]
        XCTAssertEqual(disks(from: 1, in: fusion), ["disk0", "disk4", "disk5"])
    }

    func testAPathThatEndsBeforeTheHardwareIsNoAnswer() {
        XCTAssertNil(disks(from: 1, in: Array(external.dropLast())), "an entry that cannot be read")
        XCTAssertNil(disks(from: 1, in: [Node(id: 1, wholeDisk: "disk5")]), "no parent at all")
        XCTAssertNil(disks(from: 1, in: [
            Node(id: 1, wholeDisk: "disk5", parents: [2, 3]),
            Node(id: 2, isHardware: true), Node(id: 3),
        ]), "one of two paths ends early")
    }

    func testARegistryThatLoopsEnds() {
        XCTAssertEqual(disks(from: 1, in: [
            Node(id: 1, wholeDisk: "disk5", parents: [2]), Node(id: 2, parents: [1, 3]), Node(id: 3, isHardware: true),
        ]), ["disk5"])
    }
}
