#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation
import Synchronization
import Testing
@testable import CloudStorage

/// Swirl's own SSH client against a server played in the test, which does at each step what the test asks: goes away,
/// sends something extra before its offer as the Terrapin attack does, offers only some ciphers, sends a huge packet,
/// announces keys and proves them rightly or wrongly, and answers new key exchanges while data goes both ways. The real
/// OpenSSH server is in SecureShellTests.
@Suite("Secure shell protocol", .timeLimit(.minutes(2))) struct SecureShellProtocolTests {
  enum Step: Int, CaseIterable, Sendable { case greeting, offer, reply, newKeys, service, signIn, channel }

  struct Script: Sendable {
    var isStrict = true
    /// An ignored message before the server's offer.
    var sendsEarly = false
    var ciphers = ["aes256-gcm@openssh.com"]
    var stopsAfter: Step?
    /// Keys it announces after signing in, besides its own.
    var announces: [Curve25519.Signing.PrivateKey] = []
    var provesWrongly = false
    /// A packet of this length instead of the answer to the subsystem.
    var hugePacket: Int?
    /// An ignored message of this many bytes before that answer.
    var largeIgnore: Int?
  }

  /// What the server saw.
  final class Record: Sendable {
    private let state = Mutex<(cipher: String?, rekeys: Int, afterKeys: [UInt8])>((nil, 0, []))
    var cipher: String? { state.withLock { $0.cipher } }
    var rekeys: Int { state.withLock { $0.rekeys } }
    /// The kinds of the messages that came after the first keys.
    var afterKeys: [UInt8] { state.withLock { $0.afterKeys } }
    func chose(_ cipher: String) { state.withLock { $0.cipher = cipher } }
    func rekeyed() { state.withLock { $0.rekeys += 1 } }
    func saw(_ kind: UInt8) { state.withLock { $0.afterKeys.append(kind) } }
  }

  private struct Stopped: Error {}

  /// One connection's packets, from the server's side.
  private final class Wire {
    let link: CloudFuzz.Link
    var buffer = Data()
    var sending = PacketCipher.none, receiving = PacketCipher.none
    var sent: UInt32 = 0, got: UInt32 = 0
    /// What the first exchange decided, and both sides' versions.
    var session = Data()
    var isStrict = false
    var versions = (client: "", server: "")
    var channel: UInt32 = 0

    init(_ link: CloudFuzz.Link) { self.link = link }

    func read(_ count: Int) async throws -> Data {
      while buffer.count < count {
        guard let more = await link.receive() else { throw CloudError.offline }
        buffer += more
      }
      defer { buffer = Data(buffer.dropFirst(count)) }
      return Data(buffer.prefix(count))
    }

    func line() async throws -> String {
      while true {
        if let end = buffer.firstIndex(of: 10) {
          defer { buffer = Data(buffer[(end + 1)...]) }
          return String(decoding: buffer[..<end], as: UTF8.self).trimmingCharacters(in: .newlines)
        }
        guard let more = await link.receive() else { throw CloudError.offline }
        buffer += more
      }
    }

    func send(_ payload: Data) async throws {
      let packet = try sending.seal(payload, sequence: sent)
      sent &+= 1
      await link.send(packet)
    }

    func receive() async throws -> Data {
      var cipher = receiving
      let payload = try await cipher.open(sequence: got) { try await self.read($0) }
      receiving = cipher
      got &+= 1
      return payload
    }
  }

  static func blob(_ parts: [Data]) -> Data {
    var writer = SSHWriter()
    for part in parts { writer.string(part) }
    return writer.data
  }

  static func publicBlob(_ key: Curve25519.Signing.PrivateKey) -> Data { blob([Data("ssh-ed25519".utf8), key.publicKey.rawRepresentation]) }

  /// The server, which takes one connection and plays `script` on it.
  final class Played: Sendable {
    let key: Curve25519.Signing.PrivateKey
    let record: Record
    let port: UInt16
    private let loopback: CloudFuzz.Loopback
    private let task: Task<Void, Never>

    init?(_ script: Script) async {
      guard let loopback = await CloudFuzz.Loopback.open() else { return nil }
      let key = Curve25519.Signing.PrivateKey(), record = Record()
      self.key = key
      self.record = record
      self.loopback = loopback
      port = loopback.port
      task = Task {
        guard let link = await loopback.accept(within: .seconds(10)) else { return }
        defer { link.close() }
        try? await SecureShellProtocolTests.serve(Wire(link), script, key, record)
      }
    }

    var line: String { KnownKeys.line(SecureShellProtocolTests.publicBlob(key), host: "127.0.0.1", port: port) }

    func account(knowing hostKey: String?) -> CloudAccount {
      CloudAccount(provider: .sftp, name: "", values: [.host: "127.0.0.1", .port: "\(port)", .username: "swirl", .password: "pw"], hostKey: hostKey)
    }

    func stop() {
      task.cancel()
      loopback.close()
    }
  }

  // MARK: The server's side

  private static func serve(_ wire: Wire, _ script: Script, _ key: Curve25519.Signing.PrivateKey, _ record: Record) async throws {
    func step(_ step: Step) throws { if script.stopsAfter == step { throw Stopped() } }
    let version = "SSH-2.0-Played"
    await wire.link.send(version + "\r\n")
    wire.versions = (try await wire.line(), version)
    try step(.greeting)
    if script.sendsEarly { try await wire.send(Data([2]) + blob([Data("early".utf8)])) }
    try await exchange(wire, script, key, record, theirs: nil, step: step)
    /// The next message of this kind. Requests on the way get their answers, and new keys are agreed on.
    func next(_ kind: UInt8) async throws -> Data {
      while true {
        let payload = try await wire.receive()
        record.saw(payload[0])
        if payload[0] == kind { return payload }
        try await answer(payload, wire, script, key, record, step: step)
      }
    }
    _ = try await next(5)
    try await wire.send(Data([7, 0, 0, 0, 1]) + blob([Data("server-sig-algs".utf8), Data("ssh-ed25519,rsa-sha2-512".utf8)]))
    try await wire.send(Data([6]) + blob([Data("ssh-userauth".utf8)]))
    try step(.service)
    // "none", then the password.
    _ = try await next(50)
    try await wire.send(Data([51]) + blob([Data("password".utf8)]) + Data([0]))
    let request = try await next(50)
    guard request.suffix(2) == Data("pw".utf8) else { return }
    try await wire.send(Data([52]))
    try step(.signIn)
    if !script.announces.isEmpty {
      try await wire.send(Data([80]) + blob([Data("hostkeys-00@openssh.com".utf8)]) + Data([0]) + blob(([key] + script.announces).map(publicBlob)))
    }
    var reader = SSHReader(Data(try await next(90).dropFirst()))
    _ = try reader.string()
    let channel = try reader.integer()
    wire.channel = channel
    var confirmation = SSHWriter(91)
    for value in [channel, 0, 1 << 20, 32_768] as [UInt32] { confirmation.integer(value) }
    try await wire.send(confirmation.data)
    try step(.channel)
    _ = try await next(98)
    if let size = script.largeIgnore { try await wire.send(Data([2]) + blob([Data(repeating: 1, count: size)])) }
    if let huge = script.hugePacket {
      await wire.link.send(withUnsafeBytes(of: UInt32(huge).bigEndian) { Data($0) } + Data(repeating: 0, count: 64))
      return
    }
    var success = SSHWriter(99)
    success.integer(channel)
    try await wire.send(success.data)
    // From now on: new keys when asked, proofs, keepalives, and data echoed back.
    while true { try await answer(try await wire.receive(), wire, script, key, record, step: step) }
  }

  private static func answer(
    _ payload: Data, _ wire: Wire, _ script: Script, _ key: Curve25519.Signing.PrivateKey, _ record: Record, step: (Step) throws -> Void
  ) async throws {
    switch payload[0] {
    case 20:
      try await exchange(wire, script, key, record, theirs: payload, step: step)
      record.rekeyed()
    case 80:
      var reader = SSHReader(Data(payload.dropFirst()))
      guard try reader.text() == "hostkeys-prove-00@openssh.com" else {
        if try reader.byte() != 0 { try await wire.send(Data([82])) }
        return
      }
      _ = try reader.byte()
      var signatures = SSHWriter(81)
      while !reader.isAtEnd {
        let asked = try reader.string()
        guard let signer = ([key] + script.announces).first(where: { publicBlob($0) == asked }) else { continue }
        let signed = blob([Data("hostkeys-prove-00@openssh.com".utf8), script.provesWrongly ? Data(wire.session.reversed()) : wire.session, asked])
        signatures.string(blob([Data("ssh-ed25519".utf8), try signer.signature(for: signed)]))
      }
      try await wire.send(signatures.data)
    case 94:
      var reader = SSHReader(Data(payload.dropFirst(5)))
      let data = try reader.string()
      var echo = SSHWriter(94)
      echo.integer(wire.channel)
      echo.string(data)
      try await wire.send(echo.data)
      var room = SSHWriter(93)
      room.integer(wire.channel)
      room.integer(UInt32(data.count))
      try await wire.send(room.data)
    default: return
    }
  }

  /// curve25519-sha256 from the server's side, with RFC 4253's keys for each direction. Whether it's strict is decided in the first.
  private static func exchange(
    _ wire: Wire, _ script: Script, _ key: Curve25519.Signing.PrivateKey, _ record: Record, theirs: Data?, step: (Step) throws -> Void
  ) async throws {
    let isFirst = wire.session.isEmpty
    var offer = SSHWriter(20)
    offer.data += Data(repeating: 0xAB, count: 16)
    let macs = ["hmac-sha2-256-etm@openssh.com", "hmac-sha2-256"]
    for list in [
      ["curve25519-sha256"] + (script.isStrict && isFirst ? ["kex-strict-s-v00@openssh.com"] : []), ["ssh-ed25519"], script.ciphers, script.ciphers, macs, macs,
      ["none"], ["none"], [], [],
    ] {
      offer.names(list)
    }
    offer.flag(false)
    offer.integer(0)
    try await wire.send(offer.data)
    if isFirst { try step(.offer) }
    let clients = if let theirs { theirs } else { try await wire.receive() }
    let (lists, _) = try SSHAlgorithms.lists(of: clients)
    if isFirst { wire.isStrict = script.isStrict && lists[0].contains("kex-strict-c-v00@openssh.com") }
    let cipher = try #require(lists[2].first(where: script.ciphers.contains)), back = try #require(lists[3].first(where: script.ciphers.contains))
    let mac = PacketCipher.isSealed(cipher) ? "" : try #require(lists[4].first(where: macs.contains))
    let backMAC = PacketCipher.isSealed(back) ? "" : try #require(lists[5].first(where: macs.contains))
    record.chose(cipher)
    var reader = SSHReader(Data(try await wire.receive().dropFirst()))
    let theirShare = try reader.string()
    let ephemeral = try SSHKeyAgreement("curve25519-sha256"), secret = try ephemeral.secret(theirShare)
    let hostKey = publicBlob(key)
    let transcript = SSHKeyAgreement.transcript(
      client: wire.versions.client, server: wire.versions.server, clientOffer: clients, serverOffer: offer.data, hostKey: hostKey, clientShare: theirShare,
      serverShare: ephemeral.sent, secret: secret)
    let hash = Data(SHA256.hash(data: transcript))
    if isFirst { wire.session = hash }
    let session = wire.session
    var reply = SSHWriter(31)
    reply.string(hostKey)
    reply.string(ephemeral.sent)
    reply.string(blob([Data("ssh-ed25519".utf8), try key.signature(for: hash)]))
    try await wire.send(reply.data)
    if isFirst { try step(.reply) }
    func make(_ letter: Character, _ count: Int) -> Data {
      var key = Data(SHA256.hash(data: secret + hash + Data(String(letter).utf8) + session))
      while key.count < count { key += Data(SHA256.hash(data: secret + hash + key)) }
      return Data(key.prefix(count))
    }
    try await wire.send(Data([21]))
    wire.sending = PacketCipher(cipher, mac: mac, key: make("D", PacketCipher.keySize(cipher)), nonce: make("B", 16), macKey: make("F", PacketCipher.macSize(mac)))
    if wire.isStrict { wire.sent = 0 }
    guard try await wire.receive() == Data([21]) else { throw CloudError.busy }
    wire.receiving = PacketCipher(back, mac: backMAC, key: make("C", PacketCipher.keySize(back)), nonce: make("A", 16), macKey: make("E", PacketCipher.macSize(backMAC)))
    if wire.isStrict { wire.got = 0 }
    if isFirst { try step(.newKeys) }
  }

  // MARK: Tests

  /// What connecting with `script` ends with, and the server that played it.
  private func connect(_ script: Script = Script(), knowing: Bool = true, limits: SecureShell.Limits = .init()) async throws -> (Result<any SFTPTransport, CloudError>, Played) {
    let played = try #require(await Played(script))
    let account = played.account(knowing: knowing ? played.line : nil)
    do {
      let transport = try await SecureShell.$limits.withValue(limits) { try await SecureShell.start(account) }
      return (.success(transport), played)
    } catch {
      return (.failure(error as? CloudError ?? .offline), played)
    }
  }

  @Test func connects() async throws {
    let (result, played) = try await connect()
    defer { played.stop() }
    let transport = try result.get()
    #expect(transport.hostKey() == played.line)
    #expect(played.record.cipher == "aes256-gcm@openssh.com")
    transport.stop()
  }

  /// Nothing about the person goes to a server nobody said yes to, or to one with another key.
  @Test func refusesServersWithoutTheirSavedKey() async throws {
    let (unknown, played) = try await connect(knowing: false)
    defer { played.stop() }
    let fingerprint = ServerKey(host: "127.0.0.1", line: played.line).fingerprint
    #expect(throws: CloudError.unknownServer(host: "127.0.0.1", fingerprint: fingerprint)) { try unknown.get() }
    #expect(played.record.afterKeys.isEmpty)
    let other = try #require(await Played(Script()))
    defer { other.stop() }
    do {
      _ = try await SecureShell.start(other.account(knowing: played.line))
      Issue.record("It connected to a server with another key")
    } catch {
      #expect(error as? CloudError == .serverKeyChanged(host: "127.0.0.1", fingerprint: ServerKey(host: "", line: other.line).fingerprint))
    }
    #expect(other.record.afterKeys.isEmpty)
  }

  /// Terrapin puts something in before the server's offer. A strict server never sends anything there, so that ends it.
  @Test func stopsWhatComesBeforeAStrictOffer() async throws {
    var script = Script()
    script.sendsEarly = true
    let (strict, played) = try await connect(script)
    defer { played.stop() }
    #expect(throws: CloudError.tampered) { try strict.get() }
    script.isStrict = false
    let (loose, other) = try await connect(script)
    defer { other.stop() }
    try loose.get().stop()
  }

  /// ChaCha20-Poly1305 only comes before AES-CTR where the server is strict, and AES-GCM before both.
  @Test(arguments: [
    (true, ["chacha20-poly1305@openssh.com", "aes256-ctr"], "chacha20-poly1305@openssh.com"), (false, ["chacha20-poly1305@openssh.com", "aes256-ctr"], "aes256-ctr"),
    (false, ["chacha20-poly1305@openssh.com"], "chacha20-poly1305@openssh.com"), (true, ["aes128-ctr", "chacha20-poly1305@openssh.com", "aes128-gcm@openssh.com"], "aes128-gcm@openssh.com"),
  ]) func choosesCiphers(_ isStrict: Bool, _ ciphers: [String], _ expected: String) async throws {
    var script = Script()
    script.isStrict = isStrict
    script.ciphers = ciphers
    let (result, played) = try await connect(script)
    defer { played.stop() }
    try result.get().stop()
    #expect(played.record.cipher == expected)
  }

  /// A server that goes away at any step ends the connection with that, not by waiting for the time limit.
  @Test(arguments: Step.allCases) func endsWhenTheServerGoesAway(_ step: Step) async throws {
    var script = Script()
    script.stopsAfter = step
    let (result, played) = try await connect(script)
    defer { played.stop() }
    guard case .failure(let error) = result else {
      Issue.record("It connected to a server that went away after \(step)")
      return
    }
    #expect(error != .timedOut)
  }

  /// A packet longer than 256 KB isn't read, and one just under it is.
  @Test func limitsPackets() async throws {
    var script = Script()
    script.hugePacket = PacketCipher.largest + 16
    let (huge, played) = try await connect(script)
    defer { played.stop() }
    #expect(throws: CloudError.tampered) { try huge.get() }
    script = Script()
    script.largeIgnore = PacketCipher.largest - 1_024
    let (large, other) = try await connect(script)
    defer { other.stop() }
    try large.get().stop()
  }

  /// Keys the server announces are kept once it proved them, and not if the proof is wrong.
  @Test(arguments: [false, true]) func keepsProvenKeys(_ provesWrongly: Bool) async throws {
    var script = Script()
    script.announces = [Curve25519.Signing.PrivateKey()]
    script.provesWrongly = provesWrongly
    let (result, played) = try await connect(script)
    defer { played.stop() }
    let transport = try result.get()
    defer { transport.stop() }
    let announced = Self.publicBlob(try #require(script.announces.first))
    var keys = KnownKeys(transport.hostKey())
    for _ in 0..<30 where !keys.contains(announced) {
      try await Task.sleep(for: .milliseconds(100))
      keys = KnownKeys(transport.hostKey())
    }
    #expect(keys.contains(announced) == !provesWrongly)
    #expect(keys.contains(Self.publicBlob(played.key)))
  }

  /// Swirl asks for new keys after so many bytes, while data goes both ways, and nothing is lost or out of order.
  @Test func asksForNewKeysWhileDataFlows() async throws {
    var limits = SecureShell.Limits()
    limits.rekeyBytes = 1 << 16
    let (result, played) = try await connect(limits: limits)
    defer { played.stop() }
    let transport = try result.get()
    defer { transport.stop() }
    // Piece after piece, each of them more than what new keys are asked for after: what waits for new keys goes at once then.
    let data = Data((0..<(1 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 31) }), step = 1 << 17
    for start in stride(from: 0, to: data.count, by: step) {
      let piece = data.subdata(in: start..<start + step)
      let echoed: Data = await withCheckedContinuation { continuation in
        Thread.detachNewThread {
          Thread.detachNewThread { try? transport.write(piece) }
          var echoed = Data()
          while echoed.count < piece.count, let part = transport.read(upTo: 65_536) { echoed += part }
          continuation.resume(returning: echoed)
        }
      }
      #expect(echoed == piece)
    }
    #expect(played.record.rekeys >= 4)
  }
}
