import Foundation

/// An OpenSSH certificate (its PROTOCOL.certkeys): a key that an authority signed, for some names and some time. Servers show
/// host certificates in place of their bare keys where an authority vouches for them, and people sign in with user
/// certificates. It's read exactly, with nothing after it, and one of more than 16 KB isn't read at all.
public struct SSHCertificate: Sendable, Hashable {
  public enum Kind: UInt32, Sendable { case user = 1, host = 2 }

  /// A critical option: its name, and its value where it has one, such as the command of "force-command".
  public struct Option: Sendable, Hashable {
    public let name: String
    public let value: String
  }

  /// The certificate as SSH sends it.
  let blob: Data
  /// Its kind, such as "ssh-ed25519-cert-v01@openssh.com".
  let type: String
  /// The key it's for, bare, as SSH sends one: "ssh-ed25519" and its point, for example.
  let publicKey: Data
  public let serial: UInt64
  public let kind: Kind
  /// What the authority named it, which servers write in their logs.
  public let identity: String
  /// The user names, or the server's names, it's for. None means any.
  public let principals: [String]
  let validAfter: UInt64
  let validBefore: UInt64
  /// What a server has to enforce, such as "force-command". A server refuses a user certificate with one it doesn't know.
  public let criticalOptions: [Option]
  /// What it permits, such as "permit-pty".
  public let extensions: [String]
  /// The authority's key, bare.
  let authority: Data
  private let signature: Data
  /// What the authority signed: everything before its signature.
  private let signed: Data

  /// Each kind of certificate, and the kind of key in it. DSA's isn't read.
  static let keyTypes = [
    "ssh-ed25519-cert-v01@openssh.com": "ssh-ed25519", "ecdsa-sha2-nistp256-cert-v01@openssh.com": "ecdsa-sha2-nistp256",
    "ecdsa-sha2-nistp384-cert-v01@openssh.com": "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521-cert-v01@openssh.com": "ecdsa-sha2-nistp521",
    "ssh-rsa-cert-v01@openssh.com": "ssh-rsa",
  ]

  /// The algorithms that sign with a certificate's key, as they're agreed on, best first, each with the plain one that makes its
  /// signatures. RSA's two share one kind of certificate, and there's none with SHA-1.
  static let algorithms: [(name: String, plain: String)] = [
    ("ssh-ed25519-cert-v01@openssh.com", "ssh-ed25519"), ("ecdsa-sha2-nistp256-cert-v01@openssh.com", "ecdsa-sha2-nistp256"),
    ("ecdsa-sha2-nistp384-cert-v01@openssh.com", "ecdsa-sha2-nistp384"), ("ecdsa-sha2-nistp521-cert-v01@openssh.com", "ecdsa-sha2-nistp521"),
    ("rsa-sha2-512-cert-v01@openssh.com", "rsa-sha2-512"), ("rsa-sha2-256-cert-v01@openssh.com", "rsa-sha2-256"),
  ]

  static var names: [String] { algorithms.map(\.name) }

  /// The plain algorithm that makes a certificate algorithm's signatures, such as "rsa-sha2-512". Nil for a plain one.
  static func plain(_ algorithm: String) -> String? { algorithms.first { $0.name == algorithm }?.plain }

  /// The certificate algorithm for a plain one.
  static func certified(_ algorithm: String) -> String? { algorithms.first { $0.plain == algorithm }?.name }

  /// The kind of certificate an algorithm takes: "ssh-rsa-cert-v01@openssh.com" for both of RSA's.
  static func keyType(of algorithm: String) -> String? {
    guard let plain = plain(algorithm) else { return nil }
    let bare = SSHHostKey.keyType(of: plain)
    return keyTypes.first { $0.value == bare }?.key
  }

  static func isCertificate(_ blob: Data) -> Bool { SSHHostKey.type(of: blob).map { keyTypes[$0] != nil } == true }

  init(_ blob: Data) throws {
    guard blob.count <= 16_384 else { throw CloudError.invalidCertificate }
    do { self = try Self.read(blob) } catch { throw CloudError.invalidCertificate }
  }

  private init(
    blob: Data, type: String, publicKey: Data, serial: UInt64, kind: Kind, identity: String, principals: [String], validAfter: UInt64,
    validBefore: UInt64, criticalOptions: [Option], extensions: [String], authority: Data, signature: Data
  ) {
    self.blob = blob
    self.type = type
    self.publicKey = publicKey
    self.serial = serial
    self.kind = kind
    self.identity = identity
    self.principals = principals
    self.validAfter = validAfter
    self.validBefore = validBefore
    self.criticalOptions = criticalOptions
    self.extensions = extensions
    self.authority = authority
    self.signature = signature
    signed = Data(blob.prefix(blob.count - 4 - signature.count))
  }

