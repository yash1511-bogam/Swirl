import CryptoKit
import Foundation
import Testing
@testable import CloudStorage

private func hex(_ text: String) -> Data { Data(hexString: text.replacingOccurrences(of: " ", with: "")) ?? Data() }

/// The pieces of Swirl's own SMB client against the published examples: RFC 1320 (MD4), MS-NLMP 4.2.4 (NTLMv2 and its
/// session security), RFC 4493 (AES-CMAC) and RFC 3610 (AES-CCM).
@Suite("SMB known answers")
struct SMBKnownAnswerTests {
  @Test func md4() {
    #expect(MD4.hash(Data()) == hex("31d6cfe0d16ae931b73c59d7e0c089c0"))
    #expect(MD4.hash(Data("abc".utf8)) == hex("a448017aaf21d8525fc10ae87aa6729d"))
    #expect(MD4.hash(Data("message digest".utf8)) == hex("d9130a8164549fe818874806e1c7014b"))
    // NTOWFv1 of MS-NLMP 4.2.2.1.2, the password hash that NTLMv2 is made from.
    #expect(MD4.hash(SMBText.utf16("Password")) == hex("a4f49c406510bdcab6824ee7c30fd852"))
  }

  /// MS-NLMP 4.2.4: user "User", domain "Domain", password "Password", server "Server".
  @Test func ntlmv2() {
    let key = NTLM.ntowfv2(password: "Password", user: "User", domain: "Domain")
    #expect(key == hex("0c868a403bfd7a93a3001ef22ef02e3f"))
    let info = NTLM.encode([(NTLM.Pair.domain, SMBText.utf16("Domain")), (NTLM.Pair.computer, SMBText.utf16("Server"))])
    #expect(info == hex("02000c0044006f006d00610069006e00 01000c00530065007200760065007200 00000000"))
    let answer = NTLM.v2Response(
      key: key, serverChallenge: hex("0123456789abcdef"), clientChallenge: Data(repeating: 0xAA, count: 8), time: 0, targetInfo: info)
    #expect(answer.nt.prefix(16) == hex("68cd0ab851e51c96aabc927bebef6a1c"))
    #expect(answer.lm == hex("86c35097ac9cec102554764a57cccc19aaaaaaaaaaaaaaaa"))
    #expect(answer.sessionBaseKey == hex("8de40ccadbc14a82f15cb0ad0de95ca3"))
    var stream = RC4(key: answer.sessionBaseKey)
    let sent = stream.process(Data(repeating: 0x55, count: 16))
    #expect(sent == hex("c5dad2544fc9799094ce1ce90bc9d03e"))
  }

  /// MS-NLMP 4.2.4.4: the keys of the session, and a sealed message with its signature.
  @Test func ntlmSessionSecurity() {
    let keys = NTLM.keys(Data(repeating: 0x55, count: 16), flags: 0xE28A_8233, isClient: true)
    #expect(keys.signing == hex("4788dc861b4782f35d43fd98fe1a2d39"))
    #expect(keys.sealing == hex("59f600973cc4960a25480a7c196e4c58"))
    let plaintext = SMBText.utf16("Plaintext")
    var stream = RC4(key: keys.sealing)
    let sealed = stream.process(plaintext)
    #expect(sealed == hex("54e50165bf1936dc996020c1811b0f06fb5f"))
    // The checksum is hidden with the same stream, right after the message.
    let checksum = Data(NTLM.hmacMD5(keys.signing, Data(count: 4) + plaintext).prefix(8))
    let hidden = stream.process(checksum)
    #expect(hidden == hex("7fb38ec5c55d4976"))
    // Without sealing first, the MIC uses a fresh stream: what SPNEGO's MIC is.
    let mac = NTLM.mac(plaintext, signingKey: keys.signing, sealingKey: keys.sealing, sealing: true)
    var fresh = RC4(key: keys.sealing)
    let expected = Data([1, 0, 0, 0]) + fresh.process(checksum) + Data(count: 4)
    #expect(mac == expected)
  }

