import Foundation

/// The part of the app that takes a link, once it's known what the link is (`LinkInspector`).
public enum LinkHandler: String, Sendable, Codable, CaseIterable {
  /// Torrent files and magnet links.
  case torrents
  /// Video and audio on a page, for the media downloader.
  case media
  /// An ordinary file, or the files a Metalink file lists: web downloads.
  case webDownloads
  /// Another page, whose linked files can be chosen by kind.
  case pageFiles
}

extension LinkFacts.Kind {
  public var handler: LinkHandler {
    switch self {
    case .magnet, .torrent: .torrents
    case .videoPage: .media
    case .metalink, .file: .webDownloads
    case .page: .pageFiles
    }
  }
}

extension LinkFacts {
  /// What it can be taken as: what was found, then what else it could be, for the person to choose.
  public var choices: [Kind] {
    var all = [kind]
    for other in alternatives where !all.contains(other) { all.append(other) }
    return all
  }

  /// The kind to go with: the person's choice where it's one of `choices`, otherwise what was found. A magnet link can't be
  /// anything else, and a page can't become a torrent the server never sent.
  public func choosing(_ choice: Kind?) -> Kind {
    guard let choice, choices.contains(choice) else { return kind }
    return choice
  }
}

/// Links that were pasted, dropped or shared together, sorted for the parts of the app that take them.
public struct LinkBatch: Sendable, Hashable {
  /// Magnet links, which the torrent engine takes as they are.
  public var magnets: [URL]
  /// Web, FTP and SFTP addresses, in order, with numbered series written out.
  public var others: [URL]

  public init(text: String, limit: Int = DownloadLinks.limit) {
    self.init(links: DownloadLinks.find(in: text, limit: limit))
  }

  public init(links: [URL]) {
    var magnets: [URL] = [], others: [URL] = []
    var seen: Set<String> = []
    for link in links.prefix(DownloadLinks.limit) where seen.insert(link.absoluteString).inserted {
      switch link.scheme?.lowercased() {
      case "magnet": magnets.append(link)
      case "http", "https", "ftp", "ftps", "sftp": others.append(link)
      default: continue
      }
    }
    self.magnets = magnets
    self.others = others
  }

  public var isEmpty: Bool { magnets.isEmpty && others.isEmpty }

  /// Who takes all of `others`, once the first of them was inspected. Links that come together are nearly always of one
  /// kind, such as a numbered series, so the first one decides for the rest instead of asking every server. Several pages
  /// go to the media downloader, which looks at each: choosing files by kind is for one page at a time.
  public func handler(first: LinkFacts) -> LinkHandler {
    let handler = first.kind.handler
    return others.count > 1 && handler == .pageFiles ? .media : handler
  }
}
