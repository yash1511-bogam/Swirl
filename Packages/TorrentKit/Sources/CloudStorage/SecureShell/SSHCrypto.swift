#if os(Android)
import Crypto
import CryptoExtras
#else
import CommonCrypto
import CryptoKit
import Security
#endif
import Foundation

/// AES in counter mode, which CryptoKit doesn't have.
struct AESCounter {
  private let key: Data
  private var counter: Data

  init(key: Data, counter: Data) {
    self.key = key
    self.counter = counter
  }

  /// Encrypts or decrypts whole blocks. They're the same.
  mutating func apply(_ data: Data) throws -> Data {
    let output = try Self.run(key, counter, data)
    var carry = UInt64(data.count / 16)
    for index in counter.indices.reversed() where carry > 0 {
      carry += UInt64(counter[index])
      counter[index] = UInt8(truncatingIfNeeded: carry)
      carry >>= 8
    }
    return output
  }

  #if os(Android)
  private static func run(_ key: Data, _ counter: Data, _ data: Data) throws -> Data {
    try AES._CTR.encrypt(data, using: SymmetricKey(data: key), nonce: AES._CTR.Nonce(nonceBytes: counter))
  }
  #else
  private static func run(_ key: Data, _ counter: Data, _ data: Data) throws -> Data {
    var cryptor: CCCryptorRef?
    let made = counter.withUnsafeBytes { counter in
      key.withUnsafeBytes { key in
        CCCryptorCreateWithMode(
          CCOperation(kCCEncrypt), CCMode(kCCModeCTR), CCAlgorithm(kCCAlgorithmAES), CCPadding(ccNoPadding), counter.baseAddress, key.baseAddress,
          key.count, nil, 0, 0, CCModeOptions(kCCModeOptionCTR_BE), &cryptor)
      }
    }
    guard made == kCCSuccess, let cryptor else { throw CloudError.busy }
    defer { CCCryptorRelease(cryptor) }
    var output = Data(count: data.count), count = 0
    let status = output.withUnsafeMutableBytes { output in
      data.withUnsafeBytes { CCCryptorUpdate(cryptor, $0.baseAddress, $0.count, output.baseAddress, output.count, &count) }
    }
    guard status == kCCSuccess, count == data.count else { throw CloudError.busy }
    return output
  }
  #endif
}

/// Protects the packets in one direction.
enum PacketCipher {
  static let names = ["aes256-gcm@openssh.com", "aes128-gcm@openssh.com", "aes256-ctr", "aes128-ctr"]
  static let macs = ["hmac-sha2-256-etm@openssh.com", "hmac-sha2-512-etm@openssh.com", "hmac-sha2-256", "hmac-sha2-512"]

  case none
  case gcm(key: SymmetricKey, nonce: Data)
  case counter(AESCounter, mac: SymmetricKey, isLong: Bool, isAfter: Bool)

  static func keySize(_ name: String) -> Int { name.contains("256") ? 32 : 16 }
  static func macSize(_ name: String) -> Int { name.contains("512") ? 64 : 32 }

  init(_ name: String, mac: String, key: Data, nonce: Data, macKey: Data) {
    self =
      name.contains("gcm")
      ? .gcm(key: SymmetricKey(data: key), nonce: Data(nonce.prefix(12)))
      : .counter(
        AESCounter(key: key, counter: Data(nonce.prefix(16))), mac: SymmetricKey(data: macKey), isLong: mac.contains("512"), isAfter: mac.contains("etm"))
  }

  var tagSize: Int {
    switch self {
    case .none: 0
    case .gcm: 16
    case .counter(_, _, let isLong, _): isLong ? 64 : 32
    }
  }
  /// Whether the length at the start of a packet can be read without decrypting anything.
  private var hasPlainLength: Bool {
    switch self {
    case .none, .gcm: true
    case .counter(_, _, _, let isAfter): isAfter
    }
  }

  private static func advance(_ nonce: inout Data) {
    for index in nonce.indices.suffix(8).reversed() {
      nonce[index] &+= 1
      if nonce[index] != 0 { break }
    }
  }

  private static func tag(_ sequence: UInt32, _ data: Data, _ key: SymmetricKey, _ isLong: Bool) -> Data {
    let content = withUnsafeBytes(of: sequence.bigEndian) { Data($0) } + data
    return isLong ? Data(HMAC<SHA512>.authenticationCode(for: content, using: key)) : Data(HMAC<SHA256>.authenticationCode(for: content, using: key))
  }

