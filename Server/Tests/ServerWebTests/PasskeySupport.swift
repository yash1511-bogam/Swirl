import Crypto
import CryptoExtras
import Foundation

@testable import ServerWeb

/// CBOR as the tests write it, including what the reader has to refuse.
enum CBORWrite {
  static func head(_ major: UInt8, _ value: UInt64) -> [UInt8] {
    let kind = major << 5
    if value < 24 { return [kind | UInt8(value)] }
    if value <= 0xFF { return [kind | 24, UInt8(value)] }
    if value <= 0xFFFF { return [kind | 25] + bigEndian(value, count: 2) }
    if value <= 0xFFFF_FFFF { return [kind | 26] + bigEndian(value, count: 4) }
    return [kind | 27] + bigEndian(value, count: 8)
  }

  static func bigEndian(_ value: UInt64, count: Int) -> [UInt8] {
    (0..<count).reversed().map { UInt8(truncatingIfNeeded: value >> UInt64(8 * $0)) }
  }

  static func int(_ value: Int) -> [UInt8] { value >= 0 ? head(0, UInt64(value)) : head(1, UInt64(-1 - value)) }
  static func bytes(_ data: [UInt8]) -> [UInt8] { head(2, UInt64(data.count)) + data }
  static func text(_ text: String) -> [UInt8] { head(3, UInt64(text.utf8.count)) + Array(text.utf8) }
  static func array(_ items: [[UInt8]]) -> [UInt8] { head(4, UInt64(items.count)) + items.flatMap { $0 } }
  static func map(_ pairs: [([UInt8], [UInt8])]) -> [UInt8] { head(5, UInt64(pairs.count)) + pairs.flatMap { $0.0 + $0.1 } }
}

/// The server, its challenges and the web device of the tests.
enum PasskeyFixture {
  static let party = WebAuthn.Party(id: "nas.local", origin: "https://nas.local:7444")
  static let challenge = Data((1...32).map { UInt8($0) })
  static let signInChallenge = Data((1...32).map { UInt8(100 + $0) })
  static let user = Data("web-device-7f3a".utf8)
  static let now = Date(timeIntervalSince1970: 1_767_225_600)

  /// The flags of authenticator data: the person present (UP) and verified (UV), a passkey that may be backed up (BE) and is
  /// (BS), a new passkey (AT) and extensions (ED).
  static let up: UInt8 = 0x01, uv: UInt8 = 0x04, be: UInt8 = 0x08, bs: UInt8 = 0x10, at: UInt8 = 0x40, ed: UInt8 = 0x80
  /// What an authenticator sets when it makes a passkey, and when it signs in.
  static let made: UInt8 = 0x45, signed: UInt8 = 0x05

  static func clientData(_ type: String, challenge: Data, origin: String = PasskeyFixture.party.origin, more: String = "") -> Data {
    Data(#"{"type":"\#(type)","challenge":"\#(Base64URL.encode(challenge))","origin":"\#(origin)"\#(more)}"#.utf8)
  }

  static func authenticatorData(
    rpID: String = PasskeyFixture.party.id, flags: UInt8, signCount: UInt32 = 0, credential: [UInt8]? = nil, extensions: [UInt8]? = nil
  ) -> [UInt8] {
    var bytes = Array(SHA256.hash(data: Data(rpID.utf8)))
    bytes.append(flags)
    bytes += CBORWrite.bigEndian(UInt64(signCount), count: 4)
    if let credential { bytes += credential }
    if let extensions { bytes += extensions }
    return bytes
  }

  static func attestationObject(format: String = "none", statement: [UInt8] = CBORWrite.map([]), authenticatorData: [UInt8]) -> Data {
    Data(
      CBORWrite.map([
        (CBORWrite.text("fmt"), CBORWrite.text(format)), (CBORWrite.text("attStmt"), statement), (CBORWrite.text("authData"), CBORWrite.bytes(authenticatorData)),
      ]))
  }

  /// `WebAuthn.register` as the server calls it, with the fixture's party and time.
  static func register(
    _ made: TestAuthenticator.Registration, challenge: Data = PasskeyFixture.challenge, transports: [String] = ["internal"]
  ) throws(WebAuthn.Failure) -> WebAuthn.Passkey {
    try WebAuthn.register(
      clientDataJSON: made.clientData, attestationObject: made.attestationObject, transports: transports, challenge: challenge, party: party, now: now)
  }

  /// `WebAuthn.signIn` as the server calls it, with the fixture's party and web device.
  static func signIn(
    _ assertion: TestAuthenticator.Assertion, passkey: WebAuthn.Passkey, userHandle: Data? = PasskeyFixture.user,
    challenge: Data = PasskeyFixture.signInChallenge
  ) throws(WebAuthn.Failure) -> UInt32 {
    try WebAuthn.signIn(
      clientDataJSON: assertion.clientData, authenticatorData: assertion.authenticatorData, signature: assertion.signature, userHandle: userHandle,
      expectedUser: user, challenge: challenge, party: party, passkey: passkey)
  }
}

/// An authenticator of the tests' own, with a key made in the test: it makes a passkey and signs in as a real one does, and
/// each part of what it sends can be changed on its own.
struct TestAuthenticator {
  enum Key {
    case p256(P256.Signing.PrivateKey)
    case ed25519(Curve25519.Signing.PrivateKey)
    case rsa(_RSA.Signing.PrivateKey)
  }

