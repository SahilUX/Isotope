import Foundation

/// The message for a drive whose ISO folder could not be listed (PRD F77).
public enum FolderReadFailure {
    public static func message(for error: Error) -> String {
        let text = "The ISO folder could not be read: \(error.localizedDescription)"
        guard isPermissionError(error) else { return text }
        return text + (text.hasSuffix(".") ? "" : ".")
            + " Allow Isotope in System Settings → Privacy & Security → Files and Folders → Isotope → Removable Volumes, then press Rescan."
    }

    /// Whether macOS refused access: the error itself, or one it wraps.
    public static func isPermissionError(_ error: Error) -> Bool {
        var current: NSError? = error as NSError
        // An error can wrap itself; real chains are two or three deep.
        for _ in 0..<8 {
            guard let found = current else { return false }
            switch found.domain {
            case NSCocoaErrorDomain where found.code == CocoaError.Code.fileReadNoPermission.rawValue: return true
            case NSPOSIXErrorDomain where found.code == Int(EPERM) || found.code == Int(EACCES): return true
            default: current = found.userInfo[NSUnderlyingErrorKey] as? NSError
            }
        }
        return false
    }
}
