#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation
import NetworkRoute
import Synchronization

/// An SSH connection of the app's own, for systems without an SSH program: iOS and Android. It does what SFTP needs
/// and nothing else, with today's algorithms only (`SSHAlgorithms`). Where the server can, the key exchange is post-quantum.
///
/// A server is only taken with a key that's saved for it: one that nobody said yes to is `CloudError.unknownServer`, and
/// another key is `serverKeyChanged`, before anything about the person is sent. Keys the server announces after signing in
/// (hostkeys-00@openssh.com) are kept once it proved them. The first key exchange is strict where the server is
/// (kex-strict-s-v00@openssh.com, against Terrapin), and new keys come after 1 GB either way or an hour.
///
/// It goes the way the route says for SFTP: straight there, bound to the VPN, or through the proxy, which then looks the
/// server's name up. The connection closes by itself once that's no longer the way.
final class SecureShell: SFTPTransport, @unchecked Sendable {
  private static let version = "SSH-2.0-Swirl"

  /// When keys are replaced while connected, and how often the connection is checked. Tests make them small.
  struct Limits: Sendable {
    /// New keys after this many bytes in either direction, as RFC 4253 9 suggests. AES and ChaCha20 stay far from their bounds.
    var rekeyBytes = 1 << 30
    /// Or after this long.
    var rekeyTime = Duration.seconds(3_600)
    /// Or after this many packets, long before their 32-bit numbers could come round, which strict key exchange forbids.
    var rekeyPackets = 1 << 28
    /// A key exchange after the first that takes longer ends the connection.
    var exchangeTime = Duration.seconds(60)
    /// How often it asks whether the server is still there, and looks at the time for new keys.
    var keepAliveInterval = Duration.seconds(15)
    /// How long the person has to answer what the server asks while signing in. Servers usually give up sooner.
    var questionTime = Duration.seconds(180)
  }
  @TaskLocal static var limits = Limits()
  /// Who answers what servers ask, and who signs with keys in Android's Keystore. Tests stand in for both.
  @TaskLocal static var questions = ShellQuestions.shared
  @TaskLocal static var signer = DeviceKeySigner.shared

  /// What a connection is for: SFTP, or carrying another SSH connection to a server behind this one, which is then the server
  /// in between (ProxyJump).
  enum Purpose: Sendable, Equatable {
    case files
    case forward(host: String, port: UInt16)
  }

  let account: CloudAccount
  let host: String
  private let port: UInt16
  private let router: NetworkRouter
  let limits: Limits
  private let purpose: Purpose
  /// The server this one is reached through, if any.
  private let jump: CloudAccount?
  /// Authorities that vouch for this server with host certificates.
  private let authorities: [HostAuthority]
  let questions: ShellQuestions
  let signer: DeviceKeySigner
  /// Opening may take 40 seconds, besides the time people take to answer.
  let openTime = OpeningLimit()
  /// Only looks at the server's key: any key it proves is taken, and nobody signs in.
  private let isScan: Bool
  /// The ways of proving a key to offer, when only some are looked for.
  private let offered: [String]?
  /// Once it's connected.
  private let link = Mutex<(any SSHLink)?>(nil)

  // Used while connecting, and then only by `receive`.
  private var received = Data()
  private var opening = PacketCipher.none
  private var openingSequence: UInt32 = 0
  private var receivedBytes = 0
  private var receivedPackets = 0
  private var serverVersion = ""
  /// The first exchange hash, which names the connection.
  private(set) var session = Data()
  /// The key the server proved in the first exchange. Later exchanges can't bring another.
  private var sessionKey: Data?
  /// How it proved it, which later exchanges offer first, so the server proves the same key again.
  private var sessionAlgorithm: String?
  private(set) var signatures: [String] = []
  /// Whether packets are numbered from zero after each new key, and nothing else may come in the first exchange.
  private var isStrict = false
  /// Something came before the server's first offer, which isn't allowed when the exchange is strict.
  private var cameEarly = false
  /// The first exchange is over, with the server's first new keys.
  private var isEstablished = false
  private var known: KnownKeys
  private var isSignedIn = false
  private var hasAnnounced = false

