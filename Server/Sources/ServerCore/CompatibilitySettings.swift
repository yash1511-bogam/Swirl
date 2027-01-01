#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import Foundation

/// The interfaces of Transmission and qBittorrent (Docs/SERVER.md "Programs made for Transmission or qBittorrent"),
/// and the socket of the command line `swirl`. Both interfaces are off unless the file turns them on, and then they only answer
/// the home network or an encrypted address in between, always with a password, with rights of their own that never include
/// managing the server.
public struct CompatibilitySettings: Sendable, Equatable {
  public enum Kind: String, Sendable, CaseIterable {
    case transmission, qbittorrent

    public var defaultPort: UInt16 { self == .transmission ? 9091 : 8080 }
    /// Its section in the file.
    public var section: String { "compatibility.\(rawValue)" }
  }

  /// What a program that signs in may do besides looking, which none of them works without. Managing the server (its settings,
  /// feeds, cloud accounts and devices) is never among them.
  public enum Right: String, Sendable, CaseIterable, Comparable {
    /// Add torrents and magnet links, into the allowed folders.
    case add
    /// Start, stop, check, remove from the list, prioritize, rename, move between allowed folders, change files, trackers,
    /// limits, labels and categories, and the speed limits of everything.
    case control
    /// Also delete the downloaded files with a transfer.
    case delete

    public static func < (lhs: Right, rhs: Right) -> Bool { allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)! }
  }

  /// Who may connect without an encrypted address in between: the same as remote control's home network (Docs/REMOTE.md,
  /// "Who can connect"), or that and Tailscale's addresses.
  public enum Reach: String, Sendable, CaseIterable {
    case home
    case homeAndVPN = "home-and-vpn"
  }

  public struct Interface: Sendable, Equatable {
    public var kind: Kind
    public var addresses: [ServerSettings.Address]
    public var user: String
    public var passwordHash: PasswordHash
    /// The person whose transfers it shows and changes, by their place in the file.
    public var person: Int
    public var rights: Set<Right>
    public var reach: Reach
    /// Reverse proxies, by address, whose `X-Forwarded-For` and `X-Forwarded-Proto` are believed. Their requests count as
    /// encrypted only when the proxy says so.
    public var proxies: [String]
    /// Names that the interface may be reached by besides addresses and `localhost`, against DNS rebinding: `nas.local`,
    /// `*.example.com`.
    public var hosts: [String]
    /// Origins besides its own that may send requests to qBittorrent's interface, such as a browser extension's.
    public var origins: [String]
    public var line: Int

    public init(
      kind: Kind, addresses: [ServerSettings.Address], user: String, passwordHash: PasswordHash, person: Int, rights: Set<Right>, reach: Reach,
      proxies: [String], hosts: [String], origins: [String], line: Int
    ) {
      self.kind = kind
      self.addresses = addresses
      self.user = user
      self.passwordHash = passwordHash
      self.person = person
      self.rights = rights
      self.reach = reach
      self.proxies = proxies
      self.hosts = hosts
      self.origins = origins
      self.line = line
    }
  }

  /// The interfaces that are turned on.
  public var interfaces: [Interface] = []
  /// The command line's socket, which only the server's user and group can open; nil turns it off.
  public var socket: String?

  public init(interfaces: [Interface] = [], socket: String? = nil) {
    self.interfaces = interfaces
    self.socket = socket
  }

  public func interface(_ kind: Kind) -> Interface? { interfaces.first { $0.kind == kind } }

  /// The longest path a Unix socket can have, with the zero at its end.
  public static let maximumSocketPath = 107
}

/// A password as the settings file keeps it: scrypt's parameters, the salt and the hash, in the PHC string format
/// (`$scrypt$ln=17,r=8,p=1$<salt>$<hash>`, base64 without padding), which `swirl hash-password` makes.
public struct PasswordHash: Sendable, Hashable, CustomStringConvertible {
  /// N = 2^logCost.
  public var logCost: Int
  public var blockSize: Int
  public var parallelism: Int
  public var salt: Data
  public var hash: Data

  public init(logCost: Int, blockSize: Int, parallelism: Int, salt: Data, hash: Data) {
    self.logCost = logCost
    self.blockSize = blockSize
    self.parallelism = parallelism
    self.salt = salt
    self.hash = hash
  }

