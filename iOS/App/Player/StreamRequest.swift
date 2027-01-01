import CloudStorage
import Foundation

/// Something to play: a torrent's file while it downloads, a web download, or a file in the cloud.
struct StreamRequest: Hashable, Identifiable {
  enum Source: Hashable {
    case torrent(id: String, file: Int)
    case media(String)
    case cloud(CloudLocation, size: Int64?)
    case file(URL)
  }

  var source: Source
  var name: String
  var isAudio = false
  var id: Self { self }

  init(torrentID: String, fileIndex: Int, name: String, isAudio: Bool = false) {
    source = .torrent(id: torrentID, file: fileIndex)
    self.name = name
    self.isAudio = isAudio
  }

  /// - Parameter fromServer: One of the paired server's, which the server plays whatever it is there (ServerMirror.swift).
  init(media item: MediaItem, fromServer: Bool = false) {
    name = item.title
    isAudio = item.options.kind == .audio
    if fromServer {
      source = .media(item.id)
    } else if item.state == .finished, let location = item.cloud {
      source = .cloud(location, size: item.totalBytes)
    } else if item.state == .finished, let url = item.fileURL {
      source = .file(url)
    } else {
      source = .media(item.id)
    }
  }

  init(cloud item: CloudItem, account: UUID) {
    source = .cloud(CloudLocation(account: account, path: item.path), size: item.size)
    name = item.name
  }

  init(file: URL, name: String, isAudio: Bool = false) {
    source = .file(file)
    self.name = name
    self.isAudio = isAudio
  }
}
