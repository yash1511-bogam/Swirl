#if os(Android) || os(Linux)
import Crypto
import CryptoExtras
#else
import CommonCrypto
import CryptoKit
import Security
#endif
import Foundation

/// AES in counter mode, which CryptoKit doesn't have. One for each direction, which goes on where the last packet ended.
final class AESCounter: @unchecked Sendable {
  #if os(Android) || os(Linux)
  private let key: SymmetricKey
  private var counter: Data

  init(key: Data, counter: Data) {
    self.key = SymmetricKey(data: key)
    self.counter = counter
  }

  /// Encrypts or decrypts whole blocks. They're the same.
  func apply(_ data: Data) throws -> Data {
    let output = try AES._CTR.encrypt(data, using: key, nonce: AES._CTR.Nonce(nonceBytes: counter))
    var carry = UInt64(data.count / 16)
    for index in counter.indices.reversed() where carry > 0 {
      carry += UInt64(counter[index])
      counter[index] = UInt8(truncatingIfNeeded: carry)
      carry >>= 8
    }
    return output
  }
  #else
  /// The system's cipher, which keeps its own place in the stream. Releasing it clears its key.
  private let cryptor: CCCryptorRef?

  init(key: Data, counter: Data) {
    var made: CCCryptorRef?
    let status = counter.withUnsafeBytes { counter in
      key.withUnsafeBytes { key in
        CCCryptorCreateWithMode(
          CCOperation(kCCEncrypt), CCMode(kCCModeCTR), CCAlgorithm(kCCAlgorithmAES), CCPadding(ccNoPadding), counter.baseAddress, key.baseAddress,
          key.count, nil, 0, 0, CCModeOptions(kCCModeOptionCTR_BE), &made)
      }
    }
    cryptor = status == kCCSuccess ? made : nil
  }

  deinit { if let cryptor { CCCryptorRelease(cryptor) } }

  /// Encrypts or decrypts whole blocks. They're the same.
  func apply(_ data: Data) throws -> Data {
    guard let cryptor else { throw CloudError.busy }
    var output = Data(count: data.count), count = 0
    let status = output.withUnsafeMutableBytes { output in
      data.withUnsafeBytes { CCCryptorUpdate(cryptor, $0.baseAddress, $0.count, output.baseAddress, output.count, &count) }
    }
    guard status == kCCSuccess, count == data.count else { throw CloudError.busy }
    return output
  }
  #endif
}

/// Protects the packets in one direction (RFC 4253 6): AES-GCM as RFC 5647 frames it, chacha20-poly1305@openssh.com, or
/// AES-CTR with HMAC-SHA2 over the plaintext or, with "-etm", over what's sent.
enum PacketCipher {
  static let names = SSHAlgorithms.ciphers(isStrict: true)
  static let macs = SSHAlgorithms.macs
  /// The longest packet that's read, as in OpenSSH. Data comes in pieces of 32 KB.
  static let largest = 262_144

  case none
  case gcm(key: SymmetricKey, nonce: Data)
  case chacha(ChaChaKeys)
  case counter(AESCounter, mac: SymmetricKey, isLong: Bool, isAfter: Bool)

  static func keySize(_ name: String) -> Int { name.hasPrefix("chacha20-poly1305") ? 64 : name.contains("256") ? 32 : 16 }
  static func macSize(_ name: String) -> Int { name.isEmpty ? 0 : name.contains("512") ? 64 : 32 }
  /// Whether it protects packets by itself, so that no MAC is chosen with it.
  static func isSealed(_ name: String) -> Bool { name.contains("gcm") || name.hasPrefix("chacha20-poly1305") }

  init(_ name: String, mac: String, key: Data, nonce: Data, macKey: Data) {
    self =
      if name.hasPrefix("chacha20-poly1305") {
        .chacha(ChaChaKeys(key))
      } else if name.contains("gcm") {
        .gcm(key: SymmetricKey(data: key), nonce: Data(nonce.prefix(12)))
      } else {
        .counter(
          AESCounter(key: key, counter: Data(nonce.prefix(16))), mac: SymmetricKey(data: macKey), isLong: mac.contains("512"), isAfter: mac.contains("etm"))
      }
  }

