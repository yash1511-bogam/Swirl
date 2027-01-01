import Foundation

/// What a feed says: RSS 2.0, RSS 1.0 and Atom, with the extensions torrent sites use (`torrent:`, `nyaa:`, Torznab and
/// Newznab attributes, ShowRSS's `tv:`, enclosures and Media RSS). Everything in it comes from a stranger, so texts are cut
/// short, lists have a limit, and a document that declares entities of its own isn't read at all: a few lines of them can
/// grow into gigabytes.
public struct FeedDocument: Sendable, Hashable {
  public var title: String?
  /// The site's own page.
  public var homepage: String?
  /// How long the feed asks to be left alone between two looks: `<ttl>`, or `sy:updatePeriod` with `sy:updateFrequency`.
  public var interval: TimeInterval?
  /// Hours (0–23, UTC) and days (1 is Sunday) in which the feed says nothing changes, from `<skipHours>` and `<skipDays>`.
  public var skipHours: Set<Int> = []
  public var skipDays: Set<Int> = []
  public var entries: [FeedEntry] = []

  public init() {}

  /// As many as a feed is read up to. Real ones have a few hundred at most.
  public static let maximumEntries = 1_000

  /// Reads a feed. Throws `FeedProblem` for what isn't one; a feed that breaks off halfway keeps what came before.
  public static func parse(_ data: Data) throws(FeedProblem) -> FeedDocument {
    guard !data.isEmpty else { throw .notAFeed }
    let prepared = try FeedMarkup.prepare(data)
    let reader = FeedReader()
    let parser = XMLParser(data: prepared)
    parser.delegate = reader
    parser.shouldResolveExternalEntities = false
    parser.shouldProcessNamespaces = false
    // On Android and Linux, the parser takes a document that ends in the middle for a whole one.
    let isComplete = parser.parse() && reader.isClosed
    if reader.declaresEntities { throw .declaresEntities }
    guard reader.isFeed || !reader.document.entries.isEmpty else { throw .notAFeed }
    if !isComplete, !reader.isFull, reader.document.entries.isEmpty, reader.document.title == nil { throw .unreadable }
    return reader.finished()
  }
}

/// One item of a feed.
public struct FeedEntry: Sendable, Hashable {
  public var title = ""
  /// A page about it.
  public var link: String?
  public var guid: String?
  /// What downloads it: a torrent file's address, or a magnet link.
  public var torrentURL: String?
  /// A magnet link, when the feed has one beside a torrent file.
  public var magnetURI: String?
  /// Lowercase hex, 40 characters for v1 and 64 for v2.
  public var infoHash: String?
  public var published: Date?
  public var size: Int64?
  public var seeds: Int?
  public var peers: Int?
  public var categories: [String] = []

  public init() {}
}

public enum FeedProblem: Error, Sendable, Hashable, LocalizedError {
  /// A web page, or anything else that isn't RSS or Atom.
  case notAFeed
  case declaresEntities
  case unreadable

  public var errorDescription: String? {
    switch self {
    case .notAFeed: String(localized: "This address doesn’t lead to an RSS or Atom feed.")
    case .declaresEntities: String(localized: "The feed declares entities of its own, which can make it grow without end, so it wasn’t read.")
    case .unreadable: String(localized: "The feed is damaged and couldn’t be read.")
    }
  }
}

/// Collects what `XMLParser` reports. Names are compared in lower case, with their prefix, because sites use the same few.
private final class FeedReader: NSObject, XMLParserDelegate {
  var document = FeedDocument()
  private(set) var root: String?
  private(set) var isFeed = false
  private(set) var isFull = false
  /// The end of its outermost element came.
  private(set) var isClosed = false
  private(set) var declaresEntities = false

  private var entry: FeedEntry?
  /// Elements inside the entry that's being read, so that one inside another doesn't end it.
  private var depth = 0
  /// The entry's description and content. Not `description`, which every NSObject has.
  private var about = ""
  private var linkIsPermanent = false
  private var path: [String] = []
  private var text = ""
  private var ttl: TimeInterval?
  private var period: TimeInterval?
  private var frequency: Double?

  /// What an element's text is kept up to. Titles and addresses are much shorter still.
  private static let textLimit = 65_536

  func finished() -> FeedDocument {
    var result = document
    var asked = ttl
    if let period {
      let each = period / max(1, min(frequency ?? 1, 10_000))
      asked = max(asked ?? 0, each)
    }
    // A week at most, whatever a feed says.
    result.interval = asked.map { min($0, 7 * 86_400) }
    // Nothing would be left to look at.
    if result.skipHours.count >= 24 { result.skipHours = [] }
    if result.skipDays.count >= 7 { result.skipDays = [] }
    return result
  }

