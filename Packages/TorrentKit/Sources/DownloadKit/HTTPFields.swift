import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Everything here reads what servers write, so every value has a length limit and is checked before it's used.

/// Small pieces of HTTP's grammar (RFC 9110 section 5).
enum HTTPText {
  /// A character of a token, which names of headers and parameters are made of.
  static func isToken(_ byte: UInt8) -> Bool {
    switch byte {
    case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"): true
    default: "!#$%&'*+-.^_`|~".utf8.contains(byte)
    }
  }

  /// A value that can be sent in a header: no line breaks or other control characters, and not too long.
  static func fieldValue(_ text: String, limit: Int) -> String? {
    let value = text.trimmingCharacters(in: .whitespaces)
    guard !value.isEmpty, value.utf8.count <= limit,
      value.unicodeScalars.allSatisfy({ $0 == "\t" || ($0.value >= 0x20 && $0.value != 0x7F) })
    else { return nil }
    return value
  }

  /// Splits a list where `separator` isn't inside quotes or angle brackets.
  static func split(_ text: Substring, separator: Character, limit: Int) -> [Substring] {
    var parts: [Substring] = []
    var inQuotes = false, inAngles = false, escaped = false
    var start = text.startIndex, index = text.startIndex
    while index < text.endIndex {
      let character = text[index]
      if escaped {
        escaped = false
      } else if inQuotes {
        if character == "\\" { escaped = true } else if character == "\"" { inQuotes = false }
      } else if inAngles {
        if character == ">" { inAngles = false }
      } else if character == "\"" {
        inQuotes = true
      } else if character == "<" {
        inAngles = true
      } else if character == separator {
        parts.append(text[start..<index])
        start = text.index(after: index)
        if parts.count >= limit { return parts }
      }
      index = text.index(after: index)
    }
    parts.append(text[start...])
    return parts
  }

  /// The text of a quoted string, or the value itself if it isn't one.
  static func unquote(_ text: Substring) -> String {
    let trimmed = text.trimmingCharacters(in: .whitespaces)
    guard trimmed.count >= 2, trimmed.hasPrefix("\""), trimmed.hasSuffix("\"") else { return trimmed }
    var result = "", escaped = false
    for character in trimmed.dropFirst().dropLast() {
      if escaped {
        result.append(character)
        escaped = false
      } else if character == "\\" {
        escaped = true
      } else {
        result.append(character)
      }
    }
    return result
  }

  /// `a=b; c="d"`, with names in lower case. The first of two parameters with the same name counts.
  static func parameters(_ text: Substring) -> [String: String] {
    var result: [String: String] = [:]
    for part in split(text, separator: ";", limit: 32) {
      guard let equals = part.firstIndex(of: "=") else {
        let name = part.trimmingCharacters(in: .whitespaces).lowercased()
        if !name.isEmpty, result[name] == nil { result[name] = "" }
        continue
      }
      let name = part[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
      guard !name.isEmpty, name.utf8.count <= 64, result[name] == nil else { continue }
      result[name] = unquote(part[part.index(after: equals)...])
    }
    return result
  }

  /// A number of bytes, written in digits only.
  static func byteCount(_ text: Substring) -> Int64? {
    let digits = text.trimmingCharacters(in: .whitespaces)
    guard !digits.isEmpty, digits.utf8.count <= 16, digits.utf8.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }),
      let value = Int64(digits), value <= DownloadLimits.largestFile
    else { return nil }
    return value
  }
}

/// `Content-Range: bytes 0-499/1234`, `bytes 0-499/*` or, with 416, `bytes */1234` (RFC 9110 14.4).
struct ContentRange: Sendable, Hashable {
  /// The bytes in this answer. Nil for `*`.
  var range: Range<Int64>?
  /// The whole file's size. Nil for `*`.
  var size: Int64?

  init?(_ text: String) {
    let value = text.trimmingCharacters(in: .whitespaces)
    guard value.utf8.count <= 100, value.lowercased().hasPrefix("bytes ") else { return nil }
    let rest = value.dropFirst(6).trimmingCharacters(in: .whitespaces)
    let halves = rest.split(separator: "/", omittingEmptySubsequences: false)
    guard halves.count == 2 else { return nil }
    if halves[1] == "*" {
      size = nil
    } else {
      guard let total = HTTPText.byteCount(halves[1]) else { return nil }
      size = total
    }
    if halves[0] == "*" {
      guard size != nil else { return nil }
      range = nil
    } else {
      let ends = halves[0].split(separator: "-", omittingEmptySubsequences: false)
      guard ends.count == 2, let first = HTTPText.byteCount(ends[0]), let last = HTTPText.byteCount(ends[1]), first <= last else { return nil }
      if let size, last >= size { return nil }
      range = first..<(last + 1)
    }
  }
}

