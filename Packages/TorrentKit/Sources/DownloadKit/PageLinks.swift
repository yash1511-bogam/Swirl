import Foundation

/// The files linked on a web page, sorted by kind, so that people can choose which kinds to download. Links to other pages
/// are left out. A page comes from a stranger: only so much of it is read, and only so many links are taken.
public struct PageLinks: Sendable, Hashable {
  public struct Link: Sendable, Hashable {
    public var url: URL
    /// The file's name, from its address.
    public var name: String
    /// What the link says on the page, if anything.
    public var text: String?
    public var kind: ContentKind

    /// One that another device read, such as a paired server.
    public init(url: URL, name: String, text: String? = nil, kind: ContentKind) {
      self.url = url
      self.name = name
      self.text = text
      self.kind = kind
    }
  }

  /// In the order they're on the page, without repeats.
  public var links: [Link]

  public static let pageLimit = 8 << 20, linkLimit = 5_000
  static let tagLimit = 500_000

  /// The links that another device read, such as a paired server, as many as a page may have here.
  public init(links: [Link]) { self.links = Array(links.prefix(Self.linkLimit)) }

  /// The kinds there are links of, the most common first.
  public var kinds: [ContentKind] {
    var counts: [ContentKind: Int] = [:]
    for link in links { counts[link.kind, default: 0] += 1 }
    return counts.sorted { ($1.value, $0.key.rawValue) < ($0.value, $1.key.rawValue) }.map(\.key)
  }

  public func links(of kinds: Set<ContentKind>) -> [Link] { links.filter { kinds.contains($0.kind) } }

  /// Reads the links of a page that was loaded from `base`.
  public init(html: Data, base: URL) {
    var scanner = HTMLScanner(bytes: [UInt8](html.prefix(Self.pageLimit)))
    var base = base
    var hasBase = false
    var seen: Set<String> = []
    var found: [Link] = []

    func consider(_ value: String?, text: String?) {
      guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty, value.utf8.count <= 4_096 else { return }
      let lower = value.lowercased()
      if lower.hasPrefix("magnet:?") {
        guard let url = URL(string: value), seen.insert(url.absoluteString).inserted else { return }
        let name = URLComponents(string: value)?.queryItems?.first(where: { $0.name == "dn" })?.value.flatMap { DownloadNames.clean($0) }
        found.append(Link(url: url, name: name ?? "magnet", text: text, kind: .torrent))
        return
      }
      guard let resolved = URL(string: value, relativeTo: base)?.absoluteURL, var parts = URLComponents(url: resolved, resolvingAgainstBaseURL: true),
        let scheme = parts.scheme?.lowercased(), ["http", "https", "ftp", "ftps", "sftp"].contains(scheme), !(parts.host ?? "").isEmpty
      else { return }
      parts.fragment = nil
      parts.user = nil
      parts.password = nil
      guard let url = parts.url, seen.insert(url.absoluteString).inserted else { return }
      let name = url.lastPathComponent
      let ending = DownloadNames.ending(of: name)
      // Addresses without a file's ending, or with a page's, lead to other pages.
      guard !ending.isEmpty, !DownloadNames.scriptEndings.contains(ending), let kind = ContentSniffer.kind(ofEnding: ending), kind != .webPage,
        let cleaned = DownloadNames.clean(name)
      else { return }
      found.append(Link(url: url, name: cleaned, text: text, kind: kind))
    }

    var tags = 0
    while found.count < Self.linkLimit, tags < Self.tagLimit, let tag = scanner.nextTag() {
      tags += 1
      switch tag.name {
      case "base" where !hasBase:
        if let href = tag.attributes["href"], let url = URL(string: href, relativeTo: base)?.absoluteURL,
          ["http", "https"].contains(url.scheme?.lowercased() ?? "")
        {
          base = url
          hasBase = true
        }
      case "a":
        consider(tag.attributes["href"], text: scanner.peekText(untilClosing: "a"))
      case "area":
        consider(tag.attributes["href"], text: tag.attributes["alt"])
      case "img", "video", "audio", "source", "embed", "track":
        consider(tag.attributes["src"], text: tag.attributes["alt"] ?? tag.attributes["title"])
      default:
        break
      }
    }
    links = found
  }
}

/// Finds the tags of an HTML page and their attributes, the way a browser would read them closely enough for links.
/// Every step moves on, so no page makes it go round in circles.
struct HTMLScanner {
  struct Tag {
    var name: String
    var attributes: [String: String]
  }

  let bytes: [UInt8]
  private var index = 0

  init(bytes: [UInt8]) { self.bytes = bytes }

  /// Elements whose content isn't HTML, so a "<a" inside them is no link.
  private static let rawText: Set<String> = ["script", "style", "textarea", "title", "xmp", "template"]

  mutating func nextTag() -> Tag? {
    while index < bytes.count {
      guard let open = bytes[index...].firstIndex(of: UInt8(ascii: "<")) else {
        index = bytes.count
        return nil
      }
      index = open + 1
      guard index < bytes.count else { return nil }
      if has("!--") {
        skip(past: "-->")
        continue
      }
      let first = bytes[index]
      if first == UInt8(ascii: "!") || first == UInt8(ascii: "?") || first == UInt8(ascii: "/") {
        skip(past: ">")
        continue
      }
      guard Self.isLetter(first) else { continue }
      let start = index
      while index < bytes.count, Self.isNameCharacter(bytes[index]), index - start < 64 { index += 1 }
      let name = String(decoding: bytes[start..<index], as: UTF8.self).lowercased()
      let attributes = readAttributes()
      if Self.rawText.contains(name) { skip(past: "</" + name) }
      return Tag(name: name, attributes: attributes)
    }
    return nil
  }

