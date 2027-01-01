#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import Foundation

/// Swirl Server's settings file (Docs/SERVER.md, "Settings"): its folders and addresses, where the key of the saved passwords
/// comes from, the people who use it, and every setting the apps have, by the names of the Android bridge's `settings.set`.
public struct ServerSettings: Sendable, Equatable {
  /// An address to listen on: a numeric IPv4 or IPv6 address and a port.
  public struct Address: Sendable, Hashable, CustomStringConvertible {
    public var host: String
    public var port: UInt16
    public var isIPv6: Bool

    public init(host: String, port: UInt16, isIPv6: Bool) {
      self.host = host
      self.port = port
      self.isIPv6 = isIPv6
    }

    public var description: String { isIPv6 ? "[\(host)]:\(port)" : "\(host):\(port)" }
    /// Whether only this computer can reach it.
    public var isLoopback: Bool { isIPv6 ? host == "::1" : host.hasPrefix("127.") }
    /// The address to reach it from this computer: the same, or the loopback one for "any".
    public var local: Address {
      if isIPv6, host == "::" { return Address(host: "::1", port: port, isIPv6: true) }
      if !isIPv6, host == "0.0.0.0" { return Address(host: "127.0.0.1", port: port, isIPv6: false) }
      return self
    }
  }

  /// Where the key of the saved passwords comes from. Docs/SERVER.md says what each one protects against.
  public enum KeyKind: String, Sendable, CaseIterable {
    case file, system, password, none
  }

  public enum LogLevel: String, Sendable, CaseIterable {
    case trace, debug, info, notice, warning, error
  }

  /// Someone with transfers, folders, limits and space of their own, in an engine of their own.
  public struct User: Sendable, Equatable {
    public var name: String
    /// Its place in the file, from 1. Logs and numbers say this instead of the name.
    public var number: Int
    public var data: String
    public var downloads: String
    public var cache: String
    /// The most their folders may take, in bytes.
    public var space: Int64?
    /// Memory for their transfers, in bytes; otherwise a share of the server's.
    public var memory: Int?
    public var language: String
    /// The server's settings with their own on top, by the names of `settings.set`.
    public var settings: TOMLTable
    public var line: Int
  }

  /// Shown to devices that connect, such as "Living room NAS".
  public var name: String
  public var data: String
  public var downloads: String
  public var cache: String
  /// yt-dlp, FFmpeg and QuickJS, and the messages in each language. Next to the program when not given.
  public var tools: String?
  public var strings: String?
  public var language: String
  public var timeZone: String?
  /// What the transfers of everyone together may use, in bytes; otherwise a quarter of what the server has left, at most 512 MB.
  public var memory: Int?
  /// Seconds that stopping may take, from the signal to the end.
  public var stopWithin: Int
  public var logLevel: LogLevel
  /// Health, version, uptime and the numbers for monitoring.
  public var status: [Address]
  /// Playing files on other devices while they download, with a secret for each file. Off when empty.
  public var streaming: [Address]
  /// The address devices reach the streaming addresses at, such as "http://nas.local:8472", for links that work as they are.
  public var streamingAddress: String?
  /// How many conversions for other devices may run at once. 0 never converts.
  public var conversions: Int
  public var conversionThreads: Int
  public var keys: KeyKind
  public var keyFile: String
  /// The name of systemd's credential for `system`.
  public var credential: String
  public var users: [User]
  /// Transmission's and qBittorrent's interfaces, and the command line's socket (CompatibilitySettings.swift).
  public var compatibility = CompatibilitySettings()
  /// Remote control from the apps (RemoteSettings.swift).
  public var remote = RemoteSettings()
  /// The web page for browsers (WebSettings.swift).
  public var web = WebSettings()

  /// Where the key's check and the password's salt are kept, apart from everyone's data.
  public var keyFolder: String { data + "/keys" }
}

/// One thing that's wrong with the settings file.
public struct SettingsProblem: Sendable, Equatable, CustomStringConvertible {
  public var line: Int?
  public var message: String

  public init(line: Int?, _ message: String) {
    self.line = line
    self.message = message
  }

  public var description: String { line.map { "line \($0): \(message)" } ?? message }
}

