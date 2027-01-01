import Foundation

/// Addresses in what people paste or drop: one or many, and numbered series written as `file[001-100].zip`.
public enum DownloadLinks {
  /// The most addresses one paste or one series becomes.
  public static let limit = 10_000

  /// The addresses in some text, in order and without repeats, with series written out. Web, FTP, SFTP and magnet links count.
  public static func find(in text: String, limit: Int = limit) -> [URL] {
    guard text.utf8.count <= 4 << 20 else { return [] }
    var found: [URL] = []
    var seen: Set<String> = []
    func add(_ address: String) -> Bool {
      guard let url = URL(string: address), let scheme = url.scheme?.lowercased(), scheme == "magnet" || !(url.host() ?? "").isEmpty,
        seen.insert(url.absoluteString).inserted
      else { return found.count < limit }
      found.append(url)
      return found.count < limit
    }
    for token in tokens(in: text) {
      if let series = expand(token, limit: limit - found.count) {
        for address in series where !add(address) { return found }
      } else if !add(token) {
        return found
      }
    }
    return found
  }

  /// The pieces of text that look like addresses: from a known scheme to the next space, quote or angle bracket, without a
  /// sentence's last mark.
  static func tokens(in text: String) -> [String] {
    var tokens: [String] = []
    let stops = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "<>\"'“”„«»`"))
    for word in text.components(separatedBy: stops) where !word.isEmpty {
      guard let start = schemes.lazy.compactMap({ word.range(of: $0, options: .caseInsensitive)?.lowerBound }).min() else { continue }
      var token = String(word[start...])
      // Longer than any address. Left out before it's looked at, so that a long paste can't keep the loop below busy.
      guard token.utf8.count <= 8_192 else { continue }
      // The end of a sentence isn't part of the address, nor is a bracket around it, unless it's a series. Only marks and
      // closing brackets come off, so the opening ones are counted once.
      let opens = token.filter { $0 == "(" }.count, squareOpens = token.filter { $0 == "[" }.count
      var closes = token.filter { $0 == ")" }.count, squareCloses = token.filter { $0 == "]" }.count
      while let last = token.last {
        if last == ")", closes > opens {
          closes -= 1
        } else if last == "]", squareCloses > squareOpens {
          squareCloses -= 1
        } else if !".,;:!?*".contains(last) {
          break
        }
        token.removeLast()
      }
      // Something has to follow the scheme: "http://" or "magnet:?" alone is no address.
      if let colon = token.firstIndex(of: ":"), token[token.index(after: colon)...].contains(where: { $0 != "/" && $0 != "?" }) { tokens.append(token) }
    }
    return tokens
  }

  private static let schemes = ["https://", "http://", "ftps://", "ftp://", "sftp://", "magnet:?"]

  /// Writes a series out: `[1-10]`, `[001-100]` (which keeps the zeros), `[a-z]`, `[0-100:5]` with steps, and lists like
  /// `{one,two}`. Several in one address multiply. Nil if there's no series in it, or it would make more than `limit`.
  public static func expand(_ address: String, limit: Int = limit) -> [String]? {
    // The host may be written in brackets ("[2001:db8::1]"), so series are only looked for after it.
    guard let schemeEnd = address.range(of: "://"), address.utf8.count <= 4_096, limit > 0 else { return nil }
    let afterScheme = address[schemeEnd.upperBound...]
    let pathStart = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" }) ?? afterScheme.endIndex
    let head = String(address[..<pathStart])
    var parts: [[String]] = []
    var literal = ""
    var index = pathStart
    var count = 1
    while index < address.endIndex {
      let character = address[index]
      if character == "[" || character == "{", let close = address[index...].firstIndex(of: character == "[" ? "]" : "}"),
        let values = values(String(address[address.index(after: index)..<close]), list: character == "{")
      {
        parts.append([literal])
        literal = ""
        parts.append(values)
        count *= values.count
        guard count <= limit else { return nil }
        index = address.index(after: close)
      } else {
        literal.append(character)
        index = address.index(after: index)
      }
    }
    guard parts.count >= 2 else { return nil }
    parts.append([literal])
    var results = [head]
    for options in parts {
      results = results.flatMap { start in options.map { start + $0 } }
    }
    return results
  }

  /// What one bracket stands for: numbers, letters or a list. Nil if it's none of these.
  private static func values(_ inside: String, list: Bool) -> [String]? {
    if list {
      let items = inside.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
      guard items.count >= 2, items.count <= 1_000, !items.contains(where: { $0.contains("{") || $0.contains("[") }) else { return nil }
      return items
    }
    var range = Substring(inside)
    var step = 1
    if let colon = range.firstIndex(of: ":") {
      guard let parsed = Int(range[range.index(after: colon)...]), parsed >= 1, parsed <= 1_000_000 else { return nil }
      step = parsed
      range = range[..<colon]
    }
    let ends = range.split(separator: "-", omittingEmptySubsequences: false)
    guard ends.count == 2, !ends[0].isEmpty, !ends[1].isEmpty else { return nil }
    if ends[0].allSatisfy(\.isASCII), ends[0].allSatisfy(\.isNumber), ends[1].allSatisfy(\.isASCII), ends[1].allSatisfy(\.isNumber),
      ends[0].count <= 9, ends[1].count <= 9, let first = Int(ends[0]), let last = Int(ends[1]), first <= last, (last - first) / step < limit
    {
      // A leading zero means every number has as many digits.
      let width = ends[0].hasPrefix("0") && ends[0].count > 1 || ends[1].hasPrefix("0") && ends[1].count > 1 ? max(ends[0].count, ends[1].count) : 0
      return stride(from: first, through: last, by: step).map { number in
        let digits = String(number)
        return String(repeating: "0", count: max(width - digits.count, 0)) + digits
      }
    }
    if ends[0].count == 1, ends[1].count == 1, let first = ends[0].unicodeScalars.first, let last = ends[1].unicodeScalars.first, first.isASCII,
      last.isASCII, first.properties.isAlphabetic, last.properties.isAlphabetic, first.properties.isLowercase == last.properties.isLowercase,
      first.value <= last.value
    {
      return stride(from: first.value, through: last.value, by: step).compactMap { Unicode.Scalar($0).map { String(Character($0)) } }
    }
    return nil
  }
}