  func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
    declaresEntities = true
    parser.abortParsing()
  }

  func parser(
    _ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
    attributes: [String: String] = [:]
  ) {
    let element = name.lowercased()
    if root == nil {
      root = element
      isFeed = ["rss", "feed", "rdf:rdf", "rdf"].contains(element)
    }
    text = ""
    path.append(element)
    var given: [String: String] = [:]
    for (key, value) in attributes.prefix(32) { given[key.lowercased()] = value }

    if element == "item" || element == "entry" {
      if entry != nil {
        depth += 1
        return
      }
      entry = FeedEntry()
      depth = 0
      about = ""
      linkIsPermanent = false
      return
    }
    guard entry != nil else {
      // Atom says where the site is in an attribute.
      if element == "link", document.homepage == nil, !path.contains("image"), let href = given["href"],
        given["rel"].map({ $0 == "alternate" }) ?? true
      {
        document.homepage = FeedText.address(href)
      }
      return
    }
    depth += 1
    switch element {
    case "enclosure", "media:content":
      guard let url = given["url"].flatMap(FeedText.address) else { break }
      let type = given["type"]?.lowercased()
      if type?.contains("bittorrent") ?? true || FeedText.isTorrentFile(url) || FeedText.isMagnet(url) { take(download: url) }
      if let length = (given["length"] ?? given["filesize"]).flatMap({ Int64($0.trimmingCharacters(in: .whitespaces)) }), length > 0 {
        fill(\.size, with: length)
      }
    case "link":
      guard let href = given["href"].flatMap(FeedText.address) else { break }
      let rel = given["rel"]?.lowercased() ?? "alternate"
      if rel == "enclosure" || given["type"]?.lowercased().contains("bittorrent") == true || FeedText.isMagnet(href) || FeedText.isTorrentFile(href) {
        take(download: href)
      } else if rel == "alternate", entry?.link == nil {
        entry?.link = href
      }
    case "category":
      // Atom's are attributes, RSS's are text.
      if let label = given["label"] ?? given["term"] { addCategory(label) }
    case "guid":
      linkIsPermanent = given["ispermalink"]?.lowercased() != "false"
    default:
      if element == "attr" || element.hasSuffix(":attr"), let attribute = given["name"]?.lowercased(), let value = given["value"] {
        takeAttribute(attribute, value)
      }
    }
  }

  func parser(_ parser: XMLParser, foundCharacters string: String) { append(string) }

  func parser(_ parser: XMLParser, foundCDATA block: Data) { append(String(decoding: block.prefix(Self.textLimit), as: UTF8.self)) }

  private func append(_ string: String) {
    guard text.utf8.count < Self.textLimit else { return }
    text += string
  }

  func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
    let element = name.lowercased()
    let value = text
    text = ""
    if path.last == element { path.removeLast() } else if let index = path.lastIndex(of: element) { path.removeSubrange(index...) }
    if path.isEmpty { isClosed = true }

    if element == "item" || element == "entry" {
      if depth > 0 {
        depth -= 1
        return
      }
      finishEntry()
      if document.entries.count >= FeedDocument.maximumEntries {
        isFull = true
        parser.abortParsing()
      }
      return
    }
    guard entry != nil else {
      channel(element, value)
      return
    }
    depth = max(0, depth - 1)
    switch element {
    case "title", "dc:title":
      if entry?.title.isEmpty ?? false { entry?.title = FeedText.line(value, limit: 1_024) }
    case "link":
      guard let address = FeedText.address(value) else { break }
      if FeedText.isMagnet(address) || FeedText.isTorrentFile(address) { take(download: address) } else if entry?.link == nil { entry?.link = address }
    case "guid", "id":
      if entry?.guid == nil { entry?.guid = FeedText.nonEmpty(FeedText.line(value, limit: 2_048)) }
    case "pubdate", "published", "dc:date", "updated", "a10:updated", "issued", "created":
      // An update doesn't change when something was first published.
      let isUpdate = element.hasSuffix("updated")
      if entry?.published == nil || !isUpdate, let date = FeedDate.parse(value) { entry?.published = date }
    case "torrent:magneturi", "magneturi", "magnet", "nyaa:magnet":
      if let address = FeedText.address(value), FeedText.isMagnet(address) { fill(\.magnetURI, with: address) }
    case "torrent:infohash", "nyaa:infohash", "infohash", "tv:info_hash", "info_hash":
      fill(\.infoHash, with: FeedText.infoHash(value))
    case "torrent:contentlength", "contentlength", "size", "nyaa:size", "torrent:size", "filesize":
      if entry?.size == nil { entry?.size = FeedSize.parse(value) }
    case "torrent:seeds", "nyaa:seeders", "seeders", "seeds", "torrent:seeders":
      if entry?.seeds == nil { entry?.seeds = FeedText.count(value) }
    case "torrent:peers", "nyaa:leechers", "leechers", "peers", "torrent:leechers":
      if entry?.peers == nil { entry?.peers = FeedText.count(value) }
    case "category", "nyaa:category", "dc:subject":
      addCategory(value)
    case "description", "summary", "content", "content:encoded", "media:description":
      if about.utf8.count < 8_192 { about += " " + String(value.prefix(8_192)) }
    default: break
    }
  }

  private func take(download address: String) {
    if FeedText.isMagnet(address) {
      if entry?.torrentURL == nil { entry?.torrentURL = address } else if entry?.torrentURL != address { fill(\.magnetURI, with: address) }
    } else if entry?.torrentURL == nil || FeedText.isMagnet(entry?.torrentURL ?? "") {
      // A torrent file is better than a link: it's complete at once, and private torrents only come that way.
      if let magnet = entry?.torrentURL { fill(\.magnetURI, with: magnet) }
      entry?.torrentURL = address
    }
  }

  private func takeAttribute(_ name: String, _ value: String) {
    switch name {
    case "seeders": fill(\.seeds, with: FeedText.count(value))
    case "peers", "leechers": fill(\.peers, with: FeedText.count(value))
    case "infohash": fill(\.infoHash, with: FeedText.infoHash(value))
    case "magneturl", "magneturi":
      if let address = FeedText.address(value), FeedText.isMagnet(address) {
        if entry?.torrentURL == nil { entry?.torrentURL = address } else { fill(\.magnetURI, with: address) }
      }
    case "size": fill(\.size, with: FeedSize.parse(value))
    case "category": addCategory(value)
    default: break
    }
  }

  /// Gives the entry a value it doesn't have yet. What it has is read first, because one step can't read and change `entry`.
  private func fill<Value>(_ field: WritableKeyPath<FeedEntry, Value?>, with value: @autoclosure () -> Value?) {
    guard var current = entry, current[keyPath: field] == nil else { return }
    current[keyPath: field] = value()
    entry = current
  }

  private func addCategory(_ raw: String) {
    guard var current = entry, current.categories.count < 16 else { return }
    let value = FeedText.line(raw, limit: 128)
    guard !value.isEmpty else { return }
    var names = [value]
    if let number = Int(value), let name = NewznabCategory.name(number) { names.append(name) }
    for name in names where !current.categories.contains(name) { current.categories.append(name) }
    entry = current
  }

  private func finishEntry() {
    guard var found = entry else { return }
    entry = nil
    if found.torrentURL == nil, let magnet = found.magnetURI {
      found.torrentURL = magnet
      found.magnetURI = nil
    }
    if found.magnetURI == found.torrentURL { found.magnetURI = nil }
    if found.infoHash == nil { found.infoHash = (found.magnetURI ?? found.torrentURL).flatMap(FeedText.infoHash(inMagnet:)) }
    // Nyaa and others link to the torrent file and give the page as the guid.
    if found.link == nil || found.link == found.torrentURL, linkIsPermanent, let guid = found.guid, let page = FeedText.address(guid), FeedText.isWebPage(page) {
      found.link = page
    }
    if found.link == found.torrentURL { found.link = nil }
    if found.size == nil || found.seeds == nil || found.peers == nil {
      let words = FeedText.withoutTags(about)
      if found.size == nil { found.size = FeedText.size(in: words) }
      if found.seeds == nil { found.seeds = FeedText.count(after: ["seeders", "seeds", "seed"], in: words) }
      if found.peers == nil { found.peers = FeedText.count(after: ["leechers", "leeches", "peers"], in: words) }
    }
    guard !found.title.isEmpty, found.torrentURL != nil || found.link != nil else { return }
    document.entries.append(found)
  }

  private func channel(_ element: String, _ value: String) {
    let isInImage = path.contains("image")
    switch element {
    case "title" where document.title == nil && !isInImage:
      document.title = FeedText.nonEmpty(FeedText.line(value, limit: 512))
    case "link" where document.homepage == nil && !isInImage:
      document.homepage = FeedText.address(value)
    case "ttl":
      if let minutes = Double(value.trimmingCharacters(in: .whitespacesAndNewlines)), minutes.isFinite, minutes >= 1 { ttl = min(minutes, 10_080) * 60 }
    case "sy:updateperiod":
      period = ["hourly": 3_600, "daily": 86_400, "weekly": 604_800, "monthly": 2_592_000, "yearly": 31_536_000][
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
    case "sy:updatefrequency":
      if let number = Double(value.trimmingCharacters(in: .whitespacesAndNewlines)), number.isFinite, number >= 1 { frequency = number }
    case "hour" where path.last == "skiphours":
      if let hour = Int(value.trimmingCharacters(in: .whitespacesAndNewlines)), (0...24).contains(hour) { document.skipHours.insert(hour % 24) }
    case "day" where path.last == "skipdays":
      let days = ["sunday": 1, "monday": 2, "tuesday": 3, "wednesday": 4, "thursday": 5, "friday": 6, "saturday": 7]
      if let day = days[value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] { document.skipDays.insert(day) }
    default: break
    }
  }
}