/// An entity tag: `"xyz"`, or `W/"xyz"` for a weak one, which can't prove that bytes are the same (RFC 9110 8.8.3).
struct EntityTag: Sendable, Hashable {
  /// As it was sent, with its quotes.
  var value: String
  var isWeak: Bool

  init?(_ text: String) {
    var tag = text.trimmingCharacters(in: .whitespaces)
    guard tag.utf8.count <= 512 else { return nil }
    var weak = false
    if tag.hasPrefix("W/") {
      weak = true
      tag.removeFirst(2)
    }
    guard tag.utf8.count >= 2, tag.hasPrefix("\""), tag.hasSuffix("\""), !tag.dropFirst().dropLast().contains("\""),
      tag.unicodeScalars.allSatisfy({ $0.value >= 0x21 && $0.value != 0x7F })
    else { return nil }
    value = tag
    isWeak = weak
  }
}

/// What proves that a file on a server is still the same one (RFC 9110 8.8): a strong ETag, or a modification time that's at
/// least a second older than the answer that gave it. Parts are only joined while it stays the same.
public struct DownloadValidator: Sendable, Codable, Hashable {
  public var etag: String?
  public var lastModified: Date?

  public init(etag: String? = nil, lastModified: Date? = nil) {
    self.etag = etag
    self.lastModified = lastModified
  }

  /// What goes in `If-Range`: the ETag if there is one, since that's exact.
  var ifRange: String? { etag ?? lastModified.map(HTTPDate.format) }

  /// Whether another answer's validator says it's the same file. Where both have an ETag, that decides.
  func isSame(as other: DownloadValidator?) -> Bool {
    guard let other else { return false }
    if let etag, let theirs = other.etag { return etag == theirs }
    if etag == nil, other.etag == nil, let lastModified, let theirs = other.lastModified { return abs(lastModified.timeIntervalSince(theirs)) < 1 }
    return false
  }
}

/// Dates the way HTTP writes them (RFC 9110 5.6.7): the usual form, and the two old ones that must still be read.
enum HTTPDate {
  private static let months: [Substring: Int] = [
    "Jan": 1, "Feb": 2, "Mar": 3, "Apr": 4, "May": 5, "Jun": 6, "Jul": 7, "Aug": 8, "Sep": 9, "Oct": 10, "Nov": 11, "Dec": 12,
  ]
  private static let monthNames = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
  private static let weekdays = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]

  static func parse(_ text: String) -> Date? {
    let value = text.trimmingCharacters(in: .whitespaces)
    guard value.utf8.count <= 64 else { return nil }
    let words = value.split(separator: " ")
    var day: Int?, month: Int?, year: Int?, time: [Int]?
    if words.count == 6, words[5] == "GMT" {
      // Sun, 06 Nov 1994 08:49:37 GMT
      (day, month, year, time) = (Int(words[1]), months[words[2]], Int(words[3]), clock(words[4]))
    } else if words.count == 4, words[3] == "GMT" {
      // Sunday, 06-Nov-94 08:49:37 GMT
      let date = words[1].split(separator: "-")
      guard date.count == 3 else { return nil }
      let short = Int(date[2]).map { $0 < 100 ? ($0 < 70 ? 2000 + $0 : 1900 + $0) : $0 }
      (day, month, year, time) = (Int(date[0]), months[date[1]], short, clock(words[2]))
    } else if words.count == 5 {
      // Sun Nov  6 08:49:37 1994
      (day, month, year, time) = (Int(words[2]), months[words[1]], Int(words[4]), clock(words[3]))
    }
    guard let day, let month, let year, let time, (1...31).contains(day), (1970...9999).contains(year) else { return nil }
    let seconds = daysFromCivil(year, month, day) * 86_400 + time[0] * 3_600 + time[1] * 60 + time[2]
    return Date(timeIntervalSince1970: TimeInterval(seconds))
  }

  private static func clock(_ text: Substring) -> [Int]? {
    let parts = text.split(separator: ":", omittingEmptySubsequences: false)
    guard parts.count == 3, parts.allSatisfy({ $0.count == 2 && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }) else { return nil }
    let values = parts.compactMap { Int($0) }
    guard values.count == 3, values[0] < 24, values[1] < 60, values[2] <= 60 else { return nil }
    return values
  }

  /// The usual form: `Sun, 06 Nov 1994 08:49:37 GMT`.
  static func format(_ date: Date) -> String {
    let seconds = Int(date.timeIntervalSince1970.rounded(.down))
    let days = seconds >= 0 ? seconds / 86_400 : (seconds - 86_399) / 86_400
    let rest = seconds - days * 86_400
    let (year, month, day) = civilFromDays(days)
    let weekday = ((days % 7) + 7 + 4) % 7
    func two(_ number: Int) -> String { number < 10 ? "0\(number)" : "\(number)" }
    return "\(weekdays[weekday]), \(two(day)) \(monthNames[month - 1]) \(year) \(two(rest / 3_600)):\(two(rest / 60 % 60)):\(two(rest % 60)) GMT"
  }

  /// Days since 1970 for a date of the Gregorian calendar, without a calendar object (Howard Hinnant's method).
  static func daysFromCivil(_ year: Int, _ month: Int, _ day: Int) -> Int {
    let y = month <= 2 ? year - 1 : year
    let era = (y >= 0 ? y : y - 399) / 400
    let yearOfEra = y - era * 400
    let dayOfYear = (153 * ((month + 9) % 12) + 2) / 5 + day - 1
    let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
    return era * 146_097 + dayOfEra - 719_468
  }

  static func civilFromDays(_ days: Int) -> (year: Int, month: Int, day: Int) {
    let z = days + 719_468
    let era = (z >= 0 ? z : z - 146_096) / 146_097
    let dayOfEra = z - era * 146_097
    let yearOfEra = (dayOfEra - dayOfEra / 1_460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
    let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
    let shifted = (5 * dayOfYear + 2) / 153
    let day = dayOfYear - (153 * shifted + 2) / 5 + 1
    let month = shifted < 10 ? shifted + 3 : shifted - 9
    return (yearOfEra + era * 400 + (month <= 2 ? 1 : 0), month, day)
  }
}

