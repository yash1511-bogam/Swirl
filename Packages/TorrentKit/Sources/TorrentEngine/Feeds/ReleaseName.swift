import Foundation

/// What a release's name says about it: the series, which episode, season, day or part it is, and its quality. It knows
/// the ways scene groups, fansubs and sites in many languages write them: "S01E02", "1x02", "Staffel 2 Folge 5",
/// "Saison 1 Épisode 3", "Temporada 1 Capitulo 5", "Cap.102", "Сезон 1, Серии 1-8", "第2期 第5話", "第5集", "시즌2 3화",
/// "[Group] Show - 05v2", "2024.03.15", "Part II" and more.
public struct ReleaseName: Sendable, Hashable {
  /// The series' name as the title writes it, without the group in front.
  public var show = ""
  /// The name for comparing: in lower case, without accents, punctuation or a year at the end.
  public var showKey = ""
  /// Further names for comparing, when a title gives several ("Шоу / Show").
  public var aliases: [String] = []
  public var episode: EpisodeNumber?
  public var year: Int?
  /// Lines of the picture: 2160, 1080, 720…
  public var resolution: Int?
  public var source: ReleaseSource?
  public var codec: ReleaseCodec?
  public var isHDR = false
  /// How often it was corrected: PROPER, REPACK, RERIP, REAL, or v2 and v3 of fansubs.
  public var version = 0

  /// Titles are only read this far.
  static let maximumLength = 512

  public init(_ title: String) {
    let original = Array(FeedText.line(title, limit: Self.maximumLength))
    let scan = ReleaseScan(original)
    let found = scan.episode()
    episode = found?.number
    let tags = scan.quality(after: found?.start)
    resolution = tags.resolution
    source = tags.source
    codec = tags.codec
    isHDR = tags.isHDR
    version = tags.version
    year = tags.year ?? found?.number.year
    // The name ends where the episode begins, or a season before it ("Temporada 2 … Cap.201"), or its tags do.
    let cut = [found?.start, scan.seasonOnly()?.start].compactMap { $0 }.min() ?? original.count
    let names = ReleaseScan.show(from: original, upTo: max(0, min(cut, original.count)), tags: tags.positions)
    show = names.show
    showKey = Self.key(names.show)
    aliases = names.parts.map(Self.key).filter { !$0.isEmpty && $0 != showKey }
  }

  /// Every name this release could be compared by.
  public var keys: [String] { ([showKey] + aliases).filter { !$0.isEmpty } }

  /// Whether this release belongs to a series with this name.
  public func belongs(to series: String) -> Bool {
    let wanted = Self.key(series)
    return !wanted.isEmpty && keys.contains(wanted)
  }

  /// "law and order", from "Law & Order", "Law.and.Order" and "LAW AND ORDER (2019)".
  public static func key(_ name: String) -> String {
    let folded = name.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
      .replacingOccurrences(of: "&", with: " and ")
    var result = ""
    var isSpace = false
    for character in folded.prefix(Self.maximumLength) {
      if "'’`´".contains(character) { continue }
      if character.isLetter || character.isNumber {
        if isSpace, !result.isEmpty { result.append(" ") }
        isSpace = false
        result.append(character)
      } else {
        isSpace = true
      }
    }
    var words = result.split(separator: " ")
    // A year at the end only sometimes belongs to the name.
    if words.count > 1, let last = words.last, last.count == 4, let year = Int(last), (1900...2100).contains(year) { words.removeLast() }
    return words.joined(separator: " ")
  }

  /// "S1E2", "S1E2-3", "E5", "S1", "S1-3", "2024-03-15", "P2", or "" when it's none of them.
  public var summary: String { episode?.summary ?? "" }

  /// "1080p WEB-DL HEVC", for showing.
  public var qualitySummary: String {
    var parts: [String] = []
    if let resolution { parts.append(resolution == 2160 ? "2160p" : "\(resolution)p") }
    if let source { parts.append(source.title) }
    if let codec { parts.append(codec.title) }
    if isHDR { parts.append("HDR") }
    return parts.joined(separator: " ")
  }
}

/// Which episode or episodes a release is.
public enum EpisodeNumber: Sendable, Hashable {
  /// One episode, or several in a row. Without a season for numbers that count across seasons, as fansubs often do.
  case episodes(season: Int?, first: Int, last: Int)
  /// A whole season, or several.
  case seasons(first: Int, last: Int)
  /// Shows that go by the day, such as the news.
  case date(year: Int, month: Int, day: Int)
  case part(Int)

