import CloudStorage
import Foundation
import TorrentEngine

/// A cloud folder's files can be read again: for seeding from the cloud, for playing a transfer's files from there
/// while it's still uploading, and for checking what's there against the torrent. Reads count for the connection's
/// monthly limit, which the engine keeps.
extension CloudTorrentDestination: ReadableTorrentDestination {
  var readingAccount: String { account?.uuidString ?? folder }

  func look(at path: [String], place: String?) async throws -> DestinationFile? {
    let target = place ?? path.reduce(folder, CloudPath.join)
    let items: [CloudItem]
    do { items = try await drive.list(CloudPath.parent(target)) } catch CloudError.notFound { return nil }
    guard let item = items.first(where: { $0.path == target && !$0.isFolder }) else { return nil }
    // A service that doesn't list sizes leaves it to reading, which notices a file that ends early.
    return DestinationFile(place: target, size: item.size ?? -1, modified: item.modified, identifier: item.remoteID)
  }

  func read(_ file: DestinationFile, range: Range<Int64>) async throws -> DestinationBytes {
    let item = CloudItem(path: file.place, isFolder: false, size: file.size >= 0 ? file.size : nil, modified: file.modified, remoteID: file.identifier)
    // A service may send less than was asked for at once, so the rest is asked for again. Nothing more before the end, more
    // than was asked for, or parts that say different versions: it isn't the file that was there anymore.
    let bytes = try await CloudFileReader.exactlyVersioned(range, of: item, on: drive)
    return DestinationBytes(data: bytes.data, version: bytes.version.map { DestinationVersion(tag: $0.tag, modified: $0.modified, size: $0.size) })
  }
}