/// Everything that's wrong with the settings file, so that it can be fixed at once.
public struct SettingsProblems: Error, Sendable, Equatable, CustomStringConvertible {
  public var file: String
  public var problems: [SettingsProblem]

  public init(file: String, problems: [SettingsProblem]) {
    self.file = file
    self.problems = problems
  }

  public var description: String {
    problems.map { problem in problem.line.map { "\(file):\($0): \(problem.message)" } ?? "\(file): \(problem.message)" }.joined(separator: "\n")
  }
}

/// The folders when the file doesn't name them: systemd's for the service, or what the container's file says.
public struct ServerDefaults: Sendable, Equatable {
  public var data: String
  public var downloads: String
  public var cache: String

  public init(data: String, downloads: String, cache: String) {
    self.data = data
    self.downloads = downloads
    self.cache = cache
  }

  /// `STATE_DIRECTORY` and `CACHE_DIRECTORY` are what systemd made for the service.
  public static func from(_ environment: [String: String]) -> ServerDefaults {
    let data = environment["STATE_DIRECTORY"]?.split(separator: ":").first.map(String.init) ?? "/var/lib/swirl"
    let cache = environment["CACHE_DIRECTORY"]?.split(separator: ":").first.map(String.init) ?? "/var/cache/swirl"
    return ServerDefaults(data: data, downloads: data + "/downloads", cache: cache)
  }
}

extension ServerSettings {
  public static let defaultStatus = Address(host: "127.0.0.1", port: 8471, isIPv6: false)
  public static let defaultListenPort = 51413
  static let maximumUsers = 64

  /// Reads and checks the file. Everything that's wrong comes at once, as `SettingsProblems`.
  public static func read(_ data: Data, file: String, defaults: ServerDefaults) throws -> ServerSettings {
    let document: TOMLTable
    do {
      document = try TOML.parse(data)
    } catch let error as TOMLError {
      throw SettingsProblems(file: file, problems: [SettingsProblem(line: error.line, error.message)])
    }
    return try make(document, file: file, defaults: defaults)
  }

  public static func make(_ document: TOMLTable, file: String, defaults: ServerDefaults) throws -> ServerSettings {
    var reader = Reader()
    let settings = reader.settings(document, defaults: defaults)
    guard reader.problems.isEmpty, let settings else { throw SettingsProblems(file: file, problems: reader.problems) }
    return settings
  }

  /// What a setting of the engine's has to be, by the kinds `EngineHost.settingKinds()` names: nil when it is.
  public static func kindProblem(_ value: TOMLValue, kind: String) -> String? {
    switch (kind, value) {
    case ("flag", .bool), ("whole", .integer), ("decimal", .integer), ("decimal", .float), ("text", .string), ("list", .array),
      ("table", .table):
      return nil
    case ("flag", _): return "has to be true or false"
    case ("whole", _): return "has to be a whole number, such as 5000"
    case ("decimal", _): return "has to be a number, such as 1.5"
    case ("text", _): return "has to be text in quotes"
    case ("list", _): return "has to be a list in brackets, such as [1, 2]"
    case ("table", _): return "has to be a table, such as { key = 1 }"
    default: return nil
    }
  }

  /// Parses an amount of bytes: a whole number, or text such as "500 GB", "1.5 TB" or "800 MiB".
  public static func bytes(_ value: TOMLValue) -> Int64? {
    switch value {
    case .integer(let number): return number >= 0 ? number : nil
    case .string(let text):
      guard let match = text.wholeMatch(of: /\s*([0-9]{1,15})(?:\.([0-9]{1,6}))?\s*([KMGTkmgt]i?[Bb]?|[Bb])?\s*/) else { return nil }
      let unit = (match.output.3.map(String.init) ?? "B").uppercased()
      let base: Double = unit.contains("I") ? 1024 : 1000
      let power: Double =
        switch unit.first {
        case "K": 1
        case "M": 2
        case "G": 3
        case "T": 4
        default: 0
        }
      let whole = Double(match.output.1) ?? 0
      let fraction = match.output.2.map { Double("0." + $0) ?? 0 } ?? 0
      let result = (whole + fraction) * pow(base, power)
      guard result.isFinite, result < 9.2e18 else { return nil }
      return Int64(result)
    default: return nil
    }
  }

