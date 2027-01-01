#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import Foundation

/// The `[remote]` section of the settings file (Docs/SERVER.md, "Remote control"): the apps control the server from other
/// devices. It's off until the file turns it on, and then reaches only the home network until `reach` says otherwise.
public struct RemoteSettings: Sendable, Equatable {
  /// Who may connect, by the names of RemoteKit's `RemoteReach` (Docs/REMOTE.md, "Who can connect").
  public static let reaches = ["homeNetwork", "homeAndVPN", "anywhere"]
  /// What a device may do, by the names of RemoteKit's `RemoteRight`.
  public static let rights = ["look", "add", "control", "manage"]
  public static let defaultPort: UInt16 = 7443
  /// Both kinds of address, on every interface. Without IPv6 on the computer, the second is left out.
  public static let defaultListen = [
    ServerSettings.Address(host: "0.0.0.0", port: defaultPort, isIPv6: false), ServerSettings.Address(host: "::", port: defaultPort, isIPv6: true),
  ]

  public var isEnabled: Bool
  public var listen: [ServerSettings.Address]
  /// Whether `listen` is the file's own: then every address of it has to work.
  public var isListenGiven: Bool
  public var reach: String
  /// Whether the server announces itself in the home network as `_swirl._tcp`, so that devices find it by its name.
  public var announce: Bool
  /// Where devices reach it from outside, such as a VPN's name or a forwarded port, as "host:port": for the QR code and the
  /// devices, before the addresses of the home network.
  public var addresses: [String]
  /// What a new device may do unless `swirl-server pair --rights` says otherwise.
  public var rights: String

  public init(
    isEnabled: Bool = false, listen: [ServerSettings.Address] = RemoteSettings.defaultListen, isListenGiven: Bool = false,
    reach: String = "homeNetwork", announce: Bool = true, addresses: [String] = [], rights: String = "control"
  ) {
    self.isEnabled = isEnabled
    self.listen = listen
    self.isListenGiven = isListenGiven
    self.reach = reach
    self.announce = announce
    self.addresses = addresses
    self.rights = rights
  }

  /// The port the QR code names for the home network: the first address's.
  public var port: UInt16 { listen.first?.port ?? Self.defaultPort }

  /// Reads the section. What's wrong is added to `problems`, each with its line.
  /// - Parameter others: The status and streaming addresses, which can't share a port with remote control.
  public static func read(_ table: TOMLTable, others: [ServerSettings.Address], problems: inout [SettingsProblem]) -> RemoteSettings {
    var result = RemoteSettings()
    let known: Set<String> = ["enabled", "listen", "reach", "announce", "addresses", "rights"]
    for key in table.keys where !known.contains(key) { problems.append(SettingsProblem(line: table.line(of: key), "[remote] has no setting \(key).")) }
    func flag(_ key: String) -> Bool? {
      guard let value = table[key] else { return nil }
      guard case .bool(let flag) = value else {
        problems.append(SettingsProblem(line: table.line(of: key), "[remote] \(key) has to be true or false."))
        return nil
      }
      return flag
    }
    func word(_ key: String, _ allowed: [String]) -> String? {
      guard let value = table[key] else { return nil }
      guard case .string(let text) = value, allowed.contains(text) else {
        let list = allowed.map { "\"\($0)\"" }.joined(separator: ", ")
        problems.append(SettingsProblem(line: table.line(of: key), "[remote] \(key) has to be one of \(list)."))
        return nil
      }
      return text
    }
    func texts(_ key: String) -> [String]? {
      guard let value = table[key] else { return nil }
      guard case .array(let items) = value, items.count <= 8 else {
        problems.append(SettingsProblem(line: table.line(of: key), "[remote] \(key) has to be a list of at most 8 addresses in quotes."))
        return nil
      }
      var result: [String] = []
      for item in items {
        guard case .string(let text) = item else {
          problems.append(SettingsProblem(line: table.line(of: key), "[remote] \(key): \(item.kindName) isn't an address in quotes."))
          continue
        }
        result.append(text)
      }
      return result
    }

    if let enabled = flag("enabled") { result.isEnabled = enabled }
    if let announce = flag("announce") { result.announce = announce }
    if let reach = word("reach", reaches) { result.reach = reach }
    if let rights = word("rights", Self.rights) { result.rights = rights }
    if let listen = texts("listen") {
      var addresses: [ServerSettings.Address] = []
      for text in listen {
        guard let address = ServerSettings.address(text) else {
          problems.append(
            SettingsProblem(
              line: table.line(of: "listen"), "[remote] listen: \"\(text.prefix(60))\" isn't an address with a port, such as \"0.0.0.0:7443\" or \"[::]:7443\"."))
          continue
        }
        if !addresses.contains(address) { addresses.append(address) }
      }
      result.listen = addresses
      result.isListenGiven = true
      if listen.isEmpty, result.isEnabled {
        problems.append(SettingsProblem(line: table.line(of: "listen"), "[remote] listen is empty: name an address, or set enabled = false."))
      }
    }
    if let outside = texts("addresses") {
      for text in outside {
        guard isReachable(text) else {
          problems.append(
            SettingsProblem(
              line: table.line(of: "addresses"),
              "[remote] addresses: \"\(text.prefix(60))\" isn't a name or address with a port, such as \"nas.tail1234.ts.net:7443\"."))
          continue
        }
        if !result.addresses.contains(text.lowercased()) { result.addresses.append(text.lowercased()) }
      }
    }
    if result.isEnabled {
      for address in result.listen {
        guard let other = others.first(where: { $0.port == address.port && overlaps($0, address) }) else { continue }
        problems.append(
          SettingsProblem(line: table.line(of: "listen"), "[remote] listen: \(address) uses the port of \(other), which the status or streaming address has."))
      }
    }
    return result
  }

  /// Whether two addresses to listen on would take the same port: the same address, or one of them on every interface.
  static func overlaps(_ one: ServerSettings.Address, _ other: ServerSettings.Address) -> Bool {
    if one.host == other.host { return true }
    let any = ["0.0.0.0", "::"]
    return any.contains(one.host) || any.contains(other.host)
  }

  /// "name:port", "192.168.1.5:7443" or "[fd7a::1]:7443", the way RemoteKit's `RemoteAddress` reads them.
  static func isReachable(_ text: String) -> Bool {
    guard text.utf8.count <= 300 else { return false }
    let host: Substring, port: Substring
    if text.hasPrefix("[") {
      guard let close = text.firstIndex(of: "]"), text[text.index(after: close)...].hasPrefix(":") else { return false }
      host = text[text.index(after: text.startIndex)..<close]
      port = text[text.index(close, offsetBy: 2)...]
      var buffer = [UInt8](repeating: 0, count: 16)
      guard inet_pton(AF_INET6, String(host), &buffer) == 1 else { return false }
    } else {
      guard let colon = text.lastIndex(of: ":"), !text[..<colon].contains(":") else { return false }
      host = text[..<colon]
      port = text[text.index(after: colon)...]
      // A name: letters, digits and hyphens, in parts of at most 63 between dots; numbers are names of that kind too.
      let parts = host.split(separator: ".", omittingEmptySubsequences: false)
      guard !host.isEmpty, host.utf8.count <= 253,
        parts.allSatisfy({ part in
          !part.isEmpty && part.utf8.count <= 63 && !part.hasPrefix("-") && !part.hasSuffix("-")
            && part.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) || $0 == 0x2D }
        })
      else { return false }
    }
    guard let number = UInt16(port), number > 0 else { return false }
    return true
  }
}