  private static func read(_ blob: Data) throws -> SSHCertificate {
    var reader = SSHReader(blob)
    let type = try reader.text()
    guard let bare = Self.keyTypes[type] else { throw CloudError.invalidCertificate }
    // The nonce, which keeps an authority from signing data that someone else chose.
    _ = try reader.string()
    var key = SSHWriter()
    key.string(bare)
    switch bare {
    case "ssh-ed25519":
      let point = try reader.string()
      guard point.count == 32 else { throw CloudError.invalidCertificate }
      key.string(point)
    case "ssh-rsa":
      // The exponent first, then the modulus, as in a bare key.
      key.string(try reader.string())
      key.string(try reader.string())
    default:
      let curve = try reader.string(), point = try reader.string()
      guard bare == "ecdsa-sha2-" + String(decoding: curve, as: UTF8.self) else { throw CloudError.invalidCertificate }
      key.string(curve)
      key.string(point)
    }
    guard SSHHostKey.isUsable(key.data) else { throw CloudError.invalidCertificate }
    let serial = try Self.number(&reader)
    guard let kind = Kind(rawValue: try reader.integer()) else { throw CloudError.invalidCertificate }
    let identity = try reader.text()
    var names = SSHReader(try reader.string()), principals: [String] = []
    while !names.isAtEnd {
      guard principals.count < 256 else { throw CloudError.invalidCertificate }
      principals.append(try names.text())
    }
    let after = try Self.number(&reader), before = try Self.number(&reader)
    let critical = try Self.options(try reader.string())
    let extensions = try Self.options(try reader.string()).map(\.name)
    _ = try reader.string()  // Reserved.
    let authority = try reader.string()
    let signature = try reader.string()
    guard reader.isAtEnd, !authority.isEmpty, !signature.isEmpty, identity.utf8.count <= 1_024 else { throw CloudError.invalidCertificate }
    return SSHCertificate(
      blob: blob, type: type, publicKey: key.data, serial: serial, kind: kind, identity: identity, principals: principals, validAfter: after,
      validBefore: before, criticalOptions: critical, extensions: extensions, authority: authority, signature: signature)
  }

  private static func number(_ reader: inout SSHReader) throws -> UInt64 {
    let high = try reader.integer(), low = try reader.integer()
    return UInt64(high) << 32 | UInt64(low)
  }

  /// Names with their data. One that's there twice makes the certificate unreadable.
  private static func options(_ data: Data) throws -> [Option] {
    var reader = SSHReader(data), result: [Option] = []
    while !reader.isAtEnd {
      guard result.count < 64 else { throw CloudError.invalidCertificate }
      let name = try reader.text()
      var inside = SSHReader(try reader.string())
      // A value is a string inside the data, where there is one.
      let value = inside.isAtEnd ? "" : (try? inside.text()) ?? ""
      guard !name.isEmpty, !result.contains(where: { $0.name == name }) else { throw CloudError.invalidCertificate }
      result.append(Option(name: name, value: String(value.prefix(1_024))))
    }
    return result
  }

  /// Whether the authority's signature is right: made with a kind of key Swirl checks, RSA only with SHA-2, and not with a
  /// certificate.
  var isSigned: Bool {
    guard !Self.isCertificate(authority), SSHHostKey.isUsable(authority) else { return false }
    return SSHHostKey.verifyProof(authority, signature: signature, of: signed)
  }

  /// Whether it's valid at that moment: from its first second up to, but not including, its last.
  public func isValid(at date: Date = .now) -> Bool {
    let now = date.timeIntervalSince1970
    guard now >= 0 else { return false }
    let seconds = UInt64(now)
    return validAfter <= seconds && seconds < validBefore
  }

  /// When it becomes valid, or nil if it always was.
  public var validFrom: Date? { validAfter == 0 ? nil : Date(timeIntervalSince1970: TimeInterval(validAfter)) }
  /// When it stops being valid, or nil if never.
  public var validUntil: Date? { validBefore == .max ? nil : Date(timeIntervalSince1970: TimeInterval(validBefore)) }

  /// The authority's fingerprint, as OpenSSH shows it.
  public var authorityFingerprint: String { ServerKey.fingerprint(of: authority) }

  /// Whether it proves that the server is `host`: a host certificate that one of `authorities` signed, valid now, made for this
  /// name, and without critical options, of which none are defined for servers, so any is one Swirl doesn't know. Unlike
  /// OpenSSH, Swirl doesn't take one without names as one for every server.
  func proves(_ host: String, by authorities: [Data], at date: Date = .now) -> Bool {
    let name = host.lowercased()
    return kind == .host && authorities.contains(authority) && criticalOptions.isEmpty && isValid(at: date) && principals.contains { $0.lowercased() == name }
      && isSigned
  }
}