  struct Registration {
    var clientData: Data
    var attestationObject: Data
  }

  struct Assertion {
    var clientData: Data
    var authenticatorData: Data
    var signature: Data

    /// The same with one part replaced, as a browser that got something wrong, or an attacker, could send it.
    func with(clientData: Data? = nil, authenticatorData: Data? = nil, signature: Data? = nil) -> Assertion {
      var copy = self
      if let clientData { copy.clientData = clientData }
      if let authenticatorData { copy.authenticatorData = authenticatorData }
      if let signature { copy.signature = signature }
      return copy
    }
  }

  let key: Key
  /// The credential's id, which a real authenticator makes at random.
  let id: [UInt8] = (0..<32).map { UInt8(0xA0 ^ $0) }

  init(algorithm: Int) throws {
    switch algorithm {
    case -7: self.init(key: .p256(P256.Signing.PrivateKey()))
    case -8: self.init(key: .ed25519(Curve25519.Signing.PrivateKey()))
    default: self.init(key: .rsa(try _RSA.Signing.PrivateKey(keySize: .bits2048)))
    }
  }

  init(key: Key) {
    self.key = key
  }

  var algorithm: Int {
    switch key {
    case .p256: return -7
    case .ed25519: return -8
    case .rsa: return -257
    }
  }

  /// The public key as a COSE key, written the way CTAP2 authenticators write it.
  var coseKey: [UInt8] {
    switch key {
    case .p256(let key):
      let raw = [UInt8](key.publicKey.rawRepresentation)
      return CBORWrite.map([
        (CBORWrite.int(1), CBORWrite.int(2)), (CBORWrite.int(3), CBORWrite.int(-7)), (CBORWrite.int(-1), CBORWrite.int(1)),
        (CBORWrite.int(-2), CBORWrite.bytes(Array(raw[0..<32]))), (CBORWrite.int(-3), CBORWrite.bytes(Array(raw[32..<64]))),
      ])
    case .ed25519(let key):
      return CBORWrite.map([
        (CBORWrite.int(1), CBORWrite.int(1)), (CBORWrite.int(3), CBORWrite.int(-8)), (CBORWrite.int(-1), CBORWrite.int(6)),
        (CBORWrite.int(-2), CBORWrite.bytes([UInt8](key.publicKey.rawRepresentation))),
      ])
    case .rsa(let key):
      let numbers = RSANumbers(key.publicKey.derRepresentation)
      return CBORWrite.map([
        (CBORWrite.int(1), CBORWrite.int(3)), (CBORWrite.int(3), CBORWrite.int(-257)), (CBORWrite.int(-1), CBORWrite.bytes(numbers.modulus)),
        (CBORWrite.int(-2), CBORWrite.bytes(numbers.exponent)),
      ])
    }
  }

  /// Attested credential data (WebAuthn §6.5.1): an AAGUID of zeros, as with attestation "none", the id's length, the id and
  /// the COSE key.
  func credentialData(id customID: [UInt8]? = nil, key customKey: [UInt8]? = nil) -> [UInt8] {
    let credentialID = customID ?? id
    var bytes = [UInt8](repeating: 0, count: 16)
    bytes += [UInt8(credentialID.count >> 8), UInt8(credentialID.count & 0xFF)]
    bytes += credentialID
    bytes += customKey ?? coseKey
    return bytes
  }

  func sign(_ message: Data) throws -> Data {
    switch key {
    case .p256(let key): return try key.signature(for: message).derRepresentation
    case .ed25519(let key): return try key.signature(for: message)
    case .rsa(let key): return try key.signature(for: SHA256.hash(data: message), padding: .insecurePKCS1v1_5).rawRepresentation
    }
  }