  /// "127.0.0.1:8471", "[::1]:8471", "0.0.0.0:8471", "localhost:8471".
  public static func address(_ text: String) -> Address? {
    let host: String, portText: Substring
    if text.hasPrefix("[") {
      guard let close = text.firstIndex(of: "]"), text[text.index(after: close)...].hasPrefix(":") else { return nil }
      host = String(text[text.index(after: text.startIndex)..<close])
      portText = text[text.index(close, offsetBy: 2)...]
    } else {
      guard let colon = text.lastIndex(of: ":"), text.firstIndex(of: ":") == colon else { return nil }
      host = String(text[..<colon])
      portText = text[text.index(after: colon)...]
    }
    guard let port = UInt16(portText), port > 0 else { return nil }
    if host == "localhost" { return Address(host: "127.0.0.1", port: port, isIPv6: false) }
    var buffer = [UInt8](repeating: 0, count: 16)
    if text.hasPrefix("[") {
      guard host.utf8.count <= 45, inet_pton(AF_INET6, host, &buffer) == 1 else { return nil }
      return Address(host: host, port: port, isIPv6: true)
    }
    guard inet_pton(AF_INET, host, &buffer) == 1 else { return nil }
    return Address(host: host, port: port, isIPv6: false)
  }

  /// An absolute path with nothing that goes up, or nil.
  public static func path(_ text: String) -> String? {
    guard text.hasPrefix("/"), text.utf8.count <= 4096, !text.contains("\0") else { return nil }
    var parts: [Substring] = []
    for part in text.split(separator: "/") where part != "." {
      guard part != ".." else { return nil }
      parts.append(part)
    }
    return "/" + parts.joined(separator: "/")
  }

  /// Whether `inner` is `outer` or inside it.
  static func isInside(_ inner: String, _ outer: String) -> Bool { inner == outer || inner.hasPrefix(outer == "/" ? "/" : outer + "/") }
}

/// Reads the sections one by one and notes every problem with its line.
private struct Reader {
  var problems: [SettingsProblem] = []

  mutating func problem(_ line: Int?, _ message: String) { problems.append(SettingsProblem(line: line, message)) }

  mutating func settings(_ document: TOMLTable, defaults: ServerDefaults) -> ServerSettings? {
    known(document, ["server", "status", "streaming", "keys", "settings", "users", "compatibility", "control", "remote", "web"], section: nil)
    let server = section(document, "server")
    let status = section(document, "status")
    let streaming = section(document, "streaming")
    let keys = section(document, "keys")
    let shared = section(document, "settings")
    known(server, ["name", "data", "downloads", "cache", "tools", "strings", "language", "time-zone", "memory", "stop-within", "log-level"], section: "server")
    known(status, ["listen"], section: "status")
    known(streaming, ["listen", "address", "conversions", "threads"], section: "streaming")
    known(keys, ["kind", "file", "credential"], section: "keys")

    let data = path(server, "data") ?? defaults.data
    let downloads = path(server, "downloads") ?? defaults.downloads
    let cache = path(server, "cache") ?? defaults.cache
    let language = self.language(server, "language") ?? "en"
    let kind: ServerSettings.KeyKind
    if let name = text(keys, "kind") {
      if let known = ServerSettings.KeyKind(rawValue: name) {
        kind = known
      } else {
        problem(keys.line(of: "kind"), "[keys] kind has to be \"file\", \"system\", \"password\" or \"none\".")
        kind = .none
      }
    } else {
      kind = .file
    }
    var result = ServerSettings(
      name: text(server, "name").map { String($0.prefix(64)) } ?? "Swirl Server", data: data, downloads: downloads, cache: cache,
      tools: path(server, "tools"), strings: path(server, "strings"), language: language, timeZone: timeZone(server),
      memory: size(server, "memory", from: 32 << 20, to: 64 << 30).map { Int($0) },
      stopWithin: whole(server, "stop-within", 2...60) ?? 8, logLevel: logLevel(server),
      status: addresses(status, "listen", section: "status") ?? [ServerSettings.defaultStatus],
      streaming: addresses(streaming, "listen", section: "streaming") ?? [], streamingAddress: streamingAddress(streaming),
      conversions: whole(streaming, "conversions", 0...8) ?? 1, conversionThreads: whole(streaming, "threads", 1...16) ?? 2,
      keys: kind, keyFile: path(keys, "file") ?? data + "/keys/vault.key", credential: credential(keys),
      users: [])
    if shared["downloadFolderPath"] != nil {
      problem(shared.line(of: "downloadFolderPath"), "[settings] downloadFolderPath: set downloads in [server] or for each user instead.")
    }
    result.users = users(document, shared: shared, server: result)
    // Before Automatic upload slots, a number in the file was the most there were, and it stays that unless the file
    // says otherwise.
    for index in result.users.indices where result.users[index].settings["uploadSlotsAutomatic"] == nil {
      guard result.users[index].settings["uploadSlots"] != nil else { continue }
      result.users[index].settings.set("uploadSlotsAutomatic", .bool(false), line: result.users[index].settings.line(of: "uploadSlots"))
    }
    checkFolders(result)
    result.compatibility = CompatibilitySettings.read(document, server: result, problems: &problems)
    let others = result.status + result.streaming + result.compatibility.interfaces.flatMap(\.addresses)
    let remote = section(document, "remote")
    result.remote = RemoteSettings.read(remote, others: others, problems: &problems)
    let page = section(document, "web")
    result.web = WebSettings.read(page, others: others + (result.remote.isEnabled ? result.remote.listen : []), problems: &problems)
    return result
  }