  /// A global request whose answer is awaited. Answers come in the order the requests went (RFC 4254 4).
  enum Asked {
    case keepAlive
    /// The keys the server announced, and the new ones among them it was asked to prove.
    case proof(announced: [Data], new: [Data])
  }

  /// Everything that sends goes through this lock, so packets are numbered in the order they leave.
  private struct Sending {
    var cipher = PacketCipher.none
    var sequence: UInt32 = 0
    /// While keys are being replaced, everything else waits.
    var held: [Data]?
    /// This side's offer for the key exchange on its way, and when it went.
    var offer: Data?
    var offered: ContinuousClock.Instant?
    /// What went since the last new keys.
    var bytes = 0
    var packets = 0
    var keysSince = ContinuousClock.now
    var asked: [Asked] = []
    /// Connected, so new keys can be asked for.
    var isRunning = false
    /// Whether any offer went in this connection.
    var hasOffered = false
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
  private var keyLines: String?
  private var receiving: Task<Void, Never>?
  private var unanswered = 0

  private static let window = 8 * 1_048_576
  /// What the server may still send before it gets more room, and what was taken from it since it did.
  private var room = SecureShell.window
  private var consumed = 0
  /// The most data in one message, as this side said when it opened the channel.
  private static let piece = 32_768

  static func start(_ account: CloudAccount) async throws -> any SFTPTransport { try await start(account, router: .shared) }

  static func start(_ account: CloudAccount, router: NetworkRouter) async throws -> any SFTPTransport {
    try await opened(account, router: router, isScan: false, offering: nil, purpose: .files) { try await $0.connect() }
  }

  /// The key that a server shows, as a line in OpenSSH's list of known servers. It has proven that it's its own. Nobody signs in.
  /// - Parameter algorithms: The ways of proving a key to offer, to look for one kind of key. All of them if nil.
  static func key(of account: CloudAccount, offering algorithms: [String]? = nil) async throws -> String {
    var account = account
    account.hostKey = nil
    let shell = try await opened(account, router: .shared, isScan: true, offering: algorithms, purpose: .files) { try await $0.greet() }
    defer { shell.stop() }
    guard let line = shell.hostKey() else { throw CloudError.noFileAccess }
    return line
  }

  /// Checks that an authority the person trusts vouches for the server with a host certificate, and that the server proves the
  /// certificate's key is its own. Nobody signs in.
  /// - Throws: `untrustedHostCertificate`, or `noEncryption` when it has no certificate of a kind Swirl takes.
  static func certify(_ account: CloudAccount) async throws {
    var account = account
    account.hostKey = nil
    let shell = try await opened(account, router: .shared, isScan: false, offering: SSHCertificate.names, purpose: .files) { try await $0.greet() }
    shell.stop()
  }

  /// A connection to `host` through the server of `account`, which is checked and signed in to on its own first. What comes
  /// through it is another SSH connection, end to end, which the server in between can't read.
  static func forwarding(through account: CloudAccount, to host: String, port: UInt16, router: NetworkRouter) async throws -> any SSHLink {
    let shell = try await opened(account, router: router, isScan: false, offering: nil, purpose: .forward(host: host, port: port)) { try await $0.connect() }
    return ForwardedLink(shell)
  }

