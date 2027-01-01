import CryptoKit
import Foundation
import Synchronization
@testable import CloudStorage

/// Bytes from one side to the other, in the same process.
final class SMBPipe: Sendable {
  private struct State {
    var buffer = Data()
    var waiting: (count: Int, continuation: CheckedContinuation<Data, any Error>)?
    var isClosed = false
  }
  private let state = Mutex(State())

  func write(_ data: Data) {
    let ready: (CheckedContinuation<Data, any Error>, Data)? = state.withLock { state in
      guard !state.isClosed else { return nil }
      state.buffer.append(data)
      guard let waiting = state.waiting, state.buffer.count >= waiting.count else { return nil }
      state.waiting = nil
      let taken = Data(state.buffer.prefix(waiting.count))
      state.buffer = Data(state.buffer.dropFirst(waiting.count))
      return (waiting.continuation, taken)
    }
    if let (continuation, data) = ready { continuation.resume(returning: data) }
  }

  func read(exactly count: Int) async throws -> Data {
    try await withCheckedThrowingContinuation { continuation in
      let result: Result<Data, any Error>? = state.withLock { state in
        if state.buffer.count >= count {
          let taken = Data(state.buffer.prefix(count))
          state.buffer = Data(state.buffer.dropFirst(count))
          return .success(taken)
        }
        if state.isClosed { return .failure(CloudError.offline) }
        state.waiting = (count, continuation)
        return nil
      }
      if let result { continuation.resume(with: result) }
    }
  }

  func close() {
    let waiting = state.withLock { state in
      state.isClosed = true
      defer { state.waiting = nil }
      return state.waiting?.continuation
    }
    waiting?.resume(throwing: CloudError.offline)
  }
}

/// The client's end of a connection to `SimulatedSMB`.
final class SMBTestLink: SMBLink {
  let toServer = SMBPipe(), toClient = SMBPipe()

  func receive(exactly count: Int) async throws -> Data { try await toClient.read(exactly: count) }
  func enqueue(_ data: Data, completion: @escaping @Sendable ((any Error)?) -> Void) {
    toServer.write(data)
    completion(nil)
  }
  func close() {
    toServer.close()
    toClient.close()
  }
}

/// A file or folder of the simulated server. Paths are the server's, with backslashes, and compared without case, like Windows.
struct SMBNode: Sendable {
  var name: String
  var isFolder: Bool
  var data = Data()
  var modified = Date()
}

/// An SMB server in the test process: SMB 2.0.2 to 3.1.1, NTLMv2 inside SPNEGO with both MICs checked, signing, encryption,
/// and the commands that Swirl uses, on files kept in memory. It can be told to misbehave.
final class SimulatedSMB: Sendable {
  struct Options: Sendable {
    var dialects: [UInt16] = [0x0202, 0x0210, 0x0300, 0x0302, 0x0311]
    /// What it picks for 3.1.1, when the client offers it. Nil for none.
    var cipher: SMBCipher? = .aes128GCM
    var signing: SMBSigning = .aesGMAC
    /// For 3.0 and 3.0.2.
    var encrypts30 = true
    var users: [String: String] = ["alice": "Wonder land"]
    /// Like Samba's "map to guest = bad user".
    var mapsToGuest = false
    var requiresSigning = true
    var share = "Media"
    var encryptsShare = false
    var copiesOnServer = true
    var available: Int64 = 500_000_000_000
  }

  /// What it does wrong on purpose.
  struct Faults: Sendable {
    /// Changes a byte of the next signed or encrypted answer.
    var tamper = false
    /// Ends the connection once this much more was written.
    var dropAfter: Int?
    /// Says that files are this much larger than they are.
    var sizeError: Int64 = 0
    /// Doesn't sign the next answer that it should.
    var unsigned = false
    /// Keeps one byte of the next write other than it was sent.
    var changesByte = false
    /// Answers the write that has this offset in it as if it had kept it, and doesn't, which leaves zeros there.
    var losesWriteAt: Int?
    /// Loses the end of the next file that's flushed.
    var cutsFile = false
  }

  let options: Options
  let files = Mutex<[String: SMBNode]>(["": SMBNode(name: "", isFolder: true)])
  let faults = Mutex(Faults())
  let written = Mutex(0)
  /// Connections it was asked for, to see that the drive reconnects.
  let connections = Mutex(0)

  init(_ options: Options = Options()) { self.options = options }

