import Foundation

/// Chooses a category for a transfer. The rules of `CategorySettings` are tried in their order, and the first one that
/// fits chooses.
public struct CategoryRule: Sendable, Codable, Hashable, Identifiable {
  public var id: String
  /// What people call it. Empty shows the category's name.
  public var name = ""
  public var isEnabled = true
  /// The category it chooses, by its ID.
  public var category: String
  public var conditions: [CategoryCondition] = []
  /// Whether all conditions have to fit, or one is enough.
  public var needsAll = true

  /// So that a hostile settings file can't make every transfer that's added slow.
  public static let maximumConditions = 32

  public init(id: String = UUID().uuidString, category: String, conditions: [CategoryCondition] = [], needsAll: Bool = true) {
    self.id = id
    self.category = category
    self.conditions = conditions
    self.needsAll = needsAll
  }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(String.self, forKey: .id)
    name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
    isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
    category = try c.decode(String.self, forKey: .category)
    // A condition a later version added can't be judged here, so the whole rule never fits rather than fitting too often.
    let all = try c.decodeIfPresent([Lenient<CategoryCondition>].self, forKey: .conditions) ?? []
    conditions = all.compactMap(\.value).prefix(Self.maximumConditions).map { $0 }
    if all.contains(where: { $0.value == nil }) { isEnabled = false }
    needsAll = try c.decodeIfPresent(Bool.self, forKey: .needsAll) ?? true
  }

  private enum CodingKeys: String, CodingKey { case id, name, isEnabled, category, conditions, needsAll }

  /// Whether it fits, or nil while something it asks about isn't known yet, such as the files of a magnet link.
  public func fits(_ facts: TransferFacts) -> Bool? {
    guard isEnabled, !conditions.isEmpty else { return false }
    var isUnknown = false
    for condition in conditions {
      switch condition.fits(facts) {
      case true?: if !needsAll { return true }
      case false?: if needsAll { return false }
      case nil: isUnknown = true
      }
    }
    if isUnknown { return nil }
    return needsAll
  }
}

/// One thing a rule asks about a transfer.
public enum CategoryCondition: Sendable, Hashable, Codable {
  /// One of its trackers is at this address, or below it: "example.org" also fits "tracker.example.org".
  case tracker(String)
  case name(TextMatch)
  /// Its size in bytes, of everything it would download, within these limits.
  case size(atLeast: Int64?, atMost: Int64?)
  /// Most of what it brings, by size, is of this kind.
  case kind(FileKind)
  /// It came from this feed, by the feed's ID.
  case feed(String)
  /// It came from this watched folder, by its ID.
  case watchedFolder(String)
  /// It's private (BEP 27), or isn't.
  case isPrivate(Bool)

  /// Nil while what it asks about isn't known yet.
  public func fits(_ facts: TransferFacts) -> Bool? {
    switch self {
    case .tracker(let wanted):
      let host = Self.host(wanted)
      guard !host.isEmpty else { return false }
      return facts.trackerHosts.contains { $0 == host || $0.hasSuffix("." + host) }
    case .name(let match): return match.fits(facts.name)
    case .size(let least, let most):
      guard let size = facts.size else { return nil }
      return size >= (least ?? 0) && size <= (most ?? .max)
    case .kind(let kind):
      guard let kinds = facts.kinds else { return nil }
      return kinds.main == kind
    case .feed(let id):
      if case .feed(id) = facts.source { return true }
      return false
    case .watchedFolder(let id):
      if case .watchedFolder(id) = facts.source { return true }
      return false
    case .isPrivate(let wanted):
      guard let isPrivate = facts.isPrivate else { return nil }
      return isPrivate == wanted
    }
  }

  /// "https://Tracker.Example.org:443/announce" and "tracker.example.org" both become "tracker.example.org".
  static func host(_ text: String) -> String {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if trimmed.contains("://"), let host = URL(string: trimmed)?.host { return host }
    return String(trimmed.split(separator: "/").first ?? "").split(separator: ":").first.map(String.init) ?? ""
  }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    switch try c.decode(String.self, forKey: .type) {
    case "tracker": self = .tracker(try c.decode(String.self, forKey: .value))
    case "name": self = .name(try c.decode(TextMatch.self, forKey: .match))
    case "size": self = .size(atLeast: try c.decodeIfPresent(Int64.self, forKey: .atLeast), atMost: try c.decodeIfPresent(Int64.self, forKey: .atMost))
    case "kind": self = .kind(try c.decode(FileKind.self, forKey: .value))
    case "feed": self = .feed(try c.decode(String.self, forKey: .value))
    case "watchedFolder": self = .watchedFolder(try c.decode(String.self, forKey: .value))
    case "private": self = .isPrivate(try c.decode(Bool.self, forKey: .value))
    case let other: throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "Unknown condition \(other)")
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .tracker(let host):
      try c.encode("tracker", forKey: .type)
      try c.encode(host, forKey: .value)
    case .name(let match):
      try c.encode("name", forKey: .type)
      try c.encode(match, forKey: .match)
    case .size(let least, let most):
      try c.encode("size", forKey: .type)
      try c.encodeIfPresent(least, forKey: .atLeast)
      try c.encodeIfPresent(most, forKey: .atMost)
    case .kind(let kind):
      try c.encode("kind", forKey: .type)
      try c.encode(kind, forKey: .value)
    case .feed(let id):
      try c.encode("feed", forKey: .type)
      try c.encode(id, forKey: .value)
    case .watchedFolder(let id):
      try c.encode("watchedFolder", forKey: .type)
      try c.encode(id, forKey: .value)
    case .isPrivate(let value):
      try c.encode("private", forKey: .type)
      try c.encode(value, forKey: .value)
    }
  }

  private enum CodingKeys: String, CodingKey { case type, value, match, atLeast, atMost }
}