  // MARK: Sections

  mutating func section(_ document: TOMLTable, _ name: String) -> TOMLTable {
    guard let value = document[name] else { return TOMLTable(line: 1) }
    guard case .table(let table) = value else {
      problem(document.line(of: name), "\(name) has to be a section, [\(name)].")
      return TOMLTable(line: document.line(of: name))
    }
    return table
  }

  mutating func known(_ table: TOMLTable, _ names: Set<String>, section: String?) {
    for key in table.keys where !names.contains(key) {
      problem(table.line(of: key), section.map { "[\($0)] has no setting \(key)." } ?? "There's no section \(key).")
    }
  }

  // MARK: Values

  mutating func text(_ table: TOMLTable, _ key: String) -> String? {
    guard let value = table[key] else { return nil }
    guard case .string(let text) = value else {
      problem(table.line(of: key), "\(key) has to be text in quotes.")
      return nil
    }
    return text
  }

  mutating func path(_ table: TOMLTable, _ key: String) -> String? {
    guard let text = text(table, key) else { return nil }
    guard let path = ServerSettings.path(text) else {
      problem(table.line(of: key), "\(key) has to be a full path that starts with / and has no \"..\".")
      return nil
    }
    return path
  }

  mutating func whole(_ table: TOMLTable, _ key: String, _ range: ClosedRange<Int>) -> Int? {
    guard let value = table[key] else { return nil }
    guard case .integer(let number) = value, let whole = Int(exactly: number), range.contains(whole) else {
      problem(table.line(of: key), "\(key) has to be a whole number from \(range.lowerBound) to \(range.upperBound).")
      return nil
    }
    return whole
  }

  mutating func size(_ table: TOMLTable, _ key: String, from lowest: Int64, to highest: Int64) -> Int64? {
    guard let value = table[key] else { return nil }
    guard let bytes = ServerSettings.bytes(value), bytes >= lowest, bytes <= highest else {
      problem(table.line(of: key), "\(key) has to be an amount such as \"500 GB\", from \(Self.shown(lowest)) to \(Self.shown(highest)).")
      return nil
    }
    return bytes
  }

  static func shown(_ bytes: Int64) -> String {
    let units = ["B", "KB", "MB", "GB", "TB"]
    var value = Double(bytes), unit = 0
    while value >= 1000, unit < units.count - 1 {
      value /= 1000
      unit += 1
    }
    return value == value.rounded() ? "\(Int(value)) \(units[unit])" : "\(String(format: "%.1f", value)) \(units[unit])"
  }

  mutating func language(_ table: TOMLTable, _ key: String) -> String? {
    guard let text = text(table, key) else { return nil }
    guard text.wholeMatch(of: /[a-z]{2,3}(-[A-Za-z]{2,4})?/) != nil else {
      problem(table.line(of: key), "\(key) has to be a language's code, such as \"de\" or \"pt-BR\".")
      return nil
    }
    return text
  }

