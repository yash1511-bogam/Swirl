#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation
import NetworkRoute
import Synchronization

/// What carries SMB: a TCP connection that went the route's way, or a pipe to a server in the same process, for tests.
protocol SMBLink: AnyObject, Sendable {
  func receive(exactly count: Int) async throws -> Data
  /// Takes bytes for sending and returns at once. They leave in the order of the calls.
  func enqueue(_ data: Data, completion: @escaping @Sendable ((any Error)?) -> Void)
  func close()
}

extension RoutedStream: SMBLink {}

enum SMBCommand {
  static let negotiate: UInt16 = 0, sessionSetup: UInt16 = 1, logoff: UInt16 = 2, treeConnect: UInt16 = 3, create: UInt16 = 5
  static let close: UInt16 = 6, flush: UInt16 = 7, read: UInt16 = 8, write: UInt16 = 9, ioctl: UInt16 = 11, cancel: UInt16 = 12
  static let echo: UInt16 = 13, queryDirectory: UInt16 = 14, queryInfo: UInt16 = 16, setInfo: UInt16 = 17, oplockBreak: UInt16 = 18
}

/// The 64 bytes in front of every message (MS-SMB2 2.2.1).
struct SMBHeader {
  static let size = 64
  static let protocolID = Data([0xFE, 0x53, 0x4D, 0x42])
  static let response: UInt32 = 0x1, asynchronous: UInt32 = 0x2, signed: UInt32 = 0x8

  let status: UInt32
  let command: UInt16
  let credits: UInt16
  let flags: UInt32
  let next: UInt32
  let messageID: UInt64
  let tree: UInt32
  let session: UInt64

  init(_ message: Data) throws {
    let reader = SMBReader(message)
    guard reader.count >= Self.size, try reader.data(at: 0, count: 4) == Self.protocolID, try reader.u16(at: 4) == 64 else { throw SMBError.malformed }
    status = try reader.u32(at: 8)
    command = try reader.u16(at: 12)
    credits = try reader.u16(at: 14)
    flags = try reader.u32(at: 16)
    next = try reader.u32(at: 20)
    messageID = try reader.u64(at: 24)
    tree = flags & Self.asynchronous != 0 ? 0 : try reader.u32(at: 36)
    session = try reader.u64(at: 40)
    guard flags & Self.response != 0 else { throw SMBError.malformed }
  }
}

/// An answer, as it arrived and was checked.
struct SMBResponse: Sendable {
  let status: UInt32
  /// The whole message, its header included. Offsets in it count from the header.
  let message: Data

  var reader: SMBReader { SMBReader(message) }

  /// Throws the server's no, unless it's one of these.
  func check(allowing allowed: Set<UInt32> = []) throws {
    guard status == SMBStatus.success || allowed.contains(status) else { throw SMBError.status(status) }
  }

  /// A part of the answer that the server places with an offset from the header and a length.
  func field(offset: Int, length: Int, atLeast start: Int, most: Int) throws -> Data {
    guard length > 0 else { return Data() }
    guard length <= most, offset >= start else { throw SMBError.malformed }
    return try reader.data(at: offset, count: length)
  }
}

/// What was agreed with the server when the connection began.
struct SMBAgreement: Sendable {
  static let dialects: [UInt16] = [0x0202, 0x0210, 0x0300, 0x0302, 0x0311]

  var dialect: UInt16 = 0
  var serverGuid = Data()
  var security: UInt16 = 0
  var capabilities: UInt32 = 0
  var maxRead = 65_536
  var maxWrite = 65_536
  var maxTransact = 65_536
  var cipher: SMBCipher?
  var signing = SMBSigning.hmacSHA256
  /// Everything said so far, for SMB 3.1.1.
  var preauth = Data(count: 64)

  var isLargeMTU: Bool { dialect > 0x0202 && capabilities & 0x4 != 0 }
}