  /// A new connection, served until either side ends it.
  func connect() -> SMBTestLink {
    let link = SMBTestLink()
    connections.withLock { $0 += 1 }
    Task.detached { [self] in
      var connection = SMBServerConnection(self)
      do {
        while true {
          let head = [UInt8](try await link.toServer.read(exactly: 4))
          let length = Int(head[1]) << 16 | Int(head[2]) << 8 | Int(head[3])
          let frame = try await link.toServer.read(exactly: length)
          for answer in try connection.handle(frame) {
            link.toClient.write(Data([0, UInt8(answer.count >> 16 & 0xFF), UInt8(answer.count >> 8 & 0xFF), UInt8(answer.count & 0xFF)]) + answer)
          }
          if connection.isDropped { break }
        }
      } catch {}
      link.close()
    }
    return link
  }

  static func key(_ path: String) -> String { path.lowercased() }
}

/// One connection's side of the server.
struct SMBServerConnection {
  private let server: SimulatedSMB
  private var dialect: UInt16 = 0
  private var hash = Data(count: 64)
  private var sessionHash = Data(count: 64)
  private var session: UInt64 = 0
  private var signer: SMBSigner?
  private var sealer: SMBSealer?
  private var cipher: SMBCipher?
  private var signing = SMBSigning.hmacSHA256
  private var isGuest = false
  private var negotiateMessage = Data()
  private var challengeMessage = Data()
  private let serverChallenge = SMBText.random(8)
  private var clientNegotiate = (capabilities: UInt32(0), guid: Data(), security: UInt16(0), dialects: [UInt16]())
  private var handles: [UInt64: (path: String, deleteOnClose: Bool, listed: Int?)] = [:]
  private var nextHandle: UInt64 = 1
  private var tree: UInt32 = 0
  private(set) var isDropped = false
  static let guid = Data(repeating: 0x5A, count: 16)

  init(_ server: SimulatedSMB) { self.server = server }

  private struct Failure: Error { let status: UInt32 }

  mutating func handle(_ frame: Data) throws -> [Data] {
    var message = frame, isEncrypted = false
    if frame.prefix(4) == SMBSealer.protocolID {
      guard let sealer else { throw Failure(status: SMBStatus.accessDenied) }
      message = try sealer.open(frame)
      isEncrypted = true
    }
    let reader = SMBReader(message)
    let command = try reader.u16(at: 12), id = try reader.u64(at: 24), flags = try reader.u32(at: 16), credits = try reader.u16(at: 14)
    if !isEncrypted, flags & SMBHeader.signed != 0, let signer, try !signer.verify(message) { throw Failure(status: SMBStatus.accessDenied) }
    let body = Data(message.dropFirst(64))
    var status = SMBStatus.success, answer = Data()
    do {
      (status, answer) = try respond(command, body, message: message)
    } catch let failure as Failure {
      status = failure.status
      answer = Data([9, 0, 0, 0, 0, 0, 0, 0, 0])
    }
    var header = SMBFields(capacity: 64 + answer.count)
    header.bytes(SMBHeader.protocolID)
    header.u16(64)
    header.u16(0)
    header.u32(status)
    header.u16(command)
    header.u16(max(credits, 1))
    header.u32(SMBHeader.response)
    header.u32(0)
    header.u64(id)
    header.u32(0xFEFF)
    header.u32(command == SMBCommand.treeConnect && status == SMBStatus.success ? 7 : tree)
    header.u64(session)
    header.zeros(16)
    header.bytes(answer)
    var out = header.data
    if command == SMBCommand.negotiate { hash = SMBKeys.preauth(hash, out) }
    if command == SMBCommand.sessionSetup, status == SMBStatus.moreProcessing { sessionHash = SMBKeys.preauth(sessionHash, out) }
    if command == SMBCommand.sessionSetup, status == SMBStatus.success { try makeKeys() }
    var faults = server.faults.withLock { $0 }
    if let sealer, isEncrypted {
      out = try sealer.seal(out, number: id)
      if faults.tamper { out[out.count - 1] ^= 1 }
    } else if let signer, !isGuest, command != SMBCommand.negotiate, command != SMBCommand.sessionSetup || status == SMBStatus.success {
      if faults.unsigned {
        faults.unsigned = false
      } else {
        try signer.sign(&out)
        if faults.tamper { out[out.count - 1] ^= 1 }
      }
    }
    faults.tamper = false
    let changed = faults
    server.faults.withLock { $0.tamper = changed.tamper; $0.unsigned = changed.unsigned }
    return [out]
  }

  private var exported: Data?
  private var ntlmFlags: UInt32 = 0

