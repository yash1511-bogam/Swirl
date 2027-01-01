import Foundation

/// The session's part in files that several torrents have (BEP 38), and in pieces that a transfer stops offering (BEP 54).
extension TorrentSession {
  /// Files of the other transfers on this device that a transfer could use instead of downloading them: for each file, one
  /// with the same v2 root if there is one, and otherwise one with its name and size in a torrent the hints relate to it.
  func sharedFiles(for query: SharedFileQuery) async -> [SharedFileSource] {
    var best: [Int: SharedFileSource] = [:]
    for id in order where id != query.asker {
      guard let controller = controllers[id] else { continue }
      let open = query.files.filter { best[$0.index]?.isExact != true }
      guard !open.isEmpty else { break }
      var asking = query
      asking.files = open
      for source in await controller.sharedFileSources(for: asking) where best[source.file] == nil || source.isExact {
        best[source.file] = source
      }
    }
    return best.values.sorted { $0.file < $1.file }
  }

  /// Stops offering pieces of a transfer to its peers, and tells those that can hear it (BEP 54). For transfers that seed
  /// from a place that lets go of pieces, such as the cloud.
  func withdrawPieces(_ pieces: [Int], of id: TorrentID) async { await controllers[id]?.withdraw(pieces) }

  /// Offers pieces again that were withdrawn, once they're there again.
  func offerPieces(_ pieces: [Int], of id: TorrentID) async { await controllers[id]?.offerAgain(pieces) }
}