  @Test func aesCMAC() throws {
    let key = hex("2b7e151628aed2a6abf7158809cf4f3c")
    #expect(AESCMAC.double(try AESCBC.encrypt(key, Data(count: 16))) == hex("fbeed618357133667c85e08f7236a8de"))
    #expect(try AESCMAC.tag(key, Data()) == hex("bb1d6929e95937287fa37d129b756746"))
    #expect(try AESCMAC.tag(key, hex("6bc1bee22e409f96e93d7e117393172a")) == hex("070a16b46b4d4144f79bdd9dd04a287c"))
    let forty = hex("6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e5130c81c46a35ce411")
    #expect(try AESCMAC.tag(key, forty) == hex("dfa66747de9ae63030ca32611497c827"))
    let sixtyFour = forty + hex("e5fbc1191a0a52eff69f2445df4f9b17ad2b417be66c3710")
    #expect(try AESCMAC.tag(key, sixtyFour) == hex("51f0bebf7e3b9d92fc49741779363cfe"))
  }

  /// RFC 3610's first packet: a 13-byte nonce, 8 bytes that are only authenticated, and an 8-byte tag.
  @Test func aesCCM() throws {
    let key = hex("c0c1c2c3c4c5c6c7c8c9cacbcccdcecf"), nonce = hex("00000003020100a0a1a2a3a4a5")
    let aad = hex("0001020304050607"), plaintext = hex("08090a0b0c0d0e0f101112131415161718191a1b1c1d1e")
    let sealed = try AESCCM.seal(key, nonce: nonce, plaintext, aad: aad, tagSize: 8)
    #expect(sealed.ciphertext == hex("588c979a61c663d2f066d0c2c0f989806d5f6b61dac384"))
    #expect(sealed.tag == hex("17e8d12cfdf926e0"))
    #expect(try AESCCM.open(key, nonce: nonce, sealed.ciphertext, tag: sealed.tag, aad: aad) == plaintext)
    var changed = sealed.ciphertext
    changed[3] ^= 1
    #expect(throws: (any Error).self) { try AESCCM.open(key, nonce: nonce, changed, tag: sealed.tag, aad: aad) }
  }

  /// SP 800-108 as MS-SMB2 3.1.4.2 lays it out, written out by hand.
  @Test func keyDerivation() {
    let key = Data((0..<16).map { UInt8($0) })
    var input = hex("00000001") + Data("SMB2AESCMAC".utf8) + [0, 0] + Data("SmbSign".utf8) + [0]
    input += hex("00000080")
    let expected = Data(Data(HMAC<SHA256>.authenticationCode(for: input, using: SymmetricKey(data: key))).prefix(16))
    #expect(SMBKeys.derive(key, label: "SMB2AESCMAC", context: SMBKeys.text("SmbSign")) == expected)
    let long = SMBKeys.derive(key, label: "SMBC2SCipherKey", context: Data(count: 64), bits: 256)
    #expect(long.count == 32)
    #expect(SMBKeys.derive(key, label: "SMBC2SCipherKey", context: Data(count: 64)) != long.prefix(16))
  }

  /// GMAC is GCM without anything to encrypt, with a nonce of the message's number and whether it's an answer.
  @Test func signatures() throws {
    var message = SMBFields()
    message.bytes(SMBHeader.protocolID)
    message.u16(64)
    message.zeros(10)
    message.u32(SMBHeader.response)
    message.u32(0)
    message.u64(0x0102_0304_0506_0708)
    message.zeros(32)
    message.bytes(Data("body".utf8))
    let key = Data(repeating: 7, count: 16)
    for algorithm in [SMBSigning.hmacSHA256, .aesCMAC, .aesGMAC] {
      var signed = message.data
      let signer = SMBSigner(algorithm: algorithm, key: key)
      try signer.sign(&signed)
      #expect(try signer.verify(signed))
      signed[signed.count - 1] ^= 1
      #expect(try !signer.verify(signed))
    }
    var unsigned = message.data
    unsigned.replaceSubrange(16..<20, with: Data([9, 0, 0, 0]))
    let nonce = hex("0807060504030201") + [1, 0, 0, 0]
    let box = try AES.GCM.seal(Data(), using: SymmetricKey(data: key), nonce: AES.GCM.Nonce(data: nonce), authenticating: unsigned)
    var signed = message.data
    try SMBSigner(algorithm: .aesGMAC, key: key).sign(&signed)
    #expect(signed.subdata(in: 48..<64) == box.tag)
  }

  @Test(arguments: SMBCipher.allCases) func encryption(_ cipher: SMBCipher) throws {
    let key = Data(repeating: 3, count: cipher.keyBits / 8), message = Data(repeating: 0xFE, count: 64) + Data("secret".utf8)
    let sealer = SMBSealer(cipher: cipher, outgoing: key, incoming: key, session: 42)
    let frame = try sealer.seal(message, number: 1)
    #expect(frame.prefix(4) == SMBSealer.protocolID && frame.count == 52 + message.count)
    #expect(try sealer.open(frame) == message)
    var changed = frame
    changed[30] ^= 1
    #expect(throws: CloudError.server(SMBWords.badSignature)) { try sealer.open(changed) }
    #expect(throws: SMBError.malformed) { try SMBSealer(cipher: cipher, outgoing: key, incoming: key, session: 43).open(frame) }
  }

