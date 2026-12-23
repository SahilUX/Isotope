import Foundation
import XCTest
@testable import IsotopeCore

/// PRD F77: a refused folder says where to allow it; any other failure doesn't.
final class FolderReadFailureTests: XCTestCase {
    private let hint = "System Settings → Privacy & Security → Files and Folders → Isotope → Removable Volumes"

    private func error(_ domain: String, _ code: Int, _ text: String = "Failed.", underlying: Error? = nil) -> NSError {
        var info: [String: Any] = [NSLocalizedDescriptionKey: text]
        if let underlying { info[NSUnderlyingErrorKey] = underlying }
        return NSError(domain: domain, code: code, userInfo: info)
    }

    func testPermissionErrorsSayWhereToAllowIt() {
        let refused = [
            error(NSCocoaErrorDomain, CocoaError.Code.fileReadNoPermission.rawValue),
            error(NSPOSIXErrorDomain, Int(EPERM)),
            error(NSPOSIXErrorDomain, Int(EACCES)),
            error(NSCocoaErrorDomain, CocoaError.Code.fileReadUnknown.rawValue,
                  underlying: error(NSPOSIXErrorDomain, Int(EPERM))),
            error("Wrapper", 1, underlying: error("Wrapper", 2, underlying: error(NSPOSIXErrorDomain, Int(EACCES)))),
        ]
        for failure in refused {
            let message = FolderReadFailure.message(for: failure)
            XCTAssertTrue(message.hasPrefix("The ISO folder could not be read: Failed. Allow Isotope in "), message)
            XCTAssertTrue(message.contains(hint), message)
        }
    }

    func testAMissingFullStopIsAdded() {
        let message = FolderReadFailure.message(for: error(NSPOSIXErrorDomain, Int(EPERM), "Operation not permitted"))
        XCTAssertTrue(message.contains("Operation not permitted. Allow Isotope"), message)
    }

    func testOtherErrorsKeepTheirText() {
        let others = [
            error(NSCocoaErrorDomain, CocoaError.Code.fileReadNoSuchFile.rawValue,
                  underlying: error(NSPOSIXErrorDomain, Int(ENOENT))),
            error(NSPOSIXErrorDomain, Int(EIO)),
            // The numbers of the permission codes, in domains where they mean something else.
            error(NSCocoaErrorDomain, Int(EPERM)),
            error("Other", CocoaError.Code.fileReadNoPermission.rawValue),
        ]
        for failure in others {
            XCTAssertEqual(FolderReadFailure.message(for: failure), "The ISO folder could not be read: Failed.")
        }
    }
}