  private static func opened(
    _ account: CloudAccount, router: NetworkRouter, isScan: Bool, offering: [String]?, purpose: Purpose,
    _ connect: @escaping @Sendable (SecureShell) async throws -> Void
  ) async throws -> SecureShell {
    let shell = try SecureShell(account, router: router, isScan: isScan, offering: offering, purpose: purpose)
    let limit = Task { if await shell.openTime.run() { shell.end(.timedOut) } }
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

  private init(_ account: CloudAccount, router: NetworkRouter, isScan: Bool, offering: [String]?, purpose: Purpose) throws {
    let target = account.sshTarget
    host = target.host
    port = target.port
    guard !host.isEmpty, !host.contains(where: \.isWhitespace), host.utf8.count <= 255 else { throw CloudError.hostNotFound(host) }
    guard port != 0 else { throw CloudError.refused(host) }
    self.account = account
    self.router = router
    self.isScan = isScan
    self.purpose = purpose
    offered = offering
    limits = Self.limits
    questions = Self.questions
    signer = Self.signer
    // There's one server in between at most, and it's reached directly.
    jump = purpose == .files ? account.ssh?.jumpHost : nil
    authorities = account.ssh?.hostAuthorities.filter { $0.vouches(for: target.host, port: target.port) } ?? []
    known = KnownKeys(account.hostKey)
  }

  // MARK: Connecting

  /// Agrees on keys with the server, which proves its own.
  private func greet() async throws {
    try await open()
    try await write(Data((Self.version + "\r\n").utf8))
    // Servers may say something else first.
    var lines = 0
    repeat {
      serverVersion = try await line()
      lines += 1
    } while !serverVersion.hasPrefix("SSH-") && lines < 50
    guard serverVersion.hasPrefix("SSH-2.0-") || serverVersion.hasPrefix("SSH-1.99-"), serverVersion.count <= 255 else { throw CloudError.noFileAccess }
    // Servers send their offer at once, and this side's can then fit it. One that waits for this side's first gets it after
    // a moment, without what needs to know the server's.
    let early = Task { [weak self] in
      guard (try? await Task.sleep(for: .seconds(3))) != nil else { return }
      _ = try? self?.offerKeys(theirs: nil, onlyFirst: true)
    }
    defer { early.cancel() }
    let theirs = try await message([20], isKeyExchange: true)
    try await exchangeKeys(theirs: theirs)
  }

  private func connect() async throws {
    try await greet()
    var service = SSHWriter(5)
    service.string("ssh-userauth")
    try send(service.data)
    _ = try await message([6])
    try await signIn()
    isSignedIn = true

    var channel = SSHWriter(90)
    channel.string(purpose == .files ? "session" : "direct-tcpip")
    channel.integer(0)
    channel.integer(UInt32(Self.window))
    channel.integer(UInt32(Self.piece))
    if case .forward(let target, let targetPort) = purpose {
      // Where to (RFC 4254 7.2), and where from, which for a program's own stream OpenSSH also gives as this.
      channel.string(target)
      channel.integer(UInt32(targetPort))
      channel.string("127.0.0.1")
      channel.integer(65_535)
    }
    try send(channel.data)
    let opened = try await message([91, 92])
    guard opened[0] == 91 else {
      guard case .forward(let target, _) = purpose else { throw CloudError.accessDenied }
      // 2 is the server in between not getting through, the rest that it doesn't let anyone (RFC 4254 5.1).
      var reader = SSHReader(Data(opened.dropFirst(5)))
      throw (try? reader.integer()) == 2 ? CloudError.refused(target) : CloudError.jumpRefused(host: host, target: target)
    }
    var reader = SSHReader(Data(opened.dropFirst(5)))
    let remote = try reader.integer(), credit = try reader.integer(), largest = try reader.integer()
    condition.withLock {
      self.remote = remote
      self.credit = Int(credit)
      self.largest = min(max(Int(largest), 1_024), Self.piece)
    }
    if purpose == .files {
      var subsystem = SSHWriter(98)
      subsystem.integer(remote)
      subsystem.string("subsystem")
      subsystem.flag(true)
      subsystem.string("sftp")
      try send(subsystem.data)
      guard try await message([99, 100])[0] == 99 else { throw CloudError.noFileAccess }
    }
    sending.withLock {
      $0.isRunning = true
      $0.keysSince = .now
    }
    receiving = Task.detached(priority: .userInitiated) { [self] in await receive() }
    keepAlive()
  }

  private func open() async throws {
    let stream: any SSHLink
    if let jump {
      // The server in between has its own 40 seconds, and its own questions.
      openTime.pause()
      defer { openTime.resume() }
      stream = try await Self.forwarding(through: jump, to: host, port: port, router: router)
    } else {
      do {
        // Waiting for the route and connecting together stay within the 40 seconds that `opened` allows.
        stream = try await router.connect(.sftp, to: host, port: port, timeout: .seconds(20), waitingAtMost: .seconds(15))
      } catch {
        throw CloudError.from(route: error, host: host) as? CloudError ?? .offline
      }
    }
    link.withLock { $0 = stream }
    // Ended while it connected: nobody would close it otherwise.
    if condition.withLock({ isOver }) { stream.close() }
  }

  /// This side's offer (RFC 4253 7.1). When the server's came first it fits it: ChaCha20-Poly1305 moves up only where the
  /// server is strict. A server whose keys are known is asked for one of those kinds first.
  private func makeOffer(theirs lists: [[String]]?) -> Data {
    let isFirst = session.isEmpty
    let isStrict = isFirst ? lists?[0].contains("kex-strict-s-v00@openssh.com") == true : self.isStrict
    var offer = SSHWriter(20, capacity: 1_024)
    for _ in 0..<16 { offer.byte(.random(in: .min ... .max)) }
    offer.names(SSHAlgorithms.keyExchanges + (isFirst ? ["ext-info-c", "kex-strict-c-v00@openssh.com"] : []))
    offer.names(hostKeyAlgorithms())
    let ciphers = SSHAlgorithms.ciphers(isStrict: isStrict)
    for list in [ciphers, ciphers, SSHAlgorithms.macs, SSHAlgorithms.macs, SSHAlgorithms.compressions, SSHAlgorithms.compressions, [], []] {
      offer.names(list)
    }
    offer.flag(false)
    offer.integer(0)
    return offer.data
  }

  private func hostKeyAlgorithms() -> [String] {
    if let offered { return offered }
    // After the first exchange the server proves the same key, the same way.
    if let sessionAlgorithm { return [sessionAlgorithm] + SSHHostKey.names.filter { $0 != sessionAlgorithm } }
    let types = known.types
    let preferred = SSHHostKey.names.filter { types.contains(SSHHostKey.keyType(of: $0)) }
    // A server that an authority vouches for is asked for its certificate first, as OpenSSH does.
    let certified = isScan || authorities.isEmpty ? [] : SSHCertificate.names
    return certified + preferred + SSHHostKey.names.filter { !preferred.contains($0) }
  }

  /// Sends this side's offer, unless it went already for the exchange on its way, and returns it. Everything else waits from
  /// then on until the new keys.
  /// - Parameter onlyFirst: Only if no offer went yet at all, for the first exchange.
  @discardableResult private func offerKeys(theirs lists: [[String]]?, onlyFirst: Bool = false) throws -> Data? {
    try sending.withLock { state in
      if let offer = state.offer { return offer }
      guard !onlyFirst || !state.hasOffered else { return nil }
      let offer = makeOffer(theirs: lists)
      try transmit(offer, &state)
      if state.held == nil { state.held = [] }
      state.offer = offer
      state.offered = .now
      state.hasOffered = true
      return offer
    }
  }

  /// Agrees on new keys: at the start, and whenever either side asks.
  /// - Parameter theirs: The server's offer.
  private func exchangeKeys(theirs: Data) async throws {
    let isFirst = session.isEmpty
    let (lists, hasGuess) = try SSHAlgorithms.lists(of: theirs)
    guard let mine = try offerKeys(theirs: lists) else { throw CloudError.busy }
    let (ours, _) = try SSHAlgorithms.lists(of: mine)
    if isFirst {
      isStrict = lists[0].contains("kex-strict-s-v00@openssh.com")
      // Terrapin works by sending something extra before the keys, which a strict server never does.
      if isStrict, cameEarly { throw CloudError.tampered }
    }
    let choice = try SSHAlgorithms.Choice(ours: ours, theirs: lists)
    // A server that guessed wrong has sent something to ignore.
    if hasGuess, lists[0].first != choice.keyExchange || lists[1].first != choice.hostKey { _ = try await packet() }

    let agreement = try SSHKeyAgreement(choice.keyExchange)
    var start = SSHWriter(30)
    start.string(agreement.sent)
    try send(start.data, isKeyExchange: true)
    var answer = SSHReader(Data(try await message([31], isKeyExchange: true).dropFirst()))
    let hostKey = try answer.string(), theirShare = try answer.string(), signature = try answer.string()
    var secret = try agreement.secret(theirShare)
    defer { secret.wipe() }

    var transcript = SSHKeyAgreement.transcript(
      client: Self.version, server: serverVersion, clientOffer: mine, serverOffer: theirs, hostKey: hostKey, clientShare: agreement.sent,
      serverShare: theirShare, secret: secret)
    let hash = agreement.hash.digest(transcript)
    transcript.wipe()
    // Only the owner of the key can sign this exchange. Anyone else in the middle can't. A certificate's key signs as itself.
    let certificate = try SSHCertificate.keyType(of: choice.hostKey).map { type in
      guard let certificate = try? SSHCertificate(hostKey), certificate.type == type else { throw CloudError.untrustedHostCertificate(host) }
      return certificate
    }
    let signer = certificate?.publicKey ?? hostKey, algorithm = SSHCertificate.plain(choice.hostKey) ?? choice.hostKey
    guard try SSHHostKey.verify(signer, signature: signature, of: hash, using: algorithm) else { throw CloudError.tampered }
    try accept(hostKey, certificate: certificate)
    if isFirst {
      session = hash
      sessionAlgorithm = choice.hostKey
    }

    func cipher(_ name: String, _ mac: String, _ letters: [Character]) -> PacketCipher {
      var nonce = agreement.hash.key(letters[0], count: 16, secret: secret, hash: hash, session: session)
      var key = agreement.hash.key(letters[1], count: PacketCipher.keySize(name), secret: secret, hash: hash, session: session)
      var macKey = agreement.hash.key(letters[2], count: PacketCipher.macSize(mac), secret: secret, hash: hash, session: session)
      defer {
        nonce.wipe()
        key.wipe()
        macKey.wipe()
      }
      return PacketCipher(name, mac: mac, key: key, nonce: nonce, macKey: macKey)
    }
    let outCipher = cipher(choice.outCipher, choice.outMAC, ["A", "C", "E"])
    let backCipher = cipher(choice.backCipher, choice.backMAC, ["B", "D", "F"])
    try send(Data([21]), isKeyExchange: true, next: outCipher)
    _ = try await message([21], isKeyExchange: true)
    opening = backCipher
    if isStrict { openingSequence = 0 }
    receivedBytes = 0
    receivedPackets = 0
    isEstablished = true
  }

  /// Takes the key the server proved, or says why not.
  /// - Parameter certificate: The host certificate the key is in, when the server showed one.
  private func accept(_ hostKey: Data, certificate: SSHCertificate? = nil) throws {
    if let sessionKey {
      // The same server all along.
      guard sessionKey == hostKey else { throw CloudError.tampered }
      return
    }
    if let certificate, !isScan {
      // A certificate for a key that's saved is taken as that key, as OpenSSH does. Otherwise an authority that vouches for
      // this server has to have made it for this name, and it has to be valid now.
      guard known.contains(certificate.publicKey) || certificate.proves(host, by: authorities.map(\.key)) else {
        throw CloudError.untrustedHostCertificate(host)
      }
      sessionKey = hostKey
      let lines = known.text(host: host, port: port)
      condition.withLock { keyLines = lines }
      return
    }
    let line = KnownKeys.line(hostKey, host: host, port: port)
    if !isScan {
      let fingerprint = ServerKey(host: host, line: line).fingerprint
      // Nothing about the person has been sent yet, and nothing will be.
      guard !known.isEmpty else { throw CloudError.unknownServer(host: host, fingerprint: fingerprint) }
      guard known.contains(hostKey) else { throw CloudError.serverKeyChanged(host: host, fingerprint: fingerprint) }
    }
    sessionKey = hostKey
    let lines = isScan ? line : known.text(host: host, port: port)
    condition.withLock { keyLines = lines }
  }

  // MARK: Signing in: SSHSignIn.swift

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
      while received.count < count { received += try await read() }
      defer { received = received.count == count ? Data() : Data(received.dropFirst(count)) }
      return Data(received.prefix(count))
    }
    openingSequence &+= 1
    receivedPackets += 1
    receivedBytes += payload.count
    guard !payload.isEmpty else { throw CloudError.busy }
    return payload
  }

