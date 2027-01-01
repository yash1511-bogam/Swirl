import CryptoKit
import Foundation
import Network
import Synchronization
@testable import CloudStorage

/// CloudStorage's entrances for the attack tests: what servers answer and what key files hold. Packages/TorrentKit/Fuzz links
/// the files of this folder, and FuzzRegressionTests replays what once broke one of them, so both run the same code.
///
/// Servers are played on this Mac: on the loopback interface, as a connection in memory, or as answers to web requests that
/// never leave the process. Whatever they say, nobody may sign in to a server that didn't prove its key, a listing only
/// holds what a folder can, and nothing hands out more bytes than were asked for.
enum CloudFuzz {
  typealias Parser = (name: String, maxLength: Int, seeds: @Sendable () -> [Data], run: @Sendable (Data) throws -> Void)
  typealias Exchange = (name: String, maxLength: Int, isolated: Bool, seeds: @Sendable () -> [Data], run: @Sendable (Data) async throws -> Void)
  typealias Bytes = FuzzBytes

  struct Violation: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
  }

  static let parsers: [Parser] = [
    ("ssh-key", 1 << 14, { keySeeds }, { try sshKey($0) }),
    ("ftp-list", 1 << 16, { listSeeds }, { try ftpList($0) }),
    ("webdav-answer", 1 << 16, { davSeeds }, { try davAnswer($0) }),
    ("crypt", 1 << 16, { cryptSeeds }, { try crypt($0) }),
    ("smb-answer", 1 << 16, { smbSeeds }, { try smbAnswer($0) }),
    ("ssh-certificate", 1 << 14, { certificateSeeds }, { try sshCertificate($0) }),
  ]

  static let exchanges: [Exchange] = [
    ("ssh-packet", 1 << 15, true, { packetSeeds }, { try await sshPacket($0) }),
    ("ssh-server", 1 << 14, false, { serverSeeds }, { try await sshServer($0) }),
    ("sftp", 1 << 14, false, { sftpSeeds }, { try await sftp($0) }),
    ("ftp-server", 1 << 14, false, { ftpSeeds }, { try await ftpServer($0) }),
    ("cloud-answer", 1 << 16, false, { answerSeeds }, { try await cloudAnswer($0) }),
  ]

  /// What every listing has to be like, whoever made it: names a folder can have, in the folder that was listed, and sizes
  /// that are sizes.
  static func check(_ items: [CloudItem], in folder: String) throws {
    for item in items {
      guard CloudPath.isValidName(item.name) else { throw Violation("a listing named an item \"\(item.name)\"") }
      guard item.path == CloudPath.join(folder, item.name) else { throw Violation("a listing of \"\(folder)\" held \(item.path)") }
      guard (item.size ?? 0) >= 0 else { throw Violation("a listing gave \(item.name) a size of \(item.size ?? 0)") }
    }
  }

  /// Runs work for at most `limit`, then cancels it: services that are busy are asked again only after seconds.
  static func briefly<T: Sendable>(_ limit: Duration, _ work: @escaping @Sendable () async throws -> T) async -> T? {
    await withTaskGroup(of: T?.self) { group in
      group.addTask { try? await work() }
      group.addTask {
        try? await Task.sleep(for: limit)
        return nil
      }
      let first = await group.next() ?? nil
      group.cancelAll()
      return first
    }
  }

  // MARK: Keys

  /// A private key's file, as people choose it (SSHUserKey): OpenSSH's own format, plain or protected with bcrypt and AES,
  /// PKCS #1 and PKCS #8. The first byte says whether there's a passphrase. A key that's taken signs, and what it signs
  /// is valid for its public half.
  static func sshKey(_ input: Data) throws {
    guard let setup = input.first else { return }
    let text = String(decoding: input.dropFirst(), as: UTF8.self)
    // A key file is the person's own, but a fuzzer shouldn't wait minutes for one: many rounds get no passphrase.
    let passphrase = setup & 1 == 1 && (rounds(text) ?? 0) <= 16 ? "fuzz" : ""
    guard let key = try? SSHUserKey(text, passphrase: passphrase) else { return }
    let message = Data("Swirl fuzz".utf8)
    for algorithm in key.algorithms {
      guard let signature = try? key.sign(message, algorithm) else { continue }
      // RSA keys made of any numbers sign nonsense, which only the server notices.
      if case .rsa = key { continue }
      guard (try? SSHHostKey.verify(key.publicKey, signature: signature, of: message, using: algorithm)) == true else {
        throw Violation("a key that was taken signs what its public half doesn't confirm (\(algorithm))")
      }
    }
  }

  /// How many rounds of bcrypt a key in OpenSSH's format asks for, or nil.
  private static func rounds(_ text: String) -> Int? {
    let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
    guard let first = lines.firstIndex(where: { $0.hasPrefix("-----BEGIN ") }), let last = lines[first...].firstIndex(where: { $0.hasPrefix("-----END ") }),
      let data = Data(base64Encoded: lines[(first + 1)..<last].joined())
    else { return nil }
    var reader = SSHReader(Data(data.dropFirst(15)))
    guard (try? reader.text()) != nil, (try? reader.text()) == "bcrypt", let options = try? reader.string() else { return nil }
    var inside = SSHReader(options)
    guard (try? inside.string()) != nil, let rounds = try? inside.integer() else { return nil }
    return Int(rounds)
  }

  private static var keySeeds: [Data] {
    let seed = Data((0..<32).map { UInt8($0) }), salt = Data(repeating: 0x5A, count: 16)
    let ed = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed), p256 = try? P256.Signing.PrivateKey(rawRepresentation: Data(repeating: 7, count: 32))
    func pem(_ title: String, _ data: Data) -> String {
      let base64 = data.base64EncodedString()
      let lines = stride(from: 0, to: base64.count, by: 64).map { String(base64.dropFirst($0).prefix(64)) }
      return (["-----BEGIN \(title)-----"] + lines + ["-----END \(title)-----", ""]).joined(separator: "\n")
    }
    // OpenSSH's format, as ssh-keygen writes it.
    func openSSH(_ kind: String, _ publicKey: Data, _ fields: [Data], cipher: String = "none", passphrase: String = "") -> String {
      var inside = SSHWriter()
      inside.integer(0x1234_5678)
      inside.integer(0x1234_5678)
      inside.string(kind)
      for field in fields { inside.string(field) }
      inside.string("fuzz@swirl")
      var padding: UInt8 = 1
      while inside.data.count % 16 != 0 {
        inside.byte(padding)
        padding += 1
      }
      var options = SSHWriter(), secret = inside.data, tag = Data()
      if cipher != "none" {
        options.string(salt)
        options.integer(2)
        let size = cipher.hasPrefix("aes128") ? 16 : 32, isSealed = cipher.contains("gcm")
        let key = BcryptKey.derive(passphrase: Data(passphrase.utf8), salt: salt, rounds: 2, count: size + (isSealed ? 12 : 16))
        if isSealed, let box = try? AES.GCM.seal(secret, using: SymmetricKey(data: key.prefix(size)), nonce: AES.GCM.Nonce(data: key.suffix(12))) {
          (secret, tag) = (box.ciphertext, box.tag)
        } else {
          let counter = AESCounter(key: Data(key.prefix(size)), counter: Data(key.suffix(16)))
          secret = (try? counter.apply(secret)) ?? secret
        }
      }
      var outside = SSHWriter()
      outside.data = Data("openssh-key-v1\0".utf8)
      outside.string(cipher)
      outside.string(cipher == "none" ? "none" : "bcrypt")
      outside.string(options.data)
      outside.integer(1)
      outside.string(publicKey)
      outside.string(secret)
      // AES-GCM's tag comes after the protected part.
      outside.data += tag
      return pem("OPENSSH PRIVATE KEY", outside.data)
    }
    var texts: [(UInt8, String)] = []
    if let ed {
      var blob = SSHWriter()
      blob.string("ssh-ed25519")
      blob.string(ed.publicKey.rawRepresentation)
      let fields = [ed.publicKey.rawRepresentation, seed + ed.publicKey.rawRepresentation]
      texts.append((0, openSSH("ssh-ed25519", blob.data, fields)))
      texts.append((1, openSSH("ssh-ed25519", blob.data, fields, cipher: "aes256-ctr", passphrase: "fuzz")))
      texts.append((1, openSSH("ssh-ed25519", blob.data, fields, cipher: "aes128-gcm@openssh.com", passphrase: "fuzz")))
      let pkcs8 = DER.sequence([DER.number(Data([0])), DER.sequence([DER.item(0x06, Data([0x2B, 0x65, 0x70]))]), DER.item(0x04, DER.item(0x04, seed))])
      texts.append((0, pem("PRIVATE KEY", pkcs8)))
    }
    if let p256 {
      texts.append((0, p256.pemRepresentation))
      var blob = SSHWriter()
      blob.string("ecdsa-sha2-nistp256")
      blob.string("nistp256")
      blob.string(p256.publicKey.x963Representation)
      texts.append((0, openSSH("ecdsa-sha2-nistp256", blob.data, [Data("nistp256".utf8), p256.publicKey.x963Representation, p256.rawRepresentation])))
    }
    texts.append((0, pem("RSA PRIVATE KEY", DER.sequence((0..<9).map { DER.number(Data([UInt8($0 + 1)])) }))))
    return texts.map { Data([$0.0]) + Data($0.1.utf8) }
  }

  // MARK: Packets

  /// SSH's packets (PacketCipher): unprotected, as before keys are agreed, or with each cipher and MAC, from packets sealed
  /// here, damaged or not, and bytes as they come. Every sealed packet opens to what was sealed, a damaged one never opens
  /// once keys protect them, and whatever opens goes on to the parts that read the server's keys and signatures.
  static func sshPacket(_ input: Data) async throws {
    var bytes = Bytes(input)
    let suite = bytes.byte(), name = PacketCipher.names[Int(suite) % PacketCipher.names.count]
    let mac = PacketCipher.macs[Int(suite >> 2) % PacketCipher.macs.count], isPlain = suite & 0x80 != 0
    func make() -> PacketCipher {
      isPlain
        ? .none
        : PacketCipher(
          name, mac: mac, key: Data(repeating: 0x11, count: PacketCipher.keySize(name)), nonce: Data(repeating: 0x22, count: 16),
          macKey: Data(repeating: 0x33, count: PacketCipher.macSize(mac)))
    }
    var sealing = make(), opening = make()
    var stream = Data(), expected: [Data?] = [], sequence: UInt32 = 0
    while !bytes.isEmpty, expected.count < 16 {
      let kind = bytes.byte() % 4, payload = bytes.chunk()
      switch kind {
      case 0, 1:
        guard !payload.isEmpty, let packet = try? sealing.seal(payload, sequence: sequence) else { continue }
        stream += packet
        expected.append(payload)
      case 2:
        guard !payload.isEmpty, var packet = try? sealing.seal(payload, sequence: sequence) else { continue }
        packet[bytes.number(below: packet.count)] ^= 1 << (bytes.byte() % 8)
        stream += packet
        expected.append(nil)
      default:
        stream += payload
        expected.append(nil)
      }
      sequence &+= 1
    }
    let source = Source(stream)
    for (number, payload) in expected.enumerated() {
      let opened = try? await opening.open(sequence: UInt32(number)) { try source.take($0) }
      if let payload {
        guard opened == payload else { throw Violation("a sealed packet of \(payload.count) bytes didn't open to them (\(name), \(mac))") }
      } else if !isPlain, opened != nil {
        throw Violation("a damaged packet opened (\(name), \(mac))")
      }
      guard let opened else { break }
      readMessage(opened)
      // After bytes that weren't sealed here, nobody knows where the next packet starts.
      if payload == nil { break }
    }
  }

  /// The parts of a message that the client reads with SSHReader: a server's key, its share and its signature, as in the
  /// answer to a key exchange, checked with every kind of key.
  private static func readMessage(_ payload: Data) {
    var reader = SSHReader(Data(payload.dropFirst()))
    guard let key = try? reader.string(), let share = try? reader.string(), let signature = try? reader.string() else { return }
    for name in SSHHostKey.names { _ = try? SSHHostKey.verify(key, signature: signature, of: share, using: name) }
    _ = DER.items(key)
  }

  /// Bytes as they arrive, which run out.
  private final class Source: Sendable {
    private let rest: Mutex<Data>
    init(_ data: Data) { rest = Mutex(data) }
    func take(_ count: Int) throws -> Data {
      try rest.withLock { rest in
        guard count >= 0, rest.count >= count else { throw CloudError.offline }
        defer { rest = Data(rest.dropFirst(count)) }
        return Data(rest.prefix(count))
      }
    }
  }

  private static var packetSeeds: [Data] {
    let payloads = [Data([20]) + Data(repeating: 1, count: 40), Data([31]) + Bytes.chunk(Data(repeating: 2, count: 51)), Data([94, 0, 0, 0, 0, 0, 0, 0, 3, 1, 2, 3])]
    // Every cipher with every MAC, and the first packets without either: two sealed, one damaged, one sealed.
    var seeds: [Data] = []
    for suite in Array(0..<16) + [0x80] {
      var seed = Data([UInt8(suite)])
      for (number, payload) in payloads.enumerated() { seed += Data([number == 1 ? 2 : 0]) + Bytes.chunk(payload) }
      seeds.append(seed)
    }
    return seeds + [Data([0x80, 3]) + Bytes.chunk(Data([0, 0, 0, 12, 4, 21, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10]))]
  }

  // MARK: An SSH server

  /// A server on this Mac that the client connects to (SecureShell): its lines before its version, its offer of
  /// algorithms, anything it sends meanwhile, and its answer to the key exchange, all from the input. It never knows the
  /// secret, so it can't prove its key, and the client must not get any further.
  static func sshServer(_ input: Data) async throws {
    let script = Script(input)
    guard let server = await Loopback.open() else { return }
    defer { server.close() }
    let known = script.bool() ? nil : "[127.0.0.1]:22 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBVNGAumlYHVhp52xBQDOJOHmz8uzOjhAgVXsM5QZIo8"
    let account = CloudAccount(
      provider: .sftp, name: "", values: [.host: "127.0.0.1", .port: "\(server.port)", .username: "fuzz", .password: "fuzz"], hostKey: known)
    let client = Task { try await SecureShell.start(account) }
    if let link = await server.accept(within: .seconds(5)) {
      // A client that waits for a version line which never comes waits no longer than this.
      let limit = Task {
        try? await Task.sleep(for: .seconds(3))
        link.close()
      }
      await serveSSH(link, script)
      limit.cancel()
      link.close()
    }
    let outcome = await briefly(.seconds(10)) { try await client.value }
    client.cancel()
    if let transport = outcome {
      transport.stop()
      throw Violation("the client signed in to a server that never proved its key")
    }
  }

  private static func serveSSH(_ link: Link, _ script: Script) async {
    var plain = PacketCipher.none, sequence: UInt32 = 0
    func packet(_ payload: Data) -> Data {
      defer { sequence &+= 1 }
      return payload.isEmpty ? Data() : (try? plain.seal(payload, sequence: sequence)) ?? Data()
    }
    var out = Data()
    for _ in 0..<Int(script.byte() % 3) { out += script.chunk() + Data("\r\n".utf8) }
    out += script.byte() % 8 == 0 ? script.chunk() + Data("\r\n".utf8) : Data("SSH-2.0-SwirlFuzz\r\n".utf8)
    await link.send(out)
    _ = await link.line()
    // Its offer: the client's own lists, or the input's.
    var offer = SSHWriter(20)
    offer.data += Data(repeating: 0xC0, count: 16)
    let lists = [
      SSHKeyAgreement.names + ["kex-strict-s-v00@openssh.com"], SSHHostKey.names, PacketCipher.names, PacketCipher.names, PacketCipher.macs, PacketCipher.macs,
      ["none"], ["none"], [], [],
    ]
    for list in lists {
      if script.byte() % 6 == 0 { offer.string(script.chunk()) } else { offer.names(list) }
    }
    offer.flag(script.byte() % 8 == 0)
    offer.integer(0)
    var packets = [script.byte() % 8 == 0 ? script.chunk() : offer.data]
    // Whatever else it sends meanwhile: ignored, debug, extensions, requests, or anything.
    for _ in 0..<Int(script.byte() % 4) {
      let kinds: [UInt8] = [2, 4, 7, 80, 3, 1, 21]
      packets.append(Data([kinds[Int(script.byte()) % kinds.count]]) + script.chunk())
    }
    var reply = SSHWriter(31)
    var key = SSHWriter()
    key.string("ssh-ed25519")
    key.string(script.byte() % 4 == 0 ? script.chunk() : Data(repeating: 0x42, count: 32))
    reply.string(script.byte() % 4 == 0 ? script.chunk() : key.data)
    reply.string(script.byte() % 4 == 0 ? script.chunk() : Data(repeating: 9, count: 32))
    var signature = SSHWriter()
    signature.string(script.byte() % 2 == 0 ? "ssh-ed25519" : String(decoding: script.chunk(), as: UTF8.self))
    signature.string(script.chunk())
    reply.string(signature.data)
    packets.append(reply.data)
    packets.append(Data([21]))
    await link.send(packets.reduce(Data()) { $0 + packet($1) } + script.rest())
    // The client's own packets, until it gives up.
    for _ in 0..<8 {
      guard await link.receive() != nil else { break }
    }
  }

  private static var serverSeeds: [Data] {
    [
      Data([0, 0, 1]) + Data(repeating: 1, count: 12) + Data([1, 1, 1, 0, 0]) + Bytes.chunk(Data(repeating: 0x33, count: 64)),
      Data([1, 2]) + Bytes.chunk(Data("Welcome".utf8)) + Bytes.chunk(Data("Hello".utf8)) + Data([1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 3, 0])
        + Bytes.chunk(Data([0, 0, 0, 0])) + Data([1]) + Bytes.chunk(Data([0, 0, 0, 1, 0, 0, 0, 15]) + Data("server-sig-algs".utf8)) + Data([1, 1, 1, 1, 1])
        + Bytes.chunk(Data(repeating: 0x44, count: 64)),
      Data([1, 0, 0]) + Data(repeating: 0, count: 11) + Data([1]) + Data([0, 1, 1, 1, 1, 1]) + Bytes.chunk(Data(repeating: 7, count: 31)),
    ]
  }

  // MARK: SFTP

  /// An SFTP server in memory (SFTPDrive over SFTPTransport): each of the client's requests gets the answer it expects, a
  /// status, another kind of answer, one for another request, or bytes as they come, as the input says. Folders are listed,
  /// a file is read, a folder made and an item deleted.
  static func sftp(_ input: Data) async throws {
    let server = SFTPPlay(Script(input))
    let drive = SFTPDrive(CloudAccount(provider: .sftp, name: "", values: [.host: "127.0.0.1"])) { _ in server }
    defer { server.stop() }
    for folder in ["", "Films"] {
      let items = await briefly(.seconds(5)) { try await drive.list(folder) } ?? []
      try check(items, in: folder)
      if let file = items.first(where: { !$0.isFolder }) {
        let data = await briefly(.seconds(5)) { try await drive.read(file, range: 0..<100) }
        if let data, data.count > 100 { throw Violation("the SFTP client handed out \(data.count) bytes for 100") }
      }
    }
    _ = await briefly(.seconds(5)) { try await drive.createFolder("Up/Here") }
    _ = await briefly(.seconds(5)) { try await drive.delete(CloudItem(path: "Old", isFolder: true)) }
    await drive.close()
  }

  /// Plays the server's side of the SFTP connection.
  final class SFTPPlay: SFTPTransport, @unchecked Sendable {
    // Everything below is guarded by the condition's lock.
    private let condition = NSCondition()
    private let script: Script
    private var pending = Data()
    private var replies = Data()
    private var isOver = false
    private var answered = 0
    private var listed: Set<Data> = []

    init(_ script: Script) { self.script = script }

    func write(_ data: Data) throws {
      condition.lock()
      defer { condition.unlock() }
      guard !isOver else { throw CloudError.offline }
      pending += data
      while pending.count >= 4 {
        let length = Int(pending.prefix(4).reduce(0) { $0 << 8 | UInt32($1) })
        guard pending.count >= 4 + length else { break }
        let packet = Data(pending.dropFirst(4).prefix(length))
        pending = Data(pending.dropFirst(4 + length))
        if !packet.isEmpty { replies += answer(packet) }
      }
      condition.broadcast()
    }

    func read(upTo count: Int) -> Data? {
      condition.lock()
      defer { condition.unlock() }
      let deadline = Date.now.addingTimeInterval(5)
      while replies.isEmpty, !isOver {
        if !condition.wait(until: deadline) { isOver = true }
      }
      guard !replies.isEmpty else { return nil }
      let part = Data(replies.prefix(count))
      replies = Data(replies.dropFirst(part.count))
      return part
    }

    func hostKey() -> String? { "[127.0.0.1]:22 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBVNGAumlYHVhp52xBQDOJOHmz8uzOjhAgVXsM5QZIo8" }
    func problem() -> CloudError { .offline }

    func stop() {
      condition.lock()
      isOver = true
      condition.broadcast()
      condition.unlock()
    }

    private func answer(_ request: Data) -> Data {
      let kind = request[request.startIndex]
      let id = kind == 1 ? Data() : Data(request.dropFirst().prefix(4))
      answered += 1
      // Past this many, everything fails, so that no loop of the client's goes on for ever.
      let mode = answered > 64 ? 2 : script.byte() % 8
      var body: Data
      switch mode {
      case 2:
        body = Data([101]) + id + Self.integer(UInt32(script.byte() % 9)) + Self.string(script.chunk()) + Self.string(Data())
      case 3: body = Data([script.byte()]) + id + script.chunk()
      case 4: body = usual(kind, Data(Self.integer((id.reduce(0) { $0 << 8 | UInt32($1) }) &+ 1)), request)
      case 5: return script.chunk()
      default: body = usual(kind, id, request)
      }
      return Self.integer(UInt32(body.count)) + body
    }

    /// The answer the client expects.
    private func usual(_ kind: UInt8, _ id: Data, _ request: Data) -> Data {
      let ok = Data([101]) + id + Self.integer(0) + Self.string(Data("OK".utf8)) + Self.string(Data())
      switch kind {
      case 1: return Data([2]) + Self.integer(3) + (script.bool() ? Self.string(Data("fsync@openssh.com".utf8)) + Self.string(Data("1".utf8)) : Data())
      case 3, 11: return Data([102]) + id + Self.string(Data("handle-\(answered)".utf8))
      case 12:
        // A folder's entries once, then its end.
        let handle = Data(request.dropFirst(9))
        guard listed.insert(handle).inserted else { return Data([101]) + id + Self.integer(1) + Self.string(Data()) + Self.string(Data()) }
        let count = Int(script.byte() % 6)
        return (0..<count).reduce(Data([104]) + id + Self.integer(UInt32(count))) { data, _ in data + entry() }
      case 5:
        return script.bool() ? Data([103]) + id + Self.string(script.chunk()) : Data([101]) + id + Self.integer(1) + Self.string(Data()) + Self.string(Data())
      case 7, 8, 17: return Data([105]) + id + attributes()
      case 16: return Data([104]) + id + Self.integer(1) + Self.string(Data("/home/fuzz".utf8)) + Self.string(Data()) + attributes()
      case 4, 6, 9, 13, 14, 15, 18: return ok
      default: return Data([101]) + id + Self.integer(8) + Self.string(Data()) + Self.string(Data())
      }
    }

    private func entry() -> Data {
      let names = ["film.mp4", "Folder", "..", ".", "a/b", "", "line\nbreak", String(repeating: "x", count: 300)]
      let name = script.byte() % 4 == 0 ? script.chunk() : Data(names[Int(script.byte()) % names.count].utf8)
      return Self.string(name) + Self.string(Data("-rw-r--r-- 1 fuzz fuzz".utf8)) + attributes()
    }

    private func attributes() -> Data {
      let flags = UInt32(script.byte()) | (script.byte() % 16 == 0 ? 0x8000_0000 : 0)
      var data = Self.integer(flags)
      if flags & 1 != 0 { data += Self.integer(script.uint32()) + Self.integer(script.uint32()) }
      if flags & 2 != 0 { data += Self.integer(1000) + Self.integer(1000) }
      if flags & 4 != 0 { data += Self.integer([0o100644, 0o040755, 0o120777, 0o060600, script.uint32()][Int(script.byte()) % 5]) }
      if flags & 8 != 0 { data += Self.integer(script.uint32()) + Self.integer(script.uint32()) }
      if flags & 0x8000_0000 != 0 { data += Self.integer(1) + Self.string(script.chunk()) + Self.string(script.chunk()) }
      return data
    }

    private static func integer(_ value: UInt32) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
    private static func string(_ data: Data) -> Data { integer(UInt32(data.count)) + data }
  }

  private static var sftpSeeds: [Data] {
    [
      Data([0, 1, 0, 0, 3, 0, 0, 13, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 9, 1, 4, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0]),
      Data([0, 0, 0, 2, 1, 4, 0, 0, 0, 0, 0, 0, 0, 0, 5, 0, 2, 0, 1, 2, 0, 0, 1, 5, 0, 3, 0, 4, 0, 0]) + Bytes.chunk(Data("../escape".utf8)),
      Data([3, 7]) + Bytes.chunk(Data("weird".utf8)) + Data([5]) + Bytes.chunk(Data([0, 0, 0, 5, 104, 0, 0, 0, 9])),
    ]
  }

  // MARK: FTP

  /// FTP's listings (FTPListing) and answers to FEAT and the checksum commands (FTPReplies): the first byte says which.
  static func ftpList(_ input: Data) throws {
    guard let kind = input.first else { return }
    let text = String(decoding: input.dropFirst(), as: UTF8.self)
    switch kind % 4 {
    case 0: try check(FTPListing.machine(text, in: "Films"), in: "Films")
    case 1: try check(FTPListing.unix(text, in: ""), in: "")
    case 2: _ = FTPReplies.features(text)
    default:
      let kinds: [Checksum] = [.sha256, .sha1, .md5, .crc32]
      let checksum = kinds[Int(kind / 4) % kinds.count]
      if let value = FTPReplies.checksum(in: text, checksum), value.count != checksum.size { throw Violation("a checksum of \(value.count) bytes was taken") }
    }
  }

  private static var listSeeds: [Data] {
    [
      "\0type=file;size=12;modify=20260102030405; film.mp4\r\ntype=dir;modify=20260102030405; Sub\r\ntype=cdir; .\r\ntype=file;size=5; five\r\n",
      "\u{1}-rw-r--r--    1 fuzz  fuzz      1234 Jan 02 03:04 notes.txt\r\ndrwxr-xr-x    2 fuzz  fuzz      4096 Jan 02  2026 Folder\r\ntotal 8\r\n",
      "\u{2}211-Features:\r\n HASH SHA-256*;SHA-1;MD5\r\n XCRC\r\n MLST type*;size*;modify*;\r\n211 End\r\n",
      "\u{3}213 SHA-256 0-49 3a7bd3e2360a3d29eea436fcfb7e44c735d117c42d1c1835420b6b9942dd4f1b film.mp4\r\n", "\u{f}250 1C291CA3\r\n",
    ].map { Data($0.utf8) }
  }

  /// An FTP server on this Mac (FTPDrive, through ccurl.c and libcurl, as on every system):
  /// its greeting and its answer to each command come from the input, as do the listings it sends over the connection for
  /// data. A folder is listed, and a file read.
  static func ftpServer(_ input: Data) async throws {
    let script = Script(input)
    guard let control = await Loopback.open() else { return }
    let account = CloudAccount(
      provider: .ftp, name: "",
      values: [.host: "127.0.0.1", .port: "\(control.port)", .security: FTPSecurity.none.rawValue, .username: "fuzz", .password: "fuzz"])
    let drive = FTPDrive(account)
    let serving = Task {
      while let link = await control.accept(within: .seconds(10)) {
        Task {
          await serveFTP(link, script)
          link.close()
        }
      }
    }
    var failure: (any Error)?
    let items = await briefly(.seconds(8)) { try await drive.list("") } ?? []
    do { try check(items, in: "") } catch { failure = error }
    if failure == nil, let file = items.first(where: { !$0.isFolder }) {
      let data = await briefly(.seconds(8)) { try await drive.read(file, range: 0..<16) }
      if let data, data.count > 16 { failure = Violation("the FTP client handed out \(data.count) bytes for 16") }
    }
    await drive.close()
    control.close()
    serving.cancel()
    if let failure { throw failure }
  }

  private static func serveFTP(_ link: Link, _ script: Script) async {
    await link.send(script.reply("220 Swirl fuzz\r\n"))
    var data: Loopback?
    defer { data?.close() }
    for _ in 0..<64 {
      guard let line = await link.line() else { return }
      let verb = line.split(separator: " ").first.map { $0.uppercased() } ?? ""
      switch verb {
      case "EPSV", "PASV":
        data?.close()
        data = await Loopback.open()
        guard let port = data?.port else {
          await link.send("425 No\r\n")
          continue
        }
        await link.send(script.reply(verb == "EPSV" ? "229 Extended (|||\(port)|)\r\n" : "227 Passive (127,0,0,1,\(port >> 8),\(port & 255))\r\n"))
      case "MLSD", "LIST", "NLST", "RETR":
        let opening = script.reply("150 Here it comes\r\n")
        await link.send(opening)
        guard opening.first == UInt8(ascii: "1"), let channel = await data?.accept(within: .seconds(2)) else { continue }
        await channel.send(script.listing(verb))
        channel.close()
        data?.close()
        data = nil
        await link.send(script.reply("226 Done\r\n"))
      case "QUIT":
        await link.send(Data("221 Bye\r\n".utf8))
        return
      default:
        let usual = [
          "USER": "331 Password\r\n", "PASS": "230 In\r\n", "PWD": "257 \"/\"\r\n", "CWD": "250 There\r\n", "REST": "350 From there\r\n", "SIZE": "213 100\r\n",
          "MDTM": "213 20260102030405\r\n", "FEAT": "211-Features:\r\n MLSD\r\n SIZE\r\n211 End\r\n", "SYST": "215 UNIX Type: L8\r\n", "AUTH": "534 No\r\n",
        ]
        await link.send(script.reply(usual[verb] ?? (["OPTS", "TYPE", "PBSZ", "PROT", "MODE", "STRU"].contains(verb) ? "200 OK\r\n" : "502 No\r\n")))
      }
    }
  }

  private static var ftpSeeds: [Data] {
    let listing = Data("type=file;size=40;modify=20260102030405; film.mp4\r\ntype=dir; Sub\r\n".utf8)
    return [
      Data(repeating: 0, count: 12) + Bytes.chunk(listing) + Data(repeating: 0, count: 8) + Bytes.chunk(Data(repeating: 0x41, count: 40)),
      Data([3]) + Bytes.chunk(Data("220-Hello\r\n220-There".utf8)) + Data(repeating: 0, count: 6) + Data([4]) + Data(repeating: 0, count: 4) + Data([1])
        + Bytes.chunk(Data("drwxr-xr-x 2 a b 0 Jan 1 2026 Sub\r\n-rw-r--r-- 1 a b 7 Jan 1 2026 seven\r\n".utf8)),
      Data([0, 0, 0, 0, 0, 0, 5]) + Bytes.chunk(Data("421".utf8)) + Data([0, 0, 0, 3]) + Bytes.chunk(Data("229 (|||0|)".utf8)),
    ]
  }

  // MARK: Web services

  /// The answers of the services that are reached over HTTPS (S3 and Backblaze, Azure), for one drive that the first byte
  /// picks: a status, headers and a body for each of its requests, as the input says. Requests never leave the process:
  /// SimulatedServices answers them.
  static func cloudAnswer(_ input: Data) async throws {
    var bytes = Bytes(input)
    let choice = bytes.byte()
    Answers.shared.play(Script(bytes.rest()))
    let secret = "c2VjcmV0"
    let drive: any CloudDrive =
      switch choice % 3 {
      case 0:
        S3Drive(CloudAccount(provider: .s3, name: "", values: [.keyID: "key", .secretKey: secret]), bucket: "films", endpoint: EndpointFinder(host: Answers.host, region: "auto"))
      case 1:
        S3Drive(
          CloudAccount(provider: .backblaze, name: "", values: [.keyID: "key", .secretKey: secret]), bucket: "films", endpoint: EndpointFinder(host: Answers.host, region: "auto"))
      default:
        AzureDrive(
          CloudAccount(provider: .azure, name: "", values: [.accountName: "films", .secretKey: secret, .bucket: "container"]), endpoint: "https://\(Answers.host)")
      }
    var failure: (any Error)?
    for folder in ["", "Films"] where failure == nil {
      let items = await briefly(.seconds(3)) { try await drive.list(folder) } ?? []
      do { try check(items, in: folder) } catch { failure = error }
      if failure == nil, let file = items.first(where: { !$0.isFolder }) {
        let data = await briefly(.seconds(3)) { try await drive.read(file, range: 0..<100) }
        if let data, data.count > 100 { failure = Violation("a service's file came as \(data.count) bytes for 100") }
      }
    }
    if failure == nil {
      _ = await briefly(.seconds(3)) { try await drive.createFolder("Up/Here") }
      _ = await briefly(.seconds(3)) { try await drive.delete(CloudItem(path: "Old/film.mp4", isFolder: false, size: 10)) }
      _ = await briefly(.seconds(3)) { try await drive.validate() }
    }
    await drive.close()
    Answers.shared.play(nil)
    if let failure { throw failure }
  }

  /// Answers every request to its host the way the input of the moment says.
  final class Answers: SimulatedServices.Service {
    static let host = "fuzz.test"
    static let shared: Answers = {
      let answers = Answers()
      for host in [host, "films.\(host)", "films.s3.auto.\(host)"] { SimulatedServices.add(answers, at: host) }
      return answers
    }()

    private let script = Mutex<Script?>(nil)

    func play(_ new: Script?) { script.withLock { $0 = new } }

    func answer(_ call: SimulatedServices.Call) -> SimulatedServices.Answer {
      guard let script = script.withLock({ $0 }) else { return SimulatedServices.Answer(status: 503) }
      let statuses = [200, 200, 200, 200, 201, 204, 206, 308, 400, 401, 403, 404, 409, 412, 416, 429, 500]
      var answer = SimulatedServices.Answer(status: statuses[Int(script.byte()) % statuses.count])
      let names = ["Content-Type", "Content-Length", "ETag", "Location", "Content-Range", "Range", "x-ms-error-code", "x-amz-version-id"]
      for _ in 0..<Int(script.byte() % 4) { answer.headers[names[Int(script.byte()) % names.count]] = String(decoding: script.chunk(), as: UTF8.self) }
      answer.body = script.chunk()
      return answer
    }
  }

  private static var answerSeeds: [Data] {
    func answer(_ status: UInt8, _ body: String) -> Data { Data([status, 0]) + Bytes.chunk(Data(body.utf8)) }
    return [
      Data([0]) + answer(0, "<ListBucketResult><IsTruncated>false</IsTruncated><Contents><Key>film.mp4</Key><Size>120</Size><LastModified>2026-01-02T03:04:05.000Z</LastModified></Contents><CommonPrefixes><Prefix>Films/</Prefix></CommonPrefixes></ListBucketResult>")
        + answer(6, String(repeating: "A", count: 100)),
      Data([1]) + answer(8, "<Error><Code>InvalidAccessKeyId</Code><Message>No</Message></Error>"),
      Data([2]) + answer(0, "<EnumerationResults><Blobs><Blob><Name>film.mp4</Name><Properties><Content-Length>120</Content-Length><Last-Modified>Fri, 02 Jan 2026 03:04:05 GMT</Last-Modified></Properties></Blob><BlobPrefix><Name>Films/</Name></BlobPrefix></Blobs><NextMarker/></EnumerationResults>"),
    ]
  }

  // MARK: Servers on this Mac

  /// The input of an exchange, read as the server needs it, from whichever thread that is.
  final class Script: Sendable {
    private let bytes: Mutex<Bytes>
    init(_ data: Data) { bytes = Mutex(Bytes(data)) }
    func byte() -> UInt8 { bytes.withLock { $0.byte() } }
    func bool() -> Bool { bytes.withLock { $0.bool() } }
    func uint32() -> UInt32 { bytes.withLock { $0.uint32() } }
    func chunk() -> Data { bytes.withLock { $0.chunk() } }
    func rest() -> Data { bytes.withLock { $0.rest() } }

    /// The usual answer to a command, or what the input says instead: other lines, a refusal, several lines, or bytes.
    func reply(_ usual: String) -> Data {
      let code = String(usual.prefix(3))
      switch byte() % 8 {
      case 3: return chunk() + Data("\r\n".utf8)
      case 4: return Data((["421", "450", "500", "530", "550"][Int(byte()) % 5] + " No\r\n").utf8)
      case 5: return Data("\(code)-More\r\n".utf8) + chunk() + Data("\r\n\(code) Done\r\n".utf8)
      case 6: return Data(usual.replacingOccurrences(of: "\r\n", with: "\n").utf8)
      default: return Data(usual.utf8)
      }
    }

    /// What goes over the connection for data: the input's bytes, or a listing of the input's names.
    func listing(_ verb: String) -> Data {
      guard byte() % 4 == 0 else { return chunk() }
      let names = ["film.mp4", "Sub", "..", "a/b", "line\tend"]
      return (0..<Int(byte() % 5)).reduce(Data()) { data, _ in
        let name = names[Int(byte()) % names.count]
        let line = verb == "MLSD" ? "type=\(bool() ? "dir" : "file");size=\(Int(byte()) * 7); \(name)" : "-rw-r--r-- 1 a b \(Int(byte()) * 7) Jan 1 2026 \(name)"
        return data + Data((line + "\r\n").utf8)
      }
    }
  }

  /// A server on this Mac's loopback interface that takes connections one at a time.
  final class Loopback: @unchecked Sendable {
    let port: UInt16
    private let listener: NWListener
    private let arrived: Arrivals

    private final class Arrivals: Sendable {
      let connections = Mutex<[NWConnection]>([])
    }

    private init(port: UInt16, listener: NWListener, arrived: Arrivals) {
      self.port = port
      self.listener = listener
      self.arrived = arrived
    }

    static func open() async -> Loopback? {
      let parameters = NWParameters.tcp
      parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
      guard let listener = try? NWListener(using: parameters) else { return nil }
      let arrived = Arrivals()
      listener.newConnectionHandler = { connection in
        let isKept = arrived.connections.withLock { connections in
          guard connections.count < 8 else { return false }
          connections.append(connection)
          return true
        }
        if !isKept { connection.cancel() }
      }
      let (ready, continuation) = AsyncStream<UInt16?>.makeStream()
      listener.stateUpdateHandler = { [weak listener] state in
        switch state {
        case .ready: continuation.yield(listener?.port?.rawValue)
        case .failed, .cancelled: continuation.yield(nil)
        default: break
        }
      }
      listener.start(queue: .global(qos: .utility))
      for await port in ready {
        guard let port else { break }
        return Loopback(port: port, listener: listener, arrived: arrived)
      }
      listener.cancel()
      return nil
    }

    /// The next connection, started, or nil if none came in time.
    func accept(within limit: Duration) async -> Link? {
      let deadline = ContinuousClock.now + limit
      while ContinuousClock.now < deadline, !Task.isCancelled {
        if let connection = arrived.connections.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) { return await Link.start(connection) }
        try? await Task.sleep(for: .milliseconds(2))
      }
      return nil
    }

    func close() {
      listener.cancel()
      for connection in arrived.connections.withLock({ connections in
        defer { connections = [] }
        return connections
      }) { connection.cancel() }
    }
  }

  /// One connection of a server on this Mac. It ends by itself after half a minute, whatever the other side does.
  final class Link: Sendable {
    private let connection: NWConnection
    private let buffer = Mutex(Data())

    private init(_ connection: NWConnection) { self.connection = connection }

    static func start(_ connection: NWConnection) async -> Link? {
      let (ready, continuation) = AsyncStream<Bool>.makeStream()
      connection.stateUpdateHandler = { state in
        switch state {
        case .ready: continuation.yield(true)
        case .failed, .cancelled: continuation.yield(false)
        default: break
        }
      }
      connection.start(queue: .global(qos: .utility))
      for await isReady in ready {
        guard isReady else { break }
        let link = Link(connection)
        Task { [weak link] in
          try? await Task.sleep(for: .seconds(30))
          link?.close()
        }
        return link
      }
      connection.cancel()
      return nil
    }

    func send(_ data: Data) async {
      guard !data.isEmpty else { return }
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        connection.send(content: data, completion: .contentProcessed { _ in continuation.resume() })
      }
    }

    func send(_ text: String) async { await send(Data(text.utf8)) }

    /// What arrived next, or nil once the connection ended.
    func receive() async -> Data? {
      let held = buffer.withLock { held in
        defer { held = Data() }
        return held
      }
      if !held.isEmpty { return held }
      return await withCheckedContinuation { continuation in
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
          continuation.resume(returning: data.flatMap { $0.isEmpty ? nil : $0 })
        }
      }
    }

    /// The next line without its end, or nil once the connection ended or a line grew too long.
    func line() async -> String? {
      var text = Data()
      while text.count < 8_192 {
        guard let more = await receive() else { return nil }
        text += more
        if let end = text.firstIndex(of: 10) {
          let rest = Data(text[(end + 1)...])
          buffer.withLock { $0 = rest + $0 }
          return String(decoding: text[..<end], as: UTF8.self).trimmingCharacters(in: .newlines)
        }
      }
      return nil
    }

    func close() { connection.cancel() }
  }
}