  var tagSize: Int {
    switch self {
    case .none: 0
    case .gcm, .chacha: 16
    case .counter(_, _, let isLong, _): isLong ? 64 : 32
    }
  }

  /// RFC 5647's invocation counter: the last 64 bits of the nonce, one more for each packet.
  private static func advance(_ nonce: inout Data) {
    for index in nonce.indices.suffix(8).reversed() {
      nonce[index] &+= 1
      if nonce[index] != 0 { break }
    }
  }

  /// HMAC of the packet's number and `data`, without copying either together.
  private static func tag(_ sequence: UInt32, _ data: Data, _ key: SymmetricKey, _ isLong: Bool) -> Data {
    let number = withUnsafeBytes(of: sequence.bigEndian) { Data($0) }
    if isLong {
      var code = HMAC<SHA512>(key: key)
      code.update(data: number)
      code.update(data: data)
      return Data(code.finalize())
    }
    var code = HMAC<SHA256>(key: key)
    code.update(data: number)
    code.update(data: data)
    return Data(code.finalize())
  }

  private static func number(_ data: Data) -> Int { Int(data.prefix(4).reduce(0) { $0 << 8 | UInt32($1) }) }

  mutating func seal(_ payload: Data, sequence: UInt32) throws -> Data {
    // The length counts towards the blocks unless it's sent apart from them. ChaCha20 and the first packets use blocks of 8.
    let (block, isApart): (Int, Bool) =
      switch self {
      case .none: (8, false)
      case .gcm: (16, true)
      case .chacha: (8, true)
      case .counter(_, _, _, let isAfter): (16, isAfter)
      }
    var padding = block - (payload.count + (isApart ? 1 : 5)) % block
    if padding < 4 { padding += block }
    let length = withUnsafeBytes(of: UInt32(payload.count + padding + 1).bigEndian) { Data($0) }
    // One buffer of the right size, so nothing secret in it is copied while it grows, and it's cleared once it's sealed.
    var body = Data(capacity: 1 + payload.count + padding)
    body.append(UInt8(padding))
    body.append(payload)
    for _ in 0..<padding { body.append(.random(in: .min ... .max)) }
    defer { body.wipe() }
    var packet = Data(capacity: 4 + body.count + tagSize)
    packet.append(length)
    switch self {
    case .none:
      packet.append(body)
    case .gcm(let key, var nonce):
      let box = try AES.GCM.seal(body, using: key, nonce: AES.GCM.Nonce(data: nonce), authenticating: length)
      Self.advance(&nonce)
      self = .gcm(key: key, nonce: nonce)
      packet.append(box.ciphertext)
      packet.append(box.tag)
    case .chacha(let keys):
      var sealed = length
      keys.length(&sealed, sequence: sequence)
      var content = body
      keys.body(&content, sequence: sequence)
      packet = sealed
      packet.append(content)
      packet.append(keys.tag(packet, sequence: sequence))
    case .counter(let cipher, let mac, let isLong, let isAfter):
      if isAfter {
        packet.append(try cipher.apply(body))
        packet.append(Self.tag(sequence, packet, mac, isLong))
      } else {
        var plain = Data(capacity: 4 + body.count)
        plain.append(length)
        plain.append(body)
        defer { plain.wipe() }
        packet = try cipher.apply(plain)
        packet.append(Self.tag(sequence, plain, mac, isLong))
      }
    }
    return packet
  }

