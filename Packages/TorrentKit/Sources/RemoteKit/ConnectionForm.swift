import Foundation

/// One of a server's cloud connections as a device adds, changes or tests it from afar: what it sends with the bridge's
/// `cloud.connect` (Docs/MOBILE.md), what the server checks before its engine reads any of it, what it answers, and what its
/// `cloud` state says of a connection for the form that changes it. The bridge's rules hold: a credential that's left empty keeps
/// the saved one, `trusts` is the fingerprint of an SFTP server's key that the person compared, and nothing that signs in ever
/// comes back. A key in a device's own secure hardware only signs on that device, so none is sent, and the server refuses one: a
/// password, or a private key the person pastes or picks, goes instead, which the server keeps in its own encrypted store.
public struct RemoteConnectionForm: Sendable, Equatable {
  /// A saved connection's, to change or test it, or a new one's, which the server then keeps it by.
  public var id: UUID
  /// `CloudProvider`'s name, such as "sftp".
  public var provider: String
  public var name: String
  /// What was typed, by `CloudField`'s names. A credential that's empty stays as it's saved.
  public var values: [String: String]
  /// The fingerprint of the SFTP server's key that the person compared or typed, or "" for the new key of one that changed.
  public var trusts: String?
  /// Nil keeps what's saved.
  public var encryption: Encryption?
  /// An SFTP connection's SSH options. Nil keeps what's saved.
  public var shell: Shell?

  public init(
    id: UUID, provider: String, name: String, values: [String: String] = [:], trusts: String? = nil, encryption: Encryption? = nil, shell: Shell? = nil
  ) {
    self.id = id
    self.provider = provider
    self.name = name
    self.values = values
    self.trusts = trusts
    self.encryption = encryption
    self.shell = shell
  }

  /// Encrypting its files before they're uploaded, as `cloud.connect`'s `encryption` has it.
  public struct Encryption: Sendable, Equatable {
    public var isOn: Bool
    /// Empty keeps the saved password, and with it an empty `salt` keeps the saved second one.
    public var password: String
    public var salt: String
    /// `CloudEncryption.Names` and `CloudEncryption.Encoding` by their names.
    public var names: String
    public var encryptsFolderNames: Bool
    public var encoding: String
    /// Where the encrypted files are at the service.
    public var folder: String

    public init(isOn: Bool, password: String = "", salt: String = "", names: String = "standard", encryptsFolderNames: Bool = true, encoding: String = "base32", folder: String = "") {
      self.isOn = isOn
      self.password = password
      self.salt = salt
      self.names = names
      self.encryptsFolderNames = encryptsFolderNames
      self.encoding = encoding
      self.folder = folder
    }

    /// Ends encrypting. Files that are there already stay as they are.
    public static let off = Encryption(isOn: false)
  }

  /// An SFTP connection's SSH options, each one kept as it's saved unless it's set.
  public struct Shell: Sendable, Equatable {
    /// Stops using the key that the server keeps in its own secure hardware, if it has one.
    public var stopsUsingServersKey: Bool
    /// The text of a -cert.pub file, or "" to remove the saved one.
    public var certificate: String?
    /// Every authority's line, once the list changed.
    public var authorities: [String]?
    public var jump: Jump

    public enum Jump: Sendable, Equatable {
      case keep
      /// Straight to the server, without one in between.
      case none
      /// Through this one: its host, port, username, password and privateKey. Empty credentials keep the saved ones.
      case through([String: String])
    }

    public init(stopsUsingServersKey: Bool = false, certificate: String? = nil, authorities: [String]? = nil, jump: Jump = .keep) {
      self.stopsUsingServersKey = stopsUsingServersKey
      self.certificate = certificate
      self.authorities = authorities
      self.jump = jump
    }

    var isEmpty: Bool { !stopsUsingServersKey && certificate == nil && authorities == nil && jump == .keep }
  }