/// The name a server suggests for a file (RFC 6266), preferring the form with a character set (RFC 8187).
enum ContentDisposition {
  static func fileName(_ header: String) -> String? {
    guard header.utf8.count <= 4_096 else { return nil }
    let parameters = HTTPText.parameters(header[...])
    if let extended = parameters["filename*"], let name = decodeExtended(extended), !name.isEmpty { return name }
    if let plain = parameters["filename"], !plain.isEmpty { return repairLatin1(plain) }
    return nil
  }

  /// `UTF-8''na%C3%AFve.txt`.
  static func decodeExtended(_ value: String) -> String? {
    let parts = value.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
    guard parts.count == 3, let bytes = percentDecoded(parts[2]) else { return nil }
    switch parts[0].lowercased() {
    case "utf-8": return String(bytes: bytes, encoding: .utf8)
    case "iso-8859-1": return String(bytes: bytes, encoding: .isoLatin1)
    default: return nil
    }
  }

  private static func percentDecoded(_ text: Substring) -> [UInt8]? {
    let utf8 = Array(text.utf8)
    var bytes: [UInt8] = []
    var index = 0
    while index < utf8.count {
      if utf8[index] == UInt8(ascii: "%") {
        guard index + 2 < utf8.count, let byte = UInt8(String(decoding: utf8[(index + 1)...(index + 2)], as: UTF8.self), radix: 16) else { return nil }
        bytes.append(byte)
        index += 3
      } else {
        bytes.append(utf8[index])
        index += 1
      }
    }
    return bytes
  }

  /// Servers often send a name's UTF-8 as it is, which arrives read as Latin-1. Such a name is read again.
  static func repairLatin1(_ text: String) -> String {
    guard text.unicodeScalars.contains(where: { $0.value >= 0x80 }), text.unicodeScalars.allSatisfy({ $0.value <= 0xFF }) else { return text }
    let bytes = text.unicodeScalars.map { UInt8($0.value) }
    return String(bytes: bytes, encoding: .utf8) ?? text
  }
}

/// Checksums that servers send along (RFC 9530, and the older RFC 3230 and RFC 1864).
enum DigestFields {
  /// What `Want-Repr-Digest` asks for: SHA-256 most, SHA-512 nearly as much.
  static let wanted = "sha-256=10, sha-512=9"