  @Test func names() throws {
    #expect(SMBName.encode("Movie: The \"Sequel\"?") == "Movie： The ＂Sequel＂？")
    #expect(SMBName.decode(SMBName.encode("a<b>c|d*e\\f.")) == "a<b>c|d*e\\f.")
    #expect(SMBName.encode("trailing ") == "trailing\u{2420}")
    #expect(throws: CloudError.invalidName) { try SMBName.checked("..") }
    let account = CloudAccount(provider: .smb, name: "", values: [.host: "smb://nas.local:4450/Films", .share: "\\Media\\", .folder: "Films/2024", .username: "HOME\\alice"])
    let target = try SMBTarget(account)
    #expect(target.host == "nas.local" && target.port == 4450 && target.share == "Media" && target.folder == ["Films", "2024"])
    #expect(target.user == "alice" && target.domain == "HOME" && target.security == .automatic)
    #expect(try SMBTarget(CloudAccount(provider: .smb, name: "", values: [.host: "[fe80::1]", .share: "M"])).host == "fe80::1")
    #expect(CloudAccount(provider: .smb, name: "", values: [.host: "nas", .share: "M", .security: "guest"]).missingField == nil)
    #expect(CloudAccount(provider: .smb, name: "", values: [.host: "nas", .share: "M"]).missingField == .username)
  }
}

/// Swirl's SMB drive against `SimulatedSMB`, in every dialect and with everything that protects it, and against servers
/// that misbehave.
@Suite("SMB", .serialized, .timeLimit(.minutes(2)))
struct SMBTests {
  static func drive(_ server: SimulatedSMB, _ values: [CloudField: String] = [:]) -> SMBDrive {
    let account = CloudAccount(
      provider: .smb, name: "", values: [.host: "nas.local", .share: "media", .username: "Alice", .password: "Wonder land"].merging(values) { $1 })
    return SMBDrive(account) { _ in server.connect() }
  }

  static let setups: [(String, SimulatedSMB.Options)] = {
    var all: [(String, SimulatedSMB.Options)] = []
    for dialect: UInt16 in [0x0202, 0x0210, 0x0300, 0x0302] {
      var options = SimulatedSMB.Options()
      options.dialects = [dialect]
      options.encrypts30 = dialect == 0x0300
      all.append((String(format: "%04x", dialect), options))
    }
    for (cipher, signing) in [(SMBCipher?.some(.aes128GCM), SMBSigning.aesGMAC), (.aes256GCM, .aesCMAC), (.aes128CCM, .hmacSHA256), (.aes256CCM, .aesGMAC), (nil, .aesCMAC)] {
      var options = SimulatedSMB.Options()
      options.cipher = cipher
      options.signing = signing
      all.append(("3.1.1 \(String(describing: cipher)) \(signing)", options))
    }
    return all
  }()

  @Test(arguments: SMBTests.setups.indices) func worksInEveryDialect(_ index: Int) async throws {
    let server = SimulatedSMB(Self.setups[index].1), drive = Self.drive(server)
    #expect(try await drive.validate())
    let data = Data((0..<3_000_123).map { UInt8(truncatingIfNeeded: $0 &* 31) })
    let receipt = try #require(try await drive.upload(try Self.file(data), to: "Films/Clip: one.bin") { _ in })
    #expect(receipt.verification == .sizeMatches && receipt.path == "Films/Clip: one.bin" && receipt.size == Int64(data.count))
    #expect(receipt.sha256 == Data(SHA256.hash(data: data)))
    // The name went to the server in characters that it can keep, and comes back as it was.
    #expect(server.files.withLock { $0["films\\clip： one.bin"]?.data } == data)
    let item = try #require(try await drive.list("Films").first)
    #expect(item.name == "Clip: one.bin" && item.size == Int64(data.count) && !item.isFolder)
    #expect(try await drive.read(item, range: 1_000_000..<2_500_000) == data[1_000_000..<2_500_000])
    #expect(try await drive.read(item, range: 2_999_000..<4_000_000) == data[2_999_000...])

    let renamed = try await drive.rename(item, to: "Clip.bin")
    let copy = try await drive.copy(renamed, to: "")
    #expect(try await drive.read(copy, range: 0..<Int64(data.count)) == data)
    await #expect(throws: CloudError.alreadyExists("Clip.bin")) { _ = try await drive.move(copy, to: "Films") }
    let space = try await drive.space()
    #expect(space.total == 1_000_000_000_000 && (space.available ?? 0) > 0)
    #expect(try await drive.search("clip", in: "").count == 2)
    try await drive.delete(CloudItem(path: "Films", isFolder: true))
    try await drive.delete(copy)
    #expect(try await drive.list("").isEmpty)
    await drive.close()
  }

