#if os(Android)
import Crypto
#else
import CryptoKit
#endif
import Foundation
import Network
import Synchronization

/// An SSH connection of the app's own, for systems without an SSH program: iOS and Android. It does what SFTP needs
/// and nothing else, with today's algorithms only. Where the server can, the key exchange is post-quantum.
final class SecureShell: SFTPTransport, @unchecked Sendable {
  private static let version = "SSH-2.0-Swirl"

  private let account: CloudAccount
  private let host: String
  private let port: UInt16
  private let link: NWConnection

  // Used while connecting, and then only by `receive`.
  private var received = Data()
  private var opening = PacketCipher.none
  private var openingSequence: UInt32 = 0
  private var serverVersion = ""
  private var session = Data()
  private var signatures: [String] = []
  private var isStrict = false
  private var knownKey: Data?

  /// Everything that sends goes through this lock, so packets are numbered in the order they leave.
  private struct Sending {
    var cipher = PacketCipher.none
    var sequence: UInt32 = 0
    /// While keys are being replaced, everything else waits.
    var held: [Data]?
  }
  private let sending = Mutex(Sending())

  /// What the SFTP client waits for on its own threads.
  private let condition = NSCondition()
  private var incoming: [Data] = []
  private var credit = 0
  private var largest = 32_768
  private var remote: UInt32 = 0
  private var isOver = false
  private var failure: CloudError?
  private var keyLine: String?
  private var receiving: Task<Void, Never>?
  private var unanswered = 0

  private static let window = 8 * 1_048_576

  static func start(_ account: CloudAccount) async throws -> any SFTPTransport { try await opened(account) { try await $0.connect() } }

  /// The key that a server shows, as a line in OpenSSH's list of known servers. It has proven that it's its own. Nobody signs in.
  static func key(of account: CloudAccount) async throws -> String {
    var account = account
    account.hostKey = nil
    let shell = try await opened(account) { try await $0.greet() }
    defer { shell.stop() }
    guard let line = shell.hostKey() else { throw CloudError.noFileAccess }
    return line
  }

  private static func opened(_ account: CloudAccount, _ connect: @escaping @Sendable (SecureShell) async throws -> Void) async throws -> SecureShell {
    let shell = try SecureShell(account)
    let limit = Task {
      guard (try? await Task.sleep(for: .seconds(40))) != nil else { return }
      shell.end(.timedOut)
    }
    defer { limit.cancel() }
    do {
      try await withTaskCancellationHandler { try await connect(shell) } onCancel: { shell.stop() }
      return shell
    } catch {
      shell.end(error as? CloudError ?? .offline)
      try Task.checkCancellation()
      throw shell.problem()
    }
  }

  private init(_ account: CloudAccount) throws {
    let text = account[.host], url = text.contains("://") ? URL(string: text) : nil
    host = url?.host() ?? text.split(separator: "/").first.map(String.init) ?? text
    guard !host.isEmpty, !host.contains(where: \.isWhitespace) else { throw CloudError.hostNotFound(host) }
    self.account = account
    port = UInt16(account[.port]) ?? url?.port.flatMap { UInt16(exactly: $0) } ?? 22
    let options = NWProtocolTCP.Options()
    options.noDelay = true
    options.connectionTimeout = 20
    link = NWConnection(host: .init(host), port: .init(rawValue: port)!, using: NWParameters(tls: nil, tcp: options))
    // The last two words of a line in OpenSSH's list of known servers.
    knownKey = account.hostKey.flatMap { $0.split(separator: " ").last }.flatMap { Data(base64Encoded: String($0)) }
  }

  // MARK: Connecting

  /// Agrees on keys with the server, which shows its own.
  private func greet() async throws {
    try await open()
    try await write(Data((Self.version + "\r\n").utf8))
    // Servers may say something else first.
    var lines = 0
    repeat {
      serverVersion = try await line()
      lines += 1
    } while !serverVersion.hasPrefix("SSH-") && lines < 50
    guard serverVersion.hasPrefix("SSH-2.0-") || serverVersion.hasPrefix("SSH-1.99-") else { throw CloudError.noFileAccess }
    try await exchangeKeys(offer: nil)
  }