  private mutating func respond(_ command: UInt16, _ body: Data, message: Data) throws -> (UInt32, Data) {
    guard session != 0 || [SMBCommand.negotiate, SMBCommand.sessionSetup].contains(command) else { throw Failure(status: SMBStatus.userSessionDeleted) }
    switch command {
    case SMBCommand.negotiate: return (0, try negotiate(body, message))
    case SMBCommand.sessionSetup: return try sessionSetup(body, message)
    case SMBCommand.treeConnect: return (0, try treeConnect(body, message))
    case SMBCommand.create: return (0, try create(body, message))
    case SMBCommand.close: return (0, try close(body))
    case SMBCommand.flush: return (0, try flush(body))
    case SMBCommand.read: return try read(body)
    case SMBCommand.write: return (0, try write(body, message))
    case SMBCommand.queryDirectory: return try queryDirectory(body, message)
    case SMBCommand.queryInfo: return (0, try queryInfo(body))
    case SMBCommand.setInfo: return (0, try setInfo(body, message))
    case SMBCommand.ioctl: return try ioctl(body, message)
    default: throw Failure(status: SMBStatus.notSupported)
    }
  }

  private mutating func negotiate(_ body: Data, _ message: Data) throws -> Data {
    let reader = SMBReader(message)
    let count = Int(try reader.u16(at: 66))
    let offered = try (0..<count).map { try reader.u16(at: 100 + 2 * $0) }
    clientNegotiate = (try reader.u32(at: 72), try reader.data(at: 76, count: 16), try reader.u16(at: 68), offered)
    guard let chosen = server.options.dialects.filter(offered.contains).max() else { throw Failure(status: SMBStatus.notSupported) }
    dialect = chosen
    var contexts: [(UInt16, Data)] = []
    if chosen == 0x0311 {
      hash = SMBKeys.preauth(Data(count: 64), message)
      signing = .aesCMAC
      var position = Int(try reader.u32(at: 92))
      for index in 0..<Int(try reader.u16(at: 96)) {
        if index > 0 { position = (position + 7) & ~7 }
        let type = try reader.u16(at: position), length = Int(try reader.u16(at: position + 2))
        let data = SMBReader(try reader.data(at: position + 8, count: length))
        position += 8 + length
        // Only these are lists of numbers: the server's name, for one, is text.
        guard [1, 2, 8].contains(type) else { continue }
        let values = try (0..<Int(try data.u16(at: 0))).map { try data.u16(at: 2 + 2 * $0) }
        if type == 2, let wanted = server.options.cipher, values.contains(wanted.rawValue) { cipher = wanted }
        if type == 8, values.contains(server.options.signing.rawValue) { signing = server.options.signing }
      }
      var preauth = SMBFields()
      preauth.u16(1)
      preauth.u16(32)
      preauth.u16(1)
      preauth.bytes(SMBText.random(32))
      contexts.append((1, preauth.data))
      var ciphers = SMBFields()
      ciphers.u16(1)
      ciphers.u16(cipher?.rawValue ?? 0)
      contexts.append((2, ciphers.data))
      var signings = SMBFields()
      signings.u16(1)
      signings.u16(signing.rawValue)
      contexts.append((8, signings.data))
    } else if chosen >= 0x0300 {
      signing = .aesCMAC
      cipher = server.options.encrypts30 ? .aes128CCM : nil
    }
    var answer = SMBFields(capacity: 200)
    answer.u16(65)
    answer.u16(server.options.requiresSigning ? 3 : 1)
    answer.u16(chosen)
    answer.u16(UInt16(contexts.count))
    answer.bytes(Self.guid)
    answer.u32((chosen > 0x0202 ? 0x4 : 0) | (chosen >= 0x0300 && chosen < 0x0311 && server.options.encrypts30 ? 0x40 : 0))
    answer.u32(8 << 20)
    answer.u32(8 << 20)
    answer.u32(8 << 20)
    answer.u64(SMBText.time(.now))
    answer.u64(0)
    answer.u16(128)
    answer.u16(0)
    answer.u32(contexts.isEmpty ? 0 : 128)
    for (index, (type, data)) in contexts.enumerated() {
      if index > 0 { answer.align(8) }
      answer.u16(type)
      answer.u16(UInt16(data.count))
      answer.u32(0)
      answer.bytes(data)
    }
    if contexts.isEmpty { answer.byte(0) }
    return answer.data
  }