  /// Reads a packet with `read`, which waits for exactly as many bytes as it's asked for. A packet that was changed on the
  /// way is `CloudError.tampered`.
  mutating func open(sequence: UInt32, _ read: (Int) async throws -> Data) async throws -> Data {
    var body: Data
    switch self {
    case .none:
      let length = Self.number(try await read(4))
      guard (5...Self.largest).contains(length) else { throw CloudError.busy }
      body = try await read(length)
    case .gcm(let key, var nonce):
      let header = try await read(4), length = Self.number(header)
      guard (16...Self.largest).contains(length), length % 16 == 0 else { throw CloudError.tampered }
      let sealed = try await read(length + 16)
      do {
        let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce), ciphertext: sealed.prefix(length), tag: sealed.suffix(16))
        body = try AES.GCM.open(box, using: key, authenticating: header)
      } catch {
        throw CloudError.tampered
      }
      Self.advance(&nonce)
      self = .gcm(key: key, nonce: nonce)
    case .chacha(let keys):
      let header = try await read(4)
      var plain = header
      keys.length(&plain, sequence: sequence)
      let length = Self.number(plain)
      guard (8...Self.largest).contains(length), length % 8 == 0 else { throw CloudError.tampered }
      let rest = try await read(length + 16)
      // The tag is checked before anything else is decrypted.
      guard Secrets.isEqual(keys.tag(header + rest.prefix(length), sequence: sequence), Data(rest.suffix(16))) else { throw CloudError.tampered }
      body = Data(rest.prefix(length))
      keys.body(&body, sequence: sequence)
    case .counter(let cipher, let mac, let isLong, let isAfter):
      if isAfter {
        let header = try await read(4), length = Self.number(header)
        guard (16...Self.largest).contains(length), length % 16 == 0 else { throw CloudError.tampered }
        let rest = try await read(length + tagSize)
        let sealed = Data(rest.prefix(length))
        guard Secrets.isEqual(Self.tag(sequence, header + sealed, mac, isLong), Data(rest.suffix(tagSize))) else { throw CloudError.tampered }
        body = try cipher.apply(sealed)
      } else {
        var plain = try cipher.apply(try await read(16))
        let length = Self.number(plain)
        guard (12...Self.largest).contains(length), (length + 4) % 16 == 0 else { throw CloudError.tampered }
        let rest = try await read(length - 12 + tagSize)
        let sealed = Data(rest.dropLast(tagSize))
        if !sealed.isEmpty { plain.append(try cipher.apply(sealed)) }
        defer { plain.wipe() }
        guard Secrets.isEqual(Self.tag(sequence, plain, mac, isLong), Data(rest.suffix(tagSize))) else { throw CloudError.tampered }
        body = Data(plain.dropFirst(4))
      }
    }
    defer { body.wipe() }
    guard let padding = body.first, padding >= 4, Int(padding) + 1 < body.count else { throw CloudError.busy }
    return Data(body.dropFirst().dropLast(Int(padding)))
  }
}

/// The hash a key exchange method makes its exchange hash and keys with.
enum SSHHash {
  case sha256, sha384, sha512

  func digest(_ data: Data) -> Data {
    switch self {
    case .sha256: Data(SHA256.hash(data: data))
    case .sha384: Data(SHA384.hash(data: data))
    case .sha512: Data(SHA512.hash(data: data))
    }
  }

  private func digest(_ parts: [Data]) -> Data {
    func run<H: HashFunction>(_ hasher: inout H) -> Data {
      for part in parts { hasher.update(data: part) }
      return Data(hasher.finalize())
    }
    switch self {
    case .sha256:
      var hasher = SHA256()
      return run(&hasher)
    case .sha384:
      var hasher = SHA384()
      return run(&hasher)
    case .sha512:
      var hasher = SHA512()
      return run(&hasher)
    }
  }

  /// A key as RFC 4253 7.2 makes it from K, already encoded, and H: HASH(K || H || letter || session id), and while that's too
  /// short, HASH(K || H || everything so far) after it.
  func key(_ letter: Character, count: Int, secret: Data, hash: Data, session: Data) -> Data {
    guard count > 0 else { return Data() }
    var key = Data(capacity: count + 64)
    key.append(digest([secret, hash, Data(String(letter).utf8), session]))
    while key.count < count { key.append(digest([secret, hash, key])) }
    defer { key.wipe() }
    return Data(key.prefix(count))
  }
}

/// Agrees on a secret with the server: X25519 (RFC 8731), ECDH on a NIST curve (RFC 5656), or ML-KEM-768 next to X25519, as
/// OpenSSH does it (the IETF's mlkem768x25519-sha256). CryptoKit's private keys clear themselves.
struct SSHKeyAgreement {
  static let names = SSHAlgorithms.keyExchanges