  private func connect() async throws {
    try await greet()
    var service = SSHWriter(5)
    service.string("ssh-userauth")
    try send(service.data)
    while try await message([6, 7])[0] == 7 {}
    try await signIn()

    var channel = SSHWriter(90)
    channel.string("session")
    channel.integer(0)
    channel.integer(UInt32(Self.window))
    channel.integer(32_768)
    try send(channel.data)
    let opened = try await message([91, 92])
    guard opened[0] == 91 else { throw CloudError.accessDenied }
    var reader = SSHReader(Data(opened.dropFirst(5)))
    let remote = try reader.integer(), credit = try reader.integer(), largest = try reader.integer()
    condition.withLock {
      self.remote = remote
      self.credit = Int(credit)
      self.largest = min(max(Int(largest), 1_024), 32_768)
    }
    var subsystem = SSHWriter(98)
    subsystem.integer(remote)
    subsystem.string("subsystem")
    subsystem.flag(true)
    subsystem.string("sftp")
    try send(subsystem.data)
    guard try await message([99, 100])[0] == 99 else { throw CloudError.noFileAccess }
    receiving = Task.detached(priority: .userInitiated) { [self] in await receive() }
    keepAlive()
  }

  private func open() async throws {
    let states = AsyncStream<CloudError?>.makeStream()
    link.stateUpdateHandler = { [host] state in
      switch state {
      case .ready: states.continuation.yield(nil)
      case .failed(let error), .waiting(let error): states.continuation.yield(Self.problem(error, host))
      case .cancelled: states.continuation.yield(.offline)
      default: break
      }
    }
    link.start(queue: DispatchQueue(label: "Swirl.ssh", qos: .userInitiated))
    for await failure in states.stream {
      if let failure { throw failure }
      break
    }
    link.stateUpdateHandler = nil
  }

  private static func problem(_ error: NWError, _ host: String) -> CloudError {
    switch error {
    case .dns: .hostNotFound(host)
    #if os(Android)
    case .posix(let code) where code == ECONNREFUSED: .refused(host)
    case .posix(let code) where code == ETIMEDOUT: .timedOut
    #else
    case .posix(.ECONNREFUSED): .refused(host)
    case .posix(.ETIMEDOUT): .timedOut
    #endif
    default: .offline
    }
  }

