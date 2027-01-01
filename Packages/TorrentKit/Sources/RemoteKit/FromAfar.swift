import Foundation

/// What remote control holds a few methods to besides the rights (Rights.swift): what no right allows from afar, the folders that
/// a call which brings back what a file names has to keep to, and what a device may not say for the server. Docs/REMOTE.md,
/// "Rights", describes each.
extension RemoteMethods {
  /// The argument with the folders that a confined call keeps everything inside, as `FolderRule` resolved them. Nobody but remote
  /// control sets it: a device that sends it itself gets the server's own list in its place, or none.
  public static let allowedFolders = "allowedFolders"

  /// Methods that bring back what a file names: a backup's transfers, settings, feeds and web downloads, and another app's
  /// transfers. The paths in their arguments are checked like any (`paths`), but only the engine reads the folders inside the
  /// file, so it gets the allowed ones and keeps to them.
  public static let confined: Set<String> = ["backup.restore", "import.preview", "import.run"]

  /// What the diagnostics report's caller says about the app and the device it runs on. From afar the report is the server's,
  /// which the server describes itself.
  static let aboutArguments = ["app", "system", "device"]

  /// Why a call can't go on from afar whatever the device's rights, or nil. A backup made from afar is always encrypted with a
  /// password the person gives, so that what it holds is never in the clear on the server's disk, wherever it goes from there.
  static func refusal(_ method: String, _ arguments: JSONValue) -> RemoteError? {
    switch method {
    case "backup.create":
      guard let password = arguments["password"]?.stringValue, !password.isEmpty else { return .invalidArgument("password") }
      return nil
    default:
      return nil
    }
  }

  /// The arguments as the engine gets them from afar, once the rights and the folders were checked.
  static func fromAfar(_ method: String, _ arguments: JSONValue, folders: FolderRule) -> JSONValue {
    guard case .object(var members) = arguments else { return arguments }
    members[allowedFolders] = confined.contains(method) ? .array(folders.roots.map(JSONValue.string)) : nil
    if method == "diagnostics.report" { for name in aboutArguments { members[name] = nil } }
    return .object(members)
  }
}

extension Redaction {
  /// What stands in for an address or a path that was taken out.
  static let addressMark = "[address]"
  static let pathMark = "[path]"
  /// Punctuation around a word, which stays where it is.
  private static let edges = Set("()[]{}<>\"'“”‘’,;.!?")

  /// Text without what could tell where someone or something is: web and other addresses, e-mail addresses, IP addresses and
  /// paths. For what a server reports about itself, such as its diagnostics, which leave them out already: this holds whatever
  /// a later line of them adds.
  public static func withoutAddresses(_ text: String) -> String {
    var result = ""
    var word = ""
    for character in text {
      if character.isWhitespace {
        if !word.isEmpty { result += redacted(word) }
        word = ""
        result.append(character)
      } else {
        word.append(character)
      }
    }
    if !word.isEmpty { result += redacted(word) }
    return result
  }

  /// Every text in a value without addresses.
  public static func withoutAddresses(in value: JSONValue) -> JSONValue {
    switch value {
    case .string(let text): .string(withoutAddresses(text))
    case .array(let items): .array(items.map { withoutAddresses(in: $0) })
    case .object(let members): .object(members.mapValues { withoutAddresses(in: $0) })
    default: value
    }
  }

  /// One word, with the punctuation around it kept.
  static func redacted(_ word: String) -> String {
    let start = word.firstIndex { !edges.contains($0) } ?? word.endIndex
    let end = word.lastIndex { !edges.contains($0) }.map { word.index(after: $0) } ?? start
    guard start < end else { return word }
    let core = word[start..<end], before = String(word[..<start]), after = String(word[end...])
    if core.contains("://") { return before + addressMark + after }
    if let at = core.firstIndex(of: "@"), at > core.startIndex, core.index(after: at) < core.endIndex { return before + addressMark + after }
    if isPath(core) { return before + pathMark + after }
    return before + withoutIPAddresses(core) + after
  }

  /// "/Users/anna", "~/Films", "D:\Films" or "\\nas\share".
  static func isPath(_ text: Substring) -> Bool {
    if text.hasPrefix("~/") || text.hasPrefix("\\\\") { return true }
    if text.hasPrefix("/") { return text.dropFirst().contains { $0.isLetter || $0.isNumber } }
    let first = Array(text.prefix(3))
    return first.count == 3 && first[0].isLetter && first[1] == ":" && first[2] == "\\"
  }

  /// The word with every IP address in it taken out, also one inside it, such as "peer=192.168.1.5:6881".
  static func withoutIPAddresses(_ word: Substring) -> String {
    var result = ""
    var run = ""
    for character in word {
      if character.isHexDigit || character == ":" || character == "." {
        run.append(character)
      } else {
        if !run.isEmpty { result += isIPAddress(run) ? addressMark : run }
        run = ""
        result.append(character)
      }
    }
    if !run.isEmpty { result += isIPAddress(run) ? addressMark : run }
    return result
  }

  /// IPv4 with or without its port, or IPv6: at least two colons and "::" or a letter, which times and durations such as
  /// "12:30:45" don't have, or all eight groups.
  static func isIPAddress(_ run: String) -> Bool {
    let trimmed = run.trimmingCharacters(in: CharacterSet(charactersIn: "."))
    let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
    if parts.count <= 2, let host = parts.first, isIPv4(host) { return true }
    let colons = trimmed.filter { $0 == ":" }.count
    guard colons >= 2 else { return false }
    return trimmed.contains("::") || trimmed.contains { $0.isLetter } || colons >= 7
  }

  static func isIPv4(_ text: Substring) -> Bool {
    let parts = text.split(separator: ".", omittingEmptySubsequences: false)
    return parts.count == 4
      && parts.allSatisfy { part in
        !part.isEmpty && part.count <= 3 && part.allSatisfy { $0.isASCII && $0.isNumber } && (Int(part) ?? 256) <= 255
      }
  }
}