  /// The next message of one of these kinds. Others are dealt with on the way.
  func message(_ kinds: Set<UInt8>, isKeyExchange: Bool = false) async throws -> Data {
    while true {
      let payload = try await packet()
      if kinds.contains(payload[0]) { return payload }
      if !isEstablished {
        // In the first exchange, a strict server sends nothing else at all (Terrapin).
        if isStrict { throw CloudError.tampered }
        cameEarly = true
      }
      switch payload[0] {
      case 1: throw Self.disconnected(payload)
      case 2, 3, 4: continue  // Ignored, not understood, and debugging.
      case 7: try readExtensions(payload)
      case 20 where !isKeyExchange: try await exchangeKeys(theirs: payload)
      case 80: try answer(payload)
      case 81, 82: answered(payload)
      case 93:
        var reader = SSHReader(Data(payload.dropFirst()))
        guard try reader.integer() == 0 else { throw CloudError.busy }
        let more = Int(try reader.integer())
        condition.withLock { credit = min(credit + more, Int(UInt32.max)) }
      default:
        if isKeyExchange { throw CloudError.busy }
        try skip(payload)
      }
    }
  }

  /// Tells the server that a message of a kind Swirl doesn't know was passed over (RFC 4253 11.4). The kinds that are only
  /// ignored, and those of the channel and of signing in, get no answer.
  private func skip(_ payload: Data) throws {
    guard payload[0] > 4, payload[0] != 7, !(50...100).contains(payload[0]) else { return }
    var reply = SSHWriter(3)
    reply.integer(openingSequence &- 1)
    try send(reply.data)
  }