/// One connection to a server. Requests leave one after another with rising message numbers, as far as the server's credits
/// allow, and their answers can come back in any order. Once a session has keys, every request is signed, or encrypted
/// where the server can, and every answer has to be too: an answer that isn't is never used.
final class SMBConnection: Sendable {
  private struct Waiting {
    var continuation: CheckedContinuation<SMBResponse, any Error>?
    var deadline: ContinuousClock.Instant
    /// Whether the answer has to be signed, or encrypted.
    var isSigned: Bool
    var isEncrypted: Bool
  }

  private struct State {
    var next: UInt64 = 0
    var credits = 1
    var waiting: [UInt64: Waiting] = [:]
    var needCredits: [(count: Int, continuation: CheckedContinuation<Void, any Error>)] = []
    var failure: CloudError?
    var session: UInt64 = 0
    var signer: SMBSigner?
    var sealer: SMBSealer?
    var encrypts = false
    var nonce: UInt64 = 0
    var agreement = SMBAgreement()
    /// What this side said at the start, which the server repeats before 3.1.1.
    var guid = Data()
    var mode: UInt16 = 3
  }

  /// What a request said, for 3.1.1's hash, and which number it got, for cancelling.
  private final class Sent: Sendable {
    let message = Mutex<Data?>(nil)
    let id = Mutex<UInt64?>(nil)
  }

  /// Read answers are at most a megabyte, listings 64 KB, so nothing larger may arrive.
  static let largestFrame = (1 << 20) + (128 << 10)

  private let state = Mutex(State())
  private let link: any SMBLink
  /// Why the link broke, in the route's words when it closed it.
  private let lost: @Sendable () -> CloudError

  init(_ link: any SMBLink, lost: @escaping @Sendable () -> CloudError = { .offline }) {
    self.link = link
    self.lost = lost
    startReading()
    startWatching()
  }

  deinit { link.close() }

  var isClosed: Bool { state.withLock { $0.failure != nil } }
  var agreement: SMBAgreement { state.withLock { $0.agreement } }
  var isEncrypting: Bool { state.withLock { $0.encrypts } }

  func close() { fail(.offline) }

  private func fail(_ error: CloudError) {
    let (waiting, credits) = state.withLock { state in
      if state.failure == nil { state.failure = error }
      defer {
        state.waiting = [:]
        state.needCredits = []
      }
      return (state.waiting.values.compactMap(\.continuation), state.needCredits.map(\.continuation))
    }
    let failure = state.withLock { $0.failure } ?? error
    for continuation in waiting { continuation.resume(throwing: failure) }
    for continuation in credits { continuation.resume(throwing: failure) }
    link.close()
  }

  // MARK: Requests

  /// Sends a request and waits for its answer.
  /// - Parameters:
  ///   - charge: Its credits: one for every 64 KB that it sends or asks for.
  ///   - isProtected: Whether it's signed or encrypted like everything once the session has keys. Signing in isn't.
  func send(
    _ command: UInt16, _ body: Data, tree: UInt32 = 0, charge: Int = 1, timeout: Duration = .seconds(30), isProtected: Bool = true
  ) async throws -> SMBResponse {
    try await exchange(command, body, tree: tree, charge: charge, timeout: timeout, isProtected: isProtected).response
  }

