import Foundation

#if canImport(FoundationXML)
import FoundationXML
#endif

/// A Metalink file: where a file can be loaded from, and what it adds up to (RFC 5854, and the older version 3.0).
///
/// It comes from a stranger, so it has a size limit, it may not declare a DOCTYPE or entities, everything in it is counted
/// and cut to size, and a damaged one is refused as a whole rather than read in part.
public struct Metalink: Sendable, Hashable {
  /// A torrent of one of the files (RFC 5854's `metaurl`, or a version 3 `url` of the type "bittorrent").
  public struct Torrent: Sendable, Hashable {
    /// Where the torrent file is: always a web address.
    public var url: URL
    /// The file's path within the torrent, cleaned, for a torrent of several files (the `metaurl`'s `name`).
    public var path: String?

    public init(url: URL, path: String? = nil) {
      self.url = url
      self.path = path
    }
  }

  public struct File: Sendable, Hashable {
    /// A path inside the destination, cleaned, such as "Debian/netinst.iso".
    public var name: String
    public var size: Int64?
    /// The best first.
    public var mirrors: [DownloadMirror]
    /// Torrents of the same file, the best first: it's loaded with BitTorrent then, from the swarm and from `mirrors` as the
    /// torrent's web seeds at once (Metalink+Torrents.swift).
    public var torrents: [Torrent]
    public var digests: [DownloadDigest]
    public var pieces: DownloadPieces?
    public var identity: String?
    public var version: String?
    public var summary: String?

    /// A download of this file. Its mirrors are addresses from elsewhere, so none of them may be in the same network.
    public func request(into destination: DownloadDestination, connections: Int? = nil) -> DownloadRequest? {
      guard let first = mirrors.first else { return nil }
      var request = DownloadRequest(
        url: first.url, destination: destination, name: name, digests: digests, pieces: pieces, size: size, connections: connections,
        looksForChecksumFile: digests.isEmpty)
      request.mirrors = mirrors
      return request
    }
  }

  public var files: [File]

  public static let limit = 16 << 20
  public static let mediaTypes: Set<String> = ["application/metalink4+xml", "application/metalink+xml"]
  static let fileLimit = 10_000, pieceLimit = 1_000_000

  /// - Parameter base: Where the Metalink file came from, for addresses in it that are relative.
  public init(_ data: Data, base: URL? = nil) throws {
    guard data.count <= Self.limit else { throw DownloadError.unreadable(what: String(localized: "This Metalink file is too large.")) }
    let unreadable = DownloadError.unreadable(what: String(localized: "This Metalink file can’t be read."))
    // UTF-16 would hide what's checked below, and nobody writes Metalink files that way.
    let start = [UInt8](data.prefix(1_024))
    guard !start.starts(with: [0xFE, 0xFF]), !start.starts(with: [0xFF, 0xFE]), !start.contains(0) else { throw unreadable }
    // Declarations are how small files grow huge, or read other files. Metalink needs none.
    if Self.declares(data) { throw unreadable }
    let reader = MetalinkReader(base: base)
    let parser = XMLParser(data: data)
    parser.shouldProcessNamespaces = true
    parser.shouldResolveExternalEntities = false
    parser.delegate = reader
    guard parser.parse(), reader.version != nil else { throw unreadable }
    guard !reader.files.isEmpty else {
      throw DownloadError.unreadable(what: String(localized: "This Metalink file lists no file that can be downloaded."))
    }
    files = reader.files
  }

  /// Whether `<!DOCTYPE` or `<!ENTITY` appears anywhere, in any case.
  private static func declares(_ data: Data) -> Bool {
    let patterns = ["<!doctype", "<!entity"].map { Array($0.utf8) }
    return data.withUnsafeBytes { raw -> Bool in
      let bytes = raw.bindMemory(to: UInt8.self)
      guard bytes.count >= 9 else { return false }
      for index in 0...(bytes.count - 8) where bytes[index] == UInt8(ascii: "<") && bytes[index + 1] == UInt8(ascii: "!") {
        for pattern in patterns where index + pattern.count <= bytes.count {
          var matches = true
          for offset in 2..<pattern.count where bytes[index + offset] | 0x20 != pattern[offset] {
            matches = false
            break
          }
          if matches { return true }
        }
      }
      return false
    }
  }
}

/// Reads a Metalink file element by element, keeping only what it needs.
private final class MetalinkReader: NSObject, XMLParserDelegate {
  static let version4 = "urn:ietf:params:xml:ns:metalink", version3 = "http://www.metalinker.org/"
  static let elementLimit = 1_200_000, textLimit = 64 << 10, depthLimit = 16, hashBytesLimit = 64 << 20

