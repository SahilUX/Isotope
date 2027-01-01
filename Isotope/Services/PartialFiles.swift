import Foundation
import IsotopeCore

/// Deletes the partial file that `URLSession` keeps in the temporary folder for
/// resume data nobody will use.
///
/// That folder is shared with other programs of the same user, so a file goes
/// only if resume data of this app names it.
struct PartialFiles: Sendable {
    var folder: URL = FileManager.default.temporaryDirectory

    /// False when the resume data names no file, or it isn't a regular file in
    /// the folder.
    @discardableResult
    func remove(namedIn resumeData: Data) -> Bool {
        guard let name = ResumeData.partialFileName(in: resumeData) else { return false }
        return Self.removeRegularFile(folder.appendingPathComponent(name)) != nil
    }

    /// Whether the file is certainly gone, as after macOS has cleared the folder.
    /// False when the resume data names no file.
    func isMissing(namedIn resumeData: Data) -> Bool {
        guard let name = ResumeData.partialFileName(in: resumeData) else { return false }
        return Self.regularFileSize(folder.appendingPathComponent(name)) == nil
    }

    /// For resume data that newer data replaces. Both can be about one file,
    /// which then stays.
    func remove(namedIn older: Data?, replacedBy newer: Data?) {
        guard let older, let newer, let kept = ResumeData.partialFileName(in: newer),
              ResumeData.partialFileName(in: older) != kept else { return }
        remove(namedIn: older)
    }

    /// The size of the file it deleted. Never follows a link, and `unlink` can't
    /// delete a folder that took the file's place after the check.
    static func removeRegularFile(_ url: URL) -> Int64? {
        guard let size = regularFileSize(url), unlink(url.path) == 0 else { return nil }
        return size
    }

    /// Nil for a link, a folder and a file that is not there.
    static func regularFileSize(_ url: URL) -> Int64? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular else { return nil }
        return (attributes[.size] as? NSNumber)?.int64Value ?? 0
    }
}