/// Compares a name with some text. Capital letters and accents don't count. Wildcards are `*` for any run of
/// characters and `?` for one. Matching only ever goes back to the last `*`, and names and patterns are cut short, so
/// a hostile name can't make it slow.
public struct TextMatch: Sendable, Hashable, Codable {
  public enum Kind: String, Sendable, Codable, CaseIterable {
    case contains, doesNotContain, startsWith, endsWith, equals, wildcard
    /// Any of the words, separated by spaces or commas.
    case containsAnyWord
  }

  public var kind: Kind
  public var text: String

  public init(_ kind: Kind, _ text: String) {
    self.kind = kind
    self.text = text
  }

  /// Names from strangers can be long. A name is only compared this far.
  static let maximumLength = 1_024

  public func fits(_ name: String) -> Bool {
    let name = Self.folded(String(name.prefix(Self.maximumLength)))
    let text = Self.folded(String(self.text.prefix(Self.maximumLength)))
    guard !text.isEmpty else { return kind == .doesNotContain }
    switch kind {
    case .contains: return name.contains(text)
    case .doesNotContain: return !name.contains(text)
    case .startsWith: return name.hasPrefix(text)
    case .endsWith: return name.hasSuffix(text)
    case .equals: return name == text
    case .wildcard: return Self.wildcard(Array(text.unicodeScalars), fits: Array(name.unicodeScalars))
    case .containsAnyWord:
      let words = text.split(whereSeparator: { $0 == " " || $0 == "," || $0 == ";" }).map(String.init)
      return words.contains { name.contains($0) }
    }
  }

  /// Without capital letters, accents, or the dots and underscores that names often have in place of spaces. Both
  /// sides are folded the same way, so ".iso" still ends "debian.iso".
  static func folded(_ text: String) -> String {
    text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
      .replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: ".", with: " ")
  }

  /// Greedy matching with one place to go back to.
  static func wildcard(_ pattern: [Unicode.Scalar], fits name: [Unicode.Scalar]) -> Bool {
    var p = 0, n = 0
    var star: Int?, resume = 0
    while n < name.count {
      if p < pattern.count, pattern[p] == "?" || (pattern[p] != "*" && pattern[p] == name[n]) {
        p += 1
        n += 1
      } else if p < pattern.count, pattern[p] == "*" {
        star = p
        resume = n
        p += 1
      } else if let star {
        p = star + 1
        resume += 1
        n = resume
      } else {
        return false
      }
    }
    while p < pattern.count, pattern[p] == "*" { p += 1 }
    return p == pattern.count
  }
}

/// What a transfer mostly brings, judged by the endings of its files and how large they are.
public enum FileKind: String, Sendable, Codable, CaseIterable {
  case video, audio, image, book, document, archive, diskImage, software, other

  static let endings: [String: FileKind] = {
    var table: [String: FileKind] = [:]
    func add(_ kind: FileKind, _ list: String) { for ending in list.split(separator: " ") { table[String(ending)] = kind } }
    add(.video, "mkv mp4 m4v mov avi wmv flv webm mpg mpeg m2ts mts ts vob ogv 3gp divx rmvb")
    add(.audio, "mp3 flac m4a m4b aac ogg oga opus wav aif aiff alac wma ape wv dsf dff mka")
    add(.image, "jpg jpeg png gif heic heif webp tif tiff bmp raw cr2 cr3 nef arw dng psd svg")
    add(.book, "epub mobi azw azw3 fb2 djvu cbz cbr cb7")
    add(.document, "pdf doc docx odt rtf txt md xls xlsx ods ppt pptx odp csv")
    add(.archive, "zip rar 7z tar gz tgz xz txz bz2 tbz2 zst tzst lz lzma z01 r00")
    add(.diskImage, "iso img dmg vhd vhdx vmdk qcow2 bin cue nrg")
    add(.software, "exe msi pkg apk appimage deb rpm flatpak snap ipa jar")
    return table
  }()