  /// Agrees on new keys: at the start, and whenever the server asks.
  /// - Parameter offer: The server's offer, if it has arrived already.
  private func exchangeKeys(offer: Data?) async throws {
    let isFirst = session.isEmpty
    var mine = SSHWriter(20)
    for _ in 0..<16 { mine.byte(.random(in: .min ... .max)) }
    // A server that's known shows the same kind of key again, if it's asked for.
    let known = knownKey.flatMap { try? { var reader = SSHReader($0); return try reader.text() }($0) }
    let hostKeys = SSHHostKey.names.filter { known == nil || $0 == known || (known == "ssh-rsa" && $0.hasPrefix("rsa")) }
    mine.names(SSHKeyAgreement.names + (isFirst ? ["ext-info-c", "kex-strict-c-v00@openssh.com"] : []))
    mine.names(hostKeys.isEmpty ? SSHHostKey.names : hostKeys)
    for list in [PacketCipher.names, PacketCipher.names, PacketCipher.macs, PacketCipher.macs, ["none"], ["none"], [], []] { mine.names(list) }
    mine.flag(false)
    mine.integer(0)
    try send(mine.data, isKeyExchange: true)
    let theirs = if let offer { offer } else { try await message([20], isKeyExchange: true) }

    var reader = SSHReader(Data(theirs.dropFirst(17)))
    let lists = try (0..<10).map { _ in try reader.names() }
    let hasGuess = try reader.byte() != 0
    func choose(_ ours: [String], _ index: Int) throws -> String {
      guard let name = ours.first(where: lists[index].contains) else { throw CloudError.noEncryption }
      return name
    }
    let agreement = try choose(SSHKeyAgreement.names, 0), hostKeyName = try choose(hostKeys.isEmpty ? SSHHostKey.names : hostKeys, 1)
    let out = try choose(PacketCipher.names, 2), back = try choose(PacketCipher.names, 3)
    let outMAC = out.contains("gcm") ? "" : try choose(PacketCipher.macs, 4), backMAC = back.contains("gcm") ? "" : try choose(PacketCipher.macs, 5)
    _ = try choose(["none"], 6)
    _ = try choose(["none"], 7)
    if isFirst { isStrict = lists[0].contains("kex-strict-s-v00@openssh.com") }
    // A server that guessed wrong has sent something to ignore.
    if hasGuess, lists[0].first != agreement || lists[1].first != hostKeyName { _ = try await packet() }

    let secrets = try SSHKeyAgreement(agreement)
    var start = SSHWriter(30)
    start.string(secrets.sent)
    try send(start.data, isKeyExchange: true)
    var answer = SSHReader(Data(try await message([31], isKeyExchange: true).dropFirst()))
    let hostKey = try answer.string(), theirShare = try answer.string(), signature = try answer.string()
    let secret = try secrets.secret(theirShare)

    var transcript = SSHWriter()
    transcript.string(Self.version)
    transcript.string(serverVersion)
    transcript.string(mine.data)
    transcript.string(theirs)
    transcript.string(hostKey)
    transcript.string(secrets.sent)
    transcript.string(theirShare)
    transcript.data += secret
    let hash = Data(SHA256.hash(data: transcript.data))
    guard try SSHHostKey.verify(hostKey, signature: signature, of: hash, using: hostKeyName) else { throw CloudError.serverChanged }
    if let knownKey, knownKey != hostKey { throw CloudError.serverChanged }
    knownKey = hostKey
    var name = SSHReader(hostKey)
    let line = "\(port == 22 ? host : "[\(host)]:\(port)") \(try name.text()) \(hostKey.base64EncodedString())"
    condition.withLock { keyLine = line }
    if isFirst { session = hash }

    func derive(_ letter: String, _ count: Int) -> Data {
      var key = Data(SHA256.hash(data: secret + hash + Data(letter.utf8) + session))
      while key.count < count { key += Data(SHA256.hash(data: secret + hash + key)) }
      return Data(key.prefix(count))
    }
    let outCipher = PacketCipher(
      out, mac: outMAC, key: derive("C", PacketCipher.keySize(out)), nonce: derive("A", 16), macKey: derive("E", PacketCipher.macSize(outMAC)))
    let backCipher = PacketCipher(
      back, mac: backMAC, key: derive("D", PacketCipher.keySize(back)), nonce: derive("B", 16), macKey: derive("F", PacketCipher.macSize(backMAC)))
    try send(Data([21]), isKeyExchange: true, next: outCipher)
    _ = try await message([21], isKeyExchange: true)
    opening = backCipher
    if isStrict { openingSequence = 0 }
  }

  // MARK: Signing in

  private func signIn() async throws {
    let user = account[.username], password = account[.password], keyText = account[.privateKey]
    func request(_ method: String) -> SSHWriter {
      var writer = SSHWriter(50)
      writer.string(user)
      writer.string("ssh-connection")
      writer.string(method)
      return writer
    }
    try send(request("none").data)
    var allowed: [String] = []
    /// Whether the last try worked. If not, `allowed` says what's left.
    func succeeded() async throws -> Bool {
      while true {
        let reply = try await message([51, 52, 53, 60])
        switch reply[0] {
        case 52: return true
        case 51:
          var reader = SSHReader(Data(reply.dropFirst()))
          allowed = try reader.names()
          return false
        case 60: try answerQuestions(reply, password)
        default: continue  // A greeting.
        }
      }
    }
    if try await succeeded() { return }

    if !keyText.isEmpty, allowed.contains("publickey") {
      let key = try SSHUserKey(keyText, passphrase: password)
      for algorithm in key.algorithms where signatures.isEmpty || signatures.contains(algorithm) || !algorithm.hasPrefix("rsa") {
        guard allowed.contains("publickey") else { break }
        var writer = request("publickey")
        writer.flag(true)
        writer.string(algorithm)
        writer.string(key.publicKey)
        var signed = SSHWriter()
        signed.string(session)
        signed.data += writer.data
        writer.string(try key.sign(signed.data, algorithm))
        try send(writer.data)
        if try await succeeded() { return }
      }
    }
    guard !password.isEmpty else { throw CloudError.invalidCredentials }
    if allowed.contains("password") {
      var writer = request("password")
      writer.flag(false)
      writer.string(password)
      try send(writer.data)
      if try await succeeded() { return }
    }
    if allowed.contains("keyboard-interactive") {
      var writer = request("keyboard-interactive")
      writer.string("")
      writer.string("")
      try send(writer.data)
      if try await succeeded() { return }
    }
    throw CloudError.invalidCredentials
  }

