import DownloadKit
import Foundation
import TorrentEngine

/// Files of a Metalink file that are also torrents. Each goes to the transfers as a torrent, which loads it from the swarm
/// and from the file's mirrors at once, as its web seeds (BEP 19): the torrent's hashes check every piece, whichever of them
/// it came from, and the file is on disk once. A file whose torrent can't be had, doesn't have it or is private goes on
/// as a web download from its mirrors; one with nothing but a torrent goes as that torrent, or not at all.
extension WebDownloadStore {
  struct MetalinkTorrents {
    /// The files that are left for web downloads.
    var files: [Metalink.File] = []
    var added = 0
    /// Why a file that had nothing but torrents couldn't be added.
    var problem: (any Error)?
  }

  /// Adds those of `files` that load as torrents, with what the person chose for the web downloads of the same Metalink file.
  func addTorrents(of files: [Metalink.File], location: SaveLocation, options: WebDownloadOptions, category: TransferCategory?, start: Bool) async
    -> MetalinkTorrents
  {
    var result = MetalinkTorrents()
    guard let session = store?.session else {
      result.files = files
      return result
    }
    var torrentOptions = AddTorrentOptions()
    torrentOptions.save(to: location)
    torrentOptions.placeIsChosen = options.location != nil
    torrentOptions.startPaused = !start
    torrentOptions.category = category.map { CategoryChoice.category($0.id) } ?? .automatic
    if case .folder(let url) = location { FolderAccess.remember(url) }
    for file in files {
      guard file.loadsAsTorrent, !Task.isCancelled else {
        result.files.append(file)
        continue
      }
      do {
        try await addTorrent(of: file, to: session, options: torrentOptions)
        result.added += 1
      } catch {
        if file.mirrors.isEmpty { result.problem = result.problem ?? error } else { result.files.append(file) }
      }
    }
    return result
  }

  /// Tries the file's torrents, the best first, until one has it.
  private func addTorrent(of file: Metalink.File, to session: TorrentSession, options: AddTorrentOptions) async throws {
    var problem: (any Error)?
    for torrent in file.torrents.prefix(3) {
      do {
        let data = try await inspector.torrentFile(torrent.url)
        try await session.add(torrentFile: data, of: file, from: torrent, options: options)
        return
      } catch SessionError.duplicate {
        // It's among the transfers already, and has the mirrors as web seeds now.
        return
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        problem = problem ?? error
      }
    }
    throw problem ?? DownloadError.notFound
  }
}
