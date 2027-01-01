// Shows what macOS does with the partial file of a cancelled download, which
// Isotope relies on (PRD F89) and no offline test can prove. Run it on a Mac:
//
//   swiftc -parse-as-library Scripts/check-cancelled-download.swift \
//     IsotopeCore/Sources/IsotopeCore/ResumeData.swift -o "$TMPDIR/check-cancelled-download"
//   "$TMPDIR/check-cancelled-download" <https URL of an ISO>
//
// It downloads at least 20 MB three times and deletes nothing itself. Expected:
//   1. "read" names a file, and "in the temporary folder" is true.
//   2. After "discard", a task made from the resume data and cancelled, the file
//      is still there (macOS 27). So a download whose resume data Isotope can't
//      read leaves its file until macOS clears the temporary folder.
//   3. After "plain cancel" the file is still there too (macOS 27).
//   If 2 or 3 leaves nothing on a later macOS, Isotope could use it.
//
// Then with the installed app, during a large download and no other one running:
//   ls -lR "$TMPDIR" | grep CFNetworkDownload_
//   Cancel: the new file is gone. Pause, or quit and reopen: it stays, and Resume
//   carries on. Discard Download in Activity: it is gone.
import Foundation

private final class Delegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let enough = DispatchSemaphore(value: 0)
    let ended = DispatchSemaphore(value: 0)

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData written: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > 20 << 20 { enough.signal() }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        print("The file is too small for this check: it finished.")
        exit(1)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        ended.signal()
    }
}

@main
private struct CheckCancelledDownload {
    static let folder = FileManager.default.temporaryDirectory

    static func partialFiles() -> Set<String> {
        let names = FileManager.default.enumerator(atPath: folder.path)?.compactMap { $0 as? String } ?? []
        return Set(names.filter { ($0 as NSString).lastPathComponent.hasPrefix("CFNetworkDownload_") })
    }

    /// Starts a download and returns it with the partial files that came with it.
    static func start(_ url: URL) -> (URLSession, URLSessionDownloadTask, Delegate, Set<String>) {
        let before = partialFiles(), delegate = Delegate()
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        let task = session.downloadTask(with: url)
        task.resume()
        guard delegate.enough.wait(timeout: .now() + 300) == .success else {
            print("No 20 MB within five minutes.")
            exit(1)
        }
        return (session, task, delegate, partialFiles().subtracting(before))
    }

    static func remaining(of files: Set<String>) -> [String] {
        Thread.sleep(forTimeInterval: 5)
        return partialFiles().intersection(files).sorted()
    }

    static func main() {
        guard CommandLine.arguments.count == 2, let url = URL(string: CommandLine.arguments[1]) else {
            print("usage: check-cancelled-download <https URL of an ISO>")
            exit(2)
        }
        print("temporary folder:", folder.path)

        let (_, plain, plainDelegate, plainFiles) = start(url)
        plain.cancel()
        plainDelegate.ended.wait()
        print("plain cancel: made \(plainFiles.sorted()), left \(remaining(of: plainFiles))")

        for discards in [false, true] {
            let (session, task, delegate, files) = start(url)
            let answered = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var resumeData: Data?
            task.cancel { data in
                resumeData = data
                answered.signal()
            }
            answered.wait()
            delegate.ended.wait()
            guard let resumeData else {
                print("no resume data: this server can't resume, try another URL")
                exit(1)
            }
            guard discards else {
                let name = ResumeData.partialFileName(in: resumeData)
                let isThere = name.map { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }
                print("resume data: made \(files.sorted()), read \(name ?? "nothing"),",
                      "in the temporary folder: \(isThere ?? false), left \(remaining(of: files))")
                continue
            }
            session.downloadTask(withResumeData: resumeData).cancel()
            print("discard: made \(files.sorted()), left \(remaining(of: files))")
        }
        print("Files listed as left are safe to delete by hand.")
    }
}