  /// What a hash in a file may ask for: at least 16 MB, and never so much memory that checking one password could hurt the
  /// server: at most 256 MB (N = 2^18 with r = 8). The usual is N = 2^17 with r = 8, 128 MB, as OWASP recommends.
  public static let costs = 14...18
  public static let blockSizes = 8...16
  public static let maximumMemory = 256 << 20

  public init?(_ text: String) {
    guard text.utf8.count <= 300 else { return nil }
    let parts = text.split(separator: "$", omittingEmptySubsequences: false)
    guard parts.count == 5, parts[0].isEmpty, parts[1] == "scrypt" else { return nil }
    var values: [String: Int] = [:]
    for pair in parts[2].split(separator: ",") {
      let halves = pair.split(separator: "=")
      guard halves.count == 2, let number = Int(halves[1]), values[String(halves[0])] == nil else { return nil }
      values[String(halves[0])] = number
    }
    guard values.count == 3, let logCost = values["ln"], let blockSize = values["r"], let parallelism = values["p"],
      Self.costs.contains(logCost), Self.blockSizes.contains(blockSize), parallelism == 1, 128 * blockSize << logCost <= Self.maximumMemory,
      let salt = Self.decode(parts[3]), (16...64).contains(salt.count), let hash = Self.decode(parts[4]), hash.count == 32
    else { return nil }
    self.init(logCost: logCost, blockSize: blockSize, parallelism: parallelism, salt: salt, hash: hash)
  }

  public var description: String {
    "$scrypt$ln=\(logCost),r=\(blockSize),p=\(parallelism)$\(Self.encode(salt))$\(Self.encode(hash))"
  }

  static func encode(_ data: Data) -> String {
    var text = data.base64EncodedString()
    while text.hasSuffix("=") { text.removeLast() }
    return text
  }

  static func decode(_ text: Substring) -> Data? {
    guard text.utf8.allSatisfy({ $0 < 0x80 }) else { return nil }
    var padded = String(text)
    while padded.utf8.count % 4 != 0 { padded += "=" }
    return Data(base64Encoded: padded)
  }
}

extension CompatibilitySettings {
  /// Reads its sections of the file, after the people, whose names `person` refers to. What's wrong goes into `problems`.
  public static func read(_ document: TOMLTable, server: ServerSettings, problems: inout [SettingsProblem]) -> CompatibilitySettings {
    var reader = CompatibilityReader(server: server)
    let settings = reader.read(document)
    problems += reader.problems
    return settings
  }
}

private struct CompatibilityReader {
  let server: ServerSettings
  var problems: [SettingsProblem] = []

  init(server: ServerSettings) { self.server = server }

  mutating func problem(_ line: Int?, _ message: String) { problems.append(SettingsProblem(line: line, message)) }

  mutating func read(_ document: TOMLTable) -> CompatibilitySettings {
    var result = CompatibilitySettings()
    let control = subtable(document, "control", line: document.line(of: "control")) ?? TOMLTable()
    for key in control.keys where key != "socket" { problem(control.line(of: key), "[control] has no setting \(key).") }
    let usual = server.data + "/control.sock"
    if let value = control["socket"] {
      if case .string(let text) = value, text.isEmpty {
        result.socket = nil
      } else if case .string(let text) = value, let path = ServerSettings.path(text) {
        result.socket = path
      } else {
        problem(control.line(of: "socket"), "[control] socket has to be a full path, or \"\" to turn it off.")
      }
    } else {
      result.socket = usual
    }
    if let socket = result.socket, socket.utf8.count > CompatibilitySettings.maximumSocketPath {
      problem(control.line(of: "socket"), "[control] socket: \(socket.prefix(60))… is longer than a socket's path may be (\(CompatibilitySettings.maximumSocketPath) bytes).")
      result.socket = nil
    }

    guard let section = subtable(document, "compatibility", line: document.line(of: "compatibility")) else { return result }
    for key in section.keys where CompatibilitySettings.Kind(rawValue: key) == nil {
      problem(section.line(of: key), "[compatibility] has no section \(key): there are [compatibility.transmission] and [compatibility.qbittorrent].")
    }
    var taken = server.status.map { ($0, "[status]") } + server.streaming.map { ($0, "[streaming]") }
    for kind in CompatibilitySettings.Kind.allCases {
      guard let table = subtable(section, kind.rawValue, line: section.line(of: kind.rawValue)),
        let interface = interface(kind, table, taken: &taken)
      else { continue }
      result.interfaces.append(interface)
    }
    return result
  }