/// Small pieces of text from feeds, made safe to keep.
enum FeedText {
  /// One line without control characters, cut at `limit` characters.
  static func line(_ text: String, limit: Int) -> String {
    var result = String.UnicodeScalarView()
    var count = 0
    var isSpace = false
    for scalar in text.unicodeScalars {
      if count >= limit * 2 { break }
      if scalar.properties.isWhitespace || scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value) {
        isSpace = count > 0
        continue
      }
      // Ones that change the direction of the text can make a name look like another.
      if (0x202A...0x202E).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value) { continue }
      if isSpace {
        result.append(" ")
        count += 1
        isSpace = false
      }
      result.append(scalar)
      count += 1
    }
    return String(String(result).prefix(limit))
  }

  /// An address as a feed gives it, or nil when it's too long or has no scheme.
  static func address(_ text: String) -> String? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.utf8.count <= 8_192, !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 }) else { return nil }
    guard let colon = trimmed.firstIndex(of: ":"), trimmed[..<colon].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+-.".contains($0)) }),
      trimmed.first?.isLetter == true
    else { return nil }
    return trimmed
  }

  static func nonEmpty(_ text: String) -> String? { text.isEmpty ? nil : text }

  static func isMagnet(_ address: String) -> Bool { address.lowercased().hasPrefix("magnet:") }
  static func isWebPage(_ address: String) -> Bool {
    let lower = address.lowercased()
    return lower.hasPrefix("http://") || lower.hasPrefix("https://")
  }
  static func isTorrentFile(_ address: String) -> Bool {
    guard isWebPage(address) else { return false }
    let path = address.split(separator: "?", maxSplits: 1).first.map(String.init) ?? address
    return path.lowercased().hasSuffix(".torrent")
  }

  /// A count a feed gives, such as seeds. Nonsense is nil.
  static func count(_ text: String) -> Int? {
    let digits = text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: "")
    guard let number = Int(digits), (0...100_000_000).contains(number) else { return nil }
    return number
  }

  static func infoHash(_ text: String) -> String? {
    let value = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if [40, 64].contains(value.count), value.allSatisfy(\.isHexDigit) { return value }
    if value.count == 32 { return base32ToHex(value) }
    return nil
  }

  /// The v1 hash a magnet link names (`xt=urn:btih:`), in hex.
  static func infoHash(inMagnet link: String) -> String? {
    guard isMagnet(link) else { return nil }
    let lower = link.lowercased()
    guard let range = lower.range(of: "urn:btih:") else { return nil }
    let value = lower[range.upperBound...].prefix { $0.isLetter || $0.isNumber }
    return infoHash(String(value))
  }

  private static func base32ToHex(_ text: String) -> String? {
    let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567")
    var bits = 0, value = 0
    var bytes: [UInt8] = []
    for character in text {
      guard let index = alphabet.firstIndex(of: character) else { return nil }
      value = (value << 5) | index
      bits += 5
      if bits >= 8 {
        bits -= 8
        bytes.append(UInt8((value >> bits) & 0xFF))
      }
    }
    guard bytes.count == 20 else { return nil }
    let digits = Array("0123456789abcdef")
    return String(bytes.flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 0x0F)]] })
  }

  /// HTML in descriptions, as plain words.
  static func withoutTags(_ html: String) -> String {
    var result = ""
    var isInTag = false
    for character in html.prefix(8_192) {
      if character == "<" {
        isInTag = true
        result.append(" ")
      } else if character == ">" {
        isInTag = false
      } else if !isInTag {
        result.append(character)
      }
    }
    return result.lowercased()
  }

  /// "Size: 1.4 GB", as some sites only say it in words.
  static func size(in words: String) -> Int64? {
    var search = words.startIndex
    while let found = words.range(of: "size", range: search..<words.endIndex) {
      search = found.upperBound
      var index = found.upperBound
      var skipped = 0
      while index < words.endIndex, !words[index].isNumber, skipped < 16 {
        index = words.index(after: index)
        skipped += 1
      }
      guard index < words.endIndex, words[index].isNumber else { continue }
      var number = ""
      while index < words.endIndex, words[index].isNumber || words[index] == "." || words[index] == ",", number.count < 24 {
        number.append(words[index])
        index = words.index(after: index)
      }
      while index < words.endIndex, words[index] == " " || words[index] == "\u{A0}" { index = words.index(after: index) }
      var unit = ""
      while index < words.endIndex, words[index].isLetter, unit.count < 6 {
        unit.append(words[index])
        index = words.index(after: index)
      }
      if !unit.isEmpty, let size = FeedSize.parse(number + " " + unit) { return size }
    }
    return nil
  }

  /// "Seeders: 12".
  static func count(after keywords: [String], in words: String) -> Int? {
    for keyword in keywords {
      guard let found = words.range(of: keyword) else { continue }
      var index = found.upperBound
      var skipped = 0
      while index < words.endIndex, !words[index].isNumber, skipped < 12 {
        if words[index].isLetter { break }
        index = words.index(after: index)
        skipped += 1
      }
      let digits = words[index...].prefix { $0.isASCII && $0.isNumber }.prefix(9)
      if let number = Int(digits) { return number }
    }
    return nil
  }
}

