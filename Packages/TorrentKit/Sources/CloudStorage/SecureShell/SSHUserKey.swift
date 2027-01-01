#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation

/// A person's private key, from the text of its file.
enum SSHUserKey {
  case ed25519(Curve25519.Signing.PrivateKey)
  case p256(P256.Signing.PrivateKey)
  case p384(P384.Signing.PrivateKey)
  case p521(P521.Signing.PrivateKey)
  /// PKCS #1, kept where it clears itself, with the numbers the server needs.
  case rsa(der: SymmetricKey, exponent: Data, modulus: Data)

  init(_ text: String, passphrase: String) throws {
    // Real keys are a few kilobytes. A file far beyond that isn't one, and isn't worked on.
    guard text.utf8.count <= 65_536 else { throw CloudError.invalidPrivateKey }
    do { self = try Self.read(text, passphrase) } catch { throw CloudError.invalidPrivateKey }
  }

  private static func read(_ text: String, _ passphrase: String) throws -> SSHUserKey {
    let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
    guard let first = lines.firstIndex(where: { $0.hasPrefix("-----BEGIN ") }), let last = lines[first...].firstIndex(where: { $0.hasPrefix("-----END ") }),
      var data = Data(base64Encoded: lines[(first + 1)..<last].joined())
    else { throw CloudError.invalidPrivateKey }
    // A key without a passphrase is in it as it is.
    defer { data.wipe() }
    let title = lines[first]
    if title.contains("OPENSSH") { return try openSSH(data, passphrase) }
    let pem = lines[first...last].joined(separator: "\n")
    if title.contains("RSA") { return try rsa(data) }
    if let key = try? P256.Signing.PrivateKey(pemRepresentation: pem) { return .p256(key) }
    if let key = try? P384.Signing.PrivateKey(pemRepresentation: pem) { return .p384(key) }
    if let key = try? P521.Signing.PrivateKey(pemRepresentation: pem) { return .p521(key) }
    // PKCS #8: a version, the kind of key, and the key itself.
    let parts = DER.items(DER.items(data).first?.content ?? Data())
    guard parts.count >= 3, let kind = DER.items(parts[1].content).first else { throw CloudError.invalidPrivateKey }
    if kind.content == Data([0x2B, 0x65, 0x70]) {
      return .ed25519(try .init(rawRepresentation: DER.items(parts[2].content).first?.content ?? Data()))
    }
    return try rsa(parts[2].content)
  }

  private static func rsa(_ der: Data) throws -> SSHUserKey {
    let numbers = DER.items(DER.items(der).first?.content ?? Data())
    guard numbers.count >= 9 else { throw CloudError.invalidPrivateKey }
    return .rsa(der: SymmetricKey(data: der), exponent: numbers[2].content, modulus: numbers[1].content)
  }