  mutating func timeZone(_ table: TOMLTable) -> String? {
    guard let text = text(table, "time-zone") else { return nil }
    guard text.wholeMatch(of: /[A-Za-z0-9_+\-]+(\/[A-Za-z0-9_+\-]+){0,2}/) != nil, text.utf8.count <= 64 else {
      problem(table.line(of: "time-zone"), "time-zone has to be a name such as \"Europe/Berlin\".")
      return nil
    }
    return text
  }

  mutating func logLevel(_ table: TOMLTable) -> ServerSettings.LogLevel {
    guard let text = text(table, "log-level") else { return .notice }
    guard let level = ServerSettings.LogLevel(rawValue: text) else {
      problem(table.line(of: "log-level"), "log-level has to be one of \(ServerSettings.LogLevel.allCases.map(\.rawValue).joined(separator: ", ")).")
      return .notice
    }
    return level
  }

  mutating func credential(_ table: TOMLTable) -> String {
    guard let text = text(table, "credential") else { return "swirl-vault-key" }
    guard text.wholeMatch(of: /[A-Za-z0-9_.\-]{1,64}/) != nil, text != ".", text != ".." else {
      problem(table.line(of: "credential"), "credential has to be a credential's name, such as \"swirl-vault-key\".")
      return "swirl-vault-key"
    }
    return text
  }

  mutating func addresses(_ table: TOMLTable, _ key: String, section: String) -> [ServerSettings.Address]? {
    guard let value = table[key] else { return nil }
    guard case .array(let items) = value, items.count <= 8 else {
      problem(table.line(of: key), "[\(section)] \(key) has to be a list of at most 8 addresses, such as [\"127.0.0.1:8471\"].")
      return nil
    }
    var result: [ServerSettings.Address] = []
    for item in items {
      guard case .string(let text) = item, let address = ServerSettings.address(text) else {
        problem(table.line(of: key), "[\(section)] \(key): \(Self.quoted(item)) isn't an address with a port, such as \"127.0.0.1:8471\" or \"[::1]:8471\".")
        continue
      }
      if result.contains(address) { continue }
      result.append(address)
    }
    return result
  }

  static func quoted(_ value: TOMLValue) -> String {
    if case .string(let text) = value { return "\"\(text.prefix(60))\"" }
    return value.kindName
  }

  mutating func streamingAddress(_ table: TOMLTable) -> String? {
    guard let text = text(table, "address") else { return nil }
    guard let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil, url.user == nil,
      url.password == nil, url.query == nil, url.fragment == nil, text.utf8.count <= 512
    else {
      problem(table.line(of: "address"), "[streaming] address has to be where devices reach it, such as \"http://nas.local:8472\".")
      return nil
    }
    return text.hasSuffix("/") ? String(text.dropLast()) : text
  }

  // MARK: Users