  private mutating func sessionSetup(_ body: Data, _ message: Data) throws -> (UInt32, Data) {
    let reader = SMBReader(message)
    let token = try reader.data(at: Int(try reader.u16(at: 76)), count: Int(try reader.u16(at: 78)))
    // A new session each time the client starts with none, also after one that failed.
    if try reader.u64(at: 40) == 0 {
      exported = nil
      sessionHash = SMBKeys.preauth(hash, message)
      negotiateMessage = try Self.initialToken(token)
      let flags = try SMBReader(negotiateMessage).u32(at: 12) | NTLM.targetInfo | 0x0002_0000
      var time = SMBFields()
      time.u64(SMBText.time(.now))
      let info = NTLM.encode([
        (NTLM.Pair.domain, SMBText.utf16("TESTDOM")), (NTLM.Pair.computer, SMBText.utf16("NAS")), (NTLM.Pair.dnsComputer, SMBText.utf16("nas.local")),
        (NTLM.Pair.timestamp, time.data),
      ])
      let name = SMBText.utf16("NAS")
      var challenge = SMBFields()
      challenge.bytes(NTLM.signature)
      challenge.u32(2)
      challenge.u16(UInt16(name.count))
      challenge.u16(UInt16(name.count))
      challenge.u32(56)
      challenge.u32(flags)
      challenge.bytes(serverChallenge)
      challenge.zeros(8)
      challenge.u16(UInt16(info.count))
      challenge.u16(UInt16(info.count))
      challenge.u32(UInt32(56 + name.count))
      challenge.bytes([10, 0, 0, 0, 0, 0, 0, 15])
      challenge.bytes(name)
      challenge.bytes(info)
      challengeMessage = challenge.data
      session = 0x0000_4000_0000_0011 + UInt64.random(in: 0..<1_000)
      let spnego = DER.item(
        0xA1, DER.item(0x30, DER.item(0xA0, DER.item(0x0A, Data([1]))) + DER.item(0xA1, SPNEGO.ntlmOID) + DER.item(0xA2, DER.item(0x04, challengeMessage))))
      return (SMBStatus.moreProcessing, Self.setupAnswer(0, spnego))
    }
    sessionHash = SMBKeys.preauth(sessionHash, message)
    let answer = try SPNEGO.parse(token)
    guard let auth = answer.token else { throw Failure(status: SMBStatus.logonFailure) }
    let fields = SMBReader(auth)
    func field(_ at: Int) throws -> Data { try fields.data(at: Int(try fields.u32(at: at + 4)), count: Int(try fields.u16(at: at))) }
    let nt = try field(20), user = SMBText.string(try field(36)) ?? "", domain = SMBText.string(try field(28)) ?? ""
    ntlmFlags = try fields.u32(at: 60)
    var flags: UInt16 = 0
    if nt.isEmpty {
      guard server.options.mapsToGuest else { throw Failure(status: SMBStatus.logonFailure) }
      flags = 2
    } else if let password = server.options.users[user.lowercased()], nt.count > 44 {
      let key = NTLM.ntowfv2(password: password, user: user, domain: domain)
      let proof = nt.prefix(16), blob = Data(nt.dropFirst(16))
      if SMBSigner.same(NTLM.hmacMD5(key, serverChallenge + blob), Data(proof)) {
        let base = NTLM.hmacMD5(key, Data(proof))
        var stream = RC4(key: base)
        exported = ntlmFlags & NTLM.keyExchange != 0 ? stream.process(try field(52)) : base
        // Its MIC covers all three messages.
        var copy = Data(auth)
        let mic = copy.subdata(in: 72..<88)
        copy.replaceSubrange(72..<88, with: Data(count: 16))
        guard let exported, SMBSigner.same(NTLM.hmacMD5(exported, negotiateMessage + challengeMessage + copy), mic) else {
          throw Failure(status: SMBStatus.logonFailure)
        }
        let keys = NTLM.keys(exported, flags: ntlmFlags, isClient: true)
        let sealing = ntlmFlags & NTLM.keyExchange != 0
        guard let theirs = answer.mic, theirs == NTLM.mac(SPNEGO.mechanisms, signingKey: keys.signing, sealingKey: keys.sealing, sealing: sealing) else {
          throw Failure(status: SMBStatus.logonFailure)
        }
      } else if server.options.mapsToGuest {
        flags = 1
      } else {
        throw Failure(status: SMBStatus.logonFailure)
      }
    } else if server.options.mapsToGuest {
      flags = 1
    } else {
      throw Failure(status: SMBStatus.logonFailure)
    }
    isGuest = flags != 0
    var fieldsOut = DER.item(0xA0, DER.item(0x0A, Data([0])))
    if let exported, !isGuest {
      let keys = NTLM.keys(exported, flags: ntlmFlags, isClient: false)
      fieldsOut += DER.item(0xA3, DER.item(0x04, NTLM.mac(SPNEGO.mechanisms, signingKey: keys.signing, sealingKey: keys.sealing, sealing: ntlmFlags & NTLM.keyExchange != 0)))
    }
    return (SMBStatus.success, Self.setupAnswer(flags, DER.item(0xA1, DER.item(0x30, fieldsOut))))
  }