  private mutating func readAttributes() -> [String: String] {
    var attributes: [String: String] = [:]
    var count = 0
    while index < bytes.count, count < 256 {
      count += 1
      skipSpaces()
      guard index < bytes.count else { break }
      let character = bytes[index]
      if character == UInt8(ascii: ">") {
        index += 1
        break
      }
      if character == UInt8(ascii: "/") || character == UInt8(ascii: "=") {
        index += 1
        continue
      }
      let start = index
      while index < bytes.count, !Self.isSpace(bytes[index]), ![UInt8(ascii: "="), UInt8(ascii: ">"), UInt8(ascii: "/")].contains(bytes[index]) {
        index += 1
      }
      let name = String(decoding: bytes[start..<index], as: UTF8.self).lowercased()
      skipSpaces()
      var value = ""
      if index < bytes.count, bytes[index] == UInt8(ascii: "=") {
        index += 1
        skipSpaces()
        if index < bytes.count, bytes[index] == UInt8(ascii: "\"") || bytes[index] == UInt8(ascii: "'") {
          let quote = bytes[index]
          index += 1
          let valueStart = index
          while index < bytes.count, bytes[index] != quote { index += 1 }
          value = Self.decode(bytes[valueStart..<index])
          if index < bytes.count { index += 1 }
        } else {
          let valueStart = index
          while index < bytes.count, !Self.isSpace(bytes[index]), bytes[index] != UInt8(ascii: ">") { index += 1 }
          value = Self.decode(bytes[valueStart..<index])
        }
      }
      if !name.isEmpty, name.utf8.count <= 64, attributes.count < 32, attributes[name] == nil { attributes[name] = value }
    }
    return attributes
  }

  /// The text up to `</name>`, without tags, read ahead without moving on, so that what's inside is still found as tags.
  func peekText(untilClosing name: String) -> String? {
    var text: [UInt8] = []
    var position = index
    var inTag = false
    let end = min(bytes.count, index + 4_096)
    let closing = Array(("</" + name).utf8)
    while position < end {
      let byte = bytes[position]
      if !inTag, byte == UInt8(ascii: "<") {
        if position + closing.count <= bytes.count, zip(bytes[position..<position + closing.count], closing).allSatisfy({ $0 | 0x20 == $1 | 0x20 }) {
          break
        }
        inTag = true
      } else if inTag {
        if byte == UInt8(ascii: ">") { inTag = false }
      } else {
        text.append(byte)
      }
      position += 1
    }
    let words = Self.decode(text[...]).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    return words.isEmpty ? nil : String(words.prefix(200))
  }

  private func has(_ text: String) -> Bool {
    let pattern = Array(text.utf8)
    return index + pattern.count <= bytes.count && zip(bytes[index..<index + pattern.count], pattern).allSatisfy { $0 | 0x20 == $1 | 0x20 }
  }

  private mutating func skip(past text: String) {
    let pattern = Array(text.utf8)
    while index < bytes.count {
      if has(text) {
        index += pattern.count
        // A closing tag ends at its ">".
        if text.hasPrefix("</") { skip(past: ">") }
        return
      }
      index += 1
    }
  }

  private mutating func skipSpaces() {
    while index < bytes.count, Self.isSpace(bytes[index]) { index += 1 }
  }

  private static func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0C || byte == 0x0D }
  private static func isLetter(_ byte: UInt8) -> Bool { (byte | 0x20) >= UInt8(ascii: "a") && (byte | 0x20) <= UInt8(ascii: "z") }
  private static func isNameCharacter(_ byte: UInt8) -> Bool {
    isLetter(byte) || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")) || byte == UInt8(ascii: "-") || byte == UInt8(ascii: ":")
  }

  /// Text with its character references written out: `&amp;`, `&#38;`, `&#x26;` and the few names that addresses use.
  static func decode(_ slice: ArraySlice<UInt8>) -> String {
    let text = String(decoding: slice, as: UTF8.self)
    guard text.contains("&") else { return text }
    var result = ""
    var rest = text[...]
    while let ampersand = rest.firstIndex(of: "&") {
      result += rest[..<ampersand]
      let after = rest[rest.index(after: ampersand)...]
      guard let semicolon = after.prefix(12).firstIndex(of: ";") else {
        result += "&"
        rest = after
        continue
      }
      let name = after[..<semicolon]
      var replacement: String?
      if name.hasPrefix("#x") || name.hasPrefix("#X") {
        replacement = UInt32(name.dropFirst(2), radix: 16).flatMap { Unicode.Scalar($0) }.map { String(Character($0)) }
      } else if name.hasPrefix("#") {
        replacement = UInt32(name.dropFirst()).flatMap { Unicode.Scalar($0) }.map { String(Character($0)) }
      } else {
        replacement = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " "][String(name)]
      }
      if let replacement {
        result += replacement
        rest = after[after.index(after: semicolon)...]
      } else {
        result += "&"
        rest = after
      }
    }
    return result + rest
  }
}
