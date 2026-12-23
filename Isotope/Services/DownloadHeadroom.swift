import Foundation
import IsotopeCore

/// What `UpdateEngine` has to know about the Mac and the servers before it
/// downloads an ISO ahead of its drive's turn (PRD F83). The decision itself is
/// `DownloadAhead`, in IsotopeCore.
struct DownloadHeadroom: Sendable {
    /// Free bytes on the volume that holds the cache; nil when unreadable.
    var freeBytes: @Sendable () -> Int64?
    /// The cache limit; `<= 0` means none.
    var cacheCapacityBytes: @Sendable () async -> Int64
    /// The size of the file at a download URL; nil when the server does not say.
    var remoteSize: @Sendable (URL) async -> Int64?

    /// Room for nothing: one download at a time per drive.
    static let none = DownloadHeadroom(freeBytes: { nil }, cacheCapacityBytes: { 0 },
                                       remoteSize: { _ in nil })

    static let client = URLSessionHTTPClient()

    /// `head` must send a HEAD and nothing else: a server that refuses it may
    /// also ignore a Range header, and would answer a GET with the whole ISO.
    static func live(cache: ISOCache, folder: URL,
                     head: @escaping @Sendable (URL) async throws -> HTTPResponse = {
                         try await client.headOnly(for: $0)
                     }) -> DownloadHeadroom {
        let path = folder.path
        return DownloadHeadroom(
            freeBytes: {
                // A new URL each time, because URL caches the values it has read.
                // The plain capacity rather than "for important usage": that one
                // also counts what macOS could purge, and caches can be purged.
                (try? URL(fileURLWithPath: path)
                    .resourceValues(forKeys: [.volumeAvailableCapacityKey]))?
                    .volumeAvailableCapacity.map(Int64.init)
            },
            cacheCapacityBytes: { await cache.capacityBytes },
            remoteSize: { url in
                guard let response = try? await head(url), response.isSuccess,
                      // A landing page's size says nothing about the ISO's.
                      response.header("Content-Type")?.lowercased().hasPrefix("text/html") != true
                else { return nil }
                return response.resourceSizeBytes
            })
    }
}
