import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// A file of a Metalink file that's also a torrent (RFC 5854's `metaurl`) is loaded with BitTorrent: from the swarm and from
// the file's mirrors at once, which become the torrent's web seeds (BEP 19). The torrent's hashes check every piece,
// whichever of them it came from, and the file is on disk once. DownloadKit doesn't know torrents, so the torrent engine
// hands over what a torrent says about its files (`TorrentLayout`), and adds the torrent the way it's decided here.

/// What a torrent says about its files, with their names as the torrent writes them, which is how a web server has them.
public struct TorrentLayout: Sendable, Hashable {
  public struct File: Sendable, Hashable {
    /// Within the torrent's folder; for a torrent of one file, its name.
    public var path: [String]
    public var size: Int64
    public var isPadding: Bool

    public init(path: [String], size: Int64, isPadding: Bool = false) {
      self.path = path
      self.size = size
      self.isPadding = isPadding
    }
  }

  /// The torrent's name: its folder, or for a torrent of one file that file's name.
  public var name: String
  public var files: [File]
  public var isMultiFile: Bool
  /// A private torrent uses its own trackers and web seeds only (BEP 27).
  public var isPrivate: Bool

  public init(name: String, files: [File], isMultiFile: Bool, isPrivate: Bool = false) {
    self.name = name
    self.files = files
    self.isMultiFile = isMultiFile
    self.isPrivate = isPrivate
  }

  /// Which of its files is `wanted`, a cleaned path: the only one of a torrent of one file, or in a torrent of several the
  /// one at that path, with or without the torrent's folder in front. Unless `isExact`, a name alone fits the one file of
  /// that name, if only one has it.
  func index(of wanted: String, isExact: Bool) -> Int? {
    let real = files.indices.filter { !files[$0].isPadding }
    guard isMultiFile else { return real.count == 1 ? real[0] : nil }
    // Compared the way the Metalink file's names were cleaned.
    func cleaned(_ path: [String]) -> String? { DownloadNames.cleanPath(path.joined(separator: "/"))?.joined(separator: "/") }
    if let found = real.first(where: { cleaned(files[$0].path) == wanted || cleaned([name] + files[$0].path) == wanted }) { return found }
    guard !isExact, let last = wanted.split(separator: "/").last.map(String.init) else { return nil }
    let alike = real.filter { index in files[index].path.last.flatMap { cleaned([$0]) } == last }
    return alike.count == 1 ? alike[0] : nil
  }
}

/// How a Metalink file's file loads with its torrent.
public struct MetalinkTorrentPlan: Sendable, Hashable {
  /// The torrent's file that's this one, by its place among the torrent's files. In a torrent of several, the others aren't
  /// wanted.
  public var file: Int
  /// The file's web mirrors as the torrent's web seeds: for a torrent of one file the file's own address, for one of several
  /// the folder above the torrent's, which the torrent's name and the file's path follow (BEP 19).
  public var webSeeds: [URL]
}

extension Metalink.File {
  /// Whether it's loaded as a torrent: it has one, and the torrent can use its mirrors too, or it has none. FTP and SFTP
  /// servers can't be web seeds, so a file with only those is loaded from them as a web download.
  public var loadsAsTorrent: Bool { !torrents.isEmpty && (mirrors.isEmpty || mirrors.contains { Self.isWeb($0.url) }) }

  /// How it loads with the torrent that `layout` describes and `torrent` names. Nil if the torrent doesn't have this file, or
  /// if it's private while there are mirrors: a private torrent uses nothing but its own, so the mirrors are the surer way.
  public func torrentPlan(_ layout: TorrentLayout, for torrent: Metalink.Torrent) -> MetalinkTorrentPlan? {
    if layout.isPrivate, !mirrors.isEmpty { return nil }
    guard let index = layout.index(of: torrent.path ?? name, isExact: torrent.path != nil) else { return nil }
    if let size, layout.files[index].size != size { return nil }
    var seeds: [URL] = [], seen: Set<String> = []
    for mirror in mirrors where Self.isWeb(mirror.url) {
      let seed = layout.isMultiFile ? Self.folder(of: mirror.url, holding: [layout.name] + layout.files[index].path) : Self.single(mirror.url)
      guard let seed, seen.insert(seed.absoluteString).inserted else { continue }
      seeds.append(seed)
    }
    return MetalinkTorrentPlan(file: index, webSeeds: seeds)
  }

  private static func isWeb(_ url: URL) -> Bool { ["http", "https"].contains(url.scheme?.lowercased() ?? "") }

  /// A torrent of one file reads it at the address itself, unless that ends with a slash, which means a folder.
  static func single(_ url: URL) -> URL? {
    guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: true), !parts.percentEncodedPath.isEmpty, !parts.percentEncodedPath.hasSuffix("/")
    else { return nil }
    parts.fragment = nil
    return parts.url
  }

  /// Where a torrent of several files is on the server: the address without the torrent's name and the file's path at its
  /// end, as `path` has them. Nil where it doesn't end with them, or has a query, which the torrent's paths can't follow.
  static func folder(of url: URL, holding path: [String]) -> URL? {
    guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: true), parts.percentEncodedQuery == nil, !path.isEmpty else { return nil }
    let components = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    // The first is the empty one before the leading slash.
    guard components.count > path.count, components.first == "" else { return nil }
    let tail = components.suffix(path.count).map { $0.removingPercentEncoding }
    guard zip(tail, path).allSatisfy({ $0 == $1 }) else { return nil }
    parts.percentEncodedPath = components.dropLast(path.count).joined(separator: "/") + "/"
    parts.fragment = nil
    return parts.url
  }
}

extension Metalink {
  /// The most a torrent file that a Metalink file names may have, as for torrent files from anywhere else.
  public static let torrentLimit = 64 << 20
}

extension LinkInspector {
  /// The torrent file at `url`, which a Metalink file named. It's a stranger's address, so it may not lead to this device or
  /// the same network, and what comes back is only taken if it's no larger than `Metalink.torrentLimit` and has the shape of
  /// a torrent file. The torrent engine reads it properly.
  public func torrentFile(_ url: URL) async throws -> Data {
    let (data, answer) = try await load(url, limit: Metalink.torrentLimit, cutsOff: false, signIn: nil, typedByPerson: false)
    // A torrent file is a bencoded dictionary, from "d" to "e". Pages that say "not found" with a success are common.
    guard data.first == UInt8(ascii: "d"), data.last == UInt8(ascii: "e"), answer.facts.type != "text/html" else {
      throw DownloadError.unreadable(what: String(localized: "The file isn’t a torrent file, or it’s damaged."))
    }
    return data
  }
}