  /// What the server says when it ends the connection (RFC 4253 11.1), as far as it's something the person can act on.
  private static func disconnected(_ payload: Data) -> CloudError {
    var reader = SSHReader(Data(payload.dropFirst()))
    switch try? reader.integer() {
    case 3: return .noEncryption
    case 7: return .noFileAccess
    case 12: return .busy
    case 14: return .invalidCredentials
    default: return .offline
    }
  }

  /// The extensions the server takes (RFC 8308), of which only the signatures it checks matter here.
  private func readExtensions(_ payload: Data) throws {
    var reader = SSHReader(Data(payload.dropFirst()))
    let count = min(try reader.integer(), 64)
    for _ in 0..<count {
      let name = try reader.text(), value = try reader.text()
      if name == "server-sig-algs" { signatures = value.split(separator: ",").prefix(64).map(String.init) }
    }
  }

  /// A global request from the server. Those that aren't understood still want an answer.
  private func answer(_ payload: Data) throws {
    var reader = SSHReader(Data(payload.dropFirst()))
    let name = try reader.text(), wantsReply = try reader.byte() != 0
    if name == "hostkeys-00@openssh.com" { try announced(reader.rest) }
    if wantsReply { try send(Data([82])) }
  }

  /// The server's keys, which OpenSSH announces after signing in (hostkeys-00@openssh.com, its PROTOCOL 2.5). Keys that
  /// aren't known yet have to be proven first. Known ones it no longer has are forgotten, as OpenSSH's UpdateHostKeys does.
  private func announced(_ data: Data) throws {
    // The server in between keeps the keys it was saved with: nothing would save what it announces.
    guard isSignedIn, !isScan, !hasAnnounced, purpose == .files, let sessionKey else { return }
    hasAnnounced = true
    var reader = SSHReader(data), keys: [Data] = []
    for _ in 0..<64 where !reader.isAtEnd {
      let key = try reader.string()
      // Kinds Swirl doesn't check, such as certificates, are left out.
      if key.count <= 16_384, SSHHostKey.isUsable(key), !keys.contains(key) { keys.append(key) }
    }
    // A list without the key that signed this connection isn't one of this server's.
    guard keys.contains(sessionKey) else { return }
    let new = keys.filter { !known.contains($0) }
    guard !new.isEmpty else { return learned(KnownKeys(keys: known.keys.filter(keys.contains))) }
    var request = SSHWriter(80)
    request.string("hostkeys-prove-00@openssh.com")
    request.flag(true)
    for key in new { request.string(key) }
    try send(request.data, asking: .proof(announced: keys, new: new))
  }

