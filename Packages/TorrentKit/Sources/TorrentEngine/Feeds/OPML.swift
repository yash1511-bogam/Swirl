import Foundation

/// Lists of feeds in OPML 1 and 2, which every feed reader reads and writes. Feeds in folders are found too, and the folder
/// is kept. Like feeds, these files can come from anyone: they have limits, and entities of their own aren't read.
public enum OPML {
  public struct Feed: Sendable, Hashable {
    public var title: String
    public var url: String
    public var homepage: String?
    /// The folder it was in, if any.
    public var folder: String?

    public init(title: String, url: String, homepage: String? = nil, folder: String? = nil) {
      self.title = title
      self.url = url
      self.homepage = homepage
      self.folder = folder
    }
  }

  public enum Problem: Error, Sendable, Hashable, LocalizedError {
    case unreadable
    case noFeeds

    public var errorDescription: String? {
      switch self {
      case .unreadable: String(localized: "This file isn’t a list of feeds (OPML) that Swirl can read.")
      case .noFeeds: String(localized: "There are no feeds in this list.")
      }
    }
  }

  public static let maximumFeeds = 2_000
  static let maximumDepth = 32

  /// What an exported list is called.
  public static var defaultTitle: String { String(localized: "Swirl Feeds") }

  public static func parse(_ data: Data) throws(Problem) -> [Feed] {
    guard !data.isEmpty, data.count <= 8 << 20 else { throw .unreadable }
    let prepared: Data
    do { prepared = try FeedMarkup.prepare(data) } catch { throw .unreadable }
    let reader = OPMLReader()
    let parser = XMLParser(data: prepared)
    parser.delegate = reader
    parser.shouldResolveExternalEntities = false
    _ = parser.parse()
    guard reader.isOPML, !reader.declaresEntities else { throw .unreadable }
    guard !reader.feeds.isEmpty else { throw .noFeeds }
    return reader.feeds
  }

  /// An address as feed readers write it, made one Swirl can load: "feed://…" and "feed:https://…" become web addresses.
  public static func address(_ text: String) -> String? {
    var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let lower = value.lowercased()
    if lower.hasPrefix("feed://") {
      value = "http://" + value.dropFirst(7)
    } else if lower.hasPrefix("feed:") {
      value = String(value.dropFirst(5))
    }
    guard value.utf8.count <= 8_192, !value.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }), FeedText.isWebPage(value),
      let url = URL(string: value), url.host?.isEmpty == false
    else { return nil }
    return value
  }

  public static func write(_ feeds: [Feed], title: String) -> Data {
    var lines = [
      #"<?xml version="1.0" encoding="UTF-8"?>"#, #"<opml version="2.0">"#, "  <head>", "    <title>\(escape(title))</title>", "  </head>", "  <body>",
    ]
    func outline(_ feed: Feed, indent: String) -> String {
      var attributes = #"type="rss" text="\#(escape(feed.title))" title="\#(escape(feed.title))" xmlUrl="\#(escape(feed.url))""#
      if let homepage = feed.homepage { attributes += #" htmlUrl="\#(escape(homepage))""# }
      return "\(indent)<outline \(attributes)/>"
    }
    // Feeds of one folder that follow each other share its outline, so that the list reads back in the same order.
    let list = Array(feeds.prefix(maximumFeeds))
    var start = 0
    while start < list.count {
      let folder = list[start].folder ?? ""
      var end = start
      while end < list.count, (list[end].folder ?? "") == folder { end += 1 }
      if folder.isEmpty {
        lines += list[start..<end].map { outline($0, indent: "    ") }
      } else {
        lines.append("    <outline text=\"\(escape(folder))\" title=\"\(escape(folder))\">")
        lines += list[start..<end].map { outline($0, indent: "      ") }
        lines.append("    </outline>")
      }
      start = end
    }
    lines += ["  </body>", "</opml>", ""]
    return Data(lines.joined(separator: "\n").utf8)
  }

  /// For text and attributes, without characters XML can't hold.
  static func escape(_ text: String) -> String {
    var result = ""
    for scalar in text.unicodeScalars {
      switch scalar {
      case "&": result += "&amp;"
      case "<": result += "&lt;"
      case ">": result += "&gt;"
      case "\"": result += "&quot;"
      case "'": result += "&apos;"
      default:
        if scalar.value < 0x20, scalar != "\t" { continue }
        if (0xFFFE...0xFFFF).contains(scalar.value) { continue }
        result.unicodeScalars.append(scalar)
      }
    }
    return result
  }
}

private final class OPMLReader: NSObject, XMLParserDelegate {
  var feeds: [OPML.Feed] = []
  private(set) var isOPML = false
  private(set) var declaresEntities = false
  private var hasRoot = false
  /// The open outlines: a folder's name, or nil for one that's a feed.
  private var outlines: [String?] = []
  private var seen = Set<String>()

  func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
    declaresEntities = true
    parser.abortParsing()
  }

  func parser(
    _ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
    attributes: [String: String] = [:]
  ) {
    let element = name.lowercased()
    if !hasRoot {
      hasRoot = true
      isOPML = element == "opml"
    }
    guard element == "outline" else { return }
    guard outlines.count < OPML.maximumDepth else {
      parser.abortParsing()
      return
    }
    var given: [String: String] = [:]
    for (key, value) in attributes.prefix(32) { given[key.lowercased()] = value }
    let title = (given["title"] ?? given["text"]).map { FeedText.line($0, limit: 512) }.flatMap { $0.isEmpty ? nil : $0 }
    guard let raw = given["xmlurl"] else {
      outlines.append(title ?? "")
      return
    }
    outlines.append(nil)
    guard let url = OPML.address(raw), seen.insert(url).inserted else { return }
    let folder = outlines.compactMap { $0 }.filter { !$0.isEmpty }.last
    let homepage = given["htmlurl"].flatMap(FeedText.address).flatMap { FeedText.isWebPage($0) ? $0 : nil }
    feeds.append(OPML.Feed(title: title ?? URL(string: url)?.host ?? url, url: url, homepage: homepage, folder: folder))
    if feeds.count >= OPML.maximumFeeds { parser.abortParsing() }
  }

  func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
    if name.lowercased() == "outline", !outlines.isEmpty { outlines.removeLast() }
  }
}
