import Foundation

/// The name a finished transfer gets, from a pattern such as "{category}/{year}/{name}". Each "/" makes a folder.
/// Whatever comes out is made safe for every disk, and an existing file is never replaced: a taken name gets a number.
public struct NamePattern: Sendable, Hashable {
  public var text: String

  public init(_ text: String) { self.text = text }

  /// What a pattern can have in braces.
  public enum Token: String, Sendable, CaseIterable {
    /// The transfer's name, without the ending of a single file, which stays.
    case name
    case category
    /// Its first tracker's address, without "tracker." or "www." in front.
    case tracker
    /// When it finished: "2026-03-14", and its parts.
    case date, year, month, day
    /// "18-05", with a dash, which every disk allows.
    case time
    /// When it was added: "2026-03-01".
    case added
  }

  public struct Values: Sendable, Hashable {
    public var name: String
    public var category: String?
    public var trackerHosts: [String]
    public var finished: Date
    public var added: Date
    /// Whether it's one file, whose ending is kept.
    public var isFile: Bool

    public init(name: String, category: String? = nil, trackerHosts: [String] = [], finished: Date = Date(), added: Date = Date(), isFile: Bool = false) {
      self.name = name
      self.category = category
      self.trackerHosts = trackerHosts
      self.finished = finished
      self.added = added
      self.isFile = isFile
    }
  }

  /// The most folders a pattern can make.
  static let maximumFolders = 8
  static let maximumLength = 512

  /// What's in braces but isn't a token, for telling the person.
  public var unknownTokens: [String] {
    var unknown: [String] = []
    for token in Self.braced(in: text) where Token(rawValue: token.lowercased()) == nil && !unknown.contains(token) { unknown.append(token) }
    return unknown
  }

  /// The folders and the name, each safe as one part of a path. Nil if nothing is left, and then the name stays.
  public func render(_ values: Values, calendar: Calendar = .current) -> (folders: [String], name: String)? {
    let (base, ending) = Self.split(values.name, isFile: values.isFile)
    var output = ""
    var rest = Substring(text.prefix(Self.maximumLength))
    while let open = rest.firstIndex(of: "{") {
      output += rest[..<open]
      let after = rest[rest.index(after: open)...]
      guard let close = after.firstIndex(of: "}") else {
        output += rest[open...]
        rest = ""
        break
      }
      let token = String(after[..<close])
      if let known = Token(rawValue: token.lowercased()) {
        // What a value holds, such as the name of a link, stays one part: only the pattern's own "/" make folders.
        output += value(of: known, values, base: base, calendar: calendar).replacingOccurrences(of: "/", with: "_")
      } else {
        output += "{\(token)}"
      }
      rest = after[after.index(after: close)...]
    }
    output += rest
    var parts = output.split(separator: "/").compactMap { PathSanitizer.component(String($0).trimmingCharacters(in: .whitespaces)) }
    parts.removeAll { $0.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).isEmpty }
    guard var name = parts.popLast() else { return nil }
    if let ending, !name.lowercased().hasSuffix("." + ending.lowercased()), let safe = PathSanitizer.component(name + "." + ending) { name = safe }
    return (Array(parts.prefix(Self.maximumFolders)), name)
  }

  private func value(of token: Token, _ values: Values, base: String, calendar: Calendar) -> String {
    // Without the locale's digits or separators, which would differ between devices.
    func padded(_ number: Int?, _ width: Int) -> String {
      let digits = String(max(number ?? 0, 0))
      return String(repeating: "0", count: max(width - digits.count, 0)) + digits
    }
    let finished = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: values.finished)
    let added = calendar.dateComponents([.year, .month, .day], from: values.added)
    switch token {
    case .name: return base
    case .category: return values.category ?? ""
    case .tracker: return values.trackerHosts.first.map(Self.shortHost) ?? ""
    case .date: return "\(padded(finished.year, 4))-\(padded(finished.month, 2))-\(padded(finished.day, 2))"
    case .year: return padded(finished.year, 4)
    case .month: return padded(finished.month, 2)
    case .day: return padded(finished.day, 2)
    case .time: return "\(padded(finished.hour, 2))-\(padded(finished.minute, 2))"
    case .added: return "\(padded(added.year, 4))-\(padded(added.month, 2))-\(padded(added.day, 2))"
    }
  }

  static func shortHost(_ address: String) -> String {
    var host = CategoryCondition.host(address)
    for prefix in ["tracker.", "www.", "announce.", "open."] where host.hasPrefix(prefix) && host.count > prefix.count {
      host.removeFirst(prefix.count)
      break
    }
    return host
  }

  /// "Film.mkv" is "Film" and "mkv"; a folder has no ending. Only short endings of letters and numbers count, so that
  /// "Version 2.5" keeps its number.
  static func split(_ name: String, isFile: Bool) -> (base: String, ending: String?) {
    guard isFile else { return (name, nil) }
    let ending = (name as NSString).pathExtension
    guard (1...8).contains(ending.count), ending.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }), ending.contains(where: \.isLetter) else {
      return (name, nil)
    }
    return ((name as NSString).deletingPathExtension, ending)
  }

  static func braced(in text: String) -> [String] {
    var found: [String] = []
    var rest = Substring(text.prefix(maximumLength))
    while let open = rest.firstIndex(of: "{") {
      let after = rest[rest.index(after: open)...]
      guard let close = after.firstIndex(of: "}") else { break }
      found.append(String(after[..<close]))
      rest = after[after.index(after: close)...]
    }
    return found
  }

  /// The name itself if it's free, and otherwise the first free one of "Name 2", "Name 3" … ("Film 2.mkv" for a file).
  public static func freeName(_ name: String, isFile: Bool, isTaken: (String) -> Bool) -> String? {
    if !isTaken(name) { return name }
    let (base, ending) = split(name, isFile: isFile)
    for number in 2...10_000 {
      let candidate = ending.map { "\(base) \(number).\($0)" } ?? "\(base) \(number)"
      guard let safe = PathSanitizer.component(candidate) else { continue }
      if !isTaken(safe) { return safe }
    }
    return nil
  }
}