  mutating func users(_ document: TOMLTable, shared: TOMLTable, server: ServerSettings) -> [ServerSettings.User] {
    var tables: [TOMLTable] = []
    if let value = document["users"] {
      if case .array(let items) = value {
        for item in items {
          if case .table(let table) = item { tables.append(table) } else { problem(document.line(of: "users"), "Each user is a section of its own, [[users]].") }
        }
      } else {
        problem(document.line(of: "users"), "Users are sections of their own, [[users]], one for each.")
      }
    }
    guard tables.count <= ServerSettings.maximumUsers else {
      problem(document.line(of: "users"), "At most \(ServerSettings.maximumUsers) users.")
      return []
    }
    // Without any, the server has one: its owner, with the server's own folders.
    guard !tables.isEmpty else {
      var settings = shared
      settings.set("downloadFolderPath", .string(server.downloads), line: shared.line)
      return [
        ServerSettings.User(
          name: "owner", number: 1, data: server.data + "/users/owner", downloads: server.downloads, cache: server.cache + "/owner", space: nil,
          memory: nil, language: server.language, settings: settings, line: 1)
      ]
    }
    var users: [ServerSettings.User] = []
    var ownPorts: [Int?] = []
    var names: Set<String> = []
    for (offset, table) in tables.enumerated() {
      known(table, ["name", "data", "downloads", "cache", "space", "memory", "language", "settings"], section: "users")
      guard let name = text(table, "name") else {
        problem(table.line, "Each user needs a name, such as name = \"anna\".")
        continue
      }
      guard name.wholeMatch(of: /[a-z0-9][a-z0-9_\-]{0,31}/) != nil else {
        problem(table.line(of: "name"), "A user's name has small letters, digits, - and _, at most 32 of them: \"\(name.prefix(40))\" has others.")
        continue
      }
      guard names.insert(name).inserted else {
        problem(table.line(of: "name"), "There are two users named \(name).")
        continue
      }
      var settings = shared
      var ownPort: Int?
      if let value = table["settings"] {
        if case .table(let own) = value {
          // One that isn't a number is still the user's own: the check of ports says what's wrong with it.
          if let port = own["listenPort"] {
            if case .integer(let number) = port { ownPort = Int(exactly: number) ?? -1 } else { ownPort = -1 }
          }
          for key in own.keys {
            guard let item = own[key] else { continue }
            settings.set(key, item, line: own.line(of: key))
          }
          if own["downloadFolderPath"] != nil {
            problem(own.line(of: "downloadFolderPath"), "downloadFolderPath: set the user's downloads instead.")
          }
        } else {
          problem(table.line(of: "settings"), "A user's settings are a section of their own, [users.settings].")
        }
      }
      let downloads = path(table, "downloads") ?? server.downloads + "/" + name
      settings.set("downloadFolderPath", .string(downloads), line: table.line)
      users.append(
        ServerSettings.User(
          name: name, number: offset + 1, data: path(table, "data") ?? server.data + "/users/" + name, downloads: downloads,
          cache: path(table, "cache") ?? server.cache + "/" + name, space: size(table, "space", from: 1 << 30, to: 1 << 60),
          memory: size(table, "memory", from: 32 << 20, to: 64 << 30).map { Int($0) }, language: language(table, "language") ?? server.language,
          settings: settings, line: table.line))
      ownPorts.append(ownPort)
    }
    assignPorts(&users, own: ownPorts, shared: shared)
    return users
  }

  /// Every engine listens on a port of its own. Who has none of their own gets the server's, plus their place in the file.
  mutating func assignPorts(_ users: inout [ServerSettings.User], own: [Int?], shared: TOMLTable) {
    guard users.count > 1 else { return }
    var base = ServerSettings.defaultListenPort
    if case .integer(let number)? = shared["listenPort"], let value = Int(exactly: number) { base = value }
    var taken: [Int: String] = [:]
    for index in users.indices {
      let port = own[index] ?? base + index
      if own[index] == nil { users[index].settings.set("listenPort", .integer(Int64(port)), line: users[index].line) }
      let line = users[index].settings.line(of: "listenPort")
      guard (1024...65535).contains(port) else {
        problem(line, "listenPort of \(users[index].name) has to be from 1024 to 65535.")
        continue
      }
      if let other = taken[port] {
        problem(line, "\(other) and \(users[index].name) both have listenPort \(port): each user needs a port of their own.")
      }
      taken[port] = users[index].name
    }
  }

  mutating func checkFolders(_ settings: ServerSettings) {
    for (index, user) in settings.users.enumerated() {
      for other in settings.users[(index + 1)...] {
        if ServerSettings.isInside(user.data, other.data) || ServerSettings.isInside(other.data, user.data) {
          problem(other.line, "\(user.name) and \(other.name) need data folders of their own, not inside each other's.")
        }
        if ServerSettings.isInside(user.downloads, other.downloads) || ServerSettings.isInside(other.downloads, user.downloads) {
          problem(other.line, "\(user.name) and \(other.name) need download folders of their own, not inside each other's.")
        }
        if ServerSettings.isInside(user.downloads, other.data) || ServerSettings.isInside(other.downloads, user.data) {
          problem(other.line, "The downloads of one user can't be in the data of another (\(user.name), \(other.name)).")
        }
      }
      if ServerSettings.isInside(settings.keyFolder, user.downloads) || ServerSettings.isInside(settings.keyFile, user.downloads) {
        problem(nil, "The key of the saved passwords can't be inside the downloads of \(user.name), which others may see.")
      }
    }
  }
}