  /// The same, with the request as it went out.
  func exchange(
    _ command: UInt16, _ body: Data, tree: UInt32 = 0, charge: Int = 1, timeout: Duration = .seconds(30), isProtected: Bool = true
  ) async throws -> (request: Data, response: SMBResponse) {
    let count = max(charge, 1)
    try Task.checkCancellation()
    try await takeCredits(count)
    let sent = Sent()
    let response = try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<SMBResponse, any Error>) in
        let problem: (any Error)? = state.withLock { state in
          if let failure = state.failure { return failure }
          let id = state.next
          state.next += UInt64(count)
          let isLarge = state.agreement.isLargeMTU
          var message = SMBFields(capacity: SMBHeader.size + body.count)
          message.bytes(SMBHeader.protocolID)
          message.u16(64)
          // 2.0.2 has no credit charges, and the first message doesn't know yet.
          message.u16(isLarge ? UInt16(count) : 0)
          message.u32(0)
          message.u16(command)
          message.u16(UInt16(min(count + 31, 512)))
          message.u32(0)
          message.u32(0)
          message.u64(id)
          message.u32(0xFEFF)
          message.u32(tree)
          message.u64(state.session)
          message.zeros(16)
          message.bytes(body)
          var data = message.data
          let encrypts = isProtected && state.encrypts && state.sealer != nil
          let signs = isProtected && !encrypts && state.signer != nil
          do {
            let wire: Data
            if encrypts, let sealer = state.sealer {
              state.nonce += 1
              wire = try sealer.seal(data, number: state.nonce)
            } else {
              if signs, let signer = state.signer { try signer.sign(&data) }
              wire = data
            }
            sent.message.withLock { $0 = data }
            sent.id.withLock { $0 = id }
            state.waiting[id] = Waiting(continuation: continuation, deadline: .now + timeout, isSigned: signs, isEncrypted: encrypts)
            let length = wire.count
            link.enqueue(Data([0, UInt8(truncatingIfNeeded: length >> 16), UInt8(truncatingIfNeeded: length >> 8), UInt8(truncatingIfNeeded: length)])) { _ in }
            link.enqueue(wire) { [weak self] error in
              guard let self, error != nil else { return }
              // Not from inside the lock that sent it.
              Task { self.fail(self.lost()) }
            }
            return nil
          } catch {
            return error
          }
        }
        if let problem { continuation.resume(throwing: problem) }
      }
    } onCancel: {
      if let id = sent.id.withLock({ $0 }) { self.abandon(id) }
    }
    return (sent.message.withLock { $0 } ?? Data(), response)
  }

  /// The answer still comes, and gives its credits, but nobody waits for it anymore.
  private func abandon(_ id: UInt64) {
    let continuation = state.withLock { state in
      defer { state.waiting[id]?.continuation = nil }
      return state.waiting[id]?.continuation
    }
    continuation?.resume(throwing: CancellationError())
  }

  private func takeCredits(_ count: Int) async throws {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
      let result: Result<Bool, CloudError> = state.withLock { state in
        if let failure = state.failure { return .failure(failure) }
        if state.needCredits.isEmpty, state.credits >= count {
          state.credits -= count
          return .success(true)
        }
        // Nothing is on its way that could bring more.
        guard !state.waiting.isEmpty else { return .failure(.busy) }
        state.needCredits.append((count, continuation))
        return .success(false)
      }
      switch result {
      case .success(true): continuation.resume()
      case .success(false): break
      case .failure(let error): continuation.resume(throwing: error)
      }
    }
  }

  // MARK: Answers

  private func startReading() {
    let link = link
    Task.detached(priority: .userInitiated) { [weak self] in
      do {
        while true {
          let head = [UInt8](try await link.receive(exactly: 4))
          let length = Int(head[1]) << 16 | Int(head[2]) << 8 | Int(head[3])
          guard head[0] == 0, (SMBHeader.size...Self.largestFrame).contains(length) else { throw SMBError.malformed }
          let frame = try await link.receive(exactly: length)
          guard let self else { return link.close() }
          try self.receive(Data(frame))
        }
      } catch {
        guard let self else { return }
        self.fail(self.reason(error))
      }
    }
  }

  private func reason(_ error: any Error) -> CloudError {
    switch error {
    case let error as CloudError: error
    case let error as SMBError: error.cloud("")
    default: lost()
    }
  }

  /// Ends the connection when an answer takes too long. A server that doesn't answer one won't answer the next either.
  private func startWatching() {
    Task.detached { [weak self] in
      while true {
        try? await Task.sleep(for: .seconds(1))
        guard let self, !self.isClosed else { return }
        let now = ContinuousClock.now
        if self.state.withLock({ $0.waiting.values.contains { $0.deadline < now } }) { self.fail(.timedOut) }
      }
    }
  }

  private func receive(_ frame: Data) throws {
    var message = frame
    var isEncrypted = false
    switch frame.prefix(4) {
    case SMBSealer.protocolID:
      guard let sealer = state.withLock({ $0.sealer }) else { throw SMBError.malformed }
      message = try sealer.open(frame)
      isEncrypted = true
    case SMBHeader.protocolID: break
    case Data([0xFF, 0x53, 0x4D, 0x42]): throw CloudError.server(SMBWords.smb1)
    default: throw SMBError.malformed
    }
    let header = try SMBHeader(message)
    // Swirl sends nothing compounded, so nothing compounded comes back.
    guard header.next == 0 else { throw SMBError.malformed }
    // Breaks of oplocks and leases, which Swirl never asks for.
    if header.messageID == .max { return }
    let isInterim = header.status == SMBStatus.pending && header.flags & SMBHeader.asynchronous != 0
    guard let waiting = state.withLock({ $0.waiting[header.messageID] }) else { throw SMBError.malformed }
    if !isInterim {
      if waiting.isEncrypted, !isEncrypted { throw CloudError.server(SMBWords.badSignature) }
      if waiting.isSigned, !isEncrypted {
        if header.flags & SMBHeader.signed == 0 {
          // A session that the server has forgotten has no key left to sign with. That only ends the connection.
          guard header.status == SMBStatus.userSessionDeleted || header.status == SMBStatus.networkSessionExpired else {
            throw CloudError.server(SMBWords.badSignature)
          }
        } else if let signer = state.withLock({ $0.signer }), try !signer.verify(message) {
          throw CloudError.server(SMBWords.badSignature)
        }
      }
    }
    let (continuation, woken, stuck) = state.withLock { state in
      state.credits = min(state.credits + Int(header.credits), 65_535)
      var woken: [CheckedContinuation<Void, any Error>] = []
      while let first = state.needCredits.first, first.count <= state.credits {
        state.credits -= first.count
        woken.append(first.continuation)
        state.needCredits.removeFirst()
      }
      var continuation: CheckedContinuation<SMBResponse, any Error>?
      if isInterim {
        // The server works on it, and says so. It may take minutes, such as a copy on the server.
        state.waiting[header.messageID]?.deadline = .now + .seconds(300)
      } else {
        continuation = state.waiting.removeValue(forKey: header.messageID)?.continuation
      }
      return (continuation, woken, state.waiting.isEmpty && !state.needCredits.isEmpty)
    }
    for waiter in woken { waiter.resume() }
    continuation?.resume(returning: SMBResponse(status: header.status, message: message))
    // The session is gone on the server, so nothing more can be signed with it. A new connection starts again.
    if !isInterim, header.status == SMBStatus.userSessionDeleted || header.status == SMBStatus.networkSessionExpired { fail(.offline) }
    // A server that gives no credits back leaves nothing to wait for.
    if stuck { fail(.busy) }
  }
}