  /// What a browser sends when this authenticator makes its passkey, with any part of it replaced: `credential` is the
  /// attested credential data (`[]` for none), and the client data is that of the fixture's challenge.
  func registration(
    flags: UInt8 = PasskeyFixture.made, signCount: UInt32 = 0, rpID: String = PasskeyFixture.party.id, clientData: Data? = nil, format: String = "none",
    statement: [UInt8] = CBORWrite.map([]), credential: [UInt8]? = nil, extensions: [UInt8]? = nil
  ) -> Registration {
    let data = PasskeyFixture.authenticatorData(
      rpID: rpID, flags: flags, signCount: signCount, credential: credential ?? credentialData(), extensions: extensions)
    return Registration(
      clientData: clientData ?? PasskeyFixture.clientData("webauthn.create", challenge: PasskeyFixture.challenge),
      attestationObject: PasskeyFixture.attestationObject(format: format, statement: statement, authenticatorData: data))
  }

  /// What a browser sends when it signs in with this authenticator: the signature is over authenticator data and the hash of
  /// the client data, as WebAuthn §6.3.3 has it.
  func assertion(
    flags: UInt8 = PasskeyFixture.signed, signCount: UInt32 = 0, rpID: String = PasskeyFixture.party.id, clientData: Data? = nil,
    credential: [UInt8]? = nil, extensions: [UInt8]? = nil
  ) throws -> Assertion {
    let client = clientData ?? PasskeyFixture.clientData("webauthn.get", challenge: PasskeyFixture.signInChallenge)
    let data = Data(PasskeyFixture.authenticatorData(rpID: rpID, flags: flags, signCount: signCount, credential: credential, extensions: extensions))
    let signature = try sign(data + Data(SHA256.hash(data: client)))
    return Assertion(clientData: client, authenticatorData: data, signature: signature)
  }

  /// The passkey that the server keeps from `registration()`.
  func passkey(signCount: UInt32 = 0) throws -> WebAuthn.Passkey {
    try PasskeyFixture.register(registration(signCount: signCount))
  }
}

/// The modulus and the exponent of an RSA public key, without zeros in front as COSE has them, from the SubjectPublicKeyInfo
/// (or PKCS #1) that swift-crypto writes.
struct RSANumbers {
  var modulus: [UInt8] = []
  var exponent: [UInt8] = []

  init(_ der: Data) {
    var outer = DERWalk([UInt8](der))
    guard let sequence = outer.next(), sequence.tag == 0x30 else { return }
    var inner = DERWalk(sequence.content)
    guard var first = inner.next() else { return }
    if first.tag == 0x30 {
      // SubjectPublicKeyInfo: the algorithm, then a bit string without unused bits that holds PKCS #1.
      guard let bits = inner.next(), bits.tag == 0x03, bits.content.first == 0 else { return }
      var key = DERWalk(Array(bits.content.dropFirst()))
      guard let numbers = key.next(), numbers.tag == 0x30 else { return }
      inner = DERWalk(numbers.content)
      guard let number = inner.next() else { return }
      first = number
    }
    guard first.tag == 0x02, let second = inner.next(), second.tag == 0x02 else { return }
    modulus = Array(first.content.drop { $0 == 0 })
    exponent = Array(second.content.drop { $0 == 0 })
  }
}

/// DER's tags, lengths and contents, as far as RSA keys need them.
struct DERWalk {
  private let bytes: [UInt8]
  private var position = 0

  init(_ bytes: [UInt8]) { self.bytes = bytes }

  mutating func next() -> (tag: UInt8, content: [UInt8])? {
    guard bytes.count - position >= 2 else { return nil }
    let tag = bytes[position]
    var length = Int(bytes[position + 1])
    position += 2
    if length >= 0x80 {
      let count = length - 0x80
      guard (1...3).contains(count), bytes.count - position >= count else { return nil }
      length = 0
      for _ in 0..<count {
        length = length << 8 | Int(bytes[position])
        position += 1
      }
    }
    guard bytes.count - position >= length else { return nil }
    defer { position += length }
    return (tag, Array(bytes[position..<position + length]))
  }
}

/// SplitMix64, so that every run damages the same bytes in the same way.
struct SeededRandom: RandomNumberGenerator {
  var state: UInt64

  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var value = state
    value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
    value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
    return value ^ (value >> 31)
  }
}