/// Sizes as feeds write them: "734003200", "1.4 GiB", "700 MB", "1,4 Go", "523.5 KiB", "2,1 ГБ".
public enum FeedSize {
  public static func parse(_ text: String) -> Int64? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !trimmed.isEmpty, trimmed.count <= 40 else { return nil }
    var number = "", unit = ""
    for character in trimmed {
      if unit.isEmpty, character.isASCII, character.isNumber || character == "." || character == "," {
        number.append(character)
      } else if character == " " || character == "\u{A0}" {
        if !unit.isEmpty { break }
      } else if character.isLetter {
        unit.append(character)
      } else {
        return nil
      }
    }
    guard !number.isEmpty, let factor = units[unit] else { return nil }
    let lastComma = number.lastIndex(of: ","), lastDot = number.lastIndex(of: ".")
    if let lastComma, let lastDot {
      // Whichever comes last separates the fraction.
      number = lastComma > lastDot
        ? number.replacingOccurrences(of: ".", with: "").replacingOccurrences(of: ",", with: ".")
        : number.replacingOccurrences(of: ",", with: "")
    } else if let lastComma {
      let after = number[number.index(after: lastComma)...]
      let commas = number.filter { $0 == "," }.count
      // "1,234 MB" counts thousands, as English sites write it; "1,4 Go" has a decimal comma.
      number = commas > 1 || after.count == 3 ? number.replacingOccurrences(of: ",", with: "") : number.replacingOccurrences(of: ",", with: ".")
    } else if number.filter({ $0 == "." }).count > 1 {
      number = number.replacingOccurrences(of: ".", with: "")
    }
    guard let value = Double(number), value.isFinite, value >= 0 else { return nil }
    let bytes = value * factor
    guard bytes < 9e18 else { return nil }
    return Int64(bytes.rounded())
  }

  private static let units: [String: Double] = {
    var table: [String: Double] = ["": 1]
    let steps: [(names: [String], power: Double)] = [
      (["b", "byte", "bytes", "o", "octet", "octets", "б", "байт"], 0),
      (["k", "kb", "kib", "ko", "kio", "кб", "кбайт"], 1),
      (["m", "mb", "mib", "mo", "mio", "мб", "мбайт"], 2),
      (["g", "gb", "gib", "go", "gio", "гб", "гбайт"], 3),
      (["t", "tb", "tib", "to", "tio", "тб", "тбайт"], 4),
      (["p", "pb", "pib", "po"], 5),
    ]
    for step in steps { for name in step.names { table[name] = pow(1024, step.power) } }
    return table
  }()
}