// MARK: - Beginning

extension SMBConnection {
  static let ciphers: [SMBCipher] = [.aes128GCM, .aes256GCM, .aes128CCM, .aes256CCM]
  static let signings: [SMBSigning] = [.aesGMAC, .aesCMAC, .hmacSHA256]

  /// The request that begins it all: every dialect from 2.0.2 to 3.1.1, and for 3.1.1 what protects it.
  static func negotiation(_ target: SMBTarget, guid: Data, salt: Data) -> Data {
    var body = SMBFields(capacity: 256)
    body.u16(36)
    body.u16(UInt16(SMBAgreement.dialects.count))
    // Signing is always wanted, and required unless it's a guest, who can't sign.
    body.u16(target.security == .guest ? 1 : 3)
    body.u16(0)
    body.u32(0x4 | 0x40)
    body.bytes(guid)
    body.u32(0)
    body.u16(0)
    body.u16(0)
    for dialect in SMBAgreement.dialects { body.u16(dialect) }
    var contexts: [(UInt16, Data)] = []
    var preauth = SMBFields()
    preauth.u16(1)
    preauth.u16(UInt16(salt.count))
    preauth.u16(1)
    preauth.bytes(salt)
    contexts.append((1, preauth.data))
    var ciphers = SMBFields()
    ciphers.u16(UInt16(Self.ciphers.count))
    for cipher in Self.ciphers { ciphers.u16(cipher.rawValue) }
    contexts.append((2, ciphers.data))
    var signings = SMBFields()
    signings.u16(UInt16(Self.signings.count))
    for signing in Self.signings { signings.u16(signing.rawValue) }
    contexts.append((8, signings.data))
    contexts.append((5, SMBText.utf16(target.host)))
    body.align(8)
    body.set(UInt32(SMBHeader.size + body.count), at: 28)
    body.set(UInt16(contexts.count), at: 32)
    for (index, (type, data)) in contexts.enumerated() {
      if index > 0 { body.align(8) }
      body.u16(type)
      body.u16(UInt16(data.count))
      body.u32(0)
      body.bytes(data)
    }
    return body.data
  }

