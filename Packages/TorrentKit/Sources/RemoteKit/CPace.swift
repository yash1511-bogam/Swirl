#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation

/// CPace with X25519 and SHA-512 (draft-irtf-cfrg-cpace-21, sections 7 and 8.2): two sides that know the same short code get the
/// same strong key, and someone in between can only test one guess per try, never many at home. The pairing code uses it.
///
/// CryptoKit and swift-crypto both have X25519 and SHA-512, so this works the same on every system. Only the map from the hash
/// to a point is Swirl's own (`Elligator2`). RemoteKitTests checks all of it against the draft's test vectors.
enum CPace {
  static let dsi = Data("CPace255".utf8)
  /// SHA-512 takes its input in blocks of 128 bytes.
  static let blockSize = 128

  /// The length in LEB128, then the bytes.
  static func prependLength(_ data: Data) -> Data {
    var length = data.count
    var result = Data()
    repeat {
      let low = UInt8(length & 0x7F)
      length >>= 7
      result.append(length == 0 ? low : low | 0x80)
    } while length != 0
    return result + data
  }

  static func lengthValues(_ parts: Data...) -> Data { lengthValues(parts) }

  static func lengthValues(_ parts: [Data]) -> Data { parts.reduce(Data()) { $0 + prependLength($1) } }

  /// The password, padded so that it fills the hash's first block, between the parts that say what this is for.
  static func generatorString(password: Data, channel: Data, session: Data) -> Data {
    let padding = max(0, blockSize - 1 - prependLength(password).count - prependLength(dsi).count)
    return lengthValues(dsi, password, Data(count: padding), channel, session)
  }

  /// The point that both sides start from. It depends on the password, so only those who know it can take part.
  static func generator(password: Data, channel: Data, session: Data) -> Data {
    Data(Elligator2.map(Field25519(bytes: [UInt8](generatorHash(generatorString(password: password, channel: channel, session: session))))))
  }

  /// The first 32 bytes of the generator string's SHA-512, which `Field25519` reads without the highest bit.
  static func generatorHash(_ string: Data) -> Data { Data(SHA512.hash(data: string)).prefix(32) }

  /// X25519, which refuses the neutral element: a point of low order would make the secret known to anyone.
  static func multiply(_ scalar: Data, _ point: Data) -> Data? {
    guard scalar.count == 32, point.count == 32 else { return nil }
    // RFC 7748 ignores the highest bit and reads values from p on as smaller ones. That's done here, so it doesn't depend on
    // how each library treats them.
    let canonical = Data(Field25519(bytes: [UInt8](point)).bytes)
    guard let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: scalar),
      let other = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: canonical),
      let shared = try? key.sharedSecretFromKeyAgreement(with: other)
    else { return nil }
    let result = shared.withUnsafeBytes { Data($0) }
    return result.matches(Data(count: 32)) ? nil : result
  }

  /// The order of the messages is fixed: the client starts.
  static func transcriptInitiatorResponder(_ ya: Data, _ ada: Data, _ yb: Data, _ adb: Data) -> Data {
    lengthValues(ya, ada) + lengthValues(yb, adb)
  }

  /// For when both could start (section 6.3); Swirl doesn't use it, but the test vectors cover it.
  static func transcriptOrdered(_ ya: Data, _ ada: Data, _ yb: Data, _ adb: Data) -> Data {
    orderedConcatenation(lengthValues(ya, ada), lengthValues(yb, adb))
  }

  static func orderedConcatenation(_ first: Data, _ second: Data) -> Data {
    Data("oc".utf8) + (isLarger(first, than: second) ? first + second : second + first)
  }

  static func isLarger(_ first: Data, than second: Data) -> Bool {
    for (a, b) in zip(first, second) where a != b { return a > b }
    return first.count > second.count
  }

  /// The intermediate session key.
  static func sessionKey(session: Data, secret: Data, transcript: Data) -> Data {
    Data(SHA512.hash(data: lengthValues(dsi + Data("_ISK".utf8), session, secret) + transcript))
  }
}

/// Pairing by a code: CPace on top of the TLS connection, bound to both its keys and to the connection itself.
///
/// - The channel is "SwirlCode1" and the SHA-256 of both public keys, the client's first. A device in between has keys of its
///   own, so the two sides would see different ones, and get different keys from CPace.
/// - The session is the TLS connection's exporter value, which nobody else has: a recorded try can't be played again.
/// - Both sides then prove that they have the same key, the server first, with an HMAC over the transcript.
enum CodePairing {
  static let label = Data("SwirlCode1".utf8)

  static func channel(client: Data, server: Data) -> Data { CPace.lengthValues(label, client, server) }

  static func confirmation(_ key: Data, side: String, transcript: Data) -> Data {
    let derived = HKDF<SHA256>.deriveKey(
      inputKeyMaterial: SymmetricKey(data: key), salt: Data(), info: Data("Swirl pairing \(side)".utf8), outputByteCount: 32)
    return Data(HMAC<SHA256>.authenticationCode(for: transcript, using: derived))
  }

  /// The client's side.
  struct Initiator {
    let generator: Data
    let session: Data
    let scalar: Data
    let share: Data

    init?(code: String, client: Data, server: Data, session: Data, scalar: Data = .random(32)) {
      generator = CPace.generator(password: Data(code.utf8), channel: CodePairing.channel(client: client, server: server), session: session)
      self.session = session
      self.scalar = scalar
      guard let share = CPace.multiply(scalar, generator) else { return nil }
      self.share = share
    }

    /// Checks the server's proof, and gives out the client's. Nil means another code, or someone in between.
    func finish(serverShare: Data, serverConfirmation: Data) -> Data? {
      guard let secret = CPace.multiply(scalar, serverShare) else { return nil }
      let transcript = CPace.transcriptInitiatorResponder(share, Data(), serverShare, Data())
      let key = CPace.sessionKey(session: session, secret: secret, transcript: transcript)
      guard CodePairing.confirmation(key, side: "server", transcript: transcript).matches(serverConfirmation) else { return nil }
      return CodePairing.confirmation(key, side: "client", transcript: transcript)
    }
  }

  /// The server's side, which answers the client's share.
  struct Responder {
    let share: Data
    let confirmation: Data
    /// What the client has to send back.
    let expected: Data

    init?(code: String, client: Data, server: Data, session: Data, clientShare: Data, scalar: Data = .random(32)) {
      let generator = CPace.generator(password: Data(code.utf8), channel: CodePairing.channel(client: client, server: server), session: session)
      guard let share = CPace.multiply(scalar, generator), let secret = CPace.multiply(scalar, clientShare) else { return nil }
      let transcript = CPace.transcriptInitiatorResponder(clientShare, Data(), share, Data())
      let key = CPace.sessionKey(session: session, secret: secret, transcript: transcript)
      self.share = share
      confirmation = CodePairing.confirmation(key, side: "server", transcript: transcript)
      expected = CodePairing.confirmation(key, side: "client", transcript: transcript)
    }
  }
}