  /// The answer to a global request of this side's.
  private func answered(_ payload: Data) {
    let asked = sending.withLock { state in state.asked.isEmpty ? nil : state.asked.removeFirst() }
    guard case .proof(let keys, let new)? = asked, payload[0] == 81 else { return }
    // A signature for each new key, in order, over the connection's name and the key. A key whose proof isn't right, or is
    // RSA with SHA-1, which OpenSSH sends unless the connection itself used RSA, isn't kept.
    var reader = SSHReader(Data(payload.dropFirst())), proven: [Data] = []
    for key in new {
      guard let signature = try? reader.string() else { break }
      var signed = SSHWriter()
      signed.string("hostkeys-prove-00@openssh.com")
      signed.string(session)
      signed.string(key)
      if SSHHostKey.verifyProof(key, signature: signature, of: signed.data) { proven.append(key) }
    }
    learned(KnownKeys(keys: keys.filter { known.contains($0) || proven.contains($0) }))
  }

  private func learned(_ keys: KnownKeys) {
    guard keys != known, !keys.isEmpty else { return }
    // The offer for new keys reads them under this lock, from other threads.
    sending.withLock { _ in known = keys }
    let lines = keys.text(host: host, port: port)
    condition.withLock { keyLines = lines }
    LearnedServerKeys.shared.record(lines, for: account.id, basis: account.hostKey)
  }