  static func file(_ data: Data) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "smb-\(UUID().uuidString).bin")
    try data.write(to: url)
    return url
  }

  @Test func explainsProblems() async throws {
    let server = SimulatedSMB()
    await #expect(throws: CloudError.invalidCredentials) { _ = try await Self.drive(server, [.password: "wrong"]).list("") }
    await #expect(throws: CloudError.server(SMBWords.noShare("Films"))) { _ = try await Self.drive(server, [.share: "Films"]).list("") }
    await #expect(throws: CloudError.notFound("nothing.bin")) { try await Self.drive(server).delete(CloudItem(path: "nothing.bin", isFolder: false)) }

    // A server that lets anyone in as a guest isn't trusted with a password, unless the person chose a guest share.
    var open = SimulatedSMB.Options()
    open.mapsToGuest = true
    open.requiresSigning = false
    await #expect(throws: CloudError.server(SMBWords.onlyGuest)) { _ = try await Self.drive(SimulatedSMB(open), [.password: "wrong"]).list("") }
    let guest = Self.drive(SimulatedSMB(open), [.security: SMBSecurity.guest.rawValue, .username: "", .password: ""])
    #expect(try await guest.validate())
    open.requiresSigning = true
    await #expect(throws: CloudError.server(SMBWords.guestNeedsSigning)) {
      _ = try await Self.drive(SimulatedSMB(open), [.security: SMBSecurity.guest.rawValue, .username: ""]).list("")
    }

    // Encryption that's required isn't given up for an older server.
    var older = SimulatedSMB.Options()
    older.dialects = [0x0210]
    await #expect(throws: CloudError.noEncryption) { _ = try await Self.drive(SimulatedSMB(older), [.security: SMBSecurity.encrypted.rawValue]).list("") }
    var plain = SimulatedSMB.Options()
    plain.cipher = nil
    plain.encryptsShare = true
    await #expect(throws: CloudError.noEncryption) { _ = try await Self.drive(SimulatedSMB(plain)).list("") }
  }

  @Test(arguments: [false, true]) func noticesAnswersThatWereChanged(isEncrypted: Bool) async throws {
    var options = SimulatedSMB.Options()
    if !isEncrypted { options.cipher = nil }
    let server = SimulatedSMB(options), drive = Self.drive(server)
    _ = try await drive.list("")
    server.faults.withLock { $0.tamper = true }
    await #expect(throws: CloudError.server(SMBWords.badSignature)) { _ = try await drive.list("") }
    if !isEncrypted {
      server.faults.withLock { $0.unsigned = true }
      await #expect(throws: CloudError.server(SMBWords.badSignature)) { _ = try await drive.list("") }
    }
    // A new connection is fine again.
    #expect(try await drive.list("").isEmpty)
    #expect(server.connections.withLock { $0 } >= 2)
  }

  @Test func comparesTheSize() async throws {
    let server = SimulatedSMB(), drive = Self.drive(server)
    server.faults.withLock { $0.sizeError = 1 }
    await #expect(throws: CloudError.damaged("cut.bin")) { try await drive.upload(try Self.file(Data(count: 100_000)), to: "cut.bin") { _ in } }
    server.faults.withLock { $0.sizeError = 0 }
    #expect(try await drive.list("").isEmpty)
  }

  @Test func neverReplacesAnything() async throws {
    let server = SimulatedSMB(), drive = Self.drive(server)
    try await drive.upload(try Self.file(Data("Mine".utf8)), to: "film.bin") { _ in }
    await #expect(throws: CloudError.alreadyExists("FILM.bin")) { _ = try await drive.write(to: "FILM.bin", size: 1, resuming: nil) { _ in } }
    // Someone else takes the name while the file is on its way: it gets another one.
    let writer = try await drive.write(to: "late.bin", size: 5, resuming: nil) { _ in }
    try await writer.write(Data("Later".utf8))
    server.files.withLock { $0["late.bin"] = SMBNode(name: "late.bin", isFolder: false, data: Data("Theirs".utf8)) }
    try await writer.finish()
    #expect(await writer.receipt?.path == "late 2.bin")
    #expect(server.files.withLock { $0["late.bin"]?.data } == Data("Theirs".utf8))
    let first = try #require(try await drive.list("").first { $0.name == "film.bin" })
    await #expect(throws: CloudError.alreadyExists("late.bin")) { _ = try await drive.rename(first, to: "late.bin") }
  }

  @Test func continuesAfterTheConnectionBroke() async throws {
    let server = SimulatedSMB(), drive = Self.drive(server)
    let data = Data((0..<9_000_000).map { UInt8(truncatingIfNeeded: $0 / 7) })
    let writer = try await drive.write(to: "again/file.bin", size: Int64(data.count), resuming: nil) { _ in }
    server.faults.withLock { $0.dropAfter = 6_000_000 }
    await #expect(throws: (any Error).self) {
      try await writer.write(data)
      try await writer.finish()
    }
    let saved = try #require(await writer.checkpoint())
    let next = try await drive.write(to: "again/file.bin", size: Int64(data.count), resuming: saved) { _ in }
    let start = await next.start
    #expect(start <= saved.offset)
    try await next.write(Data(data.dropFirst(Int(start))))
    try await next.finish()
    let item = try #require(try await drive.list("again").first)
    #expect(item.name == "file.bin" && item.size == Int64(data.count))
    #expect(try await drive.read(item, range: 0..<Int64(data.count)) == data)
    #expect(server.connections.withLock { $0 } == 2)
  }
}

