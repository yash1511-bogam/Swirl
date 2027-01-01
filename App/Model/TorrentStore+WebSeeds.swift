import Foundation
import RemoteKit
import TorrentEngine

/// Web seeds of one transfer, the same on every device: what the Trackers part of the details shows and changes.
extension TorrentStore {
  /// Adds a web seed the person typed: a server with the torrent's files, or with `kind` `.script` a script that hands out
  /// pieces. It throws with words people read, such as for a private torrent.
  func addWebSeed(_ id: TorrentID, url: String, kind: WebSeedAddress.Kind = .files) async throws {
    if let remote { return try await remote.change("torrent.addWebSeed", ["id": .string(id.rawValue), "url": .string(url), "kind": .string(kind.rawValue)]) }
    try await session.addWebSeed(id, url: url, kind: kind)
  }

  func removeWebSeed(_ id: TorrentID, url: String) {
    if remote != nil { return sendToServer("torrent.removeWebSeed", [id], nil, ["url": .string(url)], single: true) }
    let session = self.session
    Task { await session.removeWebSeed(id, url: url) }
  }

  /// Turns one web seed on or off. Turning on one that wasn't used anymore lets it try again.
  func setWebSeedEnabled(_ id: TorrentID, url: String, enabled: Bool) {
    if remote != nil { return sendToServer("torrent.setWebSeedEnabled", [id], nil, ["url": .string(url), "on": .bool(enabled)], single: true) }
    let session = self.session
    Task { await session.setWebSeedEnabled(id, url: url, enabled: enabled) }
  }

  /// Turns all web seeds of a transfer on or off.
  func setWebSeedsEnabled(_ id: TorrentID, enabled: Bool) {
    if remote != nil { return sendToServer("torrent.setWebSeedsEnabled", [id], nil, ["on": .bool(enabled)], single: true) }
    let session = self.session
    Task { await session.setWebSeedsEnabled(id, enabled: enabled) }
  }
}

extension WebSeedStatus {
  /// One line about it for people: its state, and its speed or why it waits or isn't used.
  var summary: String {
    var parts = [state.label]
    if kind == .script { parts.append(String(localized: "Script")) }
    if state == .downloading, downloadRate > 0 {
      // A value of its own, so that the key is "%@/s" for every reader of the catalogs, Android's tool included.
      let speed = ByteCountFormatter.string(fromByteCount: Int64(downloadRate), countStyle: .file)
      parts.append(String(localized: "\(speed)/s"))
    }
    if downloaded > 0 { parts.append(String(localized: "\(ByteCountFormatter.string(fromByteCount: downloaded, countStyle: .file)) received")) }
    if let retryDate, retryDate > Date() {
      let minutes = max(Int((retryDate.timeIntervalSinceNow / 60).rounded(.up)), 1)
      parts.append(String(localized: "Again in \(minutes) min"))
    }
    if let message { parts.append(message) }
    return parts.joined(separator: " · ")
  }
}
