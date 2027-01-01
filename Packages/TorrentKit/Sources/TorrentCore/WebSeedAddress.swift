import Foundation

/// The address of a web seed: an ordinary web server with the torrent's files (BEP 19, `url-list`), or a script that hands
/// out pieces (BEP 17, `httpseeds`). Addresses come from whoever made the torrent or the link, so only http and https are
/// taken, without a name and password, and of a length that real ones have.
public struct WebSeedAddress: Sendable, Hashable, Codable {
  public enum Kind: String, Sendable, Hashable, Codable, CaseIterable {
    /// A folder or file on a web server, read with byte ranges (BEP 19).
    case files
    /// A script that's asked for pieces by the torrent's info hash (BEP 17).
    case script
  }

  /// The address as it's used, without a name and password or a fragment.
  public let url: String
  public let kind: Kind

  /// As many as one torrent or link may bring along.
  public static let limit = 100
  /// Longer addresses aren't from real servers.
  public static let longest = 2_048

  public init?(_ text: String, kind: Kind) {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.utf8.count <= Self.longest, var parts = URLComponents(string: trimmed),
      let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https", let host = parts.host, !host.isEmpty
    else { return nil }
    if let port = parts.port, !(1...65_535).contains(port) { return nil }
    // A name and password from a stranger would go to whoever the address leads to. They're never used.
    parts.user = nil
    parts.password = nil
    parts.fragment = nil
    parts.scheme = scheme
    guard let url = parts.string, URL(string: url) != nil else { return nil }
    self.url = url
    self.kind = kind
  }

  /// The addresses of a torrent or a link, each once, the first ones up to the limit.
  public static func list(_ texts: [String], kind: Kind) -> [WebSeedAddress] {
    var seen = Set<String>(), result: [WebSeedAddress] = []
    for text in texts.prefix(Self.limit * 4) {
      guard result.count < Self.limit, let address = WebSeedAddress(text, kind: kind), seen.insert(address.url).inserted else { continue }
      result.append(address)
    }
    return result
  }

  /// The host, for showing.
  public var host: String { URLComponents(string: url)?.host ?? url }

  // MARK: Files (BEP 19)

  /// The address of one file: for a torrent of one file the address itself, or with its name when it ends with a slash.
  /// For a torrent of several, the address is their folder's parent, and the torrent's name and the file's path follow.
  /// Nil for a script, or for a name that can't be part of an address, such as "..".
  /// - Parameters:
  ///   - name: The torrent's name, as the torrent writes it.
  ///   - path: The file's path within the torrent's folder, as the torrent writes it.
  public func fileURL(name: String, path: [String], isMultiFile: Bool) -> URL? {
    guard kind == .files, var parts = URLComponents(string: url) else { return nil }
    var full = parts.percentEncodedPath
    if isMultiFile {
      guard let folder = Self.encoded(name) else { return nil }
      var names = [folder]
      for component in path {
        guard let encoded = Self.encoded(component) else { return nil }
        names.append(encoded)
      }
      if !full.hasSuffix("/") { full += "/" }
      full += names.joined(separator: "/")
    } else if full.isEmpty || full.hasSuffix("/") {
      guard let file = Self.encoded(name) else { return nil }
      full = (full.isEmpty ? "/" : full) + file
    }
    parts.percentEncodedPath = full
    return parts.url
  }

  /// Every byte percent-encoded but letters, digits and "-._~", so that any server reads the same name back. Names that are
  /// empty, "." or ".." would mean another folder.
  static func encoded(_ component: String) -> String? {
    guard !component.isEmpty, component != ".", component != "..", component.utf8.count <= 1_024 else { return nil }
    return component.addingPercentEncoding(withAllowedCharacters: unreserved)
  }

  static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

  // MARK: Scripts (BEP 17)

  /// The address that asks a script for one piece, or for parts of it: `ranges` are within the piece, with their last byte
  /// included, as BEP 17 writes them.
  public func pieceURL(infoHash: Data, piece: Int, ranges: [ClosedRange<Int>] = []) -> URL? {
    guard kind == .script, infoHash.count == 20, piece >= 0, ranges.allSatisfy({ $0.lowerBound >= 0 }) else { return nil }
    let digits = Array("0123456789ABCDEF")
    let hash = infoHash.map { byte -> String in
      let scalar = Unicode.Scalar(byte)
      if byte < 0x80, Self.unreserved.contains(scalar) { return String(Character(scalar)) }
      return "%" + String(digits[Int(byte >> 4)]) + String(digits[Int(byte & 0x0F)])
    }
    .joined()
    var query = "info_hash=\(hash)&piece=\(piece)"
    if !ranges.isEmpty { query += "&ranges=" + ranges.map { "\($0.lowerBound)-\($0.upperBound)" }.joined(separator: ",") }
    let base = url.split(separator: "#", maxSplits: 1).first.map(String.init) ?? url
    return URL(string: base + (base.contains("?") ? (base.hasSuffix("?") || base.hasSuffix("&") ? "" : "&") : "?") + query)
  }
}

/// The names of a torrent's files as the torrent writes them, before they're made safe for the disk: a web server has them
/// under those names. Where the torrent can't say, the safe name is taken.
public struct WebSeedNames: Sendable {
  /// The torrent's name.
  public let name: String
  /// For each file of `TorrentInfo.files`, its path within the torrent's folder.
  public let paths: [[String]]

  public init(_ info: TorrentInfo) {
    var name = info.name
    var paths = info.files.map(\.path)
    if let value = try? Bencode.decode(info.rawInfo) {
      if let raw = value["name.utf-8"]?.string ?? value["name"]?.string, !raw.isEmpty { name = raw }
      if !info.pieceHashesV1.isEmpty, let list = value["files"]?.list, list.count == info.files.count {
        for (index, entry) in list.enumerated() {
          let raw = (entry["path.utf-8"]?.list ?? entry["path"]?.list)?.compactMap(\.string) ?? []
          if !raw.isEmpty, !info.files[index].isPadding { paths[index] = raw }
        }
      } else if info.pieceHashesV1.isEmpty, let tree = value["file tree"] {
        // A v2 tree in the order the parser walked it, which is the order of its files without the padding between them.
        var found: [[String]] = []
        Self.walk(tree, path: [], depth: 0, into: &found)
        let files = info.files.indices.filter { !info.files[$0].isPadding }
        if found.count == files.count { for (index, file) in files.enumerated() { paths[file] = found[index] } }
      }
    }
    self.name = name
    self.paths = paths
  }

  private static func walk(_ node: BencodeValue, path: [String], depth: Int, into found: inout [[String]]) {
    guard depth < 64, let dictionary = node.dictionary else { return }
    for key in dictionary.keys.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
      guard let child = dictionary[key] else { continue }
      if key.isEmpty {
        found.append(path)
      } else {
        walk(child, path: path + [String(data: key, encoding: .utf8) ?? key.hexString], depth: depth + 1, into: &found)
      }
    }
  }
}