  /// `Repr-Digest` and `Content-Digest`: `sha-256=:base64:, sha-512=:base64:`. Unknown kinds and broken values are left out.
  static func structured(_ text: String) -> [DownloadDigest] {
    guard text.utf8.count <= 4_096 else { return [] }
    var found: [DownloadDigest] = []
    for member in HTTPText.split(text[...], separator: ",", limit: 16) {
      guard let equals = member.firstIndex(of: "=") else { continue }
      let name = member[..<equals].trimmingCharacters(in: .whitespaces)
      var value = member[member.index(after: equals)...].trimmingCharacters(in: .whitespaces)
      if let semicolon = value.firstIndex(of: ";") { value = String(value[..<semicolon]) }
      guard value.count >= 2, value.hasPrefix(":"), value.hasSuffix(":"), let algorithm = DownloadDigest.Algorithm(name: name),
        let bytes = Data(base64Encoded: String(value.dropFirst().dropLast())), bytes.count == algorithm.byteCount
      else { continue }
      found.append(DownloadDigest(algorithm, bytes, from: .server))
    }
    return found
  }

  /// `Digest: SHA-256=base64, MD5=base64`, which some servers still send.
  static func legacy(_ text: String) -> [DownloadDigest] {
    guard text.utf8.count <= 4_096 else { return [] }
    var found: [DownloadDigest] = []
    for member in HTTPText.split(text[...], separator: ",", limit: 16) {
      guard let equals = member.firstIndex(of: "=") else { continue }
      let name = member[..<equals].trimmingCharacters(in: .whitespaces)
      let value = member[member.index(after: equals)...].trimmingCharacters(in: .whitespaces)
      guard let algorithm = DownloadDigest.Algorithm(name: name) else { continue }
      if let digest = DownloadDigest(text: value, as: algorithm, from: .server) { found.append(digest) }
    }
    return found
  }

  /// `Content-MD5: base64`.
  static func contentMD5(_ text: String) -> DownloadDigest? {
    let value = text.trimmingCharacters(in: .whitespaces)
    guard value.utf8.count <= 64, let bytes = Data(base64Encoded: value), bytes.count == 16 else { return nil }
    return DownloadDigest(.md5, bytes, from: .server)
  }
}

/// `Link: <https://mirror.example/file>; rel=duplicate; pri=1; geo=de` (RFC 8288, and RFC 6249 for mirrors).
enum LinkField {
  struct Link: Sendable, Hashable {
    var url: URL
    var relations: Set<String>
    var parameters: [String: String]
  }

  static func parse(_ text: String, base: URL?) -> [Link] {
    guard text.utf8.count <= 16_384 else { return [] }
    var links: [Link] = []
    for entry in HTTPText.split(text[...], separator: ",", limit: 32) {
      let trimmed = entry.trimmingCharacters(in: .whitespaces)
      guard trimmed.hasPrefix("<"), let close = trimmed.firstIndex(of: ">") else { continue }
      let target = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
      guard target.utf8.count <= 2_048, let url = URL(string: target, relativeTo: base)?.absoluteURL else { continue }
      let parameters = HTTPText.parameters(trimmed[trimmed.index(after: close)...])
      let relations = Set((parameters["rel"] ?? "").lowercased().split(separator: " ").map(String.init))
      links.append(Link(url: url, relations: relations, parameters: parameters))
    }
    return links
  }
}

/// What an answer says about the file, read once, when it arrives.
struct ResponseFacts: Sendable {
  var status: Int
  var url: URL?
  /// `Content-Length`: the bytes of this answer's body.
  var length: Int64?
  var range: ContentRange?
  var etag: EntityTag?
  var lastModified: Date?
  var date: Date?
  var acceptsRanges = false
  var refusesRanges = false
  /// The media type in lower case, without its parameters.
  var type: String?
  /// A `Content-Encoding` other than none, which makes byte positions meaningless.
  var encoding: String?
  var fileName: String?
  var retryAfter: TimeInterval?
  /// Checksums of the whole file.
  var digests: [DownloadDigest] = []
  /// Checksums of only this answer's part of it (`Content-Digest` of a 206).
  var partDigests: [DownloadDigest] = []
  var links: [LinkField.Link] = []
  var location: String?
  var asksForBasic = false
  /// `Alt-Svc`: where else the server answers, such as over HTTP/3 (RFC 7838), as it wrote it.
  var alternatives: String?