/// When feeds say something was published. RFC 822 in its many forms, also with month names in a few other languages,
/// and ISO 8601. Worked out by hand, so it's the same on every system and needs no formatter.
public enum FeedDate {
  public static func parse(_ text: String) -> Date? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.utf8.count <= 64 else { return nil }
    if let first = trimmed.first, first.isASCII, first.isNumber, trimmed.dropFirst(4).first == "-" { return iso(trimmed) }
    return rfc822(trimmed) ?? iso(trimmed)
  }

  /// 2025-03-15, 2025-03-15T12:00:00Z, 2025-03-15 12:00:00.123+01:00
  static func iso(_ text: String) -> Date? {
    var scanner = Digits(Array(text.unicodeScalars))
    guard let year = scanner.number(4), scanner.skip("-"), let month = scanner.number(2), scanner.skip("-"), let day = scanner.number(2) else { return nil }
    var hour = 0, minute = 0, second = 0.0, offset = 0
    if scanner.skip("T") || scanner.skip("t") || scanner.skip(" ") {
      guard let h = scanner.number(2), scanner.skip(":"), let m = scanner.number(2) else { return nil }
      hour = h
      minute = m
      if scanner.skip(":") {
        guard let s = scanner.number(2) else { return nil }
        second = Double(s)
        if scanner.skip(".") || scanner.skip(",") {
          let start = scanner.index
          var fraction = 0.0, scale = 0.1
          while let digit = scanner.digit(), scanner.index - start <= 9 {
            fraction += Double(digit) * scale
            scale /= 10
          }
          second += fraction
        }
      }
      if scanner.skip("Z") || scanner.skip("z") {
      } else if let sign = scanner.sign() {
        guard let h = scanner.number(2) else { return nil }
        _ = scanner.skip(":")
        let m = scanner.number(2) ?? 0
        offset = sign * (h * 3_600 + m * 60)
      }
    }
    guard scanner.isAtEnd || scanner.rest.allSatisfy({ $0.properties.isWhitespace }) else { return nil }
    return date(year, month, day, hour, minute, second, offset: offset)
  }

  /// Sat, 15 Mar 2025 12:00:00 +0000 — with or without the weekday, the seconds or the zone.
  static func rfc822(_ text: String) -> Date? {
    var words = text.replacingOccurrences(of: ",", with: " ").split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
    if let first = words.first, first.first?.isLetter == true, month(first) == nil { words.removeFirst() }
    guard words.count >= 3 else { return nil }
    var day: Int?, monthNumber: Int?
    if let number = Int(words[0]) {
      day = number
      monthNumber = month(words[1])
    } else if let number = Int(words[1]) {
      // "Mar 15 2025", as some write it.
      monthNumber = month(words[0])
      day = number
    }
    guard let day, let monthNumber, var year = Int(words[2]) else { return nil }
    if words[2].count == 2 { year += year < 50 ? 2000 : 1900 }
    var hour = 0, minute = 0, second = 0, offset = 0
    var rest = words.dropFirst(3)
    if let time = rest.first, time.contains(":") {
      let parts = time.split(separator: ":").map { Int($0) }
      guard parts.count >= 2, parts.count <= 3, let h = parts[0], let m = parts[1] else { return nil }
      hour = h
      minute = m
      if parts.count == 3 {
        guard let s = parts[2] else { return nil }
        second = s
      }
      rest = rest.dropFirst()
    }
    if let zone = rest.first {
      guard let seconds = Self.zone(zone) else { return nil }
      offset = seconds
    }
    return date(year, monthNumber, day, hour, minute, Double(second), offset: offset)
  }

  private static func zone(_ text: String) -> Int? {
    let upper = text.uppercased()
    let named = ["GMT": 0, "UT": 0, "UTC": 0, "Z": 0, "EST": -5, "EDT": -4, "CST": -6, "CDT": -5, "MST": -7, "MDT": -6, "PST": -8, "PDT": -7, "CET": 1, "CEST": 2, "BST": 1, "JST": 9, "MSK": 3]
    if let hours = named[upper] { return hours * 3_600 }
    let scalars = Array(upper.unicodeScalars)
    guard let sign = scalars.first.flatMap({ $0 == "+" ? 1 : $0 == "-" ? -1 : nil }) else {
      // The military letters were never used the same way twice, so they count as UTC (RFC 5322).
      return scalars.count == 1 && scalars[0].properties.isAlphabetic ? 0 : nil
    }
    let digits = String(String.UnicodeScalarView(scalars.dropFirst().filter { $0 != ":" }))
    guard [2, 4].contains(digits.count), let number = Int(digits) else { return nil }
    let hours = digits.count == 2 ? number : number / 100, minutes = digits.count == 2 ? 0 : number % 100
    guard hours <= 14, minutes < 60 else { return nil }
    return sign * (hours * 3_600 + minutes * 60)
  }

  /// English, and the beginnings other languages use: German, French, Spanish, Italian and Portuguese.
  private static func month(_ text: String) -> Int? {
    let word = text.lowercased().folding(options: .diacriticInsensitive, locale: nil).trimmingCharacters(in: CharacterSet(charactersIn: "."))
    guard word.count >= 3 else { return nil }
    let starts: [(String, Int)] = [
      ("jan", 1), ("ene", 1), ("gen", 1), ("feb", 2), ("fev", 2), ("mar", 3), ("apr", 4), ("avr", 4), ("abr", 4), ("may", 5), ("mai", 5), ("mag", 5),
      ("jun", 6), ("juin", 6), ("giu", 6), ("jul", 7), ("juil", 7), ("lug", 7), ("aug", 8), ("aou", 8), ("ago", 8), ("sep", 9), ("set", 9),
      ("oct", 10), ("okt", 10), ("ott", 10), ("out", 10), ("nov", 11), ("dec", 12), ("dez", 12), ("dic", 12),
    ]
    // The longest beginning that fits, so that "juil" isn't taken for "jul…".
    return starts.filter { word.hasPrefix($0.0) }.max { $0.0.count < $1.0.count }?.1
  }

  static func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Double, offset: Int) -> Date? {
    guard (1900...2200).contains(year), (1...12).contains(month), day >= 1, day <= daysIn(month, year), (0...24).contains(hour), (0...59).contains(minute),
      second >= 0, second < 61
    else { return nil }
    let days = daysFromCivil(year, month, day)
    let seconds = Double(days) * 86_400 + Double(hour * 3_600 + minute * 60) + second - Double(offset)
    return Date(timeIntervalSince1970: seconds)
  }

  static func daysIn(_ month: Int, _ year: Int) -> Int {
    switch month {
    case 2: (year % 4 == 0 && year % 100 != 0) || year % 400 == 0 ? 29 : 28
    case 4, 6, 9, 11: 30
    default: 31
    }
  }

  /// Days since 1970-01-01 in the proleptic Gregorian calendar (Howard Hinnant's algorithm).
  static func daysFromCivil(_ year: Int, _ month: Int, _ day: Int) -> Int {
    let y = month <= 2 ? year - 1 : year
    let era = (y >= 0 ? y : y - 399) / 400
    let yearOfEra = y - era * 400
    let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
    let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
    return era * 146_097 + dayOfEra - 719_468
  }

  /// Reads numbers and signs from the front of some text.
  private struct Digits {
    let scalars: [Unicode.Scalar]
    var index = 0
    init(_ scalars: [Unicode.Scalar]) { self.scalars = scalars }
    var isAtEnd: Bool { index >= scalars.count }
    var rest: ArraySlice<Unicode.Scalar> { scalars[min(index, scalars.count)...] }

    mutating func digit() -> Int? {
      guard index < scalars.count, let value = Int(String(scalars[index])), scalars[index].isASCII else { return nil }
      index += 1
      return value
    }
    mutating func number(_ count: Int) -> Int? {
      let start = index
      var value = 0
      for _ in 0..<count {
        guard let digit = digit() else {
          index = start
          return nil
        }
        value = value * 10 + digit
      }
      return value
    }
    mutating func skip(_ scalar: Unicode.Scalar) -> Bool {
      guard index < scalars.count, scalars[index] == scalar else { return false }
      index += 1
      return true
    }
    mutating func sign() -> Int? {
      if skip("+") { return 1 }
      if skip("-") { return -1 }
      return nil
    }
  }
}

