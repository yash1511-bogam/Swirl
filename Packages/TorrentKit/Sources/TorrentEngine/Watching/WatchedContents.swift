import Foundation
import TorrentCore

/// The kinds of file a watched folder may have for Swirl, by their names.
public enum WatchedFileKind: String, Sendable, Codable {
  /// A torrent file.
  case torrent
  /// A ".magnet" file: magnet links, one per line.
  case magnets
  /// Any other text file, which only counts when it has magnet links.
  case text

  /// Nil for everything else: hidden files, Office's lock files, and what a browser is still downloading, such as
  /// "film.torrent.crdownload".
  public static func of(_ name: String) -> WatchedFileKind? {
    guard !name.hasPrefix("."), !name.hasPrefix("~$") else { return nil }
    switch (name as NSString).pathExtension.lowercased() {
    case "torrent": return .torrent
    case "magnet": return .magnets
    case "txt": return .text
    default: return nil
    }
  }

  /// The most of a file that's read. A text file that's larger isn't one for Swirl.
  public var limit: Int { self == .torrent ? LimitedLoader.torrentLimit : WatchedContents.textLimit }
}

/// What's in a file of a watched folder, once it was read whole.
public enum WatchedContents: Sendable, Hashable {
  /// A torrent file that parses, as it was read, with the torrent's name.
  case torrent(Data, name: String)
  /// The magnet links that can be read, each once, at most `linkLimit`.
  case links([String])
  /// Nothing for Swirl, such as a text file without magnet links. It's left alone.
  case nothing
  case damaged(WatchProblem)

  /// Text files are short; a list of a thousand links with trackers is a few hundred kilobytes.
  public static let textLimit = 1 << 20
  /// Lines that are read of a text file, and magnet links that are taken from it.
  public static let lineLimit = 20_000
  public static let linkLimit = 1_000
  /// Magnet links with many trackers are long, but never this long.
  public static let lineLength = 64 << 10

  /// Reads what a file has. Everything in it is a stranger's: it's checked, and only so much is looked at.
  public static func read(_ data: Data, kind: WatchedFileKind) -> WatchedContents {
    guard data.count <= kind.limit else { return kind == .text ? .nothing : .damaged(.tooLarge) }
    switch kind {
    case .torrent:
      guard !data.isEmpty else { return .damaged(.empty) }
      guard let metainfo = try? Metainfo(data: data) else { return .damaged(.notATorrent) }
      return .torrent(data, name: metainfo.info.name)
    case .magnets, .text:
      guard !data.isEmpty else { return kind == .text ? .nothing : .damaged(.empty) }
      // Whatever isn't UTF-8 becomes a replacement character, which no magnet link has.
      let text = String(decoding: data, as: UTF8.self)
      var links: [String] = []
      var seen = Set<String>()
      var tried = 0
      var lines = 0
      for line in text.split(whereSeparator: \.isNewline) {
        lines += 1
        if lines > lineLimit || links.count >= linkLimit { break }
        guard line.utf8.count <= lineLength else { continue }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.prefix(8).lowercased() == "magnet:?" else { continue }
        tried += 1
        guard (try? MagnetLink(trimmed)) != nil, seen.insert(trimmed.lowercased()).inserted else { continue }
        links.append(trimmed)
      }
      if !links.isEmpty { return .links(links) }
      // A file of links that can't be read was meant for Swirl. A text without any is somebody else's.
      return tried > 0 || kind == .magnets ? .damaged(.noLinks) : .nothing
    }
  }

  /// What to call it in a list of what was added.
  public var title: String? {
    switch self {
    case .torrent(_, let name): name
    case .links(let links): links.count == 1 ? (try? MagnetLink(links[0]))?.displayName : nil
    case .nothing, .damaged: nil
    }
  }
}

/// Why a file wasn't added, in words for the person.
public enum WatchProblem: Sendable, Hashable {
  case empty
  case tooLarge
  case notATorrent
  case noLinks
  /// It can't be read, in the system's words.
  case unreadable(String)
  /// The engine didn't take it, in its words.
  case notAdded(String)

  public var explanation: String {
    switch self {
    case .empty: String(localized: "The file is empty.")
    case .tooLarge: String(localized: "The file is too large for a torrent file or a list of magnet links.")
    case .notATorrent: String(localized: "The file isn’t a torrent file, or it’s damaged.")
    case .noLinks: String(localized: "None of the magnet links in the file can be read.")
    case .unreadable(let why): String(localized: "The file can’t be read: \(why)")
    case .notAdded(let why): String(localized: "Swirl couldn’t add it: \(why)")
    }
  }

  /// Whether it may still be a file that's being written, which only parses once it's complete.
  var mayBeUnfinished: Bool {
    switch self {
    case .empty, .notATorrent, .noLinks: true
    case .tooLarge, .unreadable, .notAdded: false
    }
  }
}