  public static func of(_ name: String) -> FileKind {
    let ending = (name as NSString).pathExtension.lowercased()
    return endings[ending] ?? (Self.isSplitArchive(ending) ? .archive : .other)
  }

  /// "r01", "001": parts of an archive that's split.
  static func isSplitArchive(_ ending: String) -> Bool {
    guard ending.count == 3, let first = ending.first else { return false }
    return (first == "r" || first == "z" || first.isNumber) && ending.dropFirst().allSatisfy(\.isNumber)
  }
}

/// How much of each kind a transfer brings.
public struct FileKinds: Sendable, Hashable {
  public var bytes: [FileKind: Int64] = [:]

  public init() {}

  public init(_ files: some Sequence<(name: String, size: Int64)>) {
    for file in files { bytes[FileKind.of(file.name), default: 0] += max(file.size, 0) }
  }

  /// The kind with the most bytes. Files of no known kind only decide when nothing else comes close.
  public var main: FileKind? {
    let ranked = bytes.filter { $0.value > 0 }.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key.rawValue < $1.key.rawValue }
    guard let first = ranked.first else { return bytes.isEmpty ? nil : .other }
    if first.key == .other, let second = ranked.dropFirst().first, second.value * 4 >= first.value { return second.key }
    return first.key
  }
}

/// What rules can know about a transfer. What isn't known yet, such as the files of a magnet link, is nil.
public struct TransferFacts: Sendable, Hashable {
  public var name: String
  public var trackerHosts: [String]
  /// Of what it would download.
  public var size: Int64?
  public var kinds: FileKinds?
  public var isPrivate: Bool?
  public var source: TransferSource

  public init(name: String, trackerHosts: [String] = [], size: Int64? = nil, kinds: FileKinds? = nil, isPrivate: Bool? = nil, source: TransferSource = .person) {
    self.name = name
    self.trackerHosts = trackerHosts.map { CategoryCondition.host($0) }.filter { !$0.isEmpty }
    self.size = size
    self.kinds = kinds
    self.isPrivate = isPrivate
    self.source = source
  }

  /// Everything about a torrent whose files are known.
  public init(info: TorrentInfo, trackers: [String], source: TransferSource = .person) {
    let files = info.files.filter { !$0.isPadding }
    self.init(
      name: info.name, trackerHosts: trackers, size: files.reduce(Int64(0)) { $0 + $1.length },
      kinds: FileKinds(files.map { (name: $0.path.last ?? "", size: $0.length) }), isPrivate: info.isPrivate, source: source)
  }
}

/// What the rules decided.
public enum CategoryDecision: Sendable, Hashable {
  case category(String)
  /// No rule fits, and there's no fallback.
  case noCategory
  /// A rule earlier in the list can't tell yet. It's asked again once the files are known.
  case undecided
}

extension CategorySettings {
  /// The first rule that fits, or the fallback. A rule that can't tell yet stops the search, because it might still fit.
  public func decide(_ facts: TransferFacts) -> CategoryDecision {
    let known = Set(categories.map(\.id))
    for rule in rules where rule.isEnabled && known.contains(rule.category) {
      switch rule.fits(facts) {
      case true?: return .category(rule.category)
      case false?: continue
      case nil: return .undecided
      }
    }
    if let fallback, known.contains(fallback) { return .category(fallback) }
    return .noCategory
  }

  /// Which rule chose, for the preview.
  public func decidingRule(_ facts: TransferFacts) -> CategoryRule? {
    let known = Set(categories.map(\.id))
    return rules.first { $0.isEnabled && known.contains($0.category) && $0.fits(facts) == true }
  }

  /// Whether a transfer with these facts gets its place from a category, so that nobody has to be asked for a folder.
  public func decidesPlace(_ facts: TransferFacts) -> Bool {
    guard case .category(let id) = decide(facts) else { return false }
    return category(id)?.place != nil || category(id)?.unfinishedFolder != nil
  }
}

/// What the rules would do with a transfer that's already there.
public struct CategoryPreview: Sendable, Hashable, Identifiable {
  public var id: TorrentID
  public var name: String
  /// Where it is now.
  public var current: String?
  /// Where the rules put it, or nil for none.
  public var proposed: String?
  /// The rule that decides, nil for the fallback or none.
  public var rule: String?
  /// Whether the rule being tried is the one that decides.
  public var isByTriedRule: Bool
  /// A rule asks about files that a link doesn't know yet.
  public var isUndecided: Bool
  public var changes: Bool { !isUndecided && current != proposed }

  /// Public, for the apps that read another Swirl's previews from its answers.
  public init(id: TorrentID, name: String, current: String?, proposed: String?, rule: String?, isByTriedRule: Bool, isUndecided: Bool) {
    self.id = id
    self.name = name
    self.current = current
    self.proposed = proposed
    self.rule = rule
    self.isByTriedRule = isByTriedRule
    self.isUndecided = isUndecided
  }
}