  private static func setupAnswer(_ flags: UInt16, _ token: Data) -> Data {
    var answer = SMBFields()
    answer.u16(9)
    answer.u16(flags)
    answer.u16(72)
    answer.u16(UInt16(token.count))
    answer.bytes(token)
    return answer.data
  }

  /// The NTLM message inside SPNEGO's first token.
  private static func initialToken(_ token: Data) throws -> Data {
    var outer = DERReader(token)
    var inside = DERReader(try outer.next(0x60))
    _ = try inside.next(0x06)
    var init_ = DERReader(try inside.next(0xA0))
    var fields = DERReader(try init_.next(0x30))
    while !fields.isAtEnd {
      let (tag, content) = try fields.next()
      if tag == 0xA2 {
        var value = DERReader(content)
        return try value.next(0x04)
      }
    }
    throw Failure(status: SMBStatus.logonFailure)
  }

  private mutating func makeKeys() throws {
    guard !isGuest, let exported else { return }
    let key = Data(exported.prefix(16))
    var outgoing: Data?, incoming: Data?
    switch dialect {
    case 0x0202, 0x0210: signer = SMBSigner(algorithm: .hmacSHA256, key: key)
    case 0x0300, 0x0302:
      signer = SMBSigner(algorithm: .aesCMAC, key: SMBKeys.derive(key, label: "SMB2AESCMAC", context: SMBKeys.text("SmbSign")))
      outgoing = SMBKeys.derive(key, label: "SMB2AESCCM", context: SMBKeys.text("ServerOut"))
      incoming = SMBKeys.derive(key, label: "SMB2AESCCM", context: SMBKeys.text("ServerIn "))
    default:
      signer = SMBSigner(algorithm: signing, key: SMBKeys.derive(key, label: "SMBSigningKey", context: sessionHash))
      let bits = cipher?.keyBits ?? 128
      outgoing = SMBKeys.derive(key, label: "SMBS2CCipherKey", context: sessionHash, bits: bits)
      incoming = SMBKeys.derive(key, label: "SMBC2SCipherKey", context: sessionHash, bits: bits)
    }
    if let cipher, let outgoing, let incoming { sealer = SMBSealer(cipher: cipher, outgoing: outgoing, incoming: incoming, session: session) }
  }

  private mutating func treeConnect(_ body: Data, _ message: Data) throws -> Data {
    let reader = SMBReader(message)
    let path = SMBText.string(try reader.data(at: Int(try reader.u16(at: 68)), count: Int(try reader.u16(at: 70)))) ?? ""
    guard path.lowercased().hasSuffix("\\" + server.options.share.lowercased()) else { throw Failure(status: SMBStatus.badNetworkName) }
    tree = 7
    var answer = SMBFields()
    answer.u16(16)
    answer.byte(1)
    answer.byte(0)
    answer.u32(server.options.encryptsShare ? 0x8000 : 0)
    answer.u32(0)
    answer.u32(0x001F_01FF)
    return answer.data
  }

  private static let invalid = Set("\"*:<>?|".unicodeScalars)