  func negotiate(_ target: SMBTarget, guid: Data) async throws {
    let (request, response) = try await exchange(SMBCommand.negotiate, Self.negotiation(target, guid: guid, salt: SMBText.random(32)), isProtected: false)
    try response.check()
    let reader = response.reader
    guard try reader.u16(at: 64) == 65 else { throw SMBError.malformed }
    var agreement = SMBAgreement()
    agreement.security = try reader.u16(at: 66)
    agreement.dialect = try reader.u16(at: 68)
    agreement.serverGuid = try reader.data(at: 72, count: 16)
    agreement.capabilities = try reader.u32(at: 88)
    guard SMBAgreement.dialects.contains(agreement.dialect) else { throw SMBError.malformed }
    let largest = agreement.dialect > 0x0202 && agreement.capabilities & 0x4 != 0 ? 1 << 20 : 65_536
    let sizes = try [92, 96, 100].map { Int(try reader.u32(at: $0)) }
    guard sizes.allSatisfy({ $0 >= 4_096 }) else { throw SMBError.malformed }
    (agreement.maxTransact, agreement.maxRead, agreement.maxWrite) = (min(sizes[0], largest), min(sizes[1], largest), min(sizes[2], largest))
    switch agreement.dialect {
    case 0x0202, 0x0210: agreement.signing = .hmacSHA256
    case 0x0300, 0x0302:
      agreement.signing = .aesCMAC
      agreement.cipher = agreement.capabilities & 0x40 != 0 ? .aes128CCM : nil
    default:
      agreement.signing = .aesCMAC
      try Self.readContexts(response, into: &agreement)
      agreement.preauth = SMBKeys.preauth(SMBKeys.preauth(Data(count: 64), request), response.message)
    }
    if target.security == .encrypted, agreement.cipher == nil { throw CloudError.noEncryption }
    state.withLock {
      $0.agreement = agreement
      $0.mode = target.security == .guest ? 1 : 3
    }
  }

  /// The negotiate contexts of 3.1.1's answer. Each kind may come once, and only with what was offered.
  private static func readContexts(_ response: SMBResponse, into agreement: inout SMBAgreement) throws {
    let reader = response.reader
    let count = Int(try reader.u16(at: 70))
    var position = Int(try reader.u32(at: 124)), seen = Set<UInt16>()
    guard (1...16).contains(count), position >= SMBHeader.size + 64 else { throw SMBError.malformed }
    for index in 0..<count {
      if index > 0 { position = (position + 7) & ~7 }
      let type = try reader.u16(at: position), length = Int(try reader.u16(at: position + 2))
      var data = SMBReader(try reader.data(at: position + 8, count: length))
      position += 8 + length
      guard seen.insert(type).inserted else { throw SMBError.malformed }
      switch type {
      case 1:
        let algorithms = try data.u16(), salt = Int(try data.u16())
        guard algorithms == 1, try data.u16() == 1 else { throw SMBError.malformed }
        _ = try data.data(salt)
      case 2:
        guard try data.u16() == 1 else { throw SMBError.malformed }
        let value = try data.u16()
        guard value == 0 || Self.ciphers.contains(where: { $0.rawValue == value }) else { throw SMBError.malformed }
        agreement.cipher = SMBCipher(rawValue: value)
      case 8:
        guard try data.u16() == 1, let signing = SMBSigning(rawValue: try data.u16()), Self.signings.contains(signing) else { throw SMBError.malformed }
        agreement.signing = signing
      default: continue
      }
    }
    guard seen.contains(1) else { throw SMBError.malformed }
  }