  init(_ response: HTTPURLResponse) {
    func header(_ name: String, limit: Int = 4_096) -> String? {
      guard let value = response.value(forHTTPHeaderField: name), value.utf8.count <= limit else { return nil }
      return value
    }
    status = response.statusCode
    url = response.url
    alternatives = header("Alt-Svc", limit: 1_024)
    length = header("Content-Length", limit: 32).flatMap { HTTPText.byteCount($0[...]) }
    range = header("Content-Range", limit: 100).flatMap { ContentRange($0) }
    etag = header("ETag", limit: 512).flatMap { EntityTag($0) }
    lastModified = header("Last-Modified", limit: 64).flatMap { HTTPDate.parse($0) }
    date = header("Date", limit: 64).flatMap { HTTPDate.parse($0) }
    let ranges = header("Accept-Ranges", limit: 64)?.lowercased() ?? ""
    acceptsRanges = ranges.contains("bytes")
    refusesRanges = ranges.trimmingCharacters(in: .whitespaces) == "none"
    if let type = header("Content-Type", limit: 256)?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased(),
      type.contains("/"), type.utf8.count <= 128
    {
      self.type = type
    }
    if let encoding = header("Content-Encoding", limit: 64)?.trimmingCharacters(in: .whitespaces).lowercased(), !encoding.isEmpty,
      encoding != "identity"
    {
      self.encoding = encoding
    }
    fileName = header("Content-Disposition").flatMap { ContentDisposition.fileName($0) }
    retryAfter = header("Retry-After", limit: 64).flatMap { RetryAfter.seconds($0) }
    digests = (header("Repr-Digest").map { DigestFields.structured($0) } ?? []) + (header("Digest").map { DigestFields.legacy($0) } ?? [])
    let content = header("Content-Digest").map { DigestFields.structured($0) } ?? []
    if status == 206 {
      partDigests = content
    } else if encoding == nil {
      // Without an encoding, the content of a whole answer is the file.
      digests += content
      if let md5 = header("Content-MD5", limit: 64).flatMap({ DigestFields.contentMD5($0) }) { digests.append(md5) }
    }
    links = header("Link", limit: 16_384).map { LinkField.parse($0, base: response.url) } ?? []
    location = header("Location", limit: 8_192)
    asksForBasic = header("WWW-Authenticate", limit: 4_096)?.lowercased().contains("basic") ?? false
  }

  /// Made by hand, for answers that don't come from URLSession, and for tests.
  init(status: Int) { self.status = status }

  var isSuccess: Bool { (200..<300).contains(status) }
  var isRedirect: Bool { [301, 302, 303, 307, 308].contains(status) && location != nil }

  /// What proves that the file is still the same one, if anything does (RFC 9110 8.8.1 and 8.8.2.2).
  var validator: DownloadValidator? {
    let strongTag = etag.flatMap { $0.isWeak ? nil : $0.value }
    var modified: Date?
    if let lastModified, let date, date.timeIntervalSince(lastModified) >= 1 { modified = lastModified }
    guard strongTag != nil || modified != nil else { return nil }
    return DownloadValidator(etag: strongTag, lastModified: modified)
  }

  /// The whole file's size: from `Content-Range`, or from `Content-Length` of a whole answer.
  var size: Int64? {
    if let size = range?.size { return size }
    return status == 200 && encoding == nil ? length : nil
  }

  /// Mirrors the server names for the same file (RFC 6249).
  var duplicates: [DownloadMirror] {
    links.filter { $0.relations.contains("duplicate") }.prefix(16).map { link in
      let priority = link.parameters["pri"].flatMap { Int($0) }
      let place = link.parameters["geo"].flatMap { $0.count == 2 ? $0.lowercased() : nil }
      return DownloadMirror(link.url, priority: priority, location: place)
    }
  }

  /// Metalink files that describe the file (RFC 6249).
  var metalinks: [URL] {
    links.filter { link in
      link.relations.contains("describedby") && Metalink.mediaTypes.contains(link.parameters["type"]?.lowercased() ?? "")
    }.prefix(2).map(\.url)
  }
}

enum RetryAfter {
  /// Seconds from now, from a number of seconds or a date. Nil if it's neither.
  static func seconds(_ text: String, now: Date = Date()) -> TimeInterval? {
    let value = text.trimmingCharacters(in: .whitespaces)
    if !value.isEmpty, value.utf8.count <= 10, value.utf8.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }) {
      return TimeInterval(Int(value) ?? 0)
    }
    if let date = HTTPDate.parse(value) { return max(0, date.timeIntervalSince(now)) }
    return nil
  }
}
