import Foundation

/// A parsed `magnet:` URI (BEP 9, with BEP 52 `urn:btmh` support).
public struct MagnetLink: Sendable, Hashable {
  public var infoHashes: InfoHashes
  public var displayName: String?
  public var trackers: [String]
  public var peers: [String]
  public var webSeeds: [String]
  /// BEP 53 file selection (`so=`), as zero-based file indices, counted as the torrent lists its files, padding files included.
  public var selectedFiles: Set<Int>?

  private static let maximumSelection = 100_000

  public enum ParseError: Error, LocalizedError, Sendable {
    case notAMagnetLink
    case missingInfoHash
    public var errorDescription: String? {
      switch self {
      case .notAMagnetLink: String(localized: "This isn’t a magnet link.")
      case .missingInfoHash: String(localized: "The magnet link doesn’t contain a valid info hash.")
      }
    }
  }

  public init(_ string: String) throws {
    let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.lowercased().hasPrefix("magnet:?"),
      let components = URLComponents(string: trimmed.replacingOccurrences(of: " ", with: "%20"))
    else { throw ParseError.notAMagnetLink }

    var v1: Data?
    var v2: Data?
    var trackers: [String] = []
    var peers: [String] = []
    var webSeeds: [String] = []
    var name: String?
    var selected: Set<Int>?

    for item in components.queryItems ?? [] {
      let key = item.name.lowercased()
      guard let value = item.value, !value.isEmpty else { continue }
      switch key {
      case _ where key == "xt" || key.hasPrefix("xt."):
        let lower = value.lowercased()
        if lower.hasPrefix("urn:btih:") {
          let hash = String(value.dropFirst("urn:btih:".count))
          if hash.count == 40, let data = Data(hexString: hash) {
            v1 = data
          } else if hash.count == 32, let data = Data(base32String: hash), data.count == 20 {
            v1 = data
          }
        } else if lower.hasPrefix("urn:btmh:") {
          // Multihash: 0x12 (sha2-256), 0x20 (32 bytes), digest.
          let hex = String(value.dropFirst("urn:btmh:".count))
          if let data = Data(hexString: hex), data.count == 34, data.first == 0x12, data[data.startIndex + 1] == 0x20 {
            v2 = data.suffix(32)
          }
        }
      case "dn": name = value
      case _ where key == "tr" || key.hasPrefix("tr."):
        if trackers.count < TrackerURL.limit, TrackerURL.isPublic(value), !trackers.contains(value) { trackers.append(value) }
      case "x.pe": if peers.count < 200 { peers.append(value) }
      case "ws": if webSeeds.count < 100 { webSeeds.append(value) }
      case "so":
        var indices = Set<Int>()
        for part in value.split(separator: ",") {
          let bounds = part.split(separator: "-").compactMap { Int($0) }
          guard let first = bounds.first, let last = bounds.last, bounds.count <= 2, first <= last else { continue }
          // A short link can name any number of files. This many, all ranges together, is more than a torrent has.
          let (length, overflow) = last.subtractingReportingOverflow(first)
          guard !overflow, length < Self.maximumSelection - indices.count else { break }
          indices.formUnion(first...last)
        }
        if !indices.isEmpty { selected = indices }
      default: break
      }
    }
    guard v1 != nil || v2 != nil else { throw ParseError.missingInfoHash }
    infoHashes = InfoHashes(v1: v1, v2: v2.map { Data($0) })
    displayName = name
    self.trackers = trackers
    self.peers = peers
    self.webSeeds = webSeeds
    selectedFiles = selected
  }

  public var uri: String {
    var parts: [String] = []
    if let v1 = infoHashes.v1 { parts.append("xt=urn:btih:\(v1.hexString)") }
    if let v2 = infoHashes.v2 { parts.append("xt=urn:btmh:1220\(v2.hexString)") }
    let allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+?"))
    if let displayName, let encoded = displayName.addingPercentEncoding(withAllowedCharacters: allowed) {
      parts.append("dn=\(encoded)")
    }
    for tracker in trackers {
      if let encoded = tracker.addingPercentEncoding(withAllowedCharacters: allowed) { parts.append("tr=\(encoded)") }
    }
    for seed in webSeeds {
      if let encoded = seed.addingPercentEncoding(withAllowedCharacters: allowed) { parts.append("ws=\(encoded)") }
    }
    // BEP 53: the files of the torrent that the link is for, when it's for some of them.
    if let selectedFiles, !selectedFiles.isEmpty { parts.append("so=\(Self.ranges(selectedFiles))") }
    return "magnet:?" + parts.joined(separator: "&")
  }

  /// File numbers as BEP 53 writes them: in order, with runs as ranges, such as "0,2,4-7".
  public static func ranges(_ indices: Set<Int>) -> String {
    let sorted = indices.filter { $0 >= 0 }.sorted()
    var parts: [String] = []
    var start = 0
    while start < sorted.count {
      var end = start
      while end + 1 < sorted.count, sorted[end + 1] == sorted[end] + 1 { end += 1 }
      parts.append(end == start ? "\(sorted[start])" : "\(sorted[start])-\(sorted[end])")
      start = end + 1
    }
    return parts.joined(separator: ",")
  }

  public static func magnetURI(for info: TorrentInfo, trackers: [String]) -> String {
    var link = try! MagnetLink("magnet:?xt=urn:btih:\(String(repeating: "0", count: 40))")
    link.infoHashes = info.infoHashes
    link.displayName = info.name
    link.trackers = trackers
    return link.uri
  }
}