  private static func openSSH(_ data: Data, _ passphrase: String) throws -> SSHUserKey {
    let magic = Data("openssh-key-v1\0".utf8)
    guard data.starts(with: magic) else { throw CloudError.invalidPrivateKey }
    var reader = SSHReader(Data(data.dropFirst(magic.count)))
    let cipher = try reader.text(), derivation = try reader.text()
    var options = SSHReader(try reader.string())
    guard try reader.integer() == 1 else { throw CloudError.invalidPrivateKey }
    _ = try reader.string()
    var secret = try reader.string()
    defer { secret.wipe() }
    if cipher != "none" {
      let sizes = ["aes256-ctr": 32, "aes192-ctr": 24, "aes128-ctr": 16, "aes256-gcm@openssh.com": 32, "aes128-gcm@openssh.com": 16]
      guard derivation == "bcrypt", let size = sizes[cipher], !passphrase.isEmpty else { throw CloudError.invalidPrivateKey }
      let salt = try options.string(), rounds = Int(try options.integer())
      // OpenSSH makes 16 rounds, and people choose a few hundred. Each takes some milliseconds, so a file can't hang the app.
      guard rounds <= 1_024, salt.count <= 1_024 else { throw CloudError.invalidPrivateKey }
      let isSealed = cipher.contains("gcm")
      var phrase = Data(passphrase.utf8)
      var key = BcryptKey.derive(passphrase: phrase, salt: salt, rounds: rounds, count: size + (isSealed ? 12 : 16))
      phrase.wipe()
      defer { key.wipe() }
      var sealed = secret
      if isSealed {
        let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: key.suffix(12)), ciphertext: sealed, tag: reader.rest.prefix(16))
        secret = try AES.GCM.open(box, using: SymmetricKey(data: key.prefix(size)))
      } else {
        var start = Data(key.prefix(size))
        let counter = AESCounter(key: start, counter: Data(key.suffix(16)))
        start.wipe()
        secret = try counter.apply(sealed)
      }
      sealed.wipe()
    }
    var inside = SSHReader(secret)
    // The same number twice, unless the passphrase is wrong. Compared in the same time either way.
    let check = try inside.take(4), again = try inside.take(4)
    guard Secrets.isEqual(check, again) else { throw CloudError.invalidPrivateKey }
    switch try inside.text() {
    case "ssh-ed25519":
      let stored = try inside.string()
      var pair = try inside.string()
      defer { pair.wipe() }
      // The private part is the seed and then the public key, which has to be the one the seed makes.
      let key = try Curve25519.Signing.PrivateKey(rawRepresentation: pair.prefix(32))
      guard pair.count == 64, key.publicKey.rawRepresentation == stored, pair.suffix(32) == stored else { throw CloudError.invalidPrivateKey }
      return .ed25519(key)
    case "ssh-rsa":
      let n = try inside.string(), e = try inside.string()
      var d = try inside.string(), inverse = try inside.string(), p = try inside.string(), q = try inside.string()
      // The arithmetic below takes time by the numbers' sizes, and keys of more than 16384 bits aren't used.
      guard n.count <= 2_100, d.count <= 2_100, p.count <= 1_100, q.count <= 1_100, e.count <= 2_100 else { throw CloudError.invalidPrivateKey }
      var dp = LargeNumber.remainder(d, moduloOneLessThan: p), dq = LargeNumber.remainder(d, moduloOneLessThan: q)
      var der = DER.sequence([Data([0]), n, e, d, p, q, dp, dq, inverse].map(DER.number))
      defer {
        der.wipe()
        d.wipe()
        inverse.wipe()
        p.wipe()
        q.wipe()
        dp.wipe()
        dq.wipe()
      }
      return .rsa(der: SymmetricKey(data: der), exponent: e, modulus: n)
    case "ecdsa-sha2-nistp256":
      var raw = try scalar(&inside, 32)
      defer { raw.wipe() }
      return .p256(try .init(rawRepresentation: raw))
    case "ecdsa-sha2-nistp384":
      var raw = try scalar(&inside, 48)
      defer { raw.wipe() }
      return .p384(try .init(rawRepresentation: raw))
    case "ecdsa-sha2-nistp521":
      var raw = try scalar(&inside, 66)
      defer { raw.wipe() }
      return .p521(try .init(rawRepresentation: raw))
    default: throw CloudError.invalidPrivateKey
    }
  }

  private static func scalar(_ reader: inout SSHReader, _ size: Int) throws -> Data {
    _ = try reader.string()
    _ = try reader.string()
    var number = try reader.string()
    defer { number.wipe() }
    return fixed(number, size)
  }

  /// A number with exactly this many bytes. It's made without copies on the way, because it can be a private key's.
  static func fixed(_ number: Data, _ size: Int) -> Data {
    let digits = number.drop { $0 == 0 }
    var result = Data(capacity: max(size, digits.count))
    result.append(Data(count: max(size - digits.count, 0)))
    result.append(digits)
    return result
  }

  /// How it can sign, best first. RSA has two ways, and servers may only know one.
  var algorithms: [String] {
    switch self {
    case .ed25519: ["ssh-ed25519"]
    case .p256: ["ecdsa-sha2-nistp256"]
    case .p384: ["ecdsa-sha2-nistp384"]
    case .p521: ["ecdsa-sha2-nistp521"]
    case .rsa: ["rsa-sha2-512", "rsa-sha2-256"]
    }
  }

  var publicKey: Data {
    var writer = SSHWriter()
    func point(_ name: String, _ value: Data) {
      writer.string("ecdsa-sha2-\(name)")
      writer.string(name)
      writer.string(value)
    }
    switch self {
    case .ed25519(let key):
      writer.string("ssh-ed25519")
      writer.string(key.publicKey.rawRepresentation)
    case .p256(let key): point("nistp256", key.publicKey.x963Representation)
    case .p384(let key): point("nistp384", key.publicKey.x963Representation)
    case .p521(let key): point("nistp521", key.publicKey.x963Representation)
    case .rsa(_, let exponent, let modulus):
      writer.string("ssh-rsa")
      writer.number(exponent)
      writer.number(modulus)
    }
    return writer.data
  }

  func sign(_ data: Data, _ algorithm: String) throws -> Data {
    var writer = SSHWriter()
    writer.string(algorithm)
    func numbers(_ raw: Data) {
      var inside = SSHWriter()
      inside.number(Data(raw.prefix(raw.count / 2)))
      inside.number(Data(raw.suffix(raw.count / 2)))
      writer.string(inside.data)
    }
    switch self {
    case .ed25519(let key): writer.string(try key.signature(for: data))
    case .p256(let key): numbers(try key.signature(for: data).rawRepresentation)
    case .p384(let key): numbers(try key.signature(for: data).rawRepresentation)
    case .p521(let key): numbers(try key.signature(for: data).rawRepresentation)
    case .rsa(let der, _, _): writer.string(try RSAKeys.sign(der, data, isLong: algorithm == "rsa-sha2-512"))
    }
    return writer.data
  }
}