  private mutating func create(_ body: Data, _ message: Data) throws -> Data {
    let reader = SMBReader(message)
    let access = try reader.u32(at: 88), disposition = try reader.u32(at: 100), options = try reader.u32(at: 104)
    let path = SMBText.string(try reader.data(at: Int(try reader.u16(at: 108)), count: Int(try reader.u16(at: 110)))) ?? ""
    guard !path.unicodeScalars.contains(where: { $0.value < 32 || Self.invalid.contains($0) }), !path.hasPrefix("\\") else {
      throw Failure(status: SMBStatus.objectNameInvalid)
    }
    let key = SimulatedSMB.key(path), parent = SimulatedSMB.key(path.split(separator: "\\").dropLast().joined(separator: "\\"))
    let wantsFolder = options & 0x1 != 0, wantsFile = options & 0x40 != 0
    let node: SMBNode = try server.files.withLock { files in
      guard files[parent]?.isFolder == true else { throw Failure(status: files[parent] == nil ? SMBStatus.objectPathNotFound : SMBStatus.notADirectory) }
      if let found = files[key] {
        guard disposition != 2 else { throw Failure(status: SMBStatus.objectNameCollision) }
        if wantsFolder, !found.isFolder { throw Failure(status: SMBStatus.notADirectory) }
        if wantsFile, found.isFolder { throw Failure(status: SMBStatus.fileIsADirectory) }
        if options & 0x1000 != 0, found.isFolder, files.keys.contains(where: { $0.hasPrefix(key + "\\") }) { throw Failure(status: SMBStatus.directoryNotEmpty) }
        return found
      }
      guard disposition == 2 || disposition == 3 else { throw Failure(status: SMBStatus.objectNameNotFound) }
      let new = SMBNode(name: String(path.split(separator: "\\").last ?? ""), isFolder: wantsFolder)
      files[key] = new
      return new
    }
    let id = nextHandle
    nextHandle += 1
    handles[id] = (key, options & 0x1000 != 0 && access & 0x10000 != 0, nil)
    var answer = SMBFields(capacity: 89)
    answer.u16(89)
    answer.u16(0)
    answer.u32(1)
    for _ in 0..<4 { answer.u64(SMBText.time(node.modified)) }
    answer.u64(UInt64(node.data.count))
    answer.u64(UInt64(node.data.count) + UInt64(server.faults.withLock { $0.sizeError }))
    answer.u32(node.isFolder ? 0x10 : 0x80)
    answer.u32(0)
    answer.u64(id)
    answer.u64(id)
    answer.u32(0)
    answer.u32(0)
    answer.byte(0)
    return answer.data
  }

  private func handle(of id: Data) throws -> (path: String, deleteOnClose: Bool, listed: Int?) {
    guard let found = handles[try SMBReader(id).u64(at: 0)] else { throw Failure(status: SMBStatus.fileClosed) }
    return found
  }

  /// What was written is on the disk now, unless the server loses the end of it.
  private func flush(_ body: Data) throws -> Data {
    let open = try handle(of: try SMBReader(body).data(at: 8, count: 16))
    let cuts = server.faults.withLock { faults in
      let cuts = faults.cutsFile
      faults.cutsFile = false
      return cuts
    }
    if cuts {
      server.files.withLock { files in
        guard var node = files[open.path], node.data.count > 1 else { return }
        node.data = Data(node.data.dropLast(min(1_000, node.data.count / 2)))
        files[open.path] = node
      }
    }
    return Data([4, 0, 0, 0])
  }

  private mutating func close(_ body: Data) throws -> Data {
    let id = try SMBReader(body).data(at: 8, count: 16)
    let open = try handle(of: id)
    handles[try SMBReader(id).u64(at: 0)] = nil
    if open.deleteOnClose { server.files.withLock { files in files = files.filter { $0.key != open.path && !$0.key.hasPrefix(open.path + "\\") } } }
    var answer = SMBFields()
    answer.u16(60)
    answer.zeros(58)
    return answer.data
  }

  private mutating func read(_ body: Data) throws -> (UInt32, Data) {
    let reader = SMBReader(body)
    let length = Int(try reader.u32(at: 4)), offset = Int(try reader.u64(at: 8))
    let open = try handle(of: try reader.data(at: 16, count: 16))
    let data = server.files.withLock { $0[open.path]?.data } ?? Data()
    guard offset < data.count else { throw Failure(status: SMBStatus.endOfFile) }
    let part = data.subdata(in: offset..<min(offset + length, data.count))
    var answer = SMBFields(capacity: 16 + part.count)
    answer.u16(17)
    answer.byte(0x50)
    answer.byte(0)
    answer.u32(UInt32(part.count))
    answer.u32(0)
    answer.u32(0)
    answer.bytes(part)
    return (0, answer.data)
  }

