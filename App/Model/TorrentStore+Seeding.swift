import Foundation
import RemoteKit
import RemoteModel
import TorrentEngine

/// Super seeding for each transfer, as the person switches it in a transfer's menu. The engine decides when it really
/// runs: while the transfer is a full seed here.
extension TorrentStore {
  /// Whether these transfers super seed while they're the only seed: on only if all of them do.
  func superSeeds(_ ids: [TorrentID]) -> Bool {
    let chosen = torrents.filter { ids.contains($0.id) }
    return !chosen.isEmpty && chosen.allSatisfy(\.superSeeds)
  }

  /// Whether the switch makes sense for these transfers: only for what's complete and kept on this device.
  func canSuperSeed(_ ids: [TorrentID]) -> Bool {
    // A server only does what devices may ask of it from afar (RemoteMethods).
    if let remote, !remote.allows("torrent.setSuperSeeding") { return false }
    let chosen = torrents.filter { ids.contains($0.id) }
    return !chosen.isEmpty && chosen.allSatisfy { $0.isComplete && $0.destination == nil }
  }

  func setSuperSeeding(_ ids: [TorrentID], _ isOn: Bool) {
    if remote != nil { return sendToServer("torrent.setSuperSeeding", ids, .superSeeding(isOn), ["on": .bool(isOn)]) }
    let session = self.session
    Task { await session.setSuperSeeding(ids, isOn) }
  }
}
