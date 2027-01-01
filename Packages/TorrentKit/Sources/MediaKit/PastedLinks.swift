import Foundation

/// The web links in some text, and whether there was anything else in it.
public struct PastedLinks: Equatable, Sendable {
  public static let maximum = 50

  /// In the order they appear, without repeats.
  public private(set) var links: [String] = []
  /// Whether there were words, or other kinds of addresses, besides the links.
  public private(set) var hasOtherText = false
  public private(set) var hasMagnetLink = false

  public init(_ text: String) {
    var rest = text
    let found = Self.find(in: text)
    var seen: Set<String> = []
    for range in found {
      guard let link = YTDLP.webURL(String(text[range]))?.absoluteString else { continue }
      if links.count < Self.maximum, seen.insert(link).inserted { links.append(link) }
    }
    // From the end, so that earlier ranges stay valid.
    for range in found.reversed() where YTDLP.webURL(String(text[range])) != nil { rest.removeSubrange(range) }
    hasMagnetLink = rest.localizedCaseInsensitiveContains("magnet:?")
    hasOtherText = rest.contains { $0.isLetter || $0.isNumber }
  }

  /// Where links are, without email addresses, which are links too but have nothing to download.
  private static func find(in text: String) -> [Range<String.Index>] {
    #if os(Android) || os(Linux)
    WebLinks.find(in: text)
    #else
    guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return [] }
    return detector.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
      match.url?.scheme == "mailto" ? nil : Range(match.range, in: text)
    }
    #endif
  }
}

/// Finds links where the system has nothing for it: Android's Foundation.
enum WebLinks {
  static func find(in text: String) -> [Range<String.Index>] {
    let link = /(?i)[a-z][a-z0-9+.\-]*:(?:\/\/)?[^\s<>"“”„«»]+|(?:[a-z0-9\-]+\.)+[a-z]{2,}(?::\d+)?(?:[\/?#][^\s<>"“”„«»]*)?/
    return text.matches(of: link).compactMap { match in
      var range = match.range
      if range.lowerBound > text.startIndex, "@".contains(text[text.index(before: range.lowerBound)]) { return nil }
      if range.upperBound < text.endIndex, text[range.upperBound] == "@" { return nil }
      // The end of a sentence isn't part of the link, nor is a bracket around it.
      while let last = text[range].last {
        let isOpen = last == ")" && text[range].filter { $0 == "(" }.count < text[range].filter { $0 == ")" }.count
        guard ".,;:!?'’*]}".contains(last) || isOpen else { break }
        range = range.lowerBound..<text.index(before: range.upperBound)
      }
      return range.isEmpty ? nil : range
    }
  }
}