  private func answerQuestions(_ message: Data, _ password: String) throws {
    var reader = SSHReader(Data(message.dropFirst()))
    for _ in 0..<3 { _ = try reader.string() }
    let count = try reader.integer()
    guard count < 10 else { throw CloudError.invalidCredentials }
    var writer = SSHWriter(61)
    writer.integer(count)
    for _ in 0..<count { writer.string(password) }
    try send(writer.data)
  }

  // MARK: Packets

  private func line() async throws -> String {
    while true {
      if let end = received.firstIndex(of: 10) {
        let line = String(decoding: received[..<end], as: UTF8.self)
        received = Data(received[(end + 1)...])
        return line.hasSuffix("\r") ? String(line.dropLast()) : line
      }
      guard received.count < 8_192 else { throw CloudError.noFileAccess }
      received += try await read()
    }
  }

  private func packet() async throws -> Data {
    let payload = try await opening.open(sequence: openingSequence) { [self] count in
      while received.count < count { received += try await read(atLeast: count - received.count) }
      defer { received = received.count == count ? Data() : Data(received.dropFirst(count)) }
      return Data(received.prefix(count))
    }
    openingSequence &+= 1
    return payload
  }

  /// The next message of one of these kinds. Others are dealt with on the way.
  private func message(_ kinds: Set<UInt8>, isKeyExchange: Bool = false) async throws -> Data {
    while true {
      let payload = try await packet()
      if kinds.contains(payload[0]) { return payload }
      switch payload[0] {
      case 1: throw CloudError.offline
      case 7: try readExtensions(payload)
      // Strict servers send nothing extra while keys are exchanged, so anything else is somebody meddling.
      case 2, 3, 4: if isKeyExchange, isStrict, session.isEmpty { throw CloudError.noEncryption }
      case 20 where !isKeyExchange: try await exchangeKeys(offer: payload)
      case 80: try refuse(payload)
      case 93:
        var reader = SSHReader(Data(payload.dropFirst(5)))
        let more = Int(try reader.integer())
        condition.withLock { credit += more }
      default: if isKeyExchange { throw CloudError.noEncryption }
      }
    }
  }

  private func readExtensions(_ payload: Data) throws {
    var reader = SSHReader(Data(payload.dropFirst()))
    for _ in 0..<(try reader.integer()) {
      let name = try reader.text(), value = try reader.text()
      if name == "server-sig-algs" { signatures = value.split(separator: ",").map(String.init) }
    }
  }

  /// Requests that aren't understood still want an answer.
  private func refuse(_ payload: Data) throws {
    var reader = SSHReader(Data(payload.dropFirst()))
    _ = try reader.string()
    if try reader.byte() != 0 { try send(Data([82])) }
  }

  private func send(_ payload: Data, isKeyExchange: Bool = false, next: PacketCipher? = nil) throws {
    try sending.withLock { state in
      if !isKeyExchange, state.held != nil {
        state.held?.append(payload)
        return
      }
      if isKeyExchange, state.held == nil { state.held = [] }
      func transmit(_ payload: Data) throws {
        let data = try state.cipher.seal(payload, sequence: state.sequence)
        state.sequence &+= 1
        link.send(content: data, completion: .contentProcessed { [weak self] error in if error != nil { self?.end(.offline) } })
      }
      try transmit(payload)
      guard let next else { return }
      state.cipher = next
      if isStrict { state.sequence = 0 }
      let held = state.held ?? []
      state.held = nil
      for payload in held { try transmit(payload) }
    }
  }