/// The categories of Newznab and Torznab, which feeds from indexers give as numbers.
enum NewznabCategory {
  static func name(_ number: Int) -> String? {
    if let name = names[number] { return name }
    // Numbers of an indexer's own are beyond these.
    guard (1_000..<9_000).contains(number) else { return nil }
    return names[number / 1_000 * 1_000]
  }

  private static let names: [Int: String] = [
    1_000: "Console", 1_010: "Console/NDS", 1_020: "Console/PSP", 1_030: "Console/Wii", 1_040: "Console/Xbox", 1_050: "Console/Xbox 360", 1_080: "Console/PS3",
    1_090: "Console/Other", 1_110: "Console/3DS", 1_120: "Console/PS Vita", 1_130: "Console/WiiU", 1_140: "Console/Xbox One", 1_180: "Console/PS4",
    2_000: "Movies", 2_010: "Movies/Foreign", 2_020: "Movies/Other", 2_030: "Movies/SD", 2_040: "Movies/HD", 2_045: "Movies/UHD", 2_050: "Movies/BluRay",
    2_060: "Movies/3D", 2_070: "Movies/DVD", 2_080: "Movies/WEB-DL",
    3_000: "Audio", 3_010: "Audio/MP3", 3_020: "Audio/Video", 3_030: "Audio/Audiobook", 3_040: "Audio/Lossless", 3_050: "Audio/Other", 3_060: "Audio/Foreign",
    4_000: "PC", 4_010: "PC/0day", 4_020: "PC/ISO", 4_030: "PC/Mac", 4_040: "PC/Mobile-Other", 4_050: "PC/Games", 4_060: "PC/Mobile-iOS", 4_070: "PC/Mobile-Android",
    5_000: "TV", 5_010: "TV/WEB-DL", 5_020: "TV/Foreign", 5_030: "TV/SD", 5_040: "TV/HD", 5_045: "TV/UHD", 5_050: "TV/Other", 5_060: "TV/Sport",
    5_070: "TV/Anime", 5_080: "TV/Documentary",
    6_000: "XXX", 7_000: "Books", 7_010: "Books/Mags", 7_020: "Books/EBook", 7_030: "Books/Comics", 7_040: "Books/Technical", 7_050: "Books/Other",
    7_060: "Books/Foreign", 8_000: "Other", 8_010: "Other/Misc", 8_020: "Other/Hashed",
  ]
}

