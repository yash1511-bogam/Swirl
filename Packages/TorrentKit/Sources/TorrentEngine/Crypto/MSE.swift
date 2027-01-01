import Foundation

/// Message Stream Encryption, the "Vuze/µTorrent" obfuscation protocol, both ways round: a 768-bit Diffie-Hellman exchange,
/// then RC4 with the first 1024 bytes of its stream thrown away.
///
/// It hides BitTorrent from filters that look for its handshake, and no more. RC4 is broken, and nothing proves who the other
/// side is: anyone who knows the torrent can be it, also someone in the middle (Docs/SECURITY-MODEL.md). What this file makes
/// sure of is that strangers can't make it expensive. Whatever they send has a limit before it's read, nothing is read beyond
/// what the next step needs, the whole exchange has a deadline, and every failure closes the connection. The Diffie-Hellman
/// step is the only costly part, and it comes before the other side can show that it knows a torrent here, so it waits for a
/// token of the session's `HandshakeBudget`.
enum MSE {
  static let prime = Data(
    hexString:
      "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A63A36210000000000090563"
  )!
  static let modulus = MontgomeryModulus(modulus: prime)
  /// Public keys and the shared secret have the prime's width.
  static let keyLength = 96
  static let verificationConstant = Data(count: 8)
  /// PadA, PadB, PadC and PadD have at most this many bytes.
  static let maxPad = 512
  /// The responder finds HASH('req1', S) at most this far after Ya: PadA, then the hash.
  static let requestWindow = maxPad + 20
  /// The initiator finds ENCRYPT(VC) at most this far after Yb: PadB, then the constant.
  static let answerWindow = maxPad + 8
  /// The initial payload is the BitTorrent handshake, 68 bytes, perhaps with a message or two after it.
  static let maxInitialPayload = 4_096
  /// Private exponents have exactly this many bits. The specification asks for at least 128, and more than 180 only takes longer.
  static let exponentBits = 160
  /// How long the exchange may take, from the first byte to the last.
  static let deadline: Duration = .seconds(10)
  /// The padding this side sends after its key: some, so that the first message isn't always as long, and not much, which would
  /// only cost data.
  static let paddingSent = 0...64

  struct CryptoMethods: OptionSet, Sendable {
    let rawValue: UInt32
    static let plaintext = CryptoMethods(rawValue: 0x01)
    static let rc4 = CryptoMethods(rawValue: 0x02)
  }

  /// Why a handshake didn't come about. Each one has closed the connection, except `busy` before an outgoing one, which
  /// sent nothing yet.
  enum Failure: Error, Sendable, Equatable, CustomStringConvertible {
    /// The other side's public key was 0, 1, p − 1, p or more.
    case badKey
    /// The session computes no more Diffie-Hellman steps for now, or none for this address.
    case busy
    /// HASH('req1', S) or ENCRYPT(VC) wasn't where it may be.
    case noSync
    /// A padding or the initial payload was longer than allowed.
    case tooLong
    /// The torrent the other side means isn't here.
    case unknownTorrent
    /// The verification constant was wrong.
    case badConstant
    /// No method that both sides allow, or one was chosen that wasn't offered.
    case noCommonMethod
    /// The deadline passed.
    case tooSlow

    var description: String {
      switch self {
      case .badKey: "MSE: unusable public key"
      case .busy: "MSE: too many handshakes"
      case .noSync: "MSE: sync not found"
      case .tooLong: "MSE: padding or payload too long"
      case .unknownTorrent: "MSE: unknown torrent"
      case .badConstant: "MSE: bad verification constant"
      case .noCommonMethod: "MSE: no common method"
      case .tooSlow: "MSE: handshake too slow"
      }
    }
  }

  // MARK: Keys

  /// A private exponent of exactly `exponentBits` bits, from the system's random numbers, and its public key 2^x mod p. The
  /// top bit is always set, so that no exponent is small.
  static func keyPair() -> (privateKey: Data, publicKey: Data) {
    var random = SystemRandomNumberGenerator()
    var exponent = [UInt8](repeating: 0, count: exponentBits / 8)
    for index in exponent.indices { exponent[index] = UInt8.random(in: .min ... .max, using: &random) }
    exponent[0] |= 0x80
    let privateKey = Data(exponent)
    return (privateKey, modulus.power(Data([2]), privateKey))
  }

  /// Whether the other side's public key may be used: 96 bytes, from 2 to p − 2. With 0, 1 or p − 1 the shared secret would be
  /// one that anyone knows, and p or more isn't a number of the group.
  static func isUsable(publicKey key: Data) -> Bool {
    key.count == keyLength && !key.lexicographicallyPrecedes(smallestKey) && !largestKey.lexicographicallyPrecedes(key)
  }

  private static let smallestKey = Data(count: keyLength - 1) + Data([2])
  private static let largestKey: Data = {
    var bytes = [UInt8](prime)
    var borrow = 2
    for index in bytes.indices.reversed() where borrow > 0 {
      let value = Int(bytes[index]) - borrow
      bytes[index] = UInt8(truncatingIfNeeded: value)
      borrow = value < 0 ? 1 : 0
    }
    return Data(bytes)
  }()