  public var summary: String {
    switch self {
    case .episodes(let season, let first, let last):
      let range = last > first ? "\(first)-\(last)" : "\(first)"
      return season.map { "S\($0)E\(range)" } ?? "E\(range)"
    case .seasons(let first, let last): return last > first ? "S\(first)-\(last)" : "S\(first)"
    case .date(let year, let month, let day): return "\(year)-\(Self.two(month))-\(Self.two(day))"
    case .part(let number): return "P\(number)"
    }
  }

  /// "S01E02", "S01", "2024-03-15" or "Part 2", for people.
  public var title: String {
    switch self {
    case .episodes(let season, let first, let last):
      let range = last > first ? "E\(Self.two(first))-E\(Self.two(last))" : "E\(Self.two(first))"
      return season.map { "S\(Self.two($0))\(range)" } ?? range
    case .seasons(let first, let last): return last > first ? "S\(Self.two(first))-S\(Self.two(last))" : "S\(Self.two(first))"
    case .date: return summary
    case .part(let number): return String(localized: "Part \(number)")
    }
  }

  /// One key for each episode it is, so that a release of several counts for each of them. Numbers without a season count
  /// as the first season's. At most 500, for a hostile title.
  public var keys: [String] {
    switch self {
    case .episodes(let season, let first, let last): return (first...max(first, min(last, first + 499))).map { "S\(season ?? 1)E\($0)" }
    case .seasons(let first, let last): return (first...max(first, min(last, first + 99))).map { "S\($0)" }
    case .date: return ["D" + summary]
    case .part(let number): return ["P\(number)"]
    }
  }

  /// The seasons whose every episode it brings.
  var wholeSeasons: [Int] {
    if case .seasons(let first, let last) = self { return Array(first...max(first, min(last, first + 99))) }
    return []
  }

  var isWholeSeason: Bool { if case .seasons = self { true } else { false } }

  var year: Int? { if case .date(let year, _, _) = self { year } else { nil } }

  /// Whether all of it comes before this start, so that a rule leaves it out.
  func isBefore(_ start: SeriesStart) -> Bool {
    switch (self, start) {
    case (.episodes(let season, _, let last), .episode(let startSeason, let startEpisode)):
      let mine = season ?? 1
      return mine < startSeason || (mine == startSeason && last < startEpisode)
    case (.seasons(_, let last), .episode(let startSeason, _)): return last < startSeason
    case (.date(let year, let month, let day), .date(let startYear, let startMonth, let startDay)):
      return (year, month, day) < (startYear, startMonth, startDay)
    default: return false
    }
  }

  private static func two(_ number: Int) -> String { number < 10 ? "0\(number)" : "\(number)" }
}

/// Where a release comes from, from the best to the worst.
public enum ReleaseSource: String, Sendable, Codable, CaseIterable {
  case remux, bluray, web, webrip, tv, dvd, screener, cam

  public var title: String {
    switch self {
    case .remux: "Remux"
    case .bluray: "Blu-ray"
    case .web: "WEB-DL"
    case .webrip: "WEBRip"
    case .tv: "HDTV"
    case .dvd: "DVD"
    case .screener: "Screener"
    case .cam: "CAM"
    }
  }

  /// Copies filmed in a cinema or meant for critics.
  public var isPoor: Bool { self == .cam || self == .screener }
}

public enum ReleaseCodec: String, Sendable, Codable, CaseIterable {
  case av1, hevc, avc, xvid

  public var title: String {
    switch self {
    case .av1: "AV1"
    case .hevc: "HEVC"
    case .avc: "H.264"
    case .xvid: "XviD"
    }
  }
}

/// Reads a title character by character, in lower case, with full-width forms made narrow and "_" as a space. Positions
/// are the same as in the title, so that the series' name can be cut from it.
struct ReleaseScan {
  /// The title as it is, for telling "WEB" from "Charlotte's Web".
  let raw: [Character]
  /// Folded for comparing.
  let c: [Character]

  init(_ characters: [Character]) {
    raw = characters
    c = characters.map(Self.fold)
  }

  var count: Int { c.count }