  /// Signs in with NTLMv2 inside SPNEGO, and makes the session's keys (MS-SMB2 3.2.4.2.3, 3.2.5.3).
  func signIn(_ target: SMBTarget, previous: UInt64 = 0) async throws {
    let guestFirst = target.user.isEmpty
    let tries: [NTLMClient] =
      target.security != .guest
      ? [NTLMClient(user: target.user, domain: target.domain, password: target.password, host: target.host)]
      : guestFirst
        ? [NTLMClient(user: "", domain: "", password: "", isAnonymous: true, host: target.host), NTLMClient(user: "Guest", domain: "", password: "", host: target.host)]
        : [NTLMClient(user: target.user, domain: target.domain, password: target.password, host: target.host)]
    for (index, client) in tries.enumerated() {
      do {
        return try await signIn(target, client, previous: previous)
      } catch SMBError.status(let code) where index < tries.count - 1 && (code == SMBStatus.logonFailure || code == SMBStatus.accessDenied) {
        state.withLock { $0.session = 0 }
      }
    }
    throw SMBError.status(SMBStatus.logonFailure)
  }

  private func signIn(_ target: SMBTarget, _ start: NTLMClient, previous: UInt64) async throws {
    var client = start
    let agreement = self.agreement
    var hash = agreement.preauth
    var token = SPNEGO.initial(client.negotiate)
    for round in 0..<2 {
      var body = SMBFields(capacity: 24 + token.count)
      body.u16(25)
      body.byte(0)
      body.byte(target.security == .guest ? 1 : 3)
      body.u32(0)
      body.u32(0)
      body.u16(UInt16(SMBHeader.size + 24))
      body.u16(UInt16(token.count))
      body.u64(previous)
      body.bytes(token)
      let (request, response) = try await exchange(SMBCommand.sessionSetup, body.data, isProtected: false)
      if agreement.dialect == 0x0311 { hash = SMBKeys.preauth(hash, request) }
      guard response.status == SMBStatus.success || response.status == SMBStatus.moreProcessing else { throw SMBError.status(response.status) }
      let reader = response.reader
      guard try reader.u16(at: 64) == 9 else { throw SMBError.status(response.status == 0 ? SMBStatus.logonFailure : response.status) }
      let blob = try response.field(offset: Int(try reader.u16(at: 68)), length: Int(try reader.u16(at: 70)), atLeast: SMBHeader.size + 8, most: 65_535)
      switch response.status {
      case SMBStatus.moreProcessing where round == 0:
        let session = try SMBHeader(response.message).session
        guard session != 0 else { throw SMBError.malformed }
        state.withLock { $0.session = session }
        if agreement.dialect == 0x0311 { hash = SMBKeys.preauth(hash, response.message) }
        let answer = try SPNEGO.parse(blob)
        guard answer.state == nil || answer.state == 1, let challenge = answer.token else { throw SMBError.status(SMBStatus.logonFailure) }
        let message = try client.authenticate(try NTLMChallenge(challenge))
        token = SPNEGO.response(message, mic: client.mic(SPNEGO.mechanisms))
      case SMBStatus.success where round == 1:
        let answer = blob.isEmpty ? SPNEGO.Answer() : try SPNEGO.parse(blob)
        guard answer.state == nil || answer.state == 0 else { throw SMBError.status(SMBStatus.logonFailure) }
        if let mic = answer.mic, client.exportedKey != nil, !client.isServerMIC(mic, SPNEGO.mechanisms) { throw CloudError.server(SMBWords.badSignature) }
        try finish(target, client, flags: try reader.u16(at: 66), hash: hash, last: response.message)
        return
      default:
        throw SMBError.status(response.status == SMBStatus.success || response.status == SMBStatus.moreProcessing ? SMBStatus.logonFailure : response.status)
      }
    }
    throw SMBError.malformed
  }