  private mutating func write(_ body: Data, _ message: Data) throws -> Data {
    let reader = SMBReader(message)
    let start = Int(try reader.u16(at: 66)), length = Int(try reader.u32(at: 68)), offset = Int(try reader.u64(at: 72))
    let open = try handle(of: try reader.data(at: 80, count: 16))
    var data = try reader.data(at: start, count: length)
    let (changes, loses) = server.faults.withLock { faults -> (Bool, Bool) in
      let changes = faults.changesByte && length > 0, loses = faults.losesWriteAt.map { (offset..<offset + length).contains($0) } ?? false
      if changes { faults.changesByte = false }
      if loses { faults.losesWriteAt = nil }
      return (changes, loses)
    }
    if changes { data[data.startIndex + data.count / 2] ^= 0x20 }
    let total = server.written.withLock { written in
      written += length
      return written
    }
    if let limit = server.faults.withLock({ $0.dropAfter }), total > limit {
      server.faults.withLock { $0.dropAfter = nil }
      isDropped = true
      throw Failure(status: SMBStatus.networkNameDeleted)
    }
    let isFull = Int64(server.files.withLock { files in files.values.reduce(0) { $0 + $1.data.count } } + length) > server.options.available
    if isFull { throw Failure(status: SMBStatus.diskFull) }
    server.files.withLock { files in
      guard !loses, var node = files[open.path] else { return }
      if node.data.count < offset + length { node.data.append(Data(count: offset + length - node.data.count)) }
      node.data.replaceSubrange(offset..<offset + length, with: data)
      node.modified = .now
      files[open.path] = node
    }
    var answer = SMBFields()
    answer.u16(17)
    answer.u16(0)
    answer.u32(UInt32(length))
    answer.u32(0)
    answer.u32(0)
    return answer.data
  }

  /// A page of FILE_DIRECTORY_INFORMATION, as many entries as fit, "." and ".." first like Windows.
  private mutating func queryDirectory(_ body: Data, _ message: Data) throws -> (UInt32, Data) {
    let reader = SMBReader(body)
    let flags = try reader.u8(at: 3), id = try reader.data(at: 8, count: 16), room = Int(try reader.u32(at: 28))
    let handleID = try SMBReader(id).u64(at: 0)
    let open = try handle(of: id)
    let children = server.files.withLock { files in
      files.filter { SimulatedSMB.key(String($0.key.split(separator: "\\").dropLast().joined(separator: "\\"))) == open.path && !$0.key.isEmpty && $0.key != open.path }
        .values.sorted { $0.name < $1.name }
    }
    let all = [SMBNode(name: ".", isFolder: true), SMBNode(name: "..", isFolder: true)] + children
    var index = flags & 1 != 0 ? 0 : open.listed ?? 0
    guard index < all.count else { throw Failure(status: SMBStatus.noMoreFiles) }
    var output = SMBFields(), last = 0
    while index < all.count {
      let node = all[index], name = SMBText.utf16(node.name)
      let size = (64 + name.count + 7) & ~7
      guard output.count + size <= room || output.count == 0 else { break }
      if index > 0, output.count > 0 { output.set(UInt32(output.count - last), at: last) }
      last = output.count
      output.u32(0)
      output.u32(0)
      for _ in 0..<4 { output.u64(SMBText.time(node.modified)) }
      output.u64(UInt64(node.data.count))
      output.u64(UInt64(node.data.count))
      output.u32(node.isFolder ? 0x10 : 0x80)
      output.u32(UInt32(name.count))
      output.bytes(name)
      output.align(8)
      index += 1
    }
    handles[handleID]?.listed = index
    var answer = SMBFields()
    answer.u16(9)
    answer.u16(72)
    answer.u32(UInt32(output.count))
    answer.bytes(output.data)
    return (0, answer.data)
  }

  private mutating func queryInfo(_ body: Data) throws -> Data {
    let reader = SMBReader(body)
    let type = try reader.u8(at: 2), kind = try reader.u8(at: 3)
    let open = try handle(of: try reader.data(at: 24, count: 16))
    var info = SMBFields()
    switch (type, kind) {
    case (1, 5):
      let node = server.files.withLock { $0[open.path] }
      let size = UInt64(node?.data.count ?? 0) + UInt64(server.faults.withLock { $0.sizeError })
      info.u64(size)
      info.u64(size)
      info.u32(1)
      info.byte(0)
      info.byte(node?.isFolder == true ? 1 : 0)
      info.u16(0)
    case (2, 7):
      let used = server.files.withLock { files in files.values.reduce(0) { $0 + Int64($1.data.count) } }
      info.u64(UInt64(1_000_000_000_000 / 4096))
      info.u64(UInt64(max(server.options.available - used, 0) / 4096))
      info.u64(UInt64(max(server.options.available - used, 0) / 4096))
      info.u32(8)
      info.u32(512)
    default: throw Failure(status: SMBStatus.invalidParameter)
    }
    var answer = SMBFields()
    answer.u16(9)
    answer.u16(72)
    answer.u32(UInt32(info.count))
    answer.bytes(info.data)
    return answer.data
  }