  static func fold(_ character: Character) -> Character {
    if character == "_" { return " " }
    let scalars = character.unicodeScalars
    if scalars.count == 1, let scalar = scalars.first {
      let value = scalar.value
      if value < 0x80 { return (0x41...0x5A).contains(value) ? Character(Unicode.Scalar(UInt8(value + 0x20))) : character }
      if (0xFF10...0xFF19).contains(value) { return Character(Unicode.Scalar(UInt8(value - 0xFF10 + 0x30))) }
      if (0xFF21...0xFF3A).contains(value) { return Character(Unicode.Scalar(UInt8(value - 0xFF21 + 0x61))) }
      if (0xFF41...0xFF5A).contains(value) { return Character(Unicode.Scalar(UInt8(value - 0xFF41 + 0x61))) }
      if value == 0x3000 { return " " }
    }
    let lower = String(character).lowercased()
    let folded = lower.folding(options: .diacriticInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    if folded.count == 1, let first = folded.first { return first }
    if lower.count == 1, let first = lower.first { return first }
    return character
  }

  static func folded(_ word: String) -> [Character] { Array(word).map(fold) }

  // MARK: Reading

  func isAlnum(_ i: Int) -> Bool { i >= 0 && i < count && (c[i].isLetter || c[i].isNumber) }
  func isLetter(_ i: Int) -> Bool { i >= 0 && i < count && c[i].isLetter }
  func isDigit(_ i: Int) -> Bool { i >= 0 && i < count && c[i].isASCII && c[i].isNumber }
  func isStart(_ i: Int) -> Bool { !isAlnum(i - 1) }
  func isEnd(_ i: Int) -> Bool { !isAlnum(i) }
  func character(_ i: Int) -> Character? { i >= 0 && i < count ? c[i] : nil }

  /// One to `limit` digits, and not more.
  func digits(at i: Int, most limit: Int) -> (value: Int, end: Int)? {
    var j = i, value = 0
    while isDigit(j) {
      guard j - i < limit else { return nil }
      value = value * 10 + (c[j].wholeNumberValue ?? 0)
      j += 1
    }
    return j > i ? (value, j) : nil
  }

  func has(_ word: [Character], at i: Int) -> Bool {
    guard i >= 0, i + word.count <= count else { return false }
    for k in 0..<word.count where c[i + k] != word[k] { return false }
    return true
  }

  /// The first of these words that starts at `i`, the longest first.
  func word(_ words: [[Character]], at i: Int, whole: Bool) -> Int? {
    for word in words where has(word, at: i) {
      // Scripts without spaces have no edges to look for.
      let isScriptWithoutSpaces = word.first.map { !$0.isASCII && Self.isWideScript($0) } ?? false
      if whole, !isScriptWithoutSpaces, !(isStart(i) && isEnd(i + word.count)) { continue }
      return i + word.count
    }
    return nil
  }

  static func isWideScript(_ character: Character) -> Bool {
    guard let value = character.unicodeScalars.first?.value else { return false }
    return (0x3040...0x30FF).contains(value) || (0x3400...0x9FFF).contains(value) || (0xAC00...0xD7AF).contains(value) || (0x1100...0x11FF).contains(value)
  }

  func skip(_ separators: Set<Character>, from i: Int, most: Int) -> Int {
    var j = i
    while j < count, j - i < most, separators.contains(c[j]) { j += 1 }
    return j
  }

  /// A number written in digits, and after some words also as "two", "II" or "二".
  func number(at i: Int, most: Int, words: Bool) -> (value: Int, end: Int)? {
    if let found = digits(at: i, most: most), !isLetter(found.end) || Self.isWideScript(character(found.end) ?? " ") { return found }
    if let found = Self.chinese(c, at: i) { return found }
    guard words else { return nil }
    for (index, word) in Self.numberWords.enumerated() where has(word, at: i) && isEnd(i + word.count) { return (index + 1, i + word.count) }
    for (index, word) in Self.romans.enumerated() where has(word, at: i) && isEnd(i + word.count) { return (index + 1, i + word.count) }
    return nil
  }

  /// "1-8", "01~12", "1 - 3": the last of several in a row. Seasons are only written without spaces: "S2 - 05" is an episode.
  func range(from first: (value: Int, end: Int), most: Int, allowsSpaces: Bool = true) -> (value: Int, end: Int) {
    let dash = allowsSpaces ? skip([" "], from: first.end, most: 1) : first.end
    guard let mark = character(dash), "-~–—".contains(mark) else { return first }
    var next = allowsSpaces ? skip([" "], from: dash + 1, most: 1) : dash + 1
    // "E01-E12", "S01-S03"
    if character(next) == "e" || character(next) == "s" { next += 1 }
    guard let last = digits(at: next, most: most), last.value > first.value, last.value - first.value <= 500, !isLetter(last.end) || Self.isWideScript(character(last.end) ?? " ")
    else { return first }
    return last
  }

  // MARK: Episodes

  struct Found {
    var number: EpisodeNumber
    var start: Int
    var end: Int
  }

  func episode() -> Found? {
    if let both = seasonAndEpisode() { return both }
    let season = seasonOnly()
    // The episode after the season comes first: in "Staffel 2 Folge 5", "2 Folge" isn't the second episode.
    let episode = season.flatMap { episodeOnly(from: $0.end) } ?? episodeOnly()
    if let season, let episode, abs(episode.start - season.end) <= 24 || abs(season.start - episode.end) <= 24,
      case .seasons(let first, _) = season.number, case .episodes(_, let from, let to) = episode.number
    {
      return Found(number: .episodes(season: first, first: from, last: to), start: min(season.start, episode.start), end: max(season.end, episode.end))
    }
    if let episode { return episode }
    if let date = date() { return date }
    if let season {
      // "第二季 05", "Season 2 - 05" without a word for the episode.
      let next = skip([" ", "-", "."], from: season.end, most: 3)
      if case .seasons(let first, let last) = season.number, first == last, let number = digits(at: next, most: 3), number.value > 0,
        isEnd(number.end) || character(number.end) == "v", !Self.isResolution(number.value, after: character(number.end))
      {
        return Found(number: .episodes(season: first, first: number.value, last: number.value), start: season.start, end: number.end)
      }
      return season
    }
    return part()
  }

  /// "S01E02", "S01.E02", "S01 EP02", "S01E02E03", "S01E02-E03", "S01E02-03", "1x02", "1x02-1x03", "Cap.102".
  func seasonAndEpisode() -> Found? {
    for i in 0..<count where isStart(i) {
      if c[i] == "s", let season = digits(at: i + 1, most: 4) {
        var j = season.end
        if let mark = character(j), ".- ".contains(mark), character(j + 1) == "e" { j += 1 }
        guard character(j) == "e" else { continue }
        j += 1
        if character(j) == "p" { j += 1 }
        j = skip([".", " "], from: j, most: 1)
        guard let first = digits(at: j, most: 4) else { continue }
        var last = first
        // More episodes glued on: "E02E03E04".
        while character(last.end) == "e", let next = digits(at: last.end + 1, most: 4), next.value > last.value, next.value - first.value <= 500 { last = next }
        last = range(from: last, most: 4)
        if isLetter(last.end), character(last.end) != "v", character(last.end) != "e", !Self.isWideScript(character(last.end) ?? " ") { continue }
        return Found(number: .episodes(season: season.value, first: first.value, last: last.value), start: i, end: last.end)
      }
      if let season = digits(at: i, most: 2), let mark = character(season.end), mark == "x" || mark == "×", let first = digits(at: season.end + 1, most: 3),
        !isLetter(first.end) || character(first.end) == "v"
      {
        var last = first
        // "1x02-1x03"
        if character(first.end) == "-", let again = digits(at: first.end + 1, most: 2), character(again.end) == "x", let next = digits(at: again.end + 1, most: 3),
          again.value == season.value, next.value > first.value
        {
          last = next
        } else {
          last = range(from: first, most: 3)
        }
        return Found(number: .episodes(season: season.value, first: first.value, last: last.value), start: i, end: last.end)
      }
      // Spanish releases write the season and the episode as one number: "Cap.102" is the second episode of the first.
      if has(Self.cap, at: i) {
        let j = skip([".", " "], from: i + 3, most: 1)
        if let number = digits(at: j, most: 4), number.end - j >= 3, isEnd(number.end) {
          return Found(number: .episodes(season: number.value / 100, first: number.value % 100, last: number.value % 100), start: i, end: number.end)
        }
      }
    }
    return nil
  }

  /// A season without an episode: "S01", "S01-S03", "Season 2", "Staffel 1", "2nd Season", "1 сезон", "2. Sezon", "第2期", "第二季",
  /// "시즌2", "2기".
  func seasonOnly() -> Found? {
    for i in 0..<count {
      if isStart(i), c[i] == "s", let season = digits(at: i + 1, most: 2), !isLetter(season.end) {
        let last = range(from: season, most: 2, allowsSpaces: false)
        return Found(number: .seasons(first: season.value, last: last.value), start: i, end: last.end)
      }
      if let end = word(Self.seasonBefore, at: i, whole: true) {
        let j = skip([" ", ".", ":", "-", "#"], from: end, most: 2)
        if let number = number(at: j, most: 3, words: true) {
          let last = range(from: number, most: 3, allowsSpaces: false)
          return Found(number: .seasons(first: number.value, last: last.value), start: i, end: last.end)
        }
      }
      if c[i] == "第", let number = number(at: i + 1, most: 3, words: false), let mark = character(number.end), mark == "季" || mark == "期" {
        return Found(number: .seasons(first: number.value, last: number.value), start: i, end: number.end + 1)
      }
      if isStart(i), let number = digits(at: i, most: 2) {
        // "2nd Season", "2ª temporada", "2. Staffel", "1 сезон", "2기"
        var j = number.end
        if let suffix = Self.ordinals.first(where: { has($0, at: j) }) { j += suffix.count }
        if character(j) == "기" || character(j) == "期" { return Found(number: .seasons(first: number.value, last: number.value), start: i, end: j + 1) }
        j = skip([" ", "."], from: j, most: 2)
        if let end = word(Self.seasonAfter, at: j, whole: true) { return Found(number: .seasons(first: number.value, last: number.value), start: i, end: end) }
      }
      if isStart(i) {
        for (index, word) in Self.ordinalWords.enumerated() where has(word, at: i) && isEnd(i + word.count) {
          let j = skip([" "], from: i + word.count, most: 1)
          if let end = self.word(Self.seasonAfter, at: j, whole: true) { return Found(number: .seasons(first: index + 1, last: index + 1), start: i, end: end) }
        }
      }
    }
    return nil
  }

  /// An episode without a season: "Episode 5", "Folge 12", "Серии 1-8", "5 серия", "5. Bölüm", "第5話", "第05集", "5화", "제5화",
  /// "E05", "EP 05", "#05", "[05]", and fansubs' " - 05". From `start` on.
  func episodeOnly(from start: Int = 0) -> Found? {
    for i in min(max(start, 0), count)..<count {
      if let end = word(Self.episodeBefore, at: i, whole: true) {
        let j = skip([" ", ".", ":", "#", "-"], from: end, most: 2)
        if let number = number(at: j, most: 4, words: false), !Self.isYear(number.value, digits: number.end - j) {
          let last = range(from: number, most: 4)
          return Found(number: .episodes(season: nil, first: number.value, last: last.value), start: i, end: last.end)
        }
      }
      // "E05", "EP05", "Ep.05", "Ep 05"
      if isStart(i), c[i] == "e" {
        var j = i + 1
        let isLong = character(j) == "p"
        if isLong { j += 1 }
        if isLong { j = skip([".", " "], from: j, most: 1) }
        if let number = digits(at: j, most: 4), !isLetter(number.end) || character(number.end) == "v", !Self.isYear(number.value, digits: number.end - j) {
          let last = range(from: number, most: 4)
          return Found(number: .episodes(season: nil, first: number.value, last: last.value), start: i, end: last.end)
        }
      }
      if c[i] == "第" || c[i] == "제", let number = number(at: i + 1, most: 4, words: false) {
        let last = range(from: number, most: 4)
        if let mark = character(last.end), "話话集回화회".contains(mark) {
          return Found(number: .episodes(season: nil, first: number.value, last: last.value), start: i, end: last.end + 1)
        }
      }
      if isStart(i), let number = digits(at: i, most: 4) {
        let last = range(from: number, most: 4)
        if let mark = character(last.end), "話话集화회".contains(mark) {
          return Found(number: .episodes(season: nil, first: number.value, last: last.value), start: i, end: last.end + 1)
        }
        var j = last.end
        if character(j) == "." { j += 1 }
        j = skip([" "], from: j, most: 1)
        if let end = word(Self.episodeAfter, at: j, whole: true) {
          return Found(number: .episodes(season: nil, first: number.value, last: last.value), start: i, end: end)
        }
      }
      if c[i] == "#", let number = digits(at: i + 1, most: 4), isEnd(number.end), !Self.isYear(number.value, digits: number.end - i - 1) {
        return Found(number: .episodes(season: nil, first: number.value, last: number.value), start: i, end: number.end)
      }
      // " - 05", " - 05v2", " - 01~12": fansubs write the episode after a dash.
      if c[i] == "-", character(i - 1) == " ", character(i + 1) == " ", let number = digits(at: i + 2, most: 4),
        !Self.isYear(number.value, digits: number.end - i - 2), !Self.isResolution(number.value, after: character(number.end)),
        isEnd(number.end) || (character(number.end) == "v" && isDigit(number.end + 1))
      {
        let last = range(from: number, most: 4)
        return Found(number: .episodes(season: nil, first: number.value, last: last.value), start: i, end: last.end)
      }
      // "[05]", "【05】", "[01-12]"
      if c[i] == "[" || c[i] == "【", let number = digits(at: i + 1, most: 4), !Self.isYear(number.value, digits: number.end - i - 1) {
        let last = range(from: number, most: 4)
        var j = last.end
        if character(j) == "v", isDigit(j + 1) { j += 2 }
        if let mark = character(j), mark == "]" || mark == "】" {
          return Found(number: .episodes(season: nil, first: number.value, last: last.value), start: i, end: j + 1)
        }
      }
    }
    return nil
  }

  /// 2024.03.15, 2024-03-15, 2024 03 15, 15.03.2024
  func date() -> Found? {
    for i in 0..<count where isStart(i) && isDigit(i) {
      if let year = digits(at: i, most: 4), year.end - i == 4, (1950...2100).contains(year.value), let mark = character(year.end), ".- /".contains(mark),
        let month = digits(at: year.end + 1, most: 2), character(month.end) == mark, let day = digits(at: month.end + 1, most: 2), isEnd(day.end),
        valid(year.value, month.value, day.value)
      {
        return Found(number: .date(year: year.value, month: month.value, day: day.value), start: i, end: day.end)
      }
      if let first = digits(at: i, most: 2), let mark = character(first.end), ".-/".contains(mark), let second = digits(at: first.end + 1, most: 2),
        character(second.end) == mark, let year = digits(at: second.end + 1, most: 4), year.end - second.end - 1 == 4, isEnd(year.end),
        (1950...2100).contains(year.value)
      {
        // Day first, as most of the world writes it, unless it can't be.
        let (day, month) = first.value > 12 || second.value <= 12 ? (first.value, second.value) : (second.value, first.value)
        if valid(year.value, month, day) { return Found(number: .date(year: year.value, month: month, day: day), start: i, end: year.end) }
      }
    }
    return nil
  }

  /// "Part 2", "Pt.II", "Part Two", "Teil 2", "Partie 2", "Parte 2", "Часть 2", "भाग 2", "第2部"
  func part() -> Found? {
    for i in 0..<count {
      if let end = word(Self.partWords, at: i, whole: true) {
        let j = skip([" ", ".", ":", "-"], from: end, most: 2)
        if let number = number(at: j, most: 2, words: true), number.value > 0 { return Found(number: .part(number.value), start: i, end: number.end) }
      }
      if c[i] == "第", let number = number(at: i + 1, most: 2, words: false), character(number.end) == "部" {
        return Found(number: .part(number.value), start: i, end: number.end + 1)
      }
    }
    return nil
  }

  private func valid(_ year: Int, _ month: Int, _ day: Int) -> Bool { (1...12).contains(month) && day >= 1 && day <= FeedDate.daysIn(month, year) }

  static func isYear(_ value: Int, digits: Int) -> Bool { digits == 4 && (1900...2100).contains(value) }

  static func isResolution(_ value: Int, after: Character?) -> Bool {
    guard let after, after == "p" || after == "i" || after == "k" else { return false }
    return [360, 480, 540, 576, 720, 1080, 1440, 2160, 4320, 4, 8].contains(value)
  }

  /// "一" to "九十九".
  static func chinese(_ c: [Character], at i: Int) -> (value: Int, end: Int)? {
    let digits: [Character: Int] = ["一": 1, "二": 2, "两": 2, "三": 3, "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9]
    var j = i, value = 0, current = 0
    while j < c.count, j - i < 4 {
      if let digit = digits[c[j]] {
        current = digit
      } else if c[j] == "十" {
        value += (current == 0 ? 1 : current) * 10
        current = 0
      } else {
        break
      }
      j += 1
    }
    value += current
    return j > i && value > 0 ? (value, j) : nil
  }

  // MARK: Words

  static let cap = folded("cap")
  static let seasonBefore = words(
    "seasons season series staffeln staffel saisons saison temporadas temporada stagioni stagione seizoen sezonul sezon säsong sesong kausi сезоны сезон シーズン 시즌 सीज़न सीजन")
  static let seasonAfter = words("seasons season staffel saison temporada stagione sezon sezonu сезон сезона sezona")
  static let episodeBefore = words(
    "episodes episode épisodes épisode episodios episodio episódios episódio episodi folgen folge capítulos capítulo capitulos capitulo cap puntata aflevering afl odcinek odc bölüm avsnitt jakso серии серия серий эпизоды эпизод выпуск エピソード 에피소드 एपिसोड")
  static let episodeAfter = words("серии серия серий bölüm bolum folge episode odcinek")
  static let partWords = words("partie parte part pt teil deel część czesc часть भाग パート")
  static let ordinals = words("st nd rd th ª º a o")
  /// In their order: the first is 1.
  static let ordinalWords = numbered("first second third fourth fifth sixth seventh eighth ninth tenth")
  static let numberWords = numbered(
    "one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen twenty")
  static let romans = numbered("i ii iii iv v vi vii viii ix x xi xii xiii xiv xv xvi xvii xviii xix xx")

  /// Folded the way titles are, the longest first so that "seasons" wins over "season".
  private static func words(_ list: String) -> [[Character]] { numbered(list).sorted { $0.count > $1.count } }

  private static func numbered(_ list: String) -> [[Character]] { list.split(separator: " ").map { folded(String($0)) } }

  // MARK: Quality

  struct Tags {
    var resolution: Int?
    var source: ReleaseSource?
    var codec: ReleaseCodec?
    var isHDR = false
    var version = 0
    var year: Int?
    /// Where each of them begins: the series' name ends at the first one after it begins.
    var positions: [Int] = []
  }

  /// - Parameter anchor: Where the episode begins. Words that are also tags, such as "web" or "ts", only count as tags after
  /// it, after a resolution, or in capitals.
  func quality(after anchor: Int?) -> Tags {
    var tags = Tags()
    var anchor = anchor
    func note(_ position: Int) { if position > 0 { tags.positions.append(position) } }
    var tokens: [(text: String, start: Int, end: Int)] = []
    var i = 0
    while i < count {
      guard isAlnum(i) else {
        i += 1
        continue
      }
      let start = i
      while isAlnum(i) { i += 1 }
      tokens.append((String(c[start..<i]), start, i))
    }
    // Resolutions can be glued to other things: "BD1080p", "1080p60", "1920x1080".
    var j = 0
    while j < count {
      guard isDigit(j), !isDigit(j - 1) else {
        j += 1
        continue
      }
      let start = j
      while isDigit(j), j - start < 5 { j += 1 }
      guard let value = Int(String(c[start..<j])) else { continue }
      if [360, 480, 540, 576, 720, 1080, 1440, 2160, 4320].contains(value), let mark = character(j), mark == "p" || mark == "i", !isLetter(j + 1) {
        tags.resolution = tags.resolution ?? value
        note(start)
        anchor = min(anchor ?? start, start)
      } else if character(j) == "x", let height = digits(at: j + 1, most: 4), [480, 576, 720, 1080, 1440, 2160, 4320].contains(height.value), value >= 640 {
        tags.resolution = tags.resolution ?? height.value
        note(start)
        anchor = min(anchor ?? start, start)
      }
    }
    func counts(_ token: (text: String, start: Int, end: Int)) -> Bool {
      !raw[token.start..<token.end].contains(where: \.isLowercase) || anchor.map { token.start > $0 } ?? false
    }
    var sources: [ReleaseSource] = []
    // A service says where it came from, not how: "AMZN WEBRip" is a WEBRip.
    var hasService = false
    for (index, token) in tokens.enumerated() {
      let text = token.text
      let next = index + 1 < tokens.count ? tokens[index + 1].text : ""
      let isGlued = index + 1 < tokens.count && tokens[index + 1].start == token.end + 1
      var isTag = true
      switch text {
      case "4k", "uhd": tags.resolution = tags.resolution ?? 2160
      case "8k": tags.resolution = tags.resolution ?? 4320
      case "fhd": tags.resolution = tags.resolution ?? 1080
      case "remux", "bdremux": sources.append(.remux)
      case "bluray", "bdrip", "brrip", "bdmv", "bd25", "bd50", "bdiso": sources.append(.bluray)
      case "bd": if counts(token) { sources.append(.bluray) } else { isTag = false }
      case "blu" where next == "ray": sources.append(.bluray)
      case "webdl": sources.append(.web)
      case "amzn", "dsnp", "hmax", "atvp", "hulu", "pcok", "itunes", "crunchyroll": hasService = true
      case "nf": if counts(token) { hasService = true } else { isTag = false }
      case "web":
        if counts(token) || (isGlued && (next == "dl" || next == "rip")) { sources.append(next == "rip" && isGlued ? .webrip : .web) } else { isTag = false }
      case "webrip": sources.append(.webrip)
      case "hdtv", "pdtv", "sdtv", "dsr", "dsrip", "tvrip", "hdtvrip", "satrip", "dvbrip", "dvb": sources.append(.tv)
      case "dvdrip", "dvd", "dvdr", "dvd5", "dvd9": sources.append(.dvd)
      case "screener", "dvdscr", "bdscr", "webscr": sources.append(.screener)
      case "scr": if counts(token) { sources.append(.screener) } else { isTag = false }
      case "camrip", "hdcam", "hdts", "telesync", "telecine", "hdtc": sources.append(.cam)
      case "cam", "ts", "tc": if counts(token) { sources.append(.cam) } else { isTag = false }
      case "x264", "h264", "avc": tags.codec = tags.codec ?? .avc
      case "x265", "h265", "hevc": tags.codec = tags.codec ?? .hevc
      case "h" where next == "264" && isGlued: tags.codec = tags.codec ?? .avc
      case "h" where next == "265" && isGlued: tags.codec = tags.codec ?? .hevc
      case "av1": tags.codec = tags.codec ?? .av1
      case "xvid", "divx": tags.codec = tags.codec ?? .xvid
      case "hdr", "hdr10", "hdr10plus", "dovi": tags.isHDR = true
      case "dv": if counts(token) { tags.isHDR = true } else { isTag = false }
      case "dolby" where next == "vision": tags.isHDR = true
      case "proper", "repack", "rerip": tags.version += 1
      case "real" where (next == "proper" || next == "repack") && counts(token): tags.version += 1
      default:
        isTag = false
        if text.count == 4, let year = Int(text), (1900...2100).contains(year), token.start > 0 {
          tags.year = tags.year ?? year
          note(token.start)
        }
        // Fansubs number their corrections: "05v2", "v3".
        let characters = Array(text)
        if characters.count >= 2, characters[characters.count - 2] == "v", let number = characters.last?.wholeNumberValue, (2...9).contains(number),
          characters.count == 2 || characters[characters.count - 3].isNumber
        {
          tags.version += number - 1
        }
        if text.hasPrefix("bd"), text.dropFirst(2).first?.isNumber == true { sources.append(.bluray) }
      }
      if isTag { note(token.start) }
    }
    if sources.isEmpty, hasService { sources.append(.web) }
    tags.source = ReleaseSource.allCases.first { sources.contains($0) }
    return tags
  }

  // MARK: The series' name

  /// The name in front of `cut`, without the groups in brackets that come first, and ending at the first tag after it
  /// begins. When the name is in brackets too, as in "[Group][Show][05]", it's the last of them.
  static func show(from original: [Character], upTo cut: Int, tags: [Int]) -> (show: String, parts: [String]) {
    var rest = original[0..<cut]
    var groups: [String] = []
    // Not round brackets: names begin with those too, such as "(500) Days of Summer".
    let pairs: [Character: Character] = ["[": "]", "【": "】", "{": "}", "★": "★", "「": "」", "〔": "〕"]
    while true {
      while let first = rest.first, first == " " || first == "." || first == "-" || first == "_" { rest = rest.dropFirst() }
      guard let first = rest.first, let closing = pairs[first], let end = rest.dropFirst().firstIndex(of: closing) else { break }
      groups.append(String(rest[rest.index(after: rest.startIndex)..<end]))
      rest = rest[rest.index(after: end)...]
    }
    // "Show Name [HDTV][Cap.102]", "Movie Name 2021 1080p": a tag ends the name, but not one before it, as in "[1080p] Show".
    if let tag = tags.filter({ $0 > rest.startIndex && $0 < rest.endIndex }).min() { rest = rest[rest.startIndex..<tag] }
    var text = String(rest)
    if !text.contains(" ") { text = text.replacingOccurrences(of: ".", with: " ") }
    text = text.replacingOccurrences(of: "_", with: " ")
    let trailing = Set(" -–—.:|/\\,;[({+~#★【「")
    while let last = text.last, trailing.contains(last) { text.removeLast() }
    // An opening bracket whose end was cut off.
    let closings: [Character: Character] = ["(": ")", "[": "]", "【": "】"]
    for (opening, closing) in closings where text.filter({ $0 == opening }).count > text.filter({ $0 == closing }).count {
      if let index = text.lastIndex(of: opening) { text = String(text[..<index]) }
      while let last = text.last, trailing.contains(last) { text.removeLast() }
    }
    if text.isEmpty, let last = groups.last { text = last }
    let show = FeedText.line(text, limit: 256)
    let parts = show.components(separatedBy: " / ").flatMap { $0.components(separatedBy: " | ") }
    return (show, parts.count > 1 ? parts : [])
  }
}