  private struct Draft {
    var name: String?
    var size: Int64?
    var mirrors: [(mirror: DownloadMirror, order: Int)] = []
    var torrents: [(torrent: Metalink.Torrent, priority: Int?)] = []
    var digests: [DownloadDigest] = []
    var pieces: DownloadPieces?
    var identity: String?
    var version: String?
    var summary: String?
  }

  private struct PiecesDraft {
    var algorithm: DownloadDigest.Algorithm?
    var length: Int64?
    var hashes: [(index: Int?, value: Data)] = []
    var isBroken = false
  }

  let base: URL?
  private(set) var version: Int?
  private(set) var files: [Metalink.File] = []
  private var stack: [(name: String, attributes: [String: String])] = []
  private var text = ""
  private var elements = 0
  private var hashBytes = 0
  private var draft: Draft?
  private var pieces: PiecesDraft?

  init(base: URL?) { self.base = base }

  private func stop(_ parser: XMLParser) {
    version = nil
    parser.abortParsing()
  }

  func parser(
    _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?,
    attributes attributeDict: [String: String] = [:]
  ) {
    elements += 1
    guard elements <= Self.elementLimit, stack.count < Self.depthLimit, attributeDict.count <= 32 else { return stop(parser) }
    let isOurs = namespaceURI == nil || namespaceURI == "" || namespaceURI == Self.version4 || namespaceURI == Self.version3
    if stack.isEmpty {
      guard elementName == "metalink", isOurs else { return stop(parser) }
      version = namespaceURI == Self.version3 || attributeDict["version"]?.hasPrefix("3") == true ? 3 : 4
    }
    // Elements of extensions are passed over, with all that's in them.
    let name = isOurs && stack.last?.name != "#other" ? elementName : "#other"
    let attributes = attributeDict.filter { $0.key.utf8.count <= 64 && $0.value.utf8.count <= 4_096 }
    stack.append((name, attributes))
    text = ""
    switch (stack.dropLast().last?.name, name) {
    case ("metalink"?, "file"), ("files"?, "file"):
      guard files.count < Metalink.fileLimit else { return stop(parser) }
      draft = Draft(name: attributes["name"])
    case ("file"?, "pieces"), ("verification"?, "pieces"):
      pieces = PiecesDraft(
        algorithm: attributes["type"].flatMap { DownloadDigest.Algorithm(name: $0) }, length: attributes["length"].flatMap { HTTPText.byteCount($0[...]) })
    default:
      break
    }
  }

  func parser(_ parser: XMLParser, foundCharacters string: String) {
    guard text.utf8.count + string.utf8.count <= Self.textLimit else { return stop(parser) }
    text += string
  }

