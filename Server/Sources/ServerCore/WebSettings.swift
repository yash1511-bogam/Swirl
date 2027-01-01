import Foundation

/// The `[web]` section of the settings file (Docs/SERVER.md, "The web page"): Swirl's page for browsers on devices without the
/// app, over HTTPS on a port of its own. It's off until the file turns it on, and then lets in whom remote control's `reach`
/// lets in, also while `[remote]` itself is off. People sign in after an invitation (`swirl-server invite`), with a passkey or
/// a password and a code.
public struct WebSettings: Sendable, Equatable {
  public static let defaultPort: UInt16 = 7444
  /// Both kinds of address, on every interface. Without IPv6 on the computer, the second is left out.
  public static let defaultListen = [
    ServerSettings.Address(host: "0.0.0.0", port: defaultPort, isIPv6: false), ServerSettings.Address(host: "::", port: defaultPort, isIPv6: true),
  ]

  public var isEnabled: Bool
  public var listen: [ServerSettings.Address]
  /// Whether `listen` is the file's own: then every address of it has to work.
  public var isListenGiven: Bool
  /// Names the page is reached at besides the computer's own name and its addresses, such as a Tailscale name or the owner's
  /// domain, or an address the computer itself doesn't know, as in a container; each without a port. Invitations name the
  /// first. Passkeys need a name, with a certificate that browsers trust.
  public var names: [String]
  /// The owner's certificate chain and its private key, as PEM files, such as `tailscale cert` makes. Without them, the
  /// server's own self-signed certificate, which browsers warn about.
  public var certificate: String?
  public var key: String?
  /// The page's files, when they aren't where the package puts them (`<prefix>/share/swirl/web`).
  public var files: String?

  public init(
    isEnabled: Bool = false, listen: [ServerSettings.Address] = WebSettings.defaultListen, isListenGiven: Bool = false, names: [String] = [],
    certificate: String? = nil, key: String? = nil, files: String? = nil
  ) {
    self.isEnabled = isEnabled
    self.listen = listen
    self.isListenGiven = isListenGiven
    self.names = names
    self.certificate = certificate
    self.key = key
    self.files = files
  }

  /// The port invitations name: the first address's.
  public var port: UInt16 { listen.first?.port ?? Self.defaultPort }

  static let maximumNames = 16

  /// Reads the section. What's wrong is added to `problems`, each with its line.
  /// - Parameter others: The addresses of the status, streaming, remote control and the other programs' interfaces, which
  ///   can't share a port with the page.
  public static func read(_ table: TOMLTable, others: [ServerSettings.Address], problems: inout [SettingsProblem]) -> WebSettings {
    var result = WebSettings()
    let known: Set<String> = ["enabled", "listen", "names", "certificate", "key", "files"]
    for key in table.keys where !known.contains(key) { problems.append(SettingsProblem(line: table.line(of: key), "[web] has no setting \(key).")) }
    func texts(_ key: String, limit: Int, what: String) -> [String]? {
      guard let value = table[key] else { return nil }
      guard case .array(let items) = value, items.count <= limit else {
        problems.append(SettingsProblem(line: table.line(of: key), "[web] \(key) has to be a list of at most \(limit) \(what) in quotes."))
        return nil
      }
      var result: [String] = []
      for item in items {
        guard case .string(let text) = item else {
          problems.append(SettingsProblem(line: table.line(of: key), "[web] \(key): \(item.kindName) isn't text in quotes."))
          continue
        }
        result.append(text)
      }
      return result
    }
    func path(_ key: String) -> String? {
      guard let value = table[key] else { return nil }
      guard case .string(let text) = value, let path = ServerSettings.path(text) else {
        problems.append(SettingsProblem(line: table.line(of: key), "[web] \(key) has to be a full path that starts with / and has no \"..\"."))
        return nil
      }
      return path
    }

    if let value = table["enabled"] {
      if case .bool(let flag) = value {
        result.isEnabled = flag
      } else {
        problems.append(SettingsProblem(line: table.line(of: "enabled"), "[web] enabled has to be true or false."))
      }
    }
    if let listen = texts("listen", limit: 8, what: "addresses") {
      var addresses: [ServerSettings.Address] = []
      for text in listen {
        guard let address = ServerSettings.address(text) else {
          problems.append(
            SettingsProblem(
              line: table.line(of: "listen"), "[web] listen: \"\(text.prefix(60))\" isn't an address with a port, such as \"0.0.0.0:7444\" or \"[::]:7444\"."))
          continue
        }
        if !addresses.contains(address) { addresses.append(address) }
      }
      result.listen = addresses
      result.isListenGiven = true
      if listen.isEmpty, result.isEnabled {
        problems.append(SettingsProblem(line: table.line(of: "listen"), "[web] listen is empty: name an address, or set enabled = false."))
      }
    }
    if let names = texts("names", limit: maximumNames, what: "names") {
      for text in names {
        let lower = text.lowercased()
        let name = lower.hasSuffix(".") ? String(lower.dropLast()) : lower
        // A numeric address too, such as the computer's own in a container, which only knows its own network.
        let unbracketed = name.hasPrefix("[") && name.hasSuffix("]") ? String(name.dropFirst().dropLast()) : name
        let address = isAddress(unbracketed) ? unbracketed : nil
        guard isName(name) || address != nil else {
          problems.append(
            SettingsProblem(
              line: table.line(of: "names"),
              "[web] names: \"\(text.prefix(60))\" isn't a name or an address without a port, such as \"nas.tail1234.ts.net\" or \"192.168.1.5\"."))
          continue
        }
        let kept = address ?? name
        if !result.names.contains(kept) { result.names.append(kept) }
      }
    }
    result.certificate = path("certificate")
    result.key = path("key")
    if (result.certificate == nil) != (result.key == nil), table["certificate"] != nil || table["key"] != nil {
      problems.append(
        SettingsProblem(
          line: table.line(of: table["certificate"] != nil ? "certificate" : "key"),
          "[web] certificate and key go together: the certificate chain and its private key, both as PEM files."))
    }
    result.files = path("files")
    if result.isEnabled {
      for address in result.listen {
        guard let other = others.first(where: { $0.port == address.port && RemoteSettings.overlaps($0, address) }) else { continue }
        problems.append(SettingsProblem(line: table.line(of: "listen"), "[web] listen: \(address) uses the port of \(other), which another address of the file has."))
      }
    }
    return result
  }

  /// A host name: letters, digits and hyphens in parts of at most 63 between dots, and not an address.
  static func isName(_ text: String) -> Bool {
    guard !text.isEmpty, text.utf8.count <= 253 else { return false }
    let parts = text.split(separator: ".", omittingEmptySubsequences: false)
    let isValid = parts.allSatisfy { part in
      !part.isEmpty && part.utf8.count <= 63 && !part.hasPrefix("-") && !part.hasSuffix("-")
        && part.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x7A).contains($0) || $0 == 0x2D }
    }
    let isAddress = parts.count == 4 && parts.allSatisfy { $0.utf8.allSatisfy { (0x30...0x39).contains($0) } }
    return isValid && !isAddress
  }

  /// A numeric IPv4 or IPv6 address, without brackets or a port.
  static func isAddress(_ text: String) -> Bool {
    guard !text.isEmpty, text.utf8.count <= 45 else { return false }
    return text.contains(":") ? ServerSettings.address("[\(text)]:1") != nil : ServerSettings.address("\(text):1") != nil && text != "localhost"
  }
}
