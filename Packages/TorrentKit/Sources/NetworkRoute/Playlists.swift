import Foundation

/// Playlists that a player loads through the relay. Each address in them becomes one of the relay's, so that no part of a
/// video goes around the route. One that can't be made one leads nowhere instead.
enum Playlist {
  enum Format: Sendable {
    /// HLS (RFC 8216).
    case hls
    /// MPEG-DASH.
    case dash

    var contentType: String {
      switch self {
      case .hls: "application/vnd.apple.mpegurl"
      case .dash: "application/dash+xml"
      }
    }
  }

  /// More than any real playlist.
  static let limit = 8 << 20

  /// Where a reference that can't be mapped leads: the relay answers it with nothing.
  static let nowhere = "http://127.0.0.1:9/"

  static func format(of url: URL, type: String?) -> Format? {
    let type = type?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
    let ending = url.pathExtension.lowercased()
    if ["application/vnd.apple.mpegurl", "application/x-mpegurl", "audio/mpegurl", "audio/x-mpegurl"].contains(type) || ending == "m3u8" || ending == "m3u" {
      return .hls
    }
    if type == "application/dash+xml" || ending == "mpd" { return .dash }
    return nil
  }

  static func rewrite(_ text: String, format: Format, base: URL, map: (URL) -> URL?) -> String {
    switch format {
    case .hls: hls(text, base: base, map: map)
    case .dash: dash(text, base: base, map: map)
    }
  }

  /// A line of its own is an address, and so is every URI="…" in a tag.
  static func hls(_ text: String, base: URL, map: (URL) -> URL?) -> String {
    // By scalars: "\r\n" is one Character, so splitting Characters at "\n" would leave a playlist with CRLF lines, which
    // RFC 8216 allows, as one line, and its addresses unchanged.
    text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).map { scalars -> String in
      var line = String(Substring(scalars))
      let ending = line.hasSuffix("\r") ? "\r" : ""
      if !ending.isEmpty { line.removeLast() }
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if trimmed.isEmpty { return line + ending }
      if trimmed.hasPrefix("#") { return attributes(line, base: base, map: map) + ending }
      return reference(trimmed, base: base, map: map) + ending
    }.joined(separator: "\n")
  }

  private static func attributes(_ line: String, base: URL, map: (URL) -> URL?) -> String {
    var result = "", rest = Substring(line)
    while let start = rest.range(of: "URI=\"") {
      result += rest[..<start.upperBound]
      rest = rest[start.upperBound...]
      // Without its closing quote, what follows isn't left as it is: a player might take it anyway.
      guard let end = rest.firstIndex(of: "\"") else { return result + nowhere + "\"" }
      result += reference(String(rest[..<end]), base: base, map: map)
      rest = rest[end...]
    }
    return result + rest
  }

  /// The relay's address for a reference, resolved against the playlist's own address. Other schemes than HTTP's, such as
  /// `data:` or the `skd:` of FairPlay keys, load nothing from the web and stay as they are.
  static func reference(_ text: String, base: URL, map: (URL) -> URL?) -> String {
    guard let url = URL(string: text, relativeTo: base)?.absoluteURL, let scheme = url.scheme?.lowercased() else { return nowhere }
    guard scheme == "http" || scheme == "https" else { return text }
    return map(url)?.absoluteString ?? nowhere
  }

  /// Every absolute address in the manifest. Relative ones work as they are, because the relay's addresses keep the path.
  static func dash(_ text: String, base: URL, map: (URL) -> URL?) -> String {
    var result = "", rest = Substring(text)
    while let start = rest.range(of: "http", options: .caseInsensitive) {
      result += rest[..<start.lowerBound]
      let candidate = rest[start.lowerBound...]
      let end = candidate.firstIndex { $0 == "\"" || $0 == "'" || $0 == "<" || $0.isWhitespace } ?? candidate.endIndex
      let address = String(candidate[..<end])
      let lower = address.lowercased()
      if lower.hasPrefix("http://") || lower.hasPrefix("https://"), !isName(before: result) {
        // XML writes & as &amp; in addresses.
        let plain = address.replacingOccurrences(of: "&amp;", with: "&")
        let mapped = URL(string: plain).flatMap(map)?.absoluteString ?? nowhere
        result += mapped.replacingOccurrences(of: "&", with: "&amp;")
        rest = candidate[end...]
      } else {
        result += candidate.prefix(4)
        rest = candidate.dropFirst(4)
      }
    }
    return result + rest
  }

  /// Whether what comes next is the name of an XML namespace or schema: an address that nothing loads, and that has to stay.
  private static func isName(before text: String) -> Bool {
    // Such as ` xmlns:xsi="` or ` xsi:schemaLocation="`, with or without spaces around the =.
    var tail = Substring(text.suffix(80).lowercased())
    guard let quote = tail.last, quote == "\"" || quote == "'" else { return false }
    tail = tail.dropLast()
    while tail.last == " " { tail = tail.dropLast() }
    guard tail.last == "=" else { return false }
    tail = tail.dropLast()
    while tail.last == " " { tail = tail.dropLast() }
    let attribute = String(tail.reversed().prefix { !$0.isWhitespace && $0 != "<" && $0 != "\"" && $0 != "'" }.reversed())
    return attribute == "xmlns" || attribute.hasPrefix("xmlns:") || attribute.hasSuffix("schemalocation")
  }
}