  private func write(_ data: Data) async throws {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
      link.send(
        content: data, completion: .contentProcessed { error in if error != nil { continuation.resume(throwing: CloudError.offline) } else { continuation.resume() } })
    }
  }

  private func read(atLeast count: Int = 1) async throws -> Data {
    try await withCheckedThrowingContinuation { continuation in
      link.receive(minimumIncompleteLength: min(count, 65_536), maximumLength: 262_144) { data, _, _, _ in
        if let data, !data.isEmpty { continuation.resume(returning: data) } else { continuation.resume(throwing: CloudError.offline) }
      }
    }
  }

  // MARK: The connection's life

  private func receive() async {
    var taken = 0
    do {
      while true {
        let payload = try await packet()
        condition.withLock { unanswered = 0 }
        switch payload[0] {
        case 94:
          var reader = SSHReader(Data(payload.dropFirst(5)))
          let data = try reader.string()
          taken += data.count
          condition.withLock {
            incoming.append(data)
            condition.broadcast()
          }
          if taken > Self.window / 2 {
            var adjust = SSHWriter(93)
            adjust.integer(condition.withLock { remote })
            adjust.integer(UInt32(taken))
            try send(adjust.data)
            taken = 0
          }
        case 93:
          var reader = SSHReader(Data(payload.dropFirst(5)))
          let more = Int(try reader.integer())
          condition.withLock {
            credit += more
            condition.broadcast()
          }
        case 20: try await exchangeKeys(offer: payload)
        case 80: try refuse(payload)
        case 1, 96, 97: throw CloudError.offline
        case 98:
          // How the program at the other end ended.
          var reader = SSHReader(Data(payload.dropFirst(5)))
          _ = try reader.string()
          if try reader.byte() != 0 {
            var answer = SSHWriter(100)
            answer.integer(condition.withLock { remote })
            try send(answer.data)
          }
        default: break
        }
      }
    } catch {
      end(error as? CloudError ?? .offline)
    }
  }

  /// Notices when the other side is gone, and keeps routers from forgetting the connection.
  private func keepAlive() {
    Task.detached { [weak self] in
      while true {
        try? await Task.sleep(for: .seconds(15))
        guard let self, !self.condition.withLock({ self.isOver }) else { return }
        let silence = self.condition.withLock {
          self.unanswered += 1
          return self.unanswered
        }
        guard silence <= 4 else { return self.end(.timedOut) }
        var question = SSHWriter(80)
        question.string("keepalive@openssh.com")
        question.flag(true)
        try? self.send(question.data)
      }
    }
  }

  private func end(_ error: CloudError) {
    condition.withLock {
      if failure == nil { failure = error }
      isOver = true
      condition.broadcast()
    }
    link.cancel()
  }

  // MARK: SFTPTransport

  func write(_ data: Data) throws {
    var rest = data[...]
    while !rest.isEmpty {
      let part: Data = try condition.withLock {
        while credit <= 0, !isOver { condition.wait() }
        guard !isOver else { throw failure ?? .offline }
        let part = Data(rest.prefix(min(credit, largest)))
        credit -= part.count
        return part
      }
      rest = rest.dropFirst(part.count)
      var message = SSHWriter(94)
      message.integer(condition.withLock { remote })
      message.string(part)
      try send(message.data)
    }
  }

  func read(upTo count: Int) -> Data? {
    condition.withLock {
      while incoming.isEmpty, !isOver { condition.wait() }
      guard let first = incoming.first else { return nil }
      if first.count <= count {
        incoming.removeFirst()
        return first
      }
      incoming[0] = Data(first.dropFirst(count))
      return Data(first.prefix(count))
    }
  }

  func hostKey() -> String? { condition.withLock { keyLine } }
  func problem() -> CloudError { condition.withLock { failure ?? .offline } }
  func stop() { end(.offline) }
}