/// Makes feeds from the wild readable for a strict XML parser, without changing what they mean. A bare "&", which many feeds
/// have in their addresses, becomes "&amp;", and HTML's names for characters become their numbers.
enum FeedMarkup {
  static func prepare(_ data: Data) throws(FeedProblem) -> Data {
    let raw = [UInt8](data)
    let decoded = try utf8(raw)
    let bytes = decoded ?? raw
    // Only made once something has to change, with everything before it.
    var output: [UInt8]?
    var index = 0
    func startCopying() {
      guard output == nil else { return }
      var copy: [UInt8] = []
      copy.reserveCapacity(bytes.count + 256)
      copy.append(contentsOf: bytes[0..<index])
      output = copy
    }
    let comment = Array("<!--".utf8), commentEnd = Array("-->".utf8), cdata = Array("<![CDATA[".utf8), cdataEnd = Array("]]>".utf8)
    let entity = Array("<!ENTITY".utf8)
    func starts(_ pattern: [UInt8], at position: Int) -> Bool {
      guard position + pattern.count <= bytes.count else { return false }
      for offset in 0..<pattern.count where bytes[position + offset] != pattern[offset] { return false }
      return true
    }
    func find(_ pattern: [UInt8], from position: Int) -> Int {
      var at = position
      while at + pattern.count <= bytes.count {
        if starts(pattern, at: at) { return at + pattern.count }
        at += 1
      }
      return bytes.count
    }
    // Looked for everywhere, also in what seems to be a comment: a quote in the doctype can begin one where the parser sees
    // none. The parser of Android and Linux doesn't say when it finds one.
    if bytes.indices.contains(where: { starts(entity, at: $0) }) { throw .declaresEntities }
    while index < bytes.count {
      let byte = bytes[index]
      if byte == UInt8(ascii: "<") {
        // Comments and CDATA are copied as they are.
        let end: Int? = starts(comment, at: index) ? find(commentEnd, from: index + comment.count) : starts(cdata, at: index) ? find(cdataEnd, from: index + cdata.count) : nil
        if let end {
          output?.append(contentsOf: bytes[index..<end])
          index = end
          continue
        }
      } else if byte == UInt8(ascii: "&") {
        let reference = Self.reference(bytes, at: index)
        switch reference {
        case .keep(let length):
          output?.append(contentsOf: bytes[index..<index + length])
          index += length
          continue
        case .replace(let length, let replacement):
          startCopying()
          output?.append(contentsOf: replacement)
          index += length
          continue
        case .bare:
          startCopying()
          output?.append(contentsOf: Array("&amp;".utf8))
          index += 1
          continue
        }
      }
      output?.append(byte)
      index += 1
    }
    return output.map { Data($0) } ?? decoded.map { Data($0) } ?? data
  }

  /// The document in UTF-8, or nil when it's written in ASCII's bytes already, so that the checks above see what the parser
  /// will. UTF-16 is turned into UTF-8, without the declaration that names it. An encoding that writes markup in other bytes,
  /// such as UTF-7, UTF-32 or IBM's for mainframes, and NUL, which XML never has, make it unreadable.
  static func utf8(_ bytes: [UInt8]) throws(FeedProblem) -> [UInt8]? {
    var isBigEndian: Bool?
    if bytes.count >= 2 {
      switch (bytes[0], bytes[1]) {
      case (0xFE, 0xFF), (0x00, 0x3C): isBigEndian = true
      case (0xFF, 0xFE), (0x3C, 0x00): isBigEndian = false
      default: break
      }
    }
    guard let bigEndian = isBigEndian else {
      if bytes.contains(0) || declaresOtherBytes(bytes) { throw .unreadable }
      return nil
    }
    var units: [UInt16] = []
    units.reserveCapacity(bytes.count / 2)
    var index = 0
    while index + 1 < bytes.count {
      let first = UInt16(bytes[index]), second = UInt16(bytes[index + 1])
      units.append(bigEndian ? first << 8 | second : second << 8 | first)
      index += 2
    }
    var text = String(decoding: units, as: UTF16.self)
    if text.unicodeScalars.first == "\u{FEFF}" { text.unicodeScalars.removeFirst() }
    if text.hasPrefix("<?xml"), let end = text.range(of: "?>") { text.removeSubrange(..<end.upperBound) }
    let result = Array(text.utf8)
    guard !result.contains(0) else { throw .unreadable }
    return result
  }