  private mutating func setInfo(_ body: Data, _ message: Data) throws -> Data {
    let reader = SMBReader(message)
    let kind = try reader.u8(at: 67), length = Int(try reader.u32(at: 68)), offset = Int(try reader.u16(at: 72))
    let open = try handle(of: try reader.data(at: 80, count: 16))
    let info = SMBReader(try reader.data(at: offset, count: length))
    switch kind {
    case 10:
      let replaces = try info.u8(at: 0) != 0
      let name = SMBText.string(try info.data(at: 20, count: Int(try info.u32(at: 16)))) ?? ""
      let target = SimulatedSMB.key(name)
      try server.files.withLock { files in
        guard !replaces else { throw Failure(status: SMBStatus.accessDenied) }
        if files[target] != nil, target != open.path { throw Failure(status: SMBStatus.objectNameCollision) }
        let parent = String(target.split(separator: "\\").dropLast().joined(separator: "\\"))
        guard files[parent]?.isFolder == true else { throw Failure(status: SMBStatus.objectPathNotFound) }
        for (key, var node) in files where key == open.path || key.hasPrefix(open.path + "\\") {
          files[key] = nil
          if key == open.path { node.name = String(name.split(separator: "\\").last ?? "") }
          files[target + key.dropFirst(open.path.count)] = node
        }
      }
      handles[try SMBReader(try reader.data(at: 80, count: 16)).u64(at: 0)]?.path = target
    case 20:
      let size = Int(try info.u64(at: 0))
      server.files.withLock { files in
        guard var node = files[open.path] else { return }
        node.data = size <= node.data.count ? Data(node.data.prefix(size)) : node.data + Data(count: size - node.data.count)
        files[open.path] = node
      }
    default: throw Failure(status: SMBStatus.invalidParameter)
    }
    return Data([2, 0])
  }

  private mutating func ioctl(_ body: Data, _ message: Data) throws -> (UInt32, Data) {
    let reader = SMBReader(message)
    let code = try reader.u32(at: 68), id = try reader.data(at: 72, count: 16)
    let input = try reader.data(at: Int(try reader.u32(at: 88)), count: Int(try reader.u32(at: 92)))
    var output = SMBFields()
    switch code {
    case 0x0014_0204:
      let given = SMBReader(input)
      let dialects = try (0..<Int(try given.u16(at: 22))).map { try given.u16(at: 24 + 2 * $0) }
      guard try given.u32(at: 0) == clientNegotiate.capabilities, try given.data(at: 4, count: 16) == clientNegotiate.guid,
        try given.u16(at: 20) == clientNegotiate.security, dialects == clientNegotiate.dialects
      else { throw Failure(status: SMBStatus.accessDenied) }
      output.u32((dialect > 0x0202 ? 0x4 : 0) | (dialect >= 0x0300 && server.options.encrypts30 ? 0x40 : 0))
      output.bytes(Self.guid)
      output.u16(server.options.requiresSigning ? 3 : 1)
      output.u16(dialect)
    case 0x0014_0078:
      guard server.options.copiesOnServer else { throw Failure(status: SMBStatus.notSupported) }
      output.bytes(id)
      output.zeros(8)
      output.u32(0)
    case 0x0014_80F2:
      guard server.options.copiesOnServer else { throw Failure(status: SMBStatus.notSupported) }
      let given = SMBReader(input)
      let source = try handle(of: try given.data(at: 0, count: 16)), target = try handle(of: id)
      var total = 0
      for index in 0..<Int(try given.u32(at: 24)) {
        let at = 32 + 24 * index
        let from = Int(try given.u64(at: at)), to = Int(try given.u64(at: at + 8)), length = Int(try given.u32(at: at + 16))
        server.files.withLock { files in
          guard let data = files[source.path]?.data, var node = files[target.path], from + length <= data.count else { return }
          if node.data.count < to + length { node.data.append(Data(count: to + length - node.data.count)) }
          node.data.replaceSubrange(to..<to + length, with: data.subdata(in: from..<from + length))
          files[target.path] = node
        }
        total += length
      }
      output.u32(try given.u32(at: 24))
      output.u32(0)
      output.u32(UInt32(total))
    default: throw Failure(status: SMBStatus.notSupported)
    }
    var answer = SMBFields()
    answer.u16(49)
    answer.u16(0)
    answer.u32(code)
    answer.bytes(id)
    answer.u32(112)
    answer.u32(0)
    answer.u32(112)
    answer.u32(UInt32(output.count))
    answer.u32(0)
    answer.u32(0)
    answer.bytes(output.data)
    return (0, answer.data)
  }
}
