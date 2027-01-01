import Foundation
import TorrentEngine

/// A transfer's torrent file, for handing it to another of the person's Swirls ("Send To", Docs/REMOTE.md): with the trackers it has now,
/// logins included, which private trackers need. Only this device's own app asks for it. Servers never give it to other devices
/// (RemoteKit's Rights.swift doesn't list it), since its trackers' logins are the person's.
extension Engine {
  /// `torrent.file` {id, largest?} → {base64, size}, only {size} when it's larger than `largest`, or nil while its metadata hasn't arrived.
  func torrentFileCall(_ a: Arguments) async throws -> Any? {
    guard let data = await store.session.torrentFile(for: try a.torrent()) else { return nil }
    if let largest = a.integer("largest"), data.count > largest { return ["size": data.count] }
    return ["base64": data.base64EncodedString(), "size": data.count] as [String: Any]
  }
}
