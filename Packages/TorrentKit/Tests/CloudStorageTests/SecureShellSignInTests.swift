#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation
import Network
import Synchronization
import Testing
@testable import CloudStorage

/// Swirl's own SSH client signing in to a server played in the test: keyboard-interactive questions over several rounds,
/// a key and then a code (partial success), keys in a device's hardware, user certificates, host certificates from a trusted
/// authority, and connections through a server in between (direct-tcpip), each server's key checked on its own.
@Suite("Secure shell sign-in", .timeLimit(.minutes(2))) struct SecureShellSignInTests {
  struct Round: Sendable {
    let prompt: String
    let isShown: Bool
    let answer: String
  }

  struct Script: Sendable {
    /// What it wants, one after the other, as OpenSSH's AuthenticationMethods: all but the last are partial success.
    var methods = ["password"]
    var password = "pw"
    /// Keys it takes, bare, and the authority whose user certificates it takes for the user "swirl".
    var keys: [Data] = []
    var userAuthority: Data?
    /// Rounds of keyboard-interactive questions, each with the answers it wants.
    var rounds: [[Round]] = []
    /// Shown instead of its bare key.
    var hostCertificate: Data?
    /// Lets channels through to servers on this Mac's loopback interface.
    var forwards = false
  }

  /// What the server saw.
  final class Record: Sendable {
    private let state = Mutex<(tries: [String], connections: Int, forwarded: [UInt16])>(([], 0, []))
    var tries: [String] { state.withLock { $0.tries } }
    var connections: Int { state.withLock { $0.connections } }
    var forwarded: [UInt16] { state.withLock { $0.forwarded } }
    func tried(_ method: String) { state.withLock { $0.tries.append(method) } }
    func connected() { state.withLock { $0.connections += 1 } }
    func forwarded(to port: UInt16) { state.withLock { $0.forwarded.append(port) } }
  }

  /// One connection's packets, from the server's side. Data from a server behind it is sent meanwhile, so what's sent is
  /// sealed in order under a lock and leaves through one queue. Only the task that serves reads.
  private final class Wire: @unchecked Sendable {
    let link: CloudFuzz.Link
    var buffer = Data()
    var receiving = PacketCipher.none
    var got: UInt32 = 0
    var session = Data()
    var isStrict = false
    private struct Out {
      var cipher = PacketCipher.none
      var sent: UInt32 = 0
    }
    private let out = Mutex(Out())
    private let queue: AsyncStream<Data>.Continuation
    private let sender: Task<Void, Never>

    init(_ link: CloudFuzz.Link) {
      self.link = link
      let (packets, queue) = AsyncStream<Data>.makeStream()
      self.queue = queue
      sender = Task { for await packet in packets { await link.send(packet) } }
    }

    deinit {
      queue.finish()
      sender.cancel()
    }

    /// Waits until everything queued has gone.
    func flush() async {
      queue.finish()
      await sender.value
    }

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

    func send(_ payload: Data) throws {
      try out.withLock { out in
        let packet = try out.cipher.seal(payload, sequence: out.sent)
        out.sent &+= 1
        queue.yield(packet)
      }
    }

    /// The keys for what's sent after the last packet so far.
    func sendingKeys(_ cipher: PacketCipher) {
      let isStrict = isStrict
      out.withLock { out in
        out.cipher = cipher
        if isStrict { out.sent = 0 }
      }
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
  static func publicBlob(_ key: P256.Signing.PrivateKey) -> Data {
    blob([Data("ecdsa-sha2-nistp256".utf8), Data("nistp256".utf8), key.publicKey.x963Representation])
  }

  /// An OpenSSH certificate for a key, signed by an Ed25519 authority.
  static func certificate(
    type: String, key: [Data], kind: UInt32, principals: [String], after: UInt64 = 0, before: UInt64 = .max, critical: [String] = [],
    by authority: Curve25519.Signing.PrivateKey
  ) throws -> Data {
    var writer = SSHWriter()
    writer.string(type)
    writer.string(Data((0..<32).map { _ in UInt8.random(in: 0...255) }))
    for part in key { writer.string(part) }
    for number in [0, 7] as [UInt32] { writer.integer(number) }
    writer.integer(kind)
    writer.string("test certificate")
    writer.string(blob(principals.map { Data($0.utf8) }))
    for time in [after, before] {
      writer.integer(UInt32(time >> 32))
      writer.integer(UInt32(truncatingIfNeeded: time))
    }
    writer.string(blob(critical.flatMap { [Data($0.utf8), blob([Data("value".utf8)])] }))
    writer.string(Data())
    writer.string(Data())
    writer.string(publicBlob(authority))
    writer.string(blob([Data("ssh-ed25519".utf8), try authority.signature(for: writer.data)]))
    return writer.data
  }

  static func hostCertificate(_ key: Curve25519.Signing.PrivateKey, for names: [String], by authority: Curve25519.Signing.PrivateKey, before: UInt64 = .max) throws -> Data {
    try certificate(type: "ssh-ed25519-cert-v01@openssh.com", key: [key.publicKey.rawRepresentation], kind: 2, principals: names, before: before, by: authority)
  }

  static func userCertificate(_ key: P256.Signing.PrivateKey, by authority: Curve25519.Signing.PrivateKey, before: UInt64 = .max) throws -> String {
    let blob = try certificate(
      type: "ecdsa-sha2-nistp256-cert-v01@openssh.com", key: [Data("nistp256".utf8), key.publicKey.x963Representation], kind: 1, principals: ["swirl"],
      before: before, by: authority)
    return "ecdsa-sha2-nistp256-cert-v01@openssh.com \(blob.base64EncodedString()) swirl@test"
  }

  /// The server, which takes connections and plays `script` on each.
  final class Played: Sendable {
    let key: Curve25519.Signing.PrivateKey
    let record: Record
    let port: UInt16
    private let loopback: CloudFuzz.Loopback
    private let task: Task<Void, Never>

    init?(_ script: Script, key: Curve25519.Signing.PrivateKey = .init()) async {
      guard let loopback = await CloudFuzz.Loopback.open() else { return nil }
      let record = Record()
      self.key = key
      self.record = record
      self.loopback = loopback
      port = loopback.port
      task = Task {
        await withTaskGroup(of: Void.self) { group in
          for _ in 0..<8 {
            guard let link = await loopback.accept(within: .seconds(20)) else { break }
            record.connected()
            group.addTask {
              let wire = Wire(link)
              try? await SecureShellSignInTests.serve(wire, script, key, record)
              // What's queued still goes, such as a refusal, before the connection ends.
              await wire.flush()
              link.close()
            }
          }
        }
      }
    }

    var line: String { KnownKeys.line(SecureShellSignInTests.publicBlob(key), host: "127.0.0.1", port: port) }

    func account(knowing hostKey: String?, _ values: [CloudField: String] = [:]) -> CloudAccount {
      let base: [CloudField: String] = [.host: "127.0.0.1", .port: "\(port)", .username: "swirl", .password: "pw"]
      return CloudAccount(provider: .sftp, name: "", values: base.merging(values) { $1 }, hostKey: hostKey)
    }

    func stop() {
      task.cancel()
      loopback.close()
    }
  }

  // MARK: The server's side

  private static func serve(_ wire: Wire, _ script: Script, _ key: Curve25519.Signing.PrivateKey, _ record: Record) async throws {
    let version = "SSH-2.0-Played"
    await wire.link.send(version + "\r\n")
    let client = try await wire.line()
    try await exchange(wire, script, key, versions: (client, version), theirs: nil)
    func next(_ kind: UInt8) async throws -> Data {
      while true {
        let payload = try await wire.receive()
        if payload[0] == kind { return payload }
        if payload[0] == 20 { try await exchange(wire, script, key, versions: (client, version), theirs: payload) }
      }
    }
    _ = try await next(5)
    try wire.send(Data([6]) + blob([Data("ssh-userauth".utf8)]))
    try await signIn(wire, script, record, next)
    var reader = SSHReader(Data(try await next(90).dropFirst()))
    let type = try reader.text(), channel = try reader.integer()
    _ = try reader.integer()
    _ = try reader.integer()
    var confirmation = SSHWriter(91)
    for value in [channel, 0, 1 << 20, 32_768] as [UInt32] { confirmation.integer(value) }
    if type == "direct-tcpip" {
      let host = try reader.text(), port = UInt16(truncatingIfNeeded: try reader.integer())
      guard script.forwards, host == "127.0.0.1", let link = await connect(port) else {
        var refusal = SSHWriter(92)
        refusal.integer(channel)
        refusal.integer(1)
        refusal.string("")
        refusal.string("")
        return try wire.send(refusal.data)
      }
      record.forwarded(to: port)
      defer { link.close() }
      try wire.send(confirmation.data)
      // What the server behind sends goes on to the client in pieces it takes, while the client's goes the other way.
      let pump = Task {
        while let data = await link.receive() {
          for start in stride(from: 0, to: data.count, by: 16_384) {
            var message = SSHWriter(94)
            message.integer(channel)
            message.string(data[(data.startIndex + start)..<min(data.startIndex + start + 16_384, data.endIndex)])
            try wire.send(message.data)
          }
        }
      }
      defer { pump.cancel() }
      while true {
        let payload = try await wire.receive()
        switch payload[0] {
        case 94:
          var reader = SSHReader(Data(payload.dropFirst(5)))
          let data = try reader.string()
          await link.send(data)
          var room = SSHWriter(93)
          room.integer(channel)
          room.integer(UInt32(data.count))
          try wire.send(room.data)
        case 20: try await exchange(wire, script, key, versions: (client, version), theirs: payload)
        case 97: return
        default: continue
        }
      }
    }
    try wire.send(confirmation.data)
    _ = try await next(98)
    var success = SSHWriter(99)
    success.integer(channel)
    try wire.send(success.data)
    // Data comes back as it went.
    while true {
      let payload = try await wire.receive()
      guard payload[0] == 94 else { continue }
      var reader = SSHReader(Data(payload.dropFirst(5)))
      let data = try reader.string()
      var echo = SSHWriter(94)
      echo.integer(channel)
      echo.string(data)
      try wire.send(echo.data)
      var room = SSHWriter(93)
      room.integer(channel)
      room.integer(UInt32(data.count))
      try wire.send(room.data)
    }
  }

  private static func connect(_ port: UInt16) async -> CloudFuzz.Link? {
    guard let port = NWEndpoint.Port(rawValue: port) else { return nil }
    return await CloudFuzz.Link.start(NWConnection(host: .ipv4(.loopback), port: port, using: .tcp))
  }

  /// The methods of `script.methods`, one after the other, as sshd does with AuthenticationMethods.
  private static func signIn(_ wire: Wire, _ script: Script, _ record: Record, _ next: (UInt8) async throws -> Data) async throws {
    var stage = 0
    func failure(partial: Bool) throws {
      var writer = SSHWriter(51)
      writer.names([script.methods[stage]])
      writer.flag(partial)
      try wire.send(writer.data)
    }
    while true {
      let request = try await next(50)
      var reader = SSHReader(Data(request.dropFirst()))
      let user = try reader.text()
      _ = try reader.text()
      let method = try reader.text()
      var isRight = false
      switch method {
      case "password":
        _ = try reader.byte()
        isRight = try reader.text() == script.password
      case "publickey":
        let isSigned = try reader.byte() != 0, algorithm = try reader.text(), key = try reader.string()
        let bare = acceptable(key, user: user, script)
        guard isSigned else {
          record.tried("query")
          guard bare != nil else {
            try failure(partial: false)
            continue
          }
          try wire.send(Data([60]) + blob([Data(algorithm.utf8), key]))
          continue
        }
        let signature = try reader.string()
        let signed = blob([wire.session]) + Data(request.prefix(request.count - 4 - signature.count))
        let plain = SSHCertificate.plain(algorithm) ?? algorithm
        isRight = try bare.map { try SSHHostKey.verify($0, signature: signature, of: signed, using: plain) } ?? false
      case "keyboard-interactive":
        isRight = true
        for round in script.rounds + [[]] {
          var question = SSHWriter(60)
          question.string("Played")
          question.string(round.isEmpty ? "" : "Answer, please.")
          question.string("")
          question.integer(UInt32(round.count))
          for prompt in round {
            question.string(prompt.prompt)
            question.flag(prompt.isShown)
          }
          try wire.send(question.data)
          var answer = SSHReader(Data(try await next(61).dropFirst()))
          let count = try answer.integer()
          let answers = try (0..<count).map { _ in try answer.text() }
          if answers != round.map(\.answer) { isRight = false }
          if !isRight { break }
        }
      default: break
      }
      record.tried(method)
      guard isRight, method == script.methods[stage] else {
        try failure(partial: false)
        continue
      }
      stage += 1
      guard stage < script.methods.count else { return try wire.send(Data([52])) }
      try failure(partial: true)
    }
  }

  /// The bare key that signs for `key`: one of the script's, or the key in a user certificate of its authority for this user.
  private static func acceptable(_ key: Data, user: String, _ script: Script) -> Data? {
    if script.keys.contains(key) { return key }
    guard let authority = script.userAuthority, let certificate = try? SSHCertificate(key), certificate.kind == .user, certificate.authority == authority,
      certificate.isSigned, certificate.isValid(), certificate.principals.contains(user)
    else { return nil }
    return certificate.publicKey
  }

  /// curve25519-sha256 from the server's side, strict where the client is, with its key or its certificate.
  private static func exchange(_ wire: Wire, _ script: Script, _ key: Curve25519.Signing.PrivateKey, versions: (String, String), theirs: Data?) async throws {
    let isFirst = wire.session.isEmpty
    var offer = SSHWriter(20)
    offer.data += Data(repeating: 0xCD, count: 16)
    let cipher = "aes256-gcm@openssh.com", hostKeyType = script.hostCertificate == nil ? "ssh-ed25519" : "ssh-ed25519-cert-v01@openssh.com"
    for list in [["curve25519-sha256"] + (isFirst ? ["kex-strict-s-v00@openssh.com"] : []), [hostKeyType], [cipher], [cipher], ["hmac-sha2-256"], ["hmac-sha2-256"], ["none"], ["none"], [], []] {
      offer.names(list)
    }
    offer.flag(false)
    offer.integer(0)
    try wire.send(offer.data)
    let clients = if let theirs { theirs } else { try await wire.receive() }
    let (lists, _) = try SSHAlgorithms.lists(of: clients)
    guard lists[1].contains(hostKeyType) else { throw CloudError.noEncryption }
    if isFirst { wire.isStrict = lists[0].contains("kex-strict-c-v00@openssh.com") }
    var reader = SSHReader(Data(try await wire.receive().dropFirst()))
    let theirShare = try reader.string()
    let ephemeral = try SSHKeyAgreement("curve25519-sha256"), secret = try ephemeral.secret(theirShare)
    let hostKey = script.hostCertificate ?? publicBlob(key)
    let transcript = SSHKeyAgreement.transcript(
      client: versions.0, server: versions.1, clientOffer: clients, serverOffer: offer.data, hostKey: hostKey, clientShare: theirShare,
      serverShare: ephemeral.sent, secret: secret)
    let hash = Data(SHA256.hash(data: transcript))
    if isFirst { wire.session = hash }
    let session = wire.session
    var reply = SSHWriter(31)
    reply.string(hostKey)
    reply.string(ephemeral.sent)
    reply.string(blob([Data("ssh-ed25519".utf8), try key.signature(for: hash)]))
    try wire.send(reply.data)
    func make(_ letter: Character, _ count: Int) -> Data {
      var key = Data(SHA256.hash(data: secret + hash + Data(String(letter).utf8) + session))
      while key.count < count { key += Data(SHA256.hash(data: secret + hash + key)) }
      return Data(key.prefix(count))
    }
    try wire.send(Data([21]))
    wire.sendingKeys(PacketCipher(cipher, mac: "", key: make("D", 32), nonce: make("B", 16), macKey: Data()))
    guard try await wire.receive() == Data([21]) else { throw CloudError.busy }
    wire.receiving = PacketCipher(cipher, mac: "", key: make("C", 32), nonce: make("A", 16), macKey: Data())
    if wire.isStrict { wire.got = 0 }
  }

  // MARK: Tests

  private func connect(
    _ account: CloudAccount, answering: (@Sendable (ShellQuestions.Question) async -> [String]?)? = nil, signer: DeviceKeySigner = .shared,
    limits: SecureShell.Limits = .init()
  ) async -> Result<any SFTPTransport, CloudError> {
    let questions = answering.map { ShellQuestions(answering: $0) } ?? ShellQuestions()
    do {
      let transport = try await SecureShell.$limits.withValue(limits) {
        try await SecureShell.$questions.withValue(questions) { try await SecureShell.$signer.withValue(signer) { try await SecureShell.start(account) } }
      }
      return .success(transport)
    } catch {
      return .failure(error as? CloudError ?? .offline)
    }
  }

  /// Data goes there and back through the connection.
  private func echoes(_ transport: any SFTPTransport, count: Int = 300_000) async -> Bool {
    let data = Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 7) })
    let echoed: Data = await withCheckedContinuation { continuation in
      Thread.detachNewThread {
        Thread.detachNewThread { try? transport.write(data) }
        var echoed = Data()
        while echoed.count < data.count, let part = transport.read(upTo: 65_536) { echoed += part }
        continuation.resume(returning: echoed)
      }
    }
    return echoed == data
  }

  /// Two rounds of questions, a hidden one and a shown one, which the person answers. The server's words reach them cleaned.
  @Test func asksThePersonOverSeveralRounds() async throws {
    var script = Script()
    script.methods = ["keyboard-interactive"]
    script.rounds = [[Round(prompt: "Verification code:\u{1B}[2J", isShown: false, answer: "123456")], [Round(prompt: "Favourite colour:", isShown: true, answer: "blue")]]
    let played = try #require(await Played(script))
    defer { played.stop() }
    // A class holds them: a Mutex can't be captured by a closure that outlives the call.
    let asked = Guarded<[ShellQuestions.Question]>([])
    let result = await connect(played.account(knowing: played.line, [.password: ""])) { question in
      asked.withLock { $0.append(question) }
      return question.prompts.map { $0.isShown ? "blue" : "123456" }
    }
    let transport = try result.get()
    defer { transport.stop() }
    let questions = asked.withLock { $0 }
    #expect(questions.count == 2)
    #expect(questions.first?.server == "127.0.0.1")
    #expect(questions.first?.prompts == [ShellQuestions.Prompt(text: "Verification code:[2J", isShown: false)])
    #expect(questions.last?.prompts.first?.isShown == true)
    #expect(await echoes(transport))
  }

  /// A key first, then a code, as AuthenticationMethods publickey,keyboard-interactive asks: the key's success is partial.
  @Test func signsInWithAKeyAndThenACode() async throws {
    let user = P256.Signing.PrivateKey()
    var script = Script()
    script.methods = ["publickey", "keyboard-interactive"]
    script.keys = [Self.publicBlob(user)]
    script.rounds = [[Round(prompt: "One-time code:", isShown: false, answer: "424242")]]
    let played = try #require(await Played(script))
    defer { played.stop() }
    let result = await connect(played.account(knowing: played.line, [.password: "", .privateKey: user.pemRepresentation])) { _ in ["424242"] }
    try result.get().stop()
    #expect(played.record.tries.suffix(2) == ["publickey", "keyboard-interactive"])
  }

  /// A server that only asks for the password, in its own words, gets the saved one without asking the person.
  @Test func answersAPasswordPromptItself() async throws {
    var script = Script()
    script.methods = ["keyboard-interactive"]
    script.rounds = [[Round(prompt: "Passwort für swirl:", isShown: false, answer: "pw")]]
    let played = try #require(await Played(script))
    defer { played.stop() }
    let isAsked = Flag()
    let result = await connect(played.account(knowing: played.line)) { _ in
      isAsked.set()
      return nil
    }
    try result.get().stop()
    #expect(!isAsked.isSet)
  }

  /// Nobody answering in time, the person declining, and nobody there to ask end signing in, with what the server didn't get.
  @Test func endsWhenNobodyAnswers() async throws {
    var script = Script()
    script.methods = ["keyboard-interactive"]
    script.rounds = [[Round(prompt: "Verification code:", isShown: false, answer: "123456")]]
    let played = try #require(await Played(script))
    defer { played.stop() }
    let account = played.account(knowing: played.line)
    await #expect(throws: CloudError.questionUnanswered) { try await connect(account) { _ in nil }.get() }
    // An app that shows questions, but nobody who answers them.
    let questions = ShellQuestions()
    questions.onChange {}
    var limits = SecureShell.Limits()
    limits.questionTime = .milliseconds(300)
    let waited = await SecureShell.$questions.withValue(questions) {
      await SecureShell.$limits.withValue(limits) { () async -> CloudError? in
        do {
          try await SecureShell.start(account).stop()
          return nil
        } catch { return error as? CloudError }
      }
    }
    #expect(waited == .questionUnanswered)
    #expect(questions.waiting.isEmpty)
    // Without an app, the saved password is all there is, once, and it isn't the code.
    await #expect(throws: CloudError.questionUnanswered) { try await connect(account).get() }
  }

  /// A key in a device's hardware, as Android's Keystore signs: DER from Kotlin, asked for only after the server said it
  /// takes the key.
  @Test func signsWithADeviceKey() async throws {
    let hardware = P256.Signing.PrivateKey()
    let device = try DeviceKey(alias: "swirl.ssh.\(UUID())", publicKey: hardware.publicKey.derRepresentation, isStrongBox: true, protection: .presence, comment: "phone")
    #expect(device.publicKey == Self.publicBlob(hardware))
    #expect(device.line.hasPrefix("ecdsa-sha2-nistp256 ") && device.line.hasSuffix(" phone"))
    var script = Script()
    script.methods = ["publickey"]
    script.keys = [device.publicKey]
    let played = try #require(await Played(script))
    defer { played.stop() }
    var account = played.account(knowing: played.line, [.password: ""])
    account.ssh = SSHOptions(deviceKey: device)
    let signs = DeviceKeySigner { request in
      #expect(request.asks)
      return try? hardware.signature(for: request.data).derRepresentation
    }
    try await connect(account, signer: signs).get().stop()
    #expect(played.record.tries.contains("query"))
    // One that isn't confirmed doesn't sign.
    let refuses = DeviceKeySigner { _ in nil }
    await #expect(throws: CloudError.deviceKeyLocked) { try await connect(account, signer: refuses).get() }
    // Nor one that answers with another key's signature.
    let other = P256.Signing.PrivateKey()
    let wrong = DeviceKeySigner { request in try? other.signature(for: request.data).derRepresentation }
    await #expect(throws: CloudError.deviceKeyLocked) { try await connect(account, signer: wrong).get() }
  }

  /// A user certificate is offered first, and is what the server takes. One that isn't valid now is said so.
  @Test func signsInWithACertificate() async throws {
    let authority = Curve25519.Signing.PrivateKey(), user = P256.Signing.PrivateKey()
    var script = Script()
    script.methods = ["publickey"]
    script.userAuthority = Self.publicBlob(authority)
    let played = try #require(await Played(script))
    defer { played.stop() }
    var account = played.account(knowing: played.line, [.password: "", .privateKey: user.pemRepresentation])
    account.ssh = SSHOptions(certificate: try Self.userCertificate(user, by: authority))
    try await connect(account).get().stop()
    account.ssh = SSHOptions(certificate: try Self.userCertificate(user, by: authority, before: 1_000))
    await #expect(throws: CloudError.certificateExpired) { try await connect(account).get() }
    // A certificate for another key is a mistake to point out.
    account.ssh = SSHOptions(certificate: try Self.userCertificate(P256.Signing.PrivateKey(), by: authority))
    await #expect(throws: CloudError.invalidCertificate) { try await connect(account).get() }
  }

  /// A host certificate from an authority the person trusts proves the server without a saved key, and only for its name.
  @Test func trustsHostCertificatesOfAnAuthority() async throws {
    let authority = Curve25519.Signing.PrivateKey(), key = Curve25519.Signing.PrivateKey()
    let line = "ssh-ed25519 \(Self.publicBlob(authority).base64EncodedString()) ca@test"
    for (names, before, isTrusted) in [(["127.0.0.1"], UInt64.max, true), (["other.example"], .max, false), (["127.0.0.1"], 1_000, false), ([], .max, false)] {
      var script = Script()
      script.hostCertificate = try Self.hostCertificate(key, for: names, by: authority, before: before)
      let played = try #require(await Played(script, key: key))
      defer { played.stop() }
      var account = played.account(knowing: nil)
      account.ssh = SSHOptions(authorities: [line])
      let result = await connect(account)
      if isTrusted {
        try result.get().stop()
        try await SecureShell.certify(account)
      } else {
        #expect(throws: CloudError.untrustedHostCertificate("127.0.0.1")) { try result.get() }
      }
      // An authority for other names isn't asked about at all: only certificates would do here, so nothing is agreed on.
      account.ssh = SSHOptions(authorities: ["@cert-authority *.example.com \(line)"])
      let unrelated = await connect(account)
      #expect(throws: CloudError.noEncryption) { try unrelated.get() }
    }
  }

  /// Through a server in between: its key is checked against its own, then the server's through it, end to end.
  @Test func connectsThroughAnotherServer() async throws {
    let target = try #require(await Played(Script()))
    defer { target.stop() }
    var script = Script()
    script.forwards = true
    script.password = "jump"
    let jump = try #require(await Played(script))
    defer { jump.stop() }
    var account = target.account(knowing: target.line)
    account.ssh = SSHOptions(jumpHost: jump.account(knowing: jump.line, [.password: "jump"]))
    let transport = try await connect(account).get()
    defer { transport.stop() }
    #expect(await echoes(transport))
    #expect(jump.record.forwarded == [target.port])
    #expect(transport.hostKey() == target.line)

    // A server in between whose key nobody said yes to gets nothing about the person, and the server behind it nothing at all.
    let unknown = try #require(await Played(script))
    defer { unknown.stop() }
    let other = try #require(await Played(Script()))
    defer { other.stop() }
    var through = other.account(knowing: other.line)
    through.ssh = SSHOptions(jumpHost: unknown.account(knowing: nil, [.password: "jump"]))
    let fingerprint = ServerKey(host: "127.0.0.1", line: unknown.line).fingerprint
    await #expect(throws: CloudError.unknownServer(host: "127.0.0.1", fingerprint: fingerprint)) { try await connect(through).get() }
    #expect(unknown.record.tries.isEmpty)
    #expect(other.record.connections == 0)

    // The server behind proves its own key: one that isn't saved for it is refused, though the one in between is known.
    through.ssh = SSHOptions(jumpHost: unknown.account(knowing: unknown.line, [.password: "jump"]))
    through.hostKey = target.line
    let changed = ServerKey(host: "127.0.0.1", line: other.line).fingerprint
    await #expect(throws: CloudError.serverKeyChanged(host: "127.0.0.1", fingerprint: changed)) { try await connect(through).get() }
  }

  /// A server in between that doesn't forward says so, with both names.
  @Test func saysWhenTheServerInBetweenRefuses() async throws {
    let target = try #require(await Played(Script()))
    defer { target.stop() }
    let jump = try #require(await Played(Script()))
    defer { jump.stop() }
    var account = target.account(knowing: target.line)
    account.ssh = SSHOptions(jumpHost: jump.account(knowing: jump.line))
    await #expect(throws: CloudError.jumpRefused(host: "127.0.0.1", target: "127.0.0.1")) { try await connect(account).get() }
  }

  /// Saying yes to the server in between, then to the server behind it: the first yes counts while the second waits.
  @Test func confirmsBothServersOneAfterTheOther() async throws {
    let target = try #require(await Played(Script()))
    defer { target.stop() }
    var script = Script()
    script.forwards = true
    let jump = try #require(await Played(script))
    defer { jump.stop() }
    var account = target.account(knowing: nil)
    account.ssh = SSHOptions(jumpHost: jump.account(knowing: nil))
    let jumpPrint = ServerKey(host: "127.0.0.1", line: jump.line).fingerprint, targetPrint = ServerKey(host: "127.0.0.1", line: target.line).fingerprint
    await #expect(throws: CloudError.unknownServer(host: "127.0.0.1", fingerprint: jumpPrint)) { _ = try await account.confirmingServers(nil, saved: nil) }
    await #expect(throws: CloudError.unknownServer(host: "127.0.0.1", fingerprint: targetPrint)) { _ = try await account.confirmingServers(jumpPrint, saved: nil) }
    let confirmed = try await account.confirmingServers(targetPrint, saved: nil)
    #expect(confirmed.ssh?.jumpHost?.hostKey == jump.line)
    #expect(confirmed.hostKey == target.line)
  }
}