  func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
    guard text.utf8.count + CDATABlock.count <= Self.textLimit else { return stop(parser) }
    text += String(decoding: CDATABlock, as: UTF8.self)
  }

  func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
    guard let top = stack.popLast() else { return stop(parser) }
    let (name, attributes) = top
    let parent = stack.last?.name
    let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
    text = ""
    switch (parent, name) {
    case ("metalink"?, "file"), ("files"?, "file"):
      if let draft, let file = finish(draft) { files.append(file) }
      draft = nil
    case ("file"?, "size"):
      draft?.size = HTTPText.byteCount(value[...])
    case ("file"?, "identity"):
      draft?.identity = String(value.prefix(256))
    case ("file"?, "version"):
      draft?.version = String(value.prefix(64))
    case ("file"?, "description"):
      draft?.summary = String(value.prefix(1_024))
    case ("file"?, "hash"), ("verification"?, "hash"):
      if let algorithm = attributes["type"].flatMap({ DownloadDigest.Algorithm(name: $0) }),
        let digest = DownloadDigest(text: value, as: algorithm, from: .metalink), draft?.digests.contains(digest) == false
      {
        draft?.digests.append(digest)
      }
    case ("pieces"?, "hash"):
      guard var current = pieces, current.hashes.count < Metalink.pieceLimit else { return stop(parser) }
      if let algorithm = current.algorithm, let digest = DownloadDigest(text: value, as: algorithm, from: .metalink) {
        hashBytes += digest.value.count
        guard hashBytes <= Self.hashBytesLimit else { return stop(parser) }
        current.hashes.append((attributes["piece"].flatMap { Int($0) }, digest.value))
      } else {
        current.isBroken = true
      }
      pieces = current
    case ("file"?, "pieces"), ("verification"?, "pieces"):
      if let current = pieces { draft?.pieces = finish(current) }
      pieces = nil
    case ("file"?, "url"), ("resources"?, "url"):
      addURL(value, attributes)
    case ("file"?, "metaurl"):
      if attributes["mediatype"]?.lowercased() == "torrent", let url = address(value), Self.isWeb(url), draft?.torrents.count ?? 0 < 8 {
        let path = attributes["name"].flatMap { DownloadNames.cleanPath($0) }.map { $0.joined(separator: "/") }
        draft?.torrents.append((Metalink.Torrent(url: url, path: path), Self.priority(attributes["priority"])))
      }
    default:
      break
    }
  }

  private func addURL(_ value: String, _ attributes: [String: String]) {
    guard let url = address(value), var current = draft, current.mirrors.count < DownloadLimits.mirrors else { return }
    // Version 3 ranks from 0 to 100, the higher the better.
    let preference = attributes["preference"].flatMap { Int($0) }.flatMap { (0...100).contains($0) ? 101 - $0 : nil }
    if version == 3, ["bittorrent", "torrent"].contains(attributes["type"]?.lowercased() ?? "") {
      if current.torrents.count < 8, Self.isWeb(url) { current.torrents.append((Metalink.Torrent(url: url), preference)) }
      draft = current
      return
    }
    guard ["http", "https", "ftp", "ftps", "sftp"].contains(url.scheme?.lowercased() ?? ""), !current.mirrors.contains(where: { $0.mirror.url == url }) else {
      return
    }
    var priority = Self.priority(attributes["priority"])
    if version == 3, let preference { priority = preference }
    let location = attributes["location"].flatMap { $0.count == 2 && $0.allSatisfy(\.isLetter) ? $0.lowercased() : nil }
    current.mirrors.append((DownloadMirror(url, priority: priority, location: location), current.mirrors.count))
    draft = current
  }

  /// An address from the file: absolute, without a name and password in it, and not too long.
  private func address(_ text: String) -> URL? {
    guard !text.isEmpty, text.utf8.count <= 2_048, let url = URL(string: text, relativeTo: base)?.absoluteURL, url.host() != nil else { return nil }
    return DownloadSignIn.split(url).url
  }

  /// A torrent file is only taken from a web address, never from a file on this device or a server of another kind.
  private static func isWeb(_ url: URL) -> Bool { ["http", "https"].contains(url.scheme?.lowercased() ?? "") }

  /// RFC 5854's rank, from 1 for the best. Anything else counts as none.
  private static func priority(_ text: String?) -> Int? { text.flatMap { Int($0) }.flatMap { (1...999_999).contains($0) ? $0 : nil } }

  private func finish(_ draft: Draft) -> Metalink.File? {
    guard let raw = draft.name, let path = DownloadNames.cleanPath(raw) else { return nil }
    let mirrors = draft.mirrors.sorted { ($0.mirror.priority ?? 1_000_000, $0.order) < ($1.mirror.priority ?? 1_000_000, $1.order) }.map(\.mirror)
    guard !mirrors.isEmpty || !draft.torrents.isEmpty else { return nil }
    let torrents = draft.torrents.enumerated().sorted { ($0.element.priority ?? 1_000_000, $0.offset) < ($1.element.priority ?? 1_000_000, $1.offset) }
      .map { $0.element.torrent }
    // Hashes of parts only count where they fit the file's size.
    var pieces = draft.pieces
    if let checked = pieces, !(draft.size.map { checked.fits(size: $0) } ?? false) { pieces = nil }
    return Metalink.File(
      name: path.joined(separator: "/"), size: draft.size, mirrors: mirrors, torrents: torrents, digests: draft.digests, pieces: pieces,
      identity: draft.identity, version: draft.version, summary: draft.summary)
  }

  private func finish(_ draft: PiecesDraft) -> DownloadPieces? {
    guard !draft.isBroken, let algorithm = draft.algorithm, let length = draft.length, length >= 1_024, !draft.hashes.isEmpty else { return nil }
    var hashes = draft.hashes
    // Version 3 numbers them; then the numbers have to be 0, 1, 2 and so on.
    if hashes.allSatisfy({ $0.index != nil }) {
      hashes.sort { ($0.index ?? 0) < ($1.index ?? 0) }
      guard hashes.enumerated().allSatisfy({ $0.offset == $0.element.index }) else { return nil }
    } else if hashes.contains(where: { $0.index != nil }) {
      return nil
    }
    return DownloadPieces(algorithm: algorithm, length: length, hashes: hashes.map(\.value))
  }
}