  /// `cloud.connect`'s arguments.
  public var arguments: JSONValue {
    var members: [String: JSONValue] = [
      "id": .string(id.uuidString), "provider": .string(provider), "name": .string(name), "values": .object(values.mapValues(JSONValue.string)),
    ]
    if let trusts { members["trusts"] = .string(trusts) }
    if let encryption {
      let shape: JSONValue =
        encryption.isOn
        ? [
          "on": true, "password": .string(encryption.password), "salt": .string(encryption.salt), "names": .string(encryption.names),
          "folderNames": .bool(encryption.encryptsFolderNames), "encoding": .string(encryption.encoding), "folder": .string(encryption.folder),
        ] : ["on": false]
      members["encryption"] = shape
    }
    if let shell, !shell.isEmpty {
      var ssh: [String: JSONValue] = [:]
      if shell.stopsUsingServersKey { ssh["deviceKey"] = .null }
      if let certificate = shell.certificate { ssh["certificate"] = .string(certificate) }
      if let authorities = shell.authorities { ssh["authorities"] = .array(authorities.map(JSONValue.string)) }
      switch shell.jump {
      case .keep: break
      case .none: ssh["jump"] = .null
      case .through(let fields): ssh["jump"] = .object(fields.mapValues(JSONValue.string))
      }
      members["ssh"] = .object(ssh)
    }
    return .object(members)
  }
}

// MARK: Checking what comes from afar

extension RemoteConnectionForm {
  /// The most of each part that a device may send, far more than any connection needs.
  static let longestName = 256
  static let longestValue = 4_096
  static let longestKey = 64 << 10
  static let longestCertificate = 32 << 10
  static let longestAuthority = 16 << 10
  static let longestPassword = 1_024
  static let mostFields = 32
  static let mostAuthorities = 16

  /// Checks what a device sent with `cloud.connect` before the engine reads any of it: the right kinds, at most so much of each,
  /// no line breaks or other control characters where a server would read them as the end of a command, and no key in another
  /// device's secure hardware, which can't sign for this one. What a later version sends besides is left to the engine, which
  /// doesn't read it.
  /// - Throws: `invalidArgument` with what's wrong, such as "values.host".
  public static func check(_ arguments: JSONValue) throws(RemoteError) {
    guard case .object(let members) = arguments else { throw .invalidArgument("arguments") }
    // Such as "sftp", or "s3" and "r2", which have digits.
    guard let provider = members["provider"]?.stringValue, (1...32).contains(provider.utf8.count), provider.utf8.allSatisfy(isLetterOrDigit) else {
      throw .invalidArgument("provider")
    }
    guard let name = members["name"]?.stringValue, name.utf8.count <= longestName, isLine(name) else { throw .invalidArgument("name") }
    if let id = members["id"], id != .null {
      guard let text = id.stringValue, UUID(uuidString: text) != nil else { throw .invalidArgument("id") }
    }
    if let values = members["values"] { try checkFields(values, at: "values") }
    if let trusts = members["trusts"], trusts != .null {
      guard let text = trusts.stringValue, text.utf8.count <= 512, isLine(text) else { throw .invalidArgument("trusts") }
    }
    if let encryption = members["encryption"], encryption != .null { try checkEncryption(encryption) }
    if let ssh = members["ssh"], ssh != .null { try checkShell(ssh) }
  }

  /// A connection's fields, or those of the server in between: text, of a size that fits each, and a private key with its lines.
  private static func checkFields(_ value: JSONValue, at place: String) throws(RemoteError) {
    guard case .object(let fields) = value, fields.count <= mostFields else { throw .invalidArgument(place) }
    for (field, value) in fields {
      let isKey = field == "privateKey"
      guard field.utf8.count <= 64, field.utf8.allSatisfy(isLetter), let text = value.stringValue,
        isKey ? text.utf8.count <= longestKey && !text.utf8.contains(0) : text.utf8.count <= longestValue && isLine(text)
      else { throw .invalidArgument("\(place).\(String(field.prefix(64)))") }
    }
  }

  private static func checkEncryption(_ value: JSONValue) throws(RemoteError) {
    guard case .object(let members) = value, members.count <= mostFields else { throw .invalidArgument("encryption") }
    for (name, member) in members {
      let isRight: Bool
      switch name {
      // The engine reads numbers as flags too.
      case "on", "folderNames": isRight = member.boolValue != nil || member.intValue != nil
      case "password", "salt": isRight = member.stringValue.map { $0.utf8.count <= longestPassword && !$0.utf8.contains(0) } ?? false
      case "names": isRight = member.stringValue.map { $0.utf8.count <= 32 && $0.utf8.allSatisfy(isLetter) } ?? false
      // "base32" and "base64".
      case "encoding": isRight = member.stringValue.map { $0.utf8.count <= 32 && $0.utf8.allSatisfy(isLetterOrDigit) } ?? false
      case "folder": isRight = member.stringValue.map { $0.utf8.count <= longestValue && isLine($0) } ?? false
      default: isRight = true
      }
      guard isRight else { throw .invalidArgument("encryption.\(String(name.prefix(64)))") }
    }
  }