  /// Seals a packet with the keys of the moment and hands it to the connection.
  private func transmit(_ payload: Data, _ state: inout Sending) throws {
    guard let link = link.withLock({ $0 }) else { throw CloudError.offline }
    let data = try state.cipher.seal(payload, sequence: state.sequence)
    state.sequence &+= 1
    state.bytes += payload.count
    state.packets += 1
    link.enqueue(data) { [weak self] error in if error != nil { self?.end(.offline) } }
  }

  /// - Parameters:
  ///   - isKeyExchange: Part of a key exchange, which goes while everything else waits.
  ///   - next: The keys from now on, after this packet (SSH_MSG_NEWKEYS).
  ///   - asking: A global request that wants an answer.
  func send(_ payload: Data, isKeyExchange: Bool = false, next: PacketCipher? = nil, asking: Asked? = nil) throws {
    let isTime = try sending.withLock { state in
      if let asking { state.asked.append(asking) }
      if !isKeyExchange, state.held != nil {
        state.held?.append(payload)
        return false
      }
      if isKeyExchange, state.held == nil { state.held = [] }
      try transmit(payload, &state)
      if let next {
        state.cipher = next
        if isStrict { state.sequence = 0 }
        state.offer = nil
        state.offered = nil
        state.bytes = 0
        state.packets = 0
        state.keysSince = .now
        let held = state.held ?? []
        state.held = nil
        for payload in held { try transmit(payload, &state) }
      }
      return self.isDue(state)
    }
    if isTime { try offerKeys(theirs: nil) }
  }

  /// Whether it's time for new keys, by what was sent and how long they've been in use.
  private func isDue(_ state: Sending) -> Bool {
    state.isRunning && state.offer == nil
      && (state.bytes >= limits.rekeyBytes || state.packets >= limits.rekeyPackets || ContinuousClock.now - state.keysSince >= limits.rekeyTime)
  }

  private func write(_ data: Data) async throws {
    guard let link = link.withLock({ $0 }) else { throw CloudError.offline }
    do { try await link.send(data) } catch { throw lost() }
  }

  /// Whatever has arrived, at least a byte.
  private func read() async throws -> Data {
    guard let link = link.withLock({ $0 }) else { throw CloudError.offline }
    do { return try await link.receive(upTo: 262_144) } catch { throw lost() }
  }

  /// Why the connection broke: the route's words when it closed it, such as when the VPN went away.
  private func lost() -> CloudError { router.refusal(.sftp, to: host) ?? .offline }

  // MARK: The connection's life