  private static func sha1(_ parts: Data...) -> Data { Hashing.sha1(parts.reduce(Data(), +)) }

  private static func cipher(_ label: String, secret: Data, skey: Data) -> RC4 {
    var rc4 = RC4(key: sha1(Data(label.utf8), secret, skey))
    rc4.discard(1024)
    return rc4
  }

  private static func xor(_ a: Data, _ b: Data) -> Data { Data(zip(a, b).map { $0 ^ $1 }) }

  /// The torrent whose HASH('req2', SKEY) the other side proved to know, from `table`, which maps that hash to the SKEY. Every
  /// torrent is compared, each in the same time wherever the bytes differ, so that how long it takes says nothing about
  /// which torrents are here.
  static func torrent(provenBy proof: Data, among table: [Data: Data]) -> Data? {
    var found = [UInt8](repeating: 0, count: 20)
    var matched: UInt8 = 0
    for (hash, skey) in table where hash.count == proof.count && skey.count == found.count {
      var difference: UInt8 = 0
      for (x, y) in zip(hash, proof) { difference |= x ^ y }
      // 0xFF for the torrent that matches and 0 for all others, without a branch on the bytes.
      let mask = UInt8(truncatingIfNeeded: (Int(difference) - 1) >> 8)
      for (index, byte) in skey.enumerated() { found[index] |= byte & mask }
      matched |= mask
    }
    return matched == 0 ? nil : Data(found)
  }

  // MARK: Reading

  /// Reads until `pattern` begins at most `window − pattern.count` bytes into what follows the other side's key, and returns
  /// what came after the pattern. Nothing beyond the window is read before it's found, and each place is compared in the same
  /// time, so that a near match takes as long as none.
  private static func synchronize(on pattern: Data, channel: any PeerChannel, initial: Data, window: Int) async throws -> Data {
    var buffer = Data(initial)
    let lastStart = window - pattern.count
    var next = 0
    while true {
      while next <= lastStart, next + pattern.count <= buffer.count {
        let start = buffer.startIndex + next
        if ConstantTime.equal(buffer[start..<start + pattern.count], pattern) { return Data(buffer[(start + pattern.count)...]) }
        next += 1
      }
      guard next <= lastStart else { throw Failure.noSync }
      buffer.append(try await channel.receive(upTo: window - buffer.count))
    }
  }

  /// What was read but isn't used yet, and exact reads after it: nothing is read before a step needs it.
  private struct Incoming {
    let channel: any PeerChannel
    var pending: Data

    mutating func take(_ count: Int) async throws -> Data {
      if pending.count < count { pending.append(try await channel.receive(exactly: count - pending.count)) }
      let chunk = Data(pending.prefix(count))
      pending = Data(pending.dropFirst(count))
      return chunk
    }

    /// The same, deciphered.
    mutating func take(_ count: Int, deciphering cipher: inout RC4) async throws -> Data {
      let chunk = try await take(count)
      return cipher.process(chunk)
    }
  }

  /// Runs a handshake on `channel` for at most `deadline`, and closes the channel when it fails.
  private static func within<T>(_ deadline: Duration, on channel: any PeerChannel, _ handshake: () async throws -> T) async throws -> T {
    let expired = Locked(false)
    let timer = Task { [weak channel] in
      guard (try? await Task.sleep(for: deadline)) != nil else { return }
      expired.withLock { $0 = true }
      channel?.close()
    }
    defer { timer.cancel() }
    do {
      return try await handshake()
    } catch {
      channel.close()
      if expired.withLock({ $0 }) { throw Failure.tooSlow }
      throw error
    }
  }

  // MARK: Handshakes