  private static func checkShell(_ value: JSONValue) throws(RemoteError) {
    guard case .object(let members) = value else { throw .invalidArgument("ssh") }
    // A key in a device's own secure hardware signs only there. The server would look for it in its own, and use whatever it
    // found under that name.
    if let key = members["deviceKey"], key != .null { throw .invalidArgument("ssh.deviceKey") }
    if let certificate = members["certificate"] {
      guard let text = certificate.stringValue, text.utf8.count <= longestCertificate, !text.utf8.contains(0) else { throw .invalidArgument("ssh.certificate") }
    }
    if let authorities = members["authorities"] {
      guard case .array(let lines) = authorities, lines.count <= mostAuthorities,
        lines.allSatisfy({ $0.stringValue.map { $0.utf8.count <= longestAuthority && isLine($0) } ?? false })
      else { throw .invalidArgument("ssh.authorities") }
    }
    if let jump = members["jump"], jump != .null { try checkFields(jump, at: "ssh.jump") }
  }

  static func isLetter(_ byte: UInt8) -> Bool { (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte) }
  static func isLetterOrDigit(_ byte: UInt8) -> Bool { isLetter(byte) || (0x30...0x39).contains(byte) }

  /// One line without control characters. A tab is fine; a line break would end a command to an FTP server.
  static func isLine(_ text: String) -> Bool { !text.unicodeScalars.contains { ($0.value < 0x20 && $0.value != 0x09) || $0.value == 0x7F } }
}

// MARK: What comes back

extension RemoteConnectionForm {
  /// The errors of `cloud.connect` whose `detail` is the fingerprint of the SFTP server's key that the server found, for the
  /// person to compare before anything is sent: a server that's new, one whose key isn't a saved one, and one that has no key
  /// with the fingerprint typed.
  public static let questions: Set<String> = ["unknownServer", "serverKeyChanged", "wrongFingerprint"]

  /// The fingerprint that waits for the person's yes, from the server's answer, or nil for any other error.
  public static func fingerprint(in error: any Error) -> String? {
    guard case .failed(let failure)? = error as? RemoteError else { return nil }
    return fingerprint(code: failure.code, detail: failure.detail)
  }

  /// The same from an answer's error as it came: its code and its detail.
  public static func fingerprint(code: String?, detail: String?) -> String? {
    guard let code, questions.contains(code), let detail else { return nil }
    let text = detail.trimmingCharacters(in: .whitespaces)
    // OpenSSH's form is "SHA256:" and 43 characters; MD5's has 47. Anything longer, or with spaces and controls, isn't one.
    guard (8...128).contains(text.utf8.count), text.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7F }) else { return nil }
    return text
  }

  /// What the server answered: the connection as it keeps it now, and whether its keys can delete files.
  public struct Answer: Sendable, Equatable {
    public var id: UUID
    public var canDelete: Bool

    public init(id: UUID, canDelete: Bool) {
      self.id = id
      self.canDelete = canDelete
    }

    /// - Throws: `invalidMessage` for anything that isn't a connection.
    public init(_ value: JSONValue) throws(RemoteError) {
      guard case .object(let members) = value, let text = members["id"]?.stringValue, let id = UUID(uuidString: text) else { throw .invalidMessage }
      self.id = id
      // One that doesn't say could delete what it saved to try.
      canDelete = members["canDelete"]?.boolValue ?? true
    }
  }
}

// MARK: What the server keeps

extension RemoteConnectionForm {
  /// What the server's `cloud` state says of one of its connections beyond its fields (`JSON.account`), for the form that
  /// changes it: how its files are encrypted, and its SFTP options. Passwords and keys are never in it. What doesn't read as
  /// expected is left out, and words from the server are cleaned and cut to a length a form shows.
  public struct Saved: Sendable, Equatable {
    public var encryption: SavedEncryption?
    /// The fingerprint of a key in the server's own secure hardware that it signs in with, if it has one.
    public var serversKey: String?
    public var certificate: SavedCertificate?
    public var authorities: [SavedAuthority] = []
    public var jump: SavedJump?

    public init() {}