  private func receive() async {
    do {
      while true {
        let payload = try await packet()
        condition.withLock { unanswered = 0 }
        // Only channel 0 was ever opened.
        if (93...100).contains(payload[0]) {
          var reader = SSHReader(Data(payload.dropFirst()))
          guard try reader.integer() == 0 else { throw CloudError.busy }
        }
        switch payload[0] {
        case 94, 95:
          var reader = SSHReader(Data(payload.dropFirst(5)))
          // Extended data, such as what the server program writes as errors, isn't SFTP, but it takes room too.
          if payload[0] == 95 { _ = try reader.integer() }
          let data = try reader.string()
          guard data.count <= Self.piece else { throw CloudError.busy }
          // Data beyond the room that was given isn't taken. Room comes back as the reader takes the data, so a server can't
          // make more of it wait here than the window.
          let isTooMuch = condition.withLock {
            room -= data.count
            guard room >= 0 else { return true }
            if payload[0] == 94 {
              incoming.append(data)
              condition.broadcast()
            } else {
              consumed += data.count
            }
            return false
          }
          guard !isTooMuch else { throw CloudError.busy }
          try giveBack(0)
        case 93:
          var reader = SSHReader(Data(payload.dropFirst(5)))
          let more = Int(try reader.integer())
          condition.withLock {
            credit = min(credit + more, Int(UInt32.max))
            condition.broadcast()
          }
        case 20: try await exchangeKeys(theirs: payload)
        case 80: try answer(payload)
        case 81, 82: answered(payload)
        case 1: throw Self.disconnected(payload)
        case 96, 97: throw CloudError.offline
        case 90:
          // Channels the server would open, such as forwarded ones, are refused.
          var reader = SSHReader(Data(payload.dropFirst()))
          _ = try reader.string()
          var refusal = SSHWriter(92)
          refusal.integer(try reader.integer())
          refusal.integer(1)
          refusal.string("")
          refusal.string("")
          try send(refusal.data)
        case 98:
          // How the program at the other end ended.
          var reader = SSHReader(Data(payload.dropFirst(5)))
          _ = try reader.string()
          if try reader.byte() != 0 {
            var answer = SSHWriter(100)
            answer.integer(condition.withLock { remote })
            try send(answer.data)
          }
        default: try skip(payload)
        }
        // New keys after this much arrived, too.
        if receivedBytes >= limits.rekeyBytes || receivedPackets >= limits.rekeyPackets, sending.withLock({ $0.offer == nil }) {
          try offerKeys(theirs: nil)
        }
      }
    } catch {
      end(error as? CloudError ?? .offline)
    }
  }

  /// Notices when the other side is gone, keeps routers from forgetting the connection, and asks for new keys when the
  /// time has come.
  private func keepAlive() {
    let interval = limits.keepAliveInterval
    // A minute without a word from the server is too long, however often it's asked.
    let patience = interval > .zero ? max(4, Int((Duration.seconds(60) / interval).rounded(.up))) : 4
    Task.detached { [weak self] in
      while true {
        try? await Task.sleep(for: interval)
        guard let self, !self.condition.withLock({ self.isOver }) else { return }
        let silence = self.condition.withLock {
          self.unanswered += 1
          return self.unanswered
        }
        guard silence <= patience else { return self.end(.timedOut) }
        let (isDue, isLate) = self.sending.withLock { state in
          (self.isDue(state), state.offered.map { ContinuousClock.now - $0 > self.limits.exchangeTime } ?? false)
        }
        guard !isLate else { return self.end(.timedOut) }
        if isDue { _ = try? self.offerKeys(theirs: nil) }
        var question = SSHWriter(80)
        question.string("keepalive@openssh.com")
        question.flag(true)
        try? self.send(question.data, asking: .keepAlive)
      }
    }
  }

  private func end(_ error: CloudError) {
    condition.withLock {
      if failure == nil { failure = error }
      isOver = true
      condition.broadcast()
    }
    link.withLock { $0 }?.close()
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
      var message = SSHWriter(94, capacity: 9 + part.count)
      message.integer(condition.withLock { remote })
      message.string(part)
      try send(message.data)
    }
  }

  func read(upTo count: Int) -> Data? {
    let part: Data? = condition.withLock {
      while incoming.isEmpty, !isOver { condition.wait() }
      guard let first = incoming.first else { return nil }
      if first.count <= count {
        incoming.removeFirst()
        return first
      }
      incoming[0] = Data(first.dropFirst(count))
      return Data(first.prefix(count))
    }
    if let part { try? giveBack(part.count) }
    return part
  }

  /// Gives the server room again for what the reader took, once that is half the window.
  private func giveBack(_ count: Int) throws {
    let (amount, channel) = condition.withLock { () -> (Int, UInt32) in
      consumed += count
      guard consumed > Self.window / 2 else { return (0, remote) }
      defer { consumed = 0 }
      room += consumed
      return (consumed, remote)
    }
    guard amount > 0 else { return }
    var adjust = SSHWriter(93)
    adjust.integer(channel)
    adjust.integer(UInt32(amount))
    try send(adjust.data)
  }

  func hostKey() -> String? { condition.withLock { keyLines } }
  func problem() -> CloudError { condition.withLock { failure ?? .offline } }
  func stop() { end(.offline) }
}
