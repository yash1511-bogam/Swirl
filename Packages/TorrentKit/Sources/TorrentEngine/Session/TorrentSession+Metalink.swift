import DownloadKit
import Foundation
import TorrentCore

// A file of a Metalink file that's also a torrent (RFC 5854) is loaded as a torrent transfer, from the swarm and from the
// file's mirrors at once, which become its web seeds (BEP 19). Every piece is checked with the torrent's hashes, whichever
// of them it came from. What fits which is decided in DownloadKit (Metalink+Torrents.swift).

extension TorrentLayout {
  /// What `info` says about its files, with their names as the torrent writes them, which is how web servers have them.
  public init(_ info: TorrentInfo) {
    let names = WebSeedNames(info)
    let files = info.files.indices.map { index in
      TorrentLayout.File(
        path: names.paths.indices.contains(index) ? names.paths[index] : info.files[index].path, size: info.files[index].length,
        isPadding: info.files[index].isPadding)
    }
    self.init(name: names.name, files: files, isMultiFile: info.isMultiFile, isPrivate: info.isPrivate)
  }
}

extension TorrentSession {
  /// Adds `data`, the torrent that `torrent` of a Metalink file's `file` names, with the file's web mirrors as its web seeds.
  /// In a torrent of several files only that file is wanted. If it's here already, it gets the mirrors as web seeds too, and
  /// this throws `SessionError.duplicate` as `add(torrentFile:options:)` does.
  /// - Throws: `SessionError.invalidTorrent` if it isn't a torrent, or doesn't have the file, or is private while the file
  ///   has mirrors: then they're the surer way.
  @discardableResult
  public func add(torrentFile data: Data, of file: Metalink.File, from torrent: Metalink.Torrent, options: AddTorrentOptions = AddTorrentOptions())
    async throws -> TorrentID
  {
    let metainfo: Metainfo
    do {
      metainfo = try Metainfo(data: data)
    } catch {
      throw SessionError.invalidTorrent(error.localizedDescription)
    }
    guard let plan = file.torrentPlan(TorrentLayout(metainfo.info), for: torrent) else {
      throw SessionError.invalidTorrent(String(localized: "This torrent doesn’t have the file the Metalink file describes."))
    }
    var options = options
    options.webSeeds = plan.webSeeds.map(\.absoluteString)
    if metainfo.info.isMultiFile {
      for (index, other) in metainfo.info.files.enumerated() where index != plan.file && !other.isPadding { options.filePriorities[index] = .skip }
    }
    return try await add(torrentFile: data, options: options)
  }

  /// The web seeds a new torrent starts with when it brings some from where it was found: its own and these, which count as
  /// the link's. Nil leaves it to the torrent, as do a private torrent's, which only uses its own (BEP 27).
  static func webSeeds(of metainfo: Metainfo, adding found: [String]) -> WebSeedList? {
    guard !found.isEmpty, !metainfo.info.isPrivate else { return nil }
    var list = WebSeedList(metainfo: metainfo, magnet: nil)
    for address in WebSeedAddress.list(found, kind: .files) { list.add(address, origin: .link) }
    return list
  }
}

extension TorrentController {
  /// Web seeds from where a torrent that's here already was found again, such as a Metalink file's mirrors. Those it has
  /// stay as they are, so that one the person turned off, or that sent wrong data, isn't used again. A private torrent, or
  /// one whose metadata hasn't arrived, takes none.
  func addFoundWebSeeds(_ found: [String]) {
    guard !found.isEmpty, info != nil, !isPrivate else { return }
    var list = resume.webSeeds ?? WebSeedList()
    var isChanged = false
    for address in WebSeedAddress.list(found, kind: .files) where !list.entries.contains(where: { $0.address == address }) {
      if list.add(address, origin: .link) { isChanged = true }
    }
    guard isChanged else { return }
    resume.webSeeds = list
    webSeedListChanged()
  }
}