    /// The connection with this ID in a `cloud` state, or nil when it has none such.
    public init?(_ id: UUID, in state: JSONValue) {
      guard let accounts = state["accounts"]?.arrayValue?.prefix(1_000),
        let account = accounts.first(where: { $0["id"]?.stringValue.flatMap(UUID.init(uuidString:)) == id })
      else { return nil }
      self.init(account: account)
    }

    /// One account of the `cloud` state.
    public init(account: JSONValue) {
      if let encryption = account["encryption"], encryption.objectValue != nil {
        self.encryption = SavedEncryption(
          names: Saved.word(encryption["names"]) ?? "standard", encryptsFolderNames: encryption["folderNames"]?.boolValue ?? true,
          encoding: Saved.word(encryption["encoding"]) ?? "base32", folder: Saved.text(encryption["folder"], limit: 1_000) ?? "",
          hasSalt: encryption["hasSalt"]?.boolValue ?? false)
      }
      guard let ssh = account["ssh"], ssh.objectValue != nil else { return }
      // Whose key it is as the server sees it: its own, or one of another device, which can't sign there either.
      if let key = ssh["deviceKey"], key["isThisDevice"]?.boolValue == true { serversKey = Saved.text(key["fingerprint"], limit: 128) }
      if let certificate = ssh["certificate"], certificate.objectValue != nil {
        self.certificate = SavedCertificate(
          identity: Saved.text(certificate["identity"], limit: 200) ?? "",
          principals: (certificate["principals"]?.arrayValue ?? []).prefix(32).compactMap { Saved.text($0, limit: 64) },
          validFrom: Saved.date(certificate["validFrom"]), validUntil: Saved.date(certificate["validUntil"]), isValid: certificate["isValid"]?.boolValue ?? false)
      }
      authorities = (ssh["authorities"]?.arrayValue ?? []).prefix(RemoteConnectionForm.mostAuthorities).compactMap { authority in
        guard let line = authority["line"]?.stringValue, line.utf8.count <= RemoteConnectionForm.longestAuthority, RemoteConnectionForm.isLine(line) else {
          return nil
        }
        return SavedAuthority(line: line, fingerprint: Saved.text(authority["fingerprint"], limit: 128) ?? "", names: Saved.text(authority["names"], limit: 200))
      }
      if let jump = ssh["jump"], jump.objectValue != nil, let host = Saved.text(jump["host"], limit: 255) {
        self.jump = SavedJump(
          host: host, port: Saved.text(jump["port"], limit: 5) ?? "", hasUsername: jump["hasUsername"]?.boolValue ?? false,
          hasPassword: jump["hasPassword"]?.boolValue ?? false, hasKey: jump["hasKey"]?.boolValue ?? false)
      }
    }

    static func text(_ value: JSONValue?, limit: Int) -> String? { value?.stringValue.map { Text.clean($0, limit: limit) } }

    /// A name such as "obfuscate" or "base32": letters and digits only.
    static func word(_ value: JSONValue?) -> String? {
      guard let text = value?.stringValue, (1...32).contains(text.utf8.count), text.utf8.allSatisfy(RemoteConnectionForm.isLetterOrDigit) else { return nil }
      return text
    }

    /// Seconds since 1970, as the bridge sends dates, within the years a certificate can name.
    static func date(_ value: JSONValue?) -> Date? {
      guard let seconds = value?.doubleValue, seconds.isFinite, (0...32_503_680_000).contains(seconds) else { return nil }
      return Date(timeIntervalSince1970: seconds)
    }
  }

  public struct SavedEncryption: Sendable, Equatable {
    public var names: String
    public var encryptsFolderNames: Bool
    public var encoding: String
    public var folder: String
    /// Whether it has a second password, which isn't sent either.
    public var hasSalt: Bool
  }

  public struct SavedCertificate: Sendable, Equatable {
    public var identity: String
    public var principals: [String]
    public var validFrom: Date?
    public var validUntil: Date?
    public var isValid: Bool
  }

  public struct SavedAuthority: Sendable, Equatable {
    public var line: String
    public var fingerprint: String
    public var names: String?
  }

  /// The server in between, with whether its credentials are saved.
  public struct SavedJump: Sendable, Equatable {
    public var host: String
    public var port: String
    public var hasUsername: Bool
    public var hasPassword: Bool
    public var hasKey: Bool
  }
}