  private enum Secret {
    case hybrid(MLKEM768.PrivateKey, Curve25519.KeyAgreement.PrivateKey)
    case curve(Curve25519.KeyAgreement.PrivateKey)
    case p256(P256.KeyAgreement.PrivateKey)
    case p384(P384.KeyAgreement.PrivateKey)
    case p521(P521.KeyAgreement.PrivateKey)
  }

  let hash: SSHHash
  /// What this side sends: Q_C, or C_INIT for the hybrid.
  let sent: Data
  /// This side's private key for the exchange.
  private let own: Secret

  /// What the exchange hash H is made of (RFC 4253 8, RFC 5656 4, RFC 8731 3): both versions, both offers, the server's key,
  /// both shares, and K, which is already encoded. The caller wipes it.
  static func transcript(
    client: String, server: String, clientOffer: Data, serverOffer: Data, hostKey: Data, clientShare: Data, serverShare: Data, secret: Data
  ) -> Data {
    let size = [client.utf8.count, server.utf8.count, clientOffer.count, serverOffer.count, hostKey.count, clientShare.count, serverShare.count].reduce(28, +)
    var transcript = SSHWriter(capacity: size + secret.count)
    transcript.string(client)
    transcript.string(server)
    transcript.string(clientOffer)
    transcript.string(serverOffer)
    transcript.string(hostKey)
    transcript.string(clientShare)
    transcript.string(serverShare)
    transcript.data.append(secret)
    return transcript.data
  }

  init(_ name: String) throws {
    switch name {
    case "mlkem768x25519-sha256":
      let lattice = try MLKEM768.PrivateKey(), curve = Curve25519.KeyAgreement.PrivateKey()
      own = .hybrid(lattice, curve)
      sent = lattice.publicKey.rawRepresentation + curve.publicKey.rawRepresentation
      hash = .sha256
    case "curve25519-sha256", "curve25519-sha256@libssh.org":
      let curve = Curve25519.KeyAgreement.PrivateKey()
      own = .curve(curve)
      sent = curve.publicKey.rawRepresentation
      hash = .sha256
    case "ecdh-sha2-nistp256":
      let key = P256.KeyAgreement.PrivateKey()
      own = .p256(key)
      sent = key.publicKey.x963Representation
      hash = .sha256
    case "ecdh-sha2-nistp384":
      let key = P384.KeyAgreement.PrivateKey()
      own = .p384(key)
      sent = key.publicKey.x963Representation
      hash = .sha384
    case "ecdh-sha2-nistp521":
      let key = P521.KeyAgreement.PrivateKey()
      own = .p521(key)
      sent = key.publicKey.x963Representation
      hash = .sha512
    default: throw CloudError.noEncryption
    }
  }

  /// The shared secret K the way the exchange hash and the keys take it: a number for the curves, a string for the hybrid,
  /// whose K is SHA-256 of both secrets. The caller wipes it.
  func secret(_ answer: Data) throws -> Data {
    var writer = SSHWriter(capacity: 72)
    switch own {
    case .hybrid(let lattice, let curve):
      // S_REPLY: the ciphertext for ML-KEM-768, then the server's X25519 key.
      guard answer.count == 1088 + 32 else { throw CloudError.busy }
      let shared = try lattice.decapsulate(Data(answer.prefix(1088)))
      let classic = try Self.exchange(curve, Data(answer.suffix(32)))
      var hasher = SHA256()
      shared.withUnsafeBytes { hasher.update(bufferPointer: $0) }
      classic.withUnsafeBytes { hasher.update(bufferPointer: $0) }
      let both = hasher.finalize()
      both.withUnsafeBytes { writer.string($0) }
    case .curve(let curve):
      try Self.exchange(curve, answer).withUnsafeBytes { writer.number($0) }
    case .p256(let key):
      try key.sharedSecretFromKeyAgreement(with: .init(x963Representation: answer)).withUnsafeBytes { writer.number($0) }
    case .p384(let key):
      try key.sharedSecretFromKeyAgreement(with: .init(x963Representation: answer)).withUnsafeBytes { writer.number($0) }
    case .p521(let key):
      try key.sharedSecretFromKeyAgreement(with: .init(x963Representation: answer)).withUnsafeBytes { writer.number($0) }
    }
    return writer.data
  }