  mutating func seal(_ payload: Data, sequence: UInt32) throws -> Data {
    let block = if case .none = self { 8 } else { 16 }
    let counted = hasPlainLength ? payload.count + 1 : payload.count + 5
    var padding = block - (counted % block)
    // The very first packets count their length, too.
    if case .none = self { padding = block - ((payload.count + 5) % block) }
    if padding < 4 { padding += block }
    let length = withUnsafeBytes(of: UInt32(payload.count + padding + 1).bigEndian) { Data($0) }
    let body = Data([UInt8(padding)]) + payload + Data((0..<padding).map { _ in UInt8.random(in: .min ... .max) })
    switch self {
    case .none: return length + body
    case .gcm(let key, var nonce):
      let box = try AES.GCM.seal(body, using: key, nonce: AES.GCM.Nonce(data: nonce), authenticating: length)
      Self.advance(&nonce)
      self = .gcm(key: key, nonce: nonce)
      return length + box.ciphertext + box.tag
    case .counter(var cipher, let mac, let isLong, let isAfter):
      let packet = isAfter ? length + (try cipher.apply(body)) : try cipher.apply(length + body)
      self = .counter(cipher, mac: mac, isLong: isLong, isAfter: isAfter)
      return packet + Self.tag(sequence, isAfter ? packet : length + body, mac, isLong)
    }
  }

  /// Reads a packet with `read`, which waits for exactly as many bytes as it's asked for.
  mutating func open(sequence: UInt32, _ read: (Int) async throws -> Data) async throws -> Data {
    let isPlain = hasPlainLength
    var first = try await read(isPlain ? 4 : 16)
    if !isPlain, case .counter(var cipher, let mac, let isLong, let isAfter) = self {
      first = try cipher.apply(first)
      self = .counter(cipher, mac: mac, isLong: isLong, isAfter: isAfter)
    }
    let length = Int(first.prefix(4).reduce(0) { $0 << 8 | UInt32($1) })
    guard (5...(1 << 20)).contains(length) else { throw CloudError.offline }
    var body: Data
    switch self {
    case .none: body = try await read(length)
    case .gcm(let key, var nonce):
      let sealed = try await read(length + 16)
      let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce), ciphertext: sealed.prefix(length), tag: sealed.suffix(16))
      body = try AES.GCM.open(box, using: key, authenticating: first)
      Self.advance(&nonce)
      self = .gcm(key: key, nonce: nonce)
    case .counter(var cipher, let mac, let isLong, let isAfter):
      guard isAfter || (length + 4) % 16 == 0, length >= 12 else { throw CloudError.offline }
      let rest = try await read(length - (isAfter ? 0 : 12) + tagSize)
      let sealed = Data(rest.dropLast(tagSize)), sent = Data(rest.suffix(tagSize))
      if isAfter {
        guard Self.isEqual(sent, Self.tag(sequence, first + sealed, mac, isLong)) else { throw CloudError.offline }
        body = try cipher.apply(sealed)
      } else {
        body = Data(first.dropFirst(4)) + (sealed.isEmpty ? Data() : try cipher.apply(sealed))
        guard Self.isEqual(sent, Self.tag(sequence, Data(first.prefix(4)) + body, mac, isLong)) else { throw CloudError.offline }
      }
      self = .counter(cipher, mac: mac, isLong: isLong, isAfter: isAfter)
    }
    guard let padding = body.first, Int(padding) + 1 < body.count else { throw CloudError.offline }
    return Data(body.dropFirst().dropLast(Int(padding)))
  }

  /// Takes the same time wherever they differ.
  private static func isEqual(_ a: Data, _ b: Data) -> Bool { a.count == b.count && zip(a, b).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0 }
}

/// Agrees on a secret with the server.
struct SSHKeyAgreement {
  /// The first is post-quantum: ML-KEM next to an elliptic curve.
  static let names = ["mlkem768x25519-sha256", "curve25519-sha256", "curve25519-sha256@libssh.org", "ecdh-sha2-nistp256"]

  private let name: String
  private let curve = Curve25519.KeyAgreement.PrivateKey()
  private let nist = P256.KeyAgreement.PrivateKey()
  private let lattice: MLKEM768.PrivateKey?
  let sent: Data

  init(_ name: String) throws {
    self.name = name
    lattice = name.hasPrefix("mlkem") ? try MLKEM768.PrivateKey() : nil
    sent =
      if let lattice { lattice.publicKey.rawRepresentation + curve.publicKey.rawRepresentation } else if name.hasPrefix("curve") {
        curve.publicKey.rawRepresentation
      } else { nist.publicKey.x963Representation }
  }

  /// The secret, the way it's written where the keys are made from it.
  func secret(_ answer: Data) throws -> Data {
    var writer = SSHWriter()
    if let lattice {
      guard answer.count == 1088 + 32 else { throw CloudError.noEncryption }
      let first = try lattice.decapsulate(Data(answer.prefix(1088))).withUnsafeBytes { Data($0) }
      writer.string(Data(SHA256.hash(data: first + (try exchange(Data(answer.suffix(32)))))))
    } else if name.hasPrefix("curve") {
      writer.number(try exchange(answer))
    } else {
      let shared = try nist.sharedSecretFromKeyAgreement(with: P256.KeyAgreement.PublicKey(x963Representation: answer))
      writer.number(shared.withUnsafeBytes { Data($0) })
    }
    return writer.data
  }