/// A person's certificate, as its -cert.pub file has it: the kind, the certificate in base64, and a comment.
public struct UserCertificate: Sendable, Hashable {
  public let certificate: SSHCertificate
  public let comment: String

  /// - Throws: `invalidCertificate` for anything that isn't one user certificate, signed rightly by its authority.
  public init(_ text: String) throws {
    let line = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty && !$0.hasPrefix("#") } ?? ""
    let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
    guard text.utf8.count <= 32_768, fields.count >= 2, let blob = Data(base64Encoded: fields[1]) else { throw CloudError.invalidCertificate }
    let certificate = try SSHCertificate(blob)
    guard certificate.type == fields[0], certificate.kind == .user, certificate.isSigned else { throw CloudError.invalidCertificate }
    self.certificate = certificate
    comment = fields.dropFirst(2).joined(separator: " ")
  }

  /// Whether it's for this key, bare as SSH sends it.
  func isFor(_ publicKey: Data) -> Bool { certificate.publicKey == publicKey }

  /// Whether it's for the public key in a line such as "ecdsa-sha2-nistp256 AAAA… comment".
  public func isFor(line: String) -> Bool {
    let fields = line.split(separator: " ")
    return fields.count >= 2 && Data(base64Encoded: String(fields[1])).map(isFor) == true
  }

  /// Whether it's for the person's key in a private key's text, which is decrypted with `passphrase` where it needs that.
  public func isFor(privateKey text: String, passphrase: String) -> Bool { (try? SSHUserKey(text, passphrase: passphrase)).map { isFor($0.publicKey) } == true }
}

/// OpenSSH's lists of names (known_hosts, ssh_config): commas between patterns, "*" and "?" as wildcards, and "!" in front of
/// one that excludes. A name matches when one of the patterns does and none that excludes does, without regard to case.
enum HostPatterns {
  static func matches(_ host: String, port: UInt16, _ list: String) -> Bool {
    let name = Array(port == 22 ? host.lowercased() : "[\(host.lowercased())]:\(port)")
    guard name.count <= 300, list.utf8.count <= 4_096 else { return false }
    var isMatch = false
    for part in list.split(separator: ",").prefix(64) {
      var pattern = Array(part.lowercased())
      let excludes = pattern.first == "!"
      if excludes { pattern.removeFirst() }
      guard wildcard(name, pattern) else { continue }
      if excludes { return false }
      isMatch = true
    }
    return isMatch
  }

  /// "*" for any characters, "?" for one. It goes back at most to the last "*", so it takes at most the product of the lengths.
  static func wildcard(_ text: [Character], _ pattern: [Character]) -> Bool {
    var t = 0, p = 0, star: Int? = nil, resume = 0
    while t < text.count {
      if p < pattern.count, pattern[p] == "*" {
        star = p
        resume = t
        p += 1
      } else if p < pattern.count, pattern[p] == "?" || pattern[p] == text[t] {
        t += 1
        p += 1
      } else if let star {
        p = star + 1
        resume += 1
        t = resume
      } else {
        return false
      }
    }
    while p < pattern.count, pattern[p] == "*" { p += 1 }
    return p == pattern.count
  }
}

/// An authority whose host certificates prove servers: a line of OpenSSH's known_hosts with "@cert-authority" and the names it
/// vouches for, or its bare public key, which vouches for the connection's own server only.
struct HostAuthority: Sendable, Equatable {
  /// The names it vouches for, or nil for the connection's own server.
  let patterns: String?
  /// Its key, bare.
  let key: Data

  init?(_ line: String) {
    var fields = line.trimmingCharacters(in: .whitespaces).split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
    var patterns: String?
    if fields.first == "@cert-authority" {
      guard fields.count >= 4 else { return nil }
      patterns = fields[1]
      fields.removeFirst(2)
    }
    // Revoked keys, hashed names and comments aren't authorities.
    guard fields.count >= 2, !fields[0].hasPrefix("@"), !fields[0].hasPrefix("#"), let key = Data(base64Encoded: fields[1]), key.count <= 16_384,
      SSHHostKey.type(of: key) == fields[0], SSHHostKey.isUsable(key)
    else { return nil }
    self.patterns = patterns
    self.key = key
  }

  func vouches(for host: String, port: UInt16) -> Bool { patterns.map { HostPatterns.matches(host, port: port, $0) } ?? true }

  /// The fingerprint of its key, as OpenSSH shows it.
  var fingerprint: String { ServerKey.fingerprint(of: key) }
}