/// What a hostile server or network could send. Nothing of it may crash, hang or be used.
@Suite("SMB with damaged answers", .timeLimit(.minutes(1)))
struct SMBHostileTests {
  private static func damaged(_ seed: Data, rounds: Int = 300) -> [Data] {
    var generator = SystemRandomNumberGenerator()
    return (0..<rounds).map { round in
      var data = seed
      switch round % 3 {
      case 0: data = Data(data.prefix(Int.random(in: 0...data.count, using: &generator)))
      case 1: if !data.isEmpty { for _ in 0..<4 { data[Int.random(in: 0..<data.count, using: &generator)] = .random(in: .min ... .max, using: &generator) } }
      default: data = Data((0..<Int.random(in: 0...300, using: &generator)).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
      }
      return data
    }
  }

  @Test func parsersRefuseWhatDoesntFit() throws {
    var client = NTLMClient(user: "u", domain: "", password: "p", host: "nas")
    var time = SMBFields()
    time.u64(1)
    let info = NTLM.encode([(NTLM.Pair.computer, SMBText.utf16("NAS")), (NTLM.Pair.timestamp, time.data)])
    var challenge = SMBFields()
    challenge.bytes(NTLM.signature)
    challenge.u32(2)
    challenge.zeros(8)
    challenge.u32(NTLM.wanted | NTLM.targetInfo)
    challenge.zeros(16)
    challenge.u16(UInt16(info.count))
    challenge.u16(UInt16(info.count))
    challenge.u32(56)
    challenge.zeros(8)
    challenge.bytes(info)
    let first = try? client.authenticate(try NTLMChallenge(challenge.data))
    #expect(first != nil)
    for data in Self.damaged(challenge.data) {
      // Either it makes sense, or it's refused. It never reads outside what came.
      if let parsed = try? NTLMChallenge(data) { _ = try? client.authenticate(parsed) }
    }
    let token = DER.item(0xA1, DER.item(0x30, DER.item(0xA0, DER.item(0x0A, Data([1]))) + DER.item(0xA2, DER.item(0x04, challenge.data))))
    #expect(try SPNEGO.parse(token).token == challenge.data)
    for data in Self.damaged(token) { _ = try? SPNEGO.parse(data) }
    for data in Self.damaged(Data(count: 200)) {
      _ = try? SMBShare.entries(data)
      _ = try? SMBHeader(data)
      _ = try? NTLM.pairs(data)
    }
  }

  @Test func refusesLiesAboutLengths() throws {
    // Longer than what's there, a length of four bytes, and indefinite.
    for token in [Data([0xA1, 0x05, 0x30]), Data([0xA1, 0x84, 0, 0, 0, 1, 0]), Data([0xA1, 0x80, 0x30, 0x00, 0x00, 0x00])] {
      #expect(throws: SMBError.malformed) { try SPNEGO.parse(token) }
    }
    // Pairs without an end, and too many of them.
    #expect(throws: SMBError.malformed) { try NTLM.pairs(Data([1, 0, 2, 0, 65, 0])) }
    #expect(throws: SMBError.malformed) { try NTLM.pairs(Data(repeating: 0, count: 0) + Data((0..<70).flatMap { _ in [UInt8(1), 0, 0, 0] })) }
    // A listing whose next entry is the same one again, or whose name goes past the end.
    var entry = SMBFields()
    entry.u32(0)
    entry.zeros(56)
    entry.u32(1_000)
    entry.bytes(SMBText.utf16("a"))
    #expect(throws: SMBError.malformed) { try SMBShare.entries(entry.data) }
    var loop = entry.data
    loop.replaceSubrange(60..<64, with: Data([2, 0, 0, 0]))
    loop.replaceSubrange(0..<4, with: Data([0, 0, 0, 0]))
    #expect(try SMBShare.entries(loop).map(\.name) == ["a"])
    loop.replaceSubrange(0..<4, with: Data([8, 0, 0, 0]))
    #expect(throws: SMBError.malformed) { try SMBShare.entries(loop) }
  }

  /// The server's first answer, made by the test.
  private static func negotiate(_ answer: @escaping @Sendable (Data) -> Data) async -> (any Error)? {
    let link = SMBTestLink()
    Task.detached {
      guard let head = try? await link.toServer.read(exactly: 4) else { return }
      let length = Int(head[head.startIndex + 1]) << 16 | Int(head[head.startIndex + 2]) << 8 | Int(head[head.startIndex + 3])
      guard let request = try? await link.toServer.read(exactly: length) else { return }
      link.toClient.write(answer(request))
    }
    let connection = SMBConnection(link)
    defer { connection.close() }
    do {
      let target = try SMBTarget(CloudAccount(provider: .smb, name: "", values: [.host: "nas", .share: "M", .username: "u"]))
      try await connection.negotiate(target, guid: Data(count: 16))
      return nil
    } catch {
      return error
    }
  }

  private static func framed(_ message: Data) -> Data {
    Data([0, UInt8(message.count >> 16 & 0xFF), UInt8(message.count >> 8 & 0xFF), UInt8(message.count & 0xFF)]) + message
  }

  private static func answer(to request: Data, dialect: UInt16, body: (inout SMBFields) -> Void = { _ in }) -> Data {
    var message = SMBFields()
    message.bytes(SMBHeader.protocolID)
    message.u16(64)
    message.zeros(6)
    message.u16(0)
    message.u16(1)
    message.u32(SMBHeader.response)
    message.u32(0)
    message.bytes(request.subdata(in: 24..<32))
    message.zeros(32)
    message.u16(65)
    message.u16(1)
    message.u16(dialect)
    message.u16(0)
    message.zeros(16)
    message.u32(0)
    message.u32(65_536)
    message.u32(65_536)
    message.u32(65_536)
    message.zeros(16)
    message.u16(128)
    message.u16(0)
    message.u32(0)
    body(&message)
    return message.data
  }

  @Test func refusesStrangeServers() async {
    let smb1 = await Self.negotiate { _ in Self.framed(Data([0xFF, 0x53, 0x4D, 0x42]) + Data(count: 60)) }
    #expect(smb1 as? CloudError == .server(SMBWords.smb1))
    // An oversized frame, a frame of something else, an answer to nothing, and a dialect that was never offered.
    let oversized = await Self.negotiate { _ in Data([0, 0x7F, 0xFF, 0xFF]) }
    let strange = await Self.negotiate { _ in Data([1, 0, 0, 64]) + Data(count: 64) }
    let unasked = await Self.negotiate { request in
      var answer = Self.answer(to: request, dialect: 0x0210)
      answer[24] ^= 1
      return Self.framed(answer)
    }
    let wildcard = await Self.negotiate { Self.framed(Self.answer(to: $0, dialect: 0x02FF)) }
    // 3.1.1 without the hash it needs.
    let unhashed = await Self.negotiate { Self.framed(Self.answer(to: $0, dialect: 0x0311)) }
    let fine = await Self.negotiate { Self.framed(Self.answer(to: $0, dialect: 0x0210)) }
    #expect(oversized != nil && strange != nil && unasked != nil && unhashed != nil)
    #expect(wildcard as? SMBError == .malformed)
    #expect(fine == nil)
  }
}