  private func exchange(_ other: Data) throws -> Data {
    let shared = try curve.sharedSecretFromKeyAgreement(with: Curve25519.KeyAgreement.PublicKey(rawRepresentation: other))
    let bytes = shared.withUnsafeBytes { Data($0) }
    guard bytes.contains(where: { $0 != 0 }) else { throw CloudError.noEncryption }
    return bytes
  }
}

/// Checks that the server has the key it shows.
enum SSHHostKey {
  static let names = [
    "ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521", "rsa-sha2-512", "rsa-sha2-256",
  ]

  static func verify(_ key: Data, signature: Data, of data: Data, using name: String) throws -> Bool {
    var key = SSHReader(key), signature = SSHReader(signature)
    let kind = try key.text()
    guard try signature.text() == name, kind == (name.hasPrefix("rsa") ? "ssh-rsa" : name) else { return false }
    let value = try signature.string()
    switch kind {
    case "ssh-ed25519": return try Curve25519.Signing.PublicKey(rawRepresentation: key.string()).isValidSignature(value, for: data)
    case "ssh-rsa":
      let exponent = try key.string(), modulus = try key.string()
      guard modulus.count >= 256 else { return false }
      return RSAKeys.verify(DER.sequence([DER.number(modulus), DER.number(exponent)]), value, data, isLong: name == "rsa-sha2-512")
    default:
      _ = try key.string()
      let point = try key.string()
      var parts = SSHReader(value)
      let r = try parts.string(), s = try parts.string()
      func raw(_ size: Int) -> Data { [r, s].reduce(Data()) { $0 + SSHUserKey.fixed($1, size) } }
      switch kind {
      case "ecdsa-sha2-nistp256": return try P256.Signing.PublicKey(x963Representation: point).isValidSignature(.init(rawRepresentation: raw(32)), for: data)
      case "ecdsa-sha2-nistp384": return try P384.Signing.PublicKey(x963Representation: point).isValidSignature(.init(rawRepresentation: raw(48)), for: data)
      case "ecdsa-sha2-nistp521": return try P521.Signing.PublicKey(x963Representation: point).isValidSignature(.init(rawRepresentation: raw(66)), for: data)
      default: return false
      }
    }
  }
}

/// RSA comes from the system, because CryptoKit leaves it out. Keys are PKCS #1.
enum RSAKeys {
  #if os(Android)
  static func verify(_ key: Data, _ signature: Data, _ data: Data, isLong: Bool) -> Bool {
    guard let key = try? _RSA.Signing.PublicKey(derRepresentation: key) else { return false }
    let signature = _RSA.Signing.RSASignature(rawRepresentation: signature)
    return isLong
      ? key.isValidSignature(signature, for: SHA512.hash(data: data), padding: .insecurePKCS1v1_5)
      : key.isValidSignature(signature, for: SHA256.hash(data: data), padding: .insecurePKCS1v1_5)
  }

  static func sign(_ key: Data, _ data: Data, isLong: Bool) throws -> Data {
    let key = try _RSA.Signing.PrivateKey(derRepresentation: key)
    return isLong
      ? try key.signature(for: SHA512.hash(data: data), padding: .insecurePKCS1v1_5).rawRepresentation
      : try key.signature(for: SHA256.hash(data: data), padding: .insecurePKCS1v1_5).rawRepresentation
  }
  #else
  private static func key(_ data: Data, _ kind: CFString) -> SecKey? {
    SecKeyCreateWithData(data as CFData, [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kind] as CFDictionary, nil)
  }
  private static func algorithm(_ isLong: Bool) -> SecKeyAlgorithm { isLong ? .rsaSignatureMessagePKCS1v15SHA512 : .rsaSignatureMessagePKCS1v15SHA256 }

  static func verify(_ key: Data, _ signature: Data, _ data: Data, isLong: Bool) -> Bool {
    guard let key = self.key(key, kSecAttrKeyClassPublic) else { return false }
    return SecKeyVerifySignature(key, algorithm(isLong), data as CFData, signature as CFData, nil)
  }

  static func sign(_ key: Data, _ data: Data, isLong: Bool) throws -> Data {
    guard let key = self.key(key, kSecAttrKeyClassPrivate),
      let signature = SecKeyCreateSignature(key, algorithm(isLong), data as CFData, nil)
    else { throw CloudError.invalidPrivateKey }
    return signature as Data
  }
  #endif
}