  /// Makes the keys, and checks that the server's last answer is signed with them: only the real server knows them.
  private func finish(_ target: SMBTarget, _ client: NTLMClient, flags: UInt16, hash: Data, last: Data) throws {
    let agreement = self.agreement
    let isGuest = flags & 0x3 != 0
    guard !isGuest else {
      guard target.security == .guest else { throw CloudError.server(SMBWords.onlyGuest) }
      guard agreement.security & 2 == 0 else { throw CloudError.server(SMBWords.guestNeedsSigning) }
      return
    }
    guard let exported = client.exportedKey else { throw SMBError.malformed }
    let key = Data((exported + Data(count: 16)).prefix(16))
    let signing: Data
    var sealer: SMBSealer?
    let session = state.withLock { $0.session }
    switch agreement.dialect {
    case 0x0202, 0x0210:
      signing = key
    case 0x0300, 0x0302:
      signing = SMBKeys.derive(key, label: "SMB2AESCMAC", context: SMBKeys.text("SmbSign"))
      if let cipher = agreement.cipher {
        sealer = SMBSealer(
          cipher: cipher, outgoing: SMBKeys.derive(key, label: "SMB2AESCCM", context: SMBKeys.text("ServerIn ")),
          incoming: SMBKeys.derive(key, label: "SMB2AESCCM", context: SMBKeys.text("ServerOut")), session: session)
      }
    default:
      signing = SMBKeys.derive(key, label: "SMBSigningKey", context: hash)
      if let cipher = agreement.cipher {
        sealer = SMBSealer(
          cipher: cipher, outgoing: SMBKeys.derive(key, label: "SMBC2SCipherKey", context: hash, bits: cipher.keyBits),
          incoming: SMBKeys.derive(key, label: "SMBS2CCipherKey", context: hash, bits: cipher.keyBits), session: session)
      }
    }
    let signer = SMBSigner(algorithm: agreement.signing, key: signing)
    let header = try SMBHeader(last)
    // SMB 3 always signs it. 2.x may not, and then the next answers have to be.
    if header.flags & SMBHeader.signed != 0 || agreement.dialect >= 0x0300 {
      guard header.flags & SMBHeader.signed != 0, try signer.verify(last) else { throw CloudError.server(SMBWords.badSignature) }
    }
    // Encrypted whenever the server can, and always when it asks for it.
    if flags & 0x4 != 0, sealer == nil { throw CloudError.noEncryption }
    state.withLock {
      $0.signer = signer
      $0.sealer = sealer
      $0.encrypts = sealer != nil
    }
  }

  /// Connects to the shared folder. Returns its number.
  func connect(share: String, on host: String) async throws -> UInt32 {
    let path = SMBText.utf16("\\\\" + host + "\\" + share)
    var body = SMBFields(capacity: 8 + path.count)
    body.u16(9)
    body.u16(0)
    body.u16(UInt16(SMBHeader.size + 8))
    body.u16(UInt16(path.count))
    body.bytes(path)
    let response = try await send(SMBCommand.treeConnect, body.data)
    do { try response.check() } catch SMBError.status(SMBStatus.badNetworkName) { throw CloudError.server(SMBWords.noShare(share)) }
    let reader = response.reader
    guard try reader.u16(at: 64) == 16 else { throw SMBError.malformed }
    guard try reader.u8(at: 66) == 1 else { throw CloudError.server(SMBWords.notDisk(share)) }
    let flags = try reader.u32(at: 68)
    let tree = try SMBHeader(response.message).tree
    // A share that wants encryption gets it. A server that can't encrypt can't want it.
    if flags & 0x8000 != 0 {
      guard state.withLock({ $0.sealer != nil }) else { throw CloudError.noEncryption }
      state.withLock { $0.encrypts = true }
    }
    try await validate(tree: tree)
    return tree
  }