  /// Outgoing handshake. `initialPayload` (our BitTorrent handshake) rides along encrypted. With a `budget`, it first waits a
  /// moment for a token, and if none comes it throws `Failure.busy` before anything is sent, with the channel still open.
  static func initiate(
    channel: any PeerChannel, skey: Data, initialPayload: Data, allowPlaintext: Bool, budget: HandshakeBudget? = nil,
    deadline: Duration = MSE.deadline
  ) async throws -> PeerTransport {
    if let budget, await !budget.admitOutgoing() { throw Failure.busy }
    return try await within(deadline, on: channel) {
      let (xa, ya) = keyPair()
      try await channel.send(ya + Data.random(count: Int.random(in: paddingSent)))
      let yb = try await channel.receive(exactly: keyLength)
      guard isUsable(publicKey: yb) else { throw Failure.badKey }
      let secret = modulus.power(yb, xa)

      var encryptor = cipher("keyA", secret: secret, skey: skey)
      var decryptor = cipher("keyB", secret: secret, skey: skey)
      let provide: CryptoMethods = allowPlaintext ? [.rc4, .plaintext] : [.rc4]
      var plain = verificationConstant
      plain.appendBE(provide.rawValue)
      plain.appendBE(UInt16(0))  // len(PadC)
      plain.appendBE(UInt16(initialPayload.count))
      plain.append(initialPayload)
      let message =
        sha1(Data("req1".utf8), secret) + xor(sha1(Data("req2".utf8), skey), sha1(Data("req3".utf8), secret)) + encryptor.process(plain)
      try await channel.send(message)

      // ENCRYPT(VC) in the responder's stream, after its random padding.
      var probe = decryptor
      let encryptedVC = probe.process(verificationConstant)
      let afterVC = try await synchronize(on: encryptedVC, channel: channel, initial: Data(), window: answerWindow)
      _ = decryptor.process(verificationConstant)

      var reader = Incoming(channel: channel, pending: afterVC)
      let select = CryptoMethods(rawValue: try await reader.take(4, deciphering: &decryptor).uint32BE(at: 0))
      let padD = Int(try await reader.take(2, deciphering: &decryptor).uint16BE(at: 0))
      guard padD <= maxPad else { throw Failure.tooLong }
      _ = try await reader.take(padD, deciphering: &decryptor)

      if select == .rc4 {
        return PeerTransport(channel: channel, encryptor: encryptor, decryptor: decryptor, raw: reader.pending)
      }
      guard select == .plaintext, allowPlaintext else { throw Failure.noCommonMethod }
      return PeerTransport(channel: channel, raw: reader.pending)
    }
  }

  /// Incoming handshake. `firstBytes` were already read while detecting the protocol. `lookup` maps HASH('req2', SKEY) to the
  /// torrent's SKEY (its 20-byte info hash): `torrent(provenBy:among:)` does it without comparisons that end early. With a
  /// `budget`, a stranger who finds no token is let go right after its key, before anything is computed.
  static func respond(
    channel: any PeerChannel, firstBytes: Data, allowPlaintext: Bool, budget: HandshakeBudget? = nil, deadline: Duration = MSE.deadline,
    lookup: @Sendable (Data) -> Data?
  ) async throws -> (transport: PeerTransport, skey: Data) {
    try await within(deadline, on: channel) {
      var received = Data(firstBytes)
      if received.count < keyLength { received.append(try await channel.receive(exactly: keyLength - received.count)) }
      let ya = Data(received.prefix(keyLength))
      guard isUsable(publicKey: ya) else { throw Failure.badKey }
      if let budget, !budget.admitIncoming(from: channel.remoteAddress?.host ?? "") { throw Failure.busy }
      let (xb, yb) = keyPair()
      try await channel.send(yb + Data.random(count: Int.random(in: paddingSent)))
      let secret = modulus.power(ya, xb)

      let afterHash = try await synchronize(
        on: sha1(Data("req1".utf8), secret), channel: channel, initial: Data(received.dropFirst(keyLength)), window: requestWindow)
      var reader = Incoming(channel: channel, pending: afterHash)
      let proof = xor(try await reader.take(20), sha1(Data("req3".utf8), secret))
      guard let skey = lookup(proof) else { throw Failure.unknownTorrent }

      var decryptor = cipher("keyA", secret: secret, skey: skey)
      var encryptor = cipher("keyB", secret: secret, skey: skey)
      let constant = try await reader.take(8, deciphering: &decryptor)
      guard ConstantTime.equal(constant, verificationConstant) else { throw Failure.badConstant }
      let provide = CryptoMethods(rawValue: try await reader.take(4, deciphering: &decryptor).uint32BE(at: 0))
      let padC = Int(try await reader.take(2, deciphering: &decryptor).uint16BE(at: 0))
      guard padC <= maxPad else { throw Failure.tooLong }
      _ = try await reader.take(padC, deciphering: &decryptor)
      let iaLength = Int(try await reader.take(2, deciphering: &decryptor).uint16BE(at: 0))
      guard iaLength <= maxInitialPayload else { throw Failure.tooLong }
      let initialPayload = try await reader.take(iaLength, deciphering: &decryptor)

      let select: CryptoMethods
      if provide.contains(.rc4) {
        select = .rc4
      } else if provide.contains(.plaintext), allowPlaintext {
        select = .plaintext
      } else {
        throw Failure.noCommonMethod
      }
      var reply = verificationConstant
      reply.appendBE(select.rawValue)
      reply.appendBE(UInt16(0))  // len(PadD)
      try await channel.send(encryptor.process(reply))

      if select == .rc4 {
        return (PeerTransport(channel: channel, encryptor: encryptor, decryptor: decryptor, raw: reader.pending, plain: initialPayload), skey)
      }
      return (PeerTransport(channel: channel, raw: reader.pending, plain: initialPayload), skey)
    }
  }
}

/// Comparisons whose time depends only on the lengths, which aren't secret, and not on where the bytes differ.
enum ConstantTime {
  static func equal(_ a: Data, _ b: Data) -> Bool {
    guard a.count == b.count else { return false }
    var difference: UInt8 = 0
    for (x, y) in zip(a, b) { difference |= x ^ y }
    return difference == 0
  }
}