  /// Whether the declaration at the start names an encoding in which "<" isn't the byte it is in ASCII.
  private static func declaresOtherBytes(_ bytes: [UInt8]) -> Bool {
    let start = String(decoding: bytes.prefix(256), as: UTF8.self).lowercased()
    guard let opening = start.range(of: "<?xml"), start[..<opening.lowerBound].allSatisfy({ $0 == "\u{FEFF}" }),
      let closing = start.range(of: "?>", range: opening.upperBound..<start.endIndex),
      let label = start[opening.upperBound..<closing.lowerBound].range(of: "encoding")
    else { return false }
    var rest = start[label.upperBound..<closing.lowerBound].drop { $0 == " " || $0 == "=" || $0 == "\t" }
    guard let quote = rest.first, quote == "\"" || quote == "'" else { return false }
    rest = rest.dropFirst()
    let name = String(rest.prefix { $0 != quote }.filter { $0.isLetter || $0.isNumber })
    if name.contains("utf7") || name.contains("utf32") || name.contains("ucs4") || name.contains("ebcdic") { return true }
    let mainframe: Set<Int> = [37, 273, 277, 278, 280, 284, 285, 290, 297, 420, 423, 424, 500, 870, 871, 875, 880, 905, 918, 1025, 1026, 1047]
    for prefix in ["ibm", "cp", "csibm"] where name.hasPrefix(prefix) {
      if let number = Int(name.dropFirst(prefix.count)), mainframe.contains(number) || (1_140...1_149).contains(number) { return true }
    }
    return false
  }

  private enum Reference {
    case keep(Int)
    case replace(Int, [UInt8])
    case bare
  }

  private static func reference(_ bytes: [UInt8], at start: Int) -> Reference {
    var end = start + 1
    while end < bytes.count, end - start <= 33, bytes[end] != UInt8(ascii: ";") {
      let byte = bytes[end]
      let isNameByte = (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A) || byte == UInt8(ascii: "#")
      guard isNameByte else { return .bare }
      end += 1
    }
    guard end < bytes.count, bytes[end] == UInt8(ascii: ";"), end > start + 1 else { return .bare }
    let name = String(decoding: bytes[(start + 1)..<end], as: UTF8.self)
    let length = end - start + 1
    if name.hasPrefix("#") {
      let body = name.dropFirst()
      let isHex = body.first == "x" || body.first == "X"
      let digits = isHex ? body.dropFirst() : body
      // Ones XML doesn't allow would stop the parser.
      guard !digits.isEmpty, let value = UInt32(digits, radix: isHex ? 16 : 10), Unicode.Scalar(value) != nil, value >= 0x20 || [0x9, 0xA, 0xD].contains(value)
      else { return .bare }
      return .keep(length)
    }
    if ["amp", "lt", "gt", "quot", "apos"].contains(name) { return .keep(length) }
    guard let value = html[name] else { return .bare }
    return .replace(length, Array("&#\(value);".utf8))
  }

  private static let html: [String: Int] = [
    "nbsp": 160, "iexcl": 161, "cent": 162, "pound": 163, "yen": 165, "sect": 167, "copy": 169, "laquo": 171, "reg": 174, "deg": 176, "plusmn": 177,
    "sup2": 178, "sup3": 179, "acute": 180, "micro": 181, "para": 182, "middot": 183, "raquo": 187, "frac12": 189, "iquest": 191, "Agrave": 192,
    "Aacute": 193, "Acirc": 194, "Atilde": 195, "Auml": 196, "Aring": 197, "AElig": 198, "Ccedil": 199, "Egrave": 200, "Eacute": 201, "Ecirc": 202,
    "Euml": 203, "Igrave": 204, "Iacute": 205, "Icirc": 206, "Iuml": 207, "Ntilde": 209, "Ograve": 210, "Oacute": 211, "Ocirc": 212, "Otilde": 213,
    "Ouml": 214, "times": 215, "Oslash": 216, "Ugrave": 217, "Uacute": 218, "Ucirc": 219, "Uuml": 220, "Yacute": 221, "szlig": 223, "agrave": 224,
    "aacute": 225, "acirc": 226, "atilde": 227, "auml": 228, "aring": 229, "aelig": 230, "ccedil": 231, "egrave": 232, "eacute": 233, "ecirc": 234,
    "euml": 235, "igrave": 236, "iacute": 237, "icirc": 238, "iuml": 239, "ntilde": 241, "ograve": 242, "oacute": 243, "ocirc": 244, "otilde": 245,
    "ouml": 246, "divide": 247, "oslash": 248, "ugrave": 249, "uacute": 250, "ucirc": 251, "uuml": 252, "yacute": 253, "yuml": 255, "ndash": 8_211,
    "mdash": 8_212, "lsquo": 8_216, "rsquo": 8_217, "sbquo": 8_218, "ldquo": 8_220, "rdquo": 8_221, "bdquo": 8_222, "bull": 8_226, "hellip": 8_230,
    "trade": 8_482, "euro": 8_364, "larr": 8_592, "rarr": 8_594,
  ]
}
