import Foundation
import RemoteKit
import TorrentEngine

/// "Move Files To…" for the transfers of a paired server that's shown, into a folder there. Like on this device
/// (`TorrentStore.move`), the server moves them as one batch that's noted in its library: it goes on there after it was closed
/// in the middle, its progress is in the server's batches, and it can be undone from here.
extension TorrentStore {
  /// Throws what the server refused, such as a folder it doesn't let devices name, for the sheet to say.
  /// - Returns: The batch's ID, or nil when there's nothing to move or the server is too old for batches and moved them one by
  ///   one instead.
  func moveOnServer(_ ids: [TorrentID], to path: String) async throws -> String? {
    guard let link = remote, !ids.isEmpty else { return nil }
    do {
      let answer = try await link.call("category.moveTransfers", ["ids": .array(ids.map { .string($0.rawValue) }), "folder": .string(path)])
      return answer["batch"]?.stringValue
    } catch RemoteError.unknownMethod(_) {
      for id in ids { try await link.change("torrent.move", ["id": .string(id.rawValue), "folder": .string(path)]) }
      return nil
    }
  }
}