  private static func exchange(_ key: Curve25519.KeyAgreement.PrivateKey, _ other: Data) throws -> SharedSecret {
    // RFC 8731: a key of the wrong length is refused, and so is a point of small order, which gives zeros. Some systems
    // refuse that point themselves.
    guard other.count == 32 else { throw CloudError.busy }
    let shared: SharedSecret
    do { shared = try key.sharedSecretFromKeyAgreement(with: Curve25519.KeyAgreement.PublicKey(rawRepresentation: other)) } catch {
      throw CloudError.tampered
    }
    guard !shared.withUnsafeBytes(Secrets.isZero) else { throw CloudError.tampered }
    return shared
  }
}

/// Checks that the server has the key it shows (RFC 8709 for Ed25519, RFC 5656 for ECDSA, RFC 8332 for RSA). Anything that
/// doesn't read exactly as it should is simply not valid.
enum SSHHostKey {
  static let names = SSHAlgorithms.hostKeys

  /// The kind of key that signs with an algorithm: "ssh-rsa" for both of RSA's.
  static func keyType(of algorithm: String) -> String { algorithm.hasPrefix("rsa-sha2-") ? "ssh-rsa" : algorithm }

  /// The algorithms a kind of key signs with, best first.
  static func algorithms(for type: String) -> [String] { names.filter { keyType(of: $0) == type } }

  /// The kind of key in a key's blob, such as "ssh-ed25519".
  static func type(of key: Data) -> String? {
    var reader = SSHReader(key)
    return try? reader.text()
  }

  /// Whether Swirl can check this key's signatures: a kind it knows, and RSA with 2048 bits or more.
  static func isUsable(_ key: Data) -> Bool {
    var reader = SSHReader(key)
    guard let type = try? reader.text(), !algorithms(for: type).isEmpty else { return false }
    guard type == "ssh-rsa" else { return true }
    guard (try? reader.string()) != nil, let modulus = try? reader.string(), let bits = RSAKeys.bits(of: modulus) else { return false }
    return (2048...16_384).contains(bits)
  }

  static func verify(_ key: Data, signature: Data, of data: Data, using name: String) throws -> Bool {
    (try? check(key, signature, data, name)) == true
  }

  /// A server's proof that a key it announced is its own (hostkeys-prove-00@openssh.com): the signature names its algorithm,
  /// which for RSA has to be one with SHA-2.
  static func verifyProof(_ key: Data, signature: Data, of data: Data) -> Bool {
    var reader = SSHReader(signature)
    guard let name = try? reader.text(), let kind = Self.type(of: key), keyType(of: name) == kind else { return false }
    return (try? check(key, signature, data, name)) == true
  }

  private static func check(_ key: Data, _ signature: Data, _ data: Data, _ name: String) throws -> Bool {
    var key = SSHReader(key), signature = SSHReader(signature)
    let kind = try key.text()
    guard names.contains(name), try signature.text() == name, kind == keyType(of: name) else { return false }
    let value = try signature.string()
    guard signature.isAtEnd else { return false }
    switch kind {
    case "ssh-ed25519":
      let point = try key.string()
      guard key.isAtEnd, point.count == 32, value.count == 64 else { return false }
      return try Curve25519.Signing.PublicKey(rawRepresentation: point).isValidSignature(value, for: data)
    case "ssh-rsa":
      let exponent = try key.string(), modulus = try key.string()
      guard key.isAtEnd, let bits = RSAKeys.bits(of: modulus), (2048...16_384).contains(bits), exponent.count <= modulus.count else { return false }
      // Some servers leave out a signature's zeros in front.
      let size = (bits + 7) / 8
      guard value.count <= size else { return false }
      return RSAKeys.verify(DER.sequence([DER.number(modulus), DER.number(exponent)]), SSHUserKey.fixed(value, size), data, isLong: name == "rsa-sha2-512")
    default:
      let curve = try key.string(), point = try key.string()
      guard key.isAtEnd, kind == "ecdsa-sha2-" + String(decoding: curve, as: UTF8.self) else { return false }
      var parts = SSHReader(value)
      let r = try parts.string(), s = try parts.string()
      guard parts.isAtEnd else { return false }
      func raw(_ size: Int) -> Data? {
        let numbers = [r, s].map { SSHUserKey.fixed($0, size) }
        guard numbers.allSatisfy({ $0.count == size }) else { return nil }
        return numbers[0] + numbers[1]
      }
      switch kind {
      case "ecdsa-sha2-nistp256":
        guard let raw = raw(32) else { return false }
        return try P256.Signing.PublicKey(x963Representation: point).isValidSignature(.init(rawRepresentation: raw), for: data)
      case "ecdsa-sha2-nistp384":
        guard let raw = raw(48) else { return false }
        return try P384.Signing.PublicKey(x963Representation: point).isValidSignature(.init(rawRepresentation: raw), for: data)
      case "ecdsa-sha2-nistp521":
        guard let raw = raw(66) else { return false }
        return try P521.Signing.PublicKey(x963Representation: point).isValidSignature(.init(rawRepresentation: raw), for: data)
      default: return false
      }
    }
  }
}