  mutating func subtable(_ parent: TOMLTable, _ key: String, line: Int) -> TOMLTable? {
    guard let value = parent[key] else { return nil }
    guard case .table(let table) = value else {
      problem(line, "\(key) has to be a section of its own.")
      return nil
    }
    return table
  }

  /// One interface, or nil when it's off or has a mistake.
  mutating func interface(_ kind: CompatibilitySettings.Kind, _ table: TOMLTable, taken: inout [(ServerSettings.Address, String)]) -> CompatibilitySettings.Interface? {
    let name = "[\(kind.section)]"
    let known: Set<String> = ["enabled", "address", "port", "user", "password-hash", "person", "rights", "reach", "proxies", "hosts", "origins"]
    for key in table.keys where !known.contains(key) || (key == "origins" && kind == .transmission) {
      problem(table.line(of: key), "\(name) has no setting \(key).")
    }
    let before = problems.count
    var isEnabled = false
    if let value = table["enabled"] {
      if case .bool(let flag) = value { isEnabled = flag } else { problem(table.line(of: "enabled"), "\(name) enabled has to be true or false.") }
    }

    var port = kind.defaultPort
    if let value = table["port"] {
      if case .integer(let number) = value, (1...65535).contains(number) {
        port = UInt16(number)
      } else {
        problem(table.line(of: "port"), "\(name) port has to be a whole number from 1 to 65535.")
      }
    }
    var hosts: [String] = ["0.0.0.0"]
    if let value = table["address"] {
      switch value {
      case .string(let text): hosts = [text]
      case .array(let items) where (1...4).contains(items.count):
        hosts = items.compactMap { item -> String? in if case .string(let text) = item { text } else { nil } }
        if hosts.count != items.count { problem(table.line(of: "address"), "\(name) address has to be addresses in quotes.") }
      default: problem(table.line(of: "address"), "\(name) address has to be an address such as \"0.0.0.0\" or \"192.168.1.5\", or a list of at most 4.")
      }
    }
    var addresses: [ServerSettings.Address] = []
    for host in hosts {
      let bare = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
      guard let address = ServerSettings.address(bare.contains(":") ? "[\(bare)]:\(port)" : "\(bare):\(port)") else {
        problem(table.line(of: "address"), "\(name) address: \"\(host.prefix(60))\" isn't an address such as \"0.0.0.0\", \"192.168.1.5\" or \"::\".")
        continue
      }
      // A section that's off takes no port.
      if isEnabled {
        for (other, section) in taken where other.port == address.port && Self.overlaps(other, address) {
          problem(table.line(of: "port"), "\(name) and \(section) both listen on port \(address.port).")
        }
        taken.append((address, name))
      }
      addresses.append(address)
    }

    var user = "swirl"
    if let value = table["user"] {
      if case .string(let text) = value, (1...64).contains(text.count), !text.contains(":"),
        text.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
      {
        user = text
      } else {
        problem(table.line(of: "user"), "\(name) user has to be a name of 1 to 64 characters without \":\".")
      }
    }
    var hash: PasswordHash?
    if let value = table["password-hash"] {
      if case .string(let text) = value, let parsed = PasswordHash(text) {
        hash = parsed
      } else {
        problem(table.line(of: "password-hash"), "\(name) password-hash isn't a hash that swirl hash-password made.")
      }
    } else if isEnabled {
      problem(table.line, "\(name) needs a password: put what `swirl hash-password` says into password-hash.")
    }

    var person = 1
    if let value = table["person"] {
      if case .string(let text) = value, let found = server.users.first(where: { $0.name == text }) {
        person = found.number
      } else {
        problem(table.line(of: "person"), "\(name) person has to be the name of one of the [[users]].")
      }
    }

    var rights: Set<CompatibilitySettings.Right> = [.add, .control]
    if let value = table["rights"] {
      rights = []
      if case .array(let items) = value {
        for item in items {
          guard case .string(let text) = item else {
            problem(table.line(of: "rights"), "\(name) rights are words in quotes, such as [\"add\", \"control\"].")
            continue
          }
          if text == "look" { continue }
          if text == "manage" {
            problem(table.line(of: "rights"), "\(name) rights: these interfaces are never allowed to manage the server. Use add, control and delete.")
          } else if let right = CompatibilitySettings.Right(rawValue: text) {
            rights.insert(right)
          } else {
            problem(table.line(of: "rights"), "\(name) rights: \"\(text.prefix(30))\" isn't one of look, add, control and delete.")
          }
        }
        if rights.contains(.delete), !rights.contains(.control) {
          problem(table.line(of: "rights"), "\(name) rights: delete needs control as well, since it's part of removing a transfer.")
        }
      } else {
        problem(table.line(of: "rights"), "\(name) rights has to be a list, such as [\"add\", \"control\"].")
      }
    }

    var reach = CompatibilitySettings.Reach.home
    if let value = table["reach"] {
      if case .string(let text) = value, let known = CompatibilitySettings.Reach(rawValue: text) {
        reach = known
      } else {
        problem(table.line(of: "reach"), "\(name) reach has to be \"home\" or \"home-and-vpn\".")
      }
    }
    let proxies = list(table, "proxies", name: name, example: "[\"127.0.0.1\"]") { text in
      var buffer = [UInt8](repeating: 0, count: 16)
      return inet_pton(AF_INET, text, &buffer) == 1 || inet_pton(AF_INET6, text, &buffer) == 1 ? text.lowercased() : nil
    }
    let names = list(table, "hosts", name: name, example: "[\"nas.local\", \"*.example.com\"]") { text in
      let lower = text.lowercased()
      let plain = lower.hasPrefix("*.") ? String(lower.dropFirst(2)) : lower
      guard !plain.isEmpty, plain.utf8.count <= 253 else { return nil }
      let parts = plain.split(separator: ".", omittingEmptySubsequences: false)
      return parts.allSatisfy { part in
        !part.isEmpty && part.utf8.count <= 63 && !part.hasPrefix("-") && !part.hasSuffix("-")
          && part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
      } ? lower : nil
    }
    let origins = list(table, "origins", name: name, example: "[\"chrome-extension://abcdefghijklmnop\"]") { text in
      let lower = text.lowercased()
      guard let range = lower.range(of: "://"), !lower[range.upperBound...].isEmpty, !lower[range.upperBound...].contains("/"),
        lower[..<range.lowerBound].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+-.".contains($0)) })
      else { return nil }
      return lower
    }

    guard isEnabled, problems.count == before, let hash, !addresses.isEmpty else { return nil }
    return CompatibilitySettings.Interface(
      kind: kind, addresses: addresses, user: user, passwordHash: hash, person: person, rights: rights, reach: reach, proxies: proxies, hosts: names,
      origins: origins, line: table.line)
  }

  /// A list of at most 16 texts, each checked by `check`.
  mutating func list(_ table: TOMLTable, _ key: String, name: String, example: String, check: (String) -> String?) -> [String] {
    guard let value = table[key] else { return [] }
    guard case .array(let items) = value, items.count <= 16 else {
      problem(table.line(of: key), "\(name) \(key) has to be a list of at most 16, such as \(example).")
      return []
    }
    var result: [String] = []
    for item in items {
      guard case .string(let text) = item, let checked = check(text) else {
        problem(table.line(of: key), "\(name) \(key): \(item.kindName == "text" ? "one of them" : item.kindName) isn't usable here, such as \(example).")
        continue
      }
      if !result.contains(checked) { result.append(checked) }
    }
    return result
  }

  /// Whether two addresses with the same port would take the same socket.
  static func overlaps(_ a: ServerSettings.Address, _ b: ServerSettings.Address) -> Bool {
    guard a.isIPv6 == b.isIPv6 else { return false }
    let any = a.isIPv6 ? "::" : "0.0.0.0"
    return a.host == b.host || a.host == any || b.host == any
  }
}