  /// Before 3.1.1, the server repeats what it received at the start, signed, so that nobody can have lowered the dialect or
  /// taken away the signing on the way (MS-SMB2 3.2.5.14.12). Servers that don't know it say so, and that's signed too.
  private func validate(tree: UInt32) async throws {
    let (agreement, signs, guid, mode) = state.withLock { ($0.agreement, $0.signer != nil, $0.guid, $0.mode) }
    // Only 3.0 and 3.0.2 have it. 2.x never did, and 3.1.1 hashes everything instead.
    guard agreement.dialect == 0x0300 || agreement.dialect == 0x0302, signs else { return }
    var input = SMBFields(capacity: 34)
    input.u32(0x4 | 0x40)
    input.bytes(guid)
    input.u16(mode)
    input.u16(UInt16(SMBAgreement.dialects.count))
    for dialect in SMBAgreement.dialects { input.u16(dialect) }
    let tolerated: Set<UInt32> = [SMBStatus.fileClosed, SMBStatus.invalidDeviceRequest, SMBStatus.fsDriverRequired, SMBStatus.notSupported, SMBStatus.invalidParameter]
    let (status, output) = try await ioctl(0x0014_0204, file: Data(repeating: 0xFF, count: 16), input: input.data, tree: tree, most: 24)
    if tolerated.contains(status) { return }
    guard status == SMBStatus.success, output.count == 24 else { throw CloudError.server(SMBWords.badSignature) }
    let reader = SMBReader(output)
    guard try reader.u32(at: 0) == agreement.capabilities, try reader.data(at: 4, count: 16) == agreement.serverGuid,
      try reader.u16(at: 20) == agreement.security, try reader.u16(at: 22) == agreement.dialect
    else { throw CloudError.server(SMBWords.badSignature) }
  }

  /// A file system control on a file, or on the server with a file of all ones. Returns its status, which callers decide on.
  func ioctl(_ code: UInt32, file: Data, input: Data, tree: UInt32, most: Int, timeout: Duration = .seconds(30)) async throws -> (UInt32, Data) {
    var body = SMBFields(capacity: 56 + input.count)
    body.u16(57)
    body.u16(0)
    body.u32(code)
    body.bytes(file)
    body.u32(UInt32(SMBHeader.size + 56))
    body.u32(UInt32(input.count))
    body.u32(0)
    body.u32(0)
    body.u32(0)
    body.u32(UInt32(most))
    body.u32(1)
    body.u32(0)
    body.bytes(input)
    if input.isEmpty { body.byte(0) }
    let response = try await send(SMBCommand.ioctl, body.data, tree: tree, charge: max(1, (max(input.count, most) - 1) / 65_536 + 1), timeout: timeout)
    // Copies on the server say what they can do with an error, and with the usual body.
    guard response.status == SMBStatus.success || response.status == SMBStatus.invalidParameter || response.status == SMBStatus.bufferOverflow,
      response.message.count >= SMBHeader.size + 48, try response.reader.u16(at: 64) == 49
    else { return (response.status, Data()) }
    let reader = response.reader
    let output = try response.field(offset: Int(try reader.u32(at: 96)), length: Int(try reader.u32(at: 100)), atLeast: SMBHeader.size + 48, most: most)
    return (response.status, output)
  }

  /// Signs in again after the server forgot the session, or opens everything on a new connection.
  static func open(_ target: SMBTarget, over link: any SMBLink, guid: Data, lost: @escaping @Sendable () -> CloudError = { .offline }) async throws
    -> (SMBConnection, UInt32)
  {
    let connection = SMBConnection(link, lost: lost)
    // Everything up to the shared folder stays within 40 seconds, like SSH.
    let limit = Task {
      guard (try? await Task.sleep(for: .seconds(40))) != nil else { return }
      connection.fail(.timedOut)
    }
    defer { limit.cancel() }
    do {
      connection.state.withLock { $0.guid = guid }
      try await connection.negotiate(target, guid: guid)
      try await connection.signIn(target)
      return (connection, try await connection.connect(share: target.share, on: target.host))
    } catch {
      connection.close()
      throw error
    }
  }
}