/// RSA comes from the system, because CryptoKit leaves it out. Keys are PKCS #1.
enum RSAKeys {
  /// How many bits a number has, without zeros in front.
  static func bits(of number: Data) -> Int? {
    let digits = number.drop { $0 == 0 }
    guard let first = digits.first else { return nil }
    return (digits.count - 1) * 8 + (8 - first.leadingZeroBitCount)
  }

  #if os(Android) || os(Linux)
  static func verify(_ key: Data, _ signature: Data, _ data: Data, isLong: Bool) -> Bool {
    guard let key = try? _RSA.Signing.PublicKey(derRepresentation: key) else { return false }
    let signature = _RSA.Signing.RSASignature(rawRepresentation: signature)
    return isLong
      ? key.isValidSignature(signature, for: SHA512.hash(data: data), padding: .insecurePKCS1v1_5)
      : key.isValidSignature(signature, for: SHA256.hash(data: data), padding: .insecurePKCS1v1_5)
  }

  static func sign(_ key: SymmetricKey, _ data: Data, isLong: Bool) throws -> Data {
    let key = try key.withUnsafeBytes { try _RSA.Signing.PrivateKey(derRepresentation: $0) }
    return isLong
      ? try key.signature(for: SHA512.hash(data: data), padding: .insecurePKCS1v1_5).rawRepresentation
      : try key.signature(for: SHA256.hash(data: data), padding: .insecurePKCS1v1_5).rawRepresentation
  }
  #else
  private static func key(_ data: CFData, _ kind: CFString) -> SecKey? {
    SecKeyCreateWithData(data, [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kind] as CFDictionary, nil)
  }
  private static func algorithm(_ isLong: Bool) -> SecKeyAlgorithm { isLong ? .rsaSignatureMessagePKCS1v15SHA512 : .rsaSignatureMessagePKCS1v15SHA256 }

  static func verify(_ key: Data, _ signature: Data, _ data: Data, isLong: Bool) -> Bool {
    guard let key = self.key(key as CFData, kSecAttrKeyClassPublic) else { return false }
    return SecKeyVerifySignature(key, algorithm(isLong), data as CFData, signature as CFData, nil)
  }

  /// The private key is handed over where it's kept, without a copy of Swirl's own.
  static func sign(_ key: SymmetricKey, _ data: Data, isLong: Bool) throws -> Data {
    let signature: CFData? = key.withUnsafeBytes { bytes in
      guard let base = bytes.baseAddress?.assumingMemoryBound(to: UInt8.self),
        let der = CFDataCreateWithBytesNoCopy(kCFAllocatorDefault, base, bytes.count, kCFAllocatorNull),
        let key = self.key(der, kSecAttrKeyClassPrivate)
      else { return nil }
      return SecKeyCreateSignature(key, algorithm(isLong), data as CFData, nil)
    }
    guard let signature else { throw CloudError.invalidPrivateKey }
    return signature as Data
  }
  #endif
}
