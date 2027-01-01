import Crypto
import Foundation

@testable import ServerWeb

/// The entrances of Swirl Server's web page for the attack tests: passkeys and the page's socket. Server/ServerFuzz links this
/// file, and FuzzRegressionTests replays what once broke one of them, so both run the same code.
///
/// Each takes any bytes. What it can't read is refused, which is fine. What it reads has to hold together, and a thrown
/// `Violation` says where it doesn't: that's a finding, like a crash. It must not depend on anything outside this folder besides
/// the server.
enum ServerWebFuzz {
  typealias Parser = (name: String, maxLength: Int, seeds: @Sendable () -> [Data], run: @Sendable (Data) throws -> Void)

  struct Violation: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
  }

  static let parsers: [Parser] = [
    ("passkey-cbor", 1 << 14, { cborSeeds }, { try cbor($0) }),
    ("passkey-authenticator-data", 1 << 16, { authenticatorSeeds }, { try authenticatorData($0) }),
    ("passkey-client-data", 1 << 15, { clientDataSeeds }, { try clientData($0) }),
    ("passkey-ceremony", 1 << 16, { ceremonySeeds }, { try ceremony($0) }),
    ("web-socket", 1 << 16, { socketSeeds }, { try socket($0) }),
  ]

  /// The server, its challenges and its web device, as the page has them.
  static let party = WebAuthn.Party(id: "nas.local", origin: "https://nas.local:7444")
  static let makeChallenge = Data((1...32).map { UInt8($0) })
  static let signInChallenge = Data((1...32).map { UInt8(100 + $0) })
  static let user = Data("web-device-7f3a".utf8)
  static let now = Date(timeIntervalSince1970: 1_767_225_600)

  // MARK: CBOR

  /// CBOR from strangers (RFC 8949), as passkeys bring it: what's read is at most 16 levels deep and reads the same once written
  /// in CBOR's shortest form, which is never longer; and the first value of several ends where the reader says, as the key and
  /// the extensions in authenticator data do.
  static func cbor(_ input: Data) throws {
    let bytes = [UInt8](input)
    if let value = try? WebAuthn.CBORReader.read(input) {
      guard depth(value) <= WebAuthn.CBORReader.maximumDepth else { throw Violation("a value \(depth(value)) levels deep was read") }
      let written = encode(value)
      guard written.count <= bytes.count else { throw Violation("\(bytes.count) bytes of CBOR take \(written.count) in the shortest form") }
      guard (try? WebAuthn.CBORReader.read(Data(written))) == value else { throw Violation("a value doesn't read back once written") }
    }
    var reader = WebAuthn.CBORReader(bytes)
    if (try? reader.value()) != nil {
      let end = reader.position
      guard end > 0, end <= bytes.count, (try? WebAuthn.CBORReader.read(Data(bytes[..<end]))) != nil else {
        throw Violation("the first value ended at \(end) of \(bytes.count) bytes, and doesn't read there alone")
      }
    }
  }

  /// How deep a value goes, counting itself.
  static func depth(_ value: WebAuthn.CBOR) -> Int {
    switch value {
    case .array(let items): 1 + (items.map(depth).max() ?? 0)
    case .map(let members): 1 + (members.values.map(depth).max() ?? 0)
    default: 1
    }
  }

  /// CBOR's shortest form, with a map's members in any order.
  static func encode(_ value: WebAuthn.CBOR) -> [UInt8] {
    switch value {
    case .unsigned(let number): head(0, number)
    case .negative(let number): head(1, number)
    case .bytes(let data): head(2, UInt64(data.count)) + data
    case .text(let text): head(3, UInt64(text.utf8.count)) + Array(text.utf8)
    case .array(let items): head(4, UInt64(items.count)) + items.flatMap { encode($0) }
    case .map(let members): head(5, UInt64(members.count)) + members.flatMap { encode(key: $0.key) + encode($0.value) }
    case .boolean(let flag): [flag ? 0xF5 : 0xF4]
    case .null: [0xF6]
    }
  }

  static func encode(key: WebAuthn.CBOR.Key) -> [UInt8] {
    switch key {
    case .unsigned(let number): head(0, number)
    case .negative(let number): head(1, number)
    case .text(let text): head(3, UInt64(text.utf8.count)) + Array(text.utf8)
    }
  }

  static func head(_ major: UInt8, _ number: UInt64) -> [UInt8] {
    let kind = major << 5
    func big(_ count: Int) -> [UInt8] { (0..<count).reversed().map { UInt8(truncatingIfNeeded: number >> UInt64(8 * $0)) } }
    if number < 24 { return [kind | UInt8(number)] }
    if number <= 0xFF { return [kind | 24, UInt8(number)] }
    if number <= 0xFFFF { return [kind | 25] + big(2) }
    if number <= 0xFFFF_FFFF { return [kind | 26] + big(4) }
    return [kind | 27] + big(8)
  }

  // MARK: Authenticator data

  /// Authenticator data (WebAuthn §6.1): what's read has its fixed part as it came, a new passkey only with its flag, with an id of
  /// 1 to 1023 bytes and a key that's exactly the CBOR its bytes are, and it's only taken for the name it was made for, with the
  /// person present and verified.
  static func authenticatorData(_ input: Data) throws {
    guard let data = try? WebAuthn.AuthenticatorData(input) else { return }
    let bytes = [UInt8](input)
    let counter = bytes.count >= 37 ? bytes[33..<37].reduce(UInt32(0), { $0 << 8 | UInt32($1) }) : 0
    guard (37...WebAuthn.AuthenticatorData.maximumSize).contains(bytes.count), data.rpIDHash == Data(bytes[0..<32]), data.flags.rawValue == bytes[32],
      data.signCount == counter
    else { throw Violation("authenticator data of \(bytes.count) bytes was read as something else") }
    guard data.flags.contains(.backupEligible) || !data.flags.contains(.backedUp) else { throw Violation("a passkey that may not be backed up is") }
    if let credential = data.credential {
      guard data.flags.contains(.attestedCredential), (1...WebAuthn.AuthenticatorData.maximumCredentialID).contains(credential.id.count) else {
        throw Violation("a new passkey with an id of \(credential.id.count) bytes was read")
      }
      guard (try? WebAuthn.CBORReader.read(credential.publicKey)) == credential.key else { throw Violation("a passkey's key isn't the bytes kept for it") }
      _ = try? WebAuthn.COSEKey(credential.key)
    } else if data.flags.contains(.attestedCredential) {
      throw Violation("the flag of a new passkey was read without one")
    }
    if (try? data.check(party)) != nil {
      guard data.rpIDHash == Data(SHA256.hash(data: Data(party.id.utf8))), data.flags.contains(.userPresent), data.flags.contains(.userVerified) else {
        throw Violation("authenticator data was taken for another name, or without the person")
      }
    }
  }

  // MARK: Client data

  /// Client data (WebAuthn §5.8.1) as a browser sends it with a sign-in: what's taken is JSON that names this ceremony, this
  /// challenge and this page, as Foundation's reader of JSON sees it too wherever that reads it.
  static func clientData(_ input: Data) throws {
    do {
      try WebAuthn.ClientData.check(input, type: "webauthn.get", challenge: signInChallenge, origin: party.origin)
    } catch {
      return
    }
    // Foundation may refuse what this reader takes, such as numbers it can't hold, but it never reads other strings.
    guard let object = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any] else { return }
    guard object["type"] as? String == "webauthn.get", object["challenge"] as? String == Base64URL.encode(signInChallenge),
      object["origin"] as? String == party.origin
    else { throw Violation("client data was taken that names another ceremony, challenge or page") }
    if let crossOrigin = object["crossOrigin"] as? Bool, crossOrigin { throw Violation("client data from a frame of another site was taken") }
  }

  // MARK: Ceremonies

  /// Making a passkey or signing in with one, as the browser's calls bring them, the first byte says which. A new passkey that's
  /// taken keeps to its limits and is read again at every sign-in. A sign-in is only taken with a signature that the passkey's
  /// key made over exactly what was signed, for this name and person, with a counter that went up.
  static func ceremony(_ input: Data) throws {
    var bytes = FuzzBytes(input)
    if bytes.byte() & 1 == 0 {
      let client = bytes.chunk(), transports = String(decoding: bytes.chunk(), as: UTF8.self).split(separator: ",").map(String.init)
      let object = bytes.rest()
      guard
        let passkey = try? WebAuthn.register(
          clientDataJSON: client, attestationObject: object, transports: transports, challenge: makeChallenge, party: party, now: now)
      else { return }
      guard object.count <= WebAuthn.maximumAttestationObject, (1...WebAuthn.AuthenticatorData.maximumCredentialID).contains(passkey.id.count),
        WebAuthn.algorithms.contains(passkey.algorithm), passkey.created == now
      else { throw Violation("a passkey was kept with an id of \(passkey.id.count) bytes and algorithm \(passkey.algorithm)") }
      guard let key = try? WebAuthn.COSEKey(passkey.publicKey), key.algorithm == passkey.algorithm else {
        throw Violation("a passkey was kept whose key doesn't read again")
      }
      let isHint = { (word: String) in
        (1...32).contains(word.utf8.count) && word.utf8.allSatisfy { (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x2D }
      }
      guard passkey.transports.count <= 8, Set(passkey.transports).count == passkey.transports.count, passkey.transports.allSatisfy(isHint) else {
        throw Violation("a passkey was kept with the hints \(passkey.transports.prefix(9))")
      }
    } else {
      let client = bytes.chunk(), signed = bytes.chunk(), signature = bytes.chunk()
      let handle: Data? =
        switch bytes.byte() % 3 {
        case 0: user
        case 1: nil
        default: bytes.chunk()
        }
      let stored = UInt32(bytes.byte())
      guard var passkey = Signer.passkey else { return }
      passkey.signCount = stored
      guard
        let count = try? WebAuthn.signIn(
          clientDataJSON: client, authenticatorData: signed, signature: signature, userHandle: handle, expectedUser: user, challenge: signInChallenge,
          party: party, passkey: passkey)
      else { return }
      guard Signer.isValid(signature, for: signed + Data(SHA256.hash(data: client))) else {
        throw Violation("a sign-in was taken whose signature the passkey's key never made")
      }
      guard let data = try? WebAuthn.AuthenticatorData(signed), data.credential == nil, data.flags.contains(.userPresent), data.flags.contains(.userVerified),
        data.rpIDHash == Data(SHA256.hash(data: Data(party.id.utf8)))
      else { throw Violation("a sign-in was taken for another name, without the person, or with a new passkey") }
      guard count == data.signCount, (count == 0 && stored == 0) || count > stored else { throw Violation("the counter \(count) was taken after \(stored)") }
      if let handle, handle != user { throw Violation("a sign-in was taken for another web device") }
    }
  }

  /// The authenticator of these entrances: a P-256 key of this process's own, kept as its bytes, which no input can know.
  enum Signer {
    static let secret = P256.Signing.PrivateKey().rawRepresentation
    static var key: P256.Signing.PrivateKey? { try? P256.Signing.PrivateKey(rawRepresentation: secret) }
    static let id = Data((0..<32).map { UInt8(0xA0 ^ $0) })

    /// Its public key as a COSE key, as CTAP2 authenticators write it.
    static var coseKey: Data? {
      guard let raw = key?.publicKey.rawRepresentation, raw.count == 64 else { return nil }
      let members: [WebAuthn.CBOR.Key: WebAuthn.CBOR] = [
        .unsigned(1): .unsigned(2), .unsigned(3): .negative(6), .negative(0): .unsigned(1), .negative(1): .bytes(Data(raw.prefix(32))),
        .negative(2): .bytes(Data(raw.suffix(32))),
      ]
      return Data(ServerWebFuzz.encode(.map(members)))
    }

    /// The passkey the server keeps for it.
    static var passkey: WebAuthn.Passkey? {
      coseKey.map { WebAuthn.Passkey(id: id, publicKey: $0, algorithm: -7, signCount: 0, transports: ["internal"], created: ServerWebFuzz.now) }
    }

    static func sign(_ message: Data) -> Data { (try? key?.signature(for: message))?.derRepresentation ?? Data() }

    static func isValid(_ signature: Data, for message: Data) -> Bool {
      guard let key, let parsed = try? P256.Signing.ECDSASignature(derRepresentation: signature) else { return false }
      return key.publicKey.isValidSignature(parsed, for: message)
    }
  }

  // MARK: The page's socket

  /// What a browser sends on the page's socket, in reads of the sizes the first byte says, through a reader with a small limit,
  /// and the upgrade that opens it, from header lines in the input. Every text message is UTF-8 and within the limit, a ping is
  /// short, a close has a code that may be sent, nothing comes after a close or a binary message, and the reader keeps no more
  /// than one frame and one read. The server's own frames, masked as a browser's are, read back as they were sent.
  static func socket(_ input: Data) throws {
    guard let setup = input.first else { return }
    let limit = 125 + Int(setup) * 32, step = 1 + Int(setup % 13) * 11
    var reader = WebSocketReader(limit: limit)
    var events: [WebSocketReader.Event] = []
    let bytes = [UInt8](input.dropFirst())
    for start in stride(from: 0, to: bytes.count, by: step) {
      let part = Data(bytes[start..<min(start + step, bytes.count)])
      do {
        try reader.append(part)
        while let event = try reader.next() { events.append(event) }
      } catch {
        break
      }
      guard reader.buffered <= limit + 14 + part.count else { throw Violation("the reader keeps \(reader.buffered) bytes with a limit of \(limit)") }
    }
    for (index, event) in events.enumerated() {
      switch event {
      case .text(let text):
        guard text.count <= limit, String(validatingUTF8Bytes: [UInt8](text)) != nil else { throw Violation("a text of \(text.count) bytes came") }
      case .ping(let payload): guard payload.count <= 125 else { throw Violation("a ping of \(payload.count) bytes came") }
      case .close(let code, let reason):
        guard code.map(WebSocketReader.isValid) ?? true, reason.utf8.count <= 123, index == events.count - 1 else {
          throw Violation("a close with \(code.map(String.init) ?? "no code") wasn't the end")
        }
      case .binary: guard index == events.count - 1 else { throw Violation("something came after a binary message") }
      case .pong: break
      }
    }
    try echo(input, limit: limit)
    try upgrade(input, method: setup & 1 == 0 ? "GET" : "POST")
  }

  /// The server's frames, masked the way a browser sends them, read back as they were sent.
  private static func echo(_ input: Data, limit: Int) throws {
    let text = Data(String(decoding: input.prefix(limit), as: UTF8.self).utf8)
    let reason = String(decoding: input.prefix(200), as: UTF8.self)
    let ping = Data(input.prefix(125))
    let key: [UInt8] = [0x37, 0xFA, 0x21, 0x3D]
    let frames = [WebSocket.frame(.text, text), WebSocket.frame(.ping, ping), WebSocket.close(.normal, reason: reason)]
    var reader = WebSocketReader(limit: max(limit, text.count))
    var events: [WebSocketReader.Event] = []
    do {
      try reader.append(frames.map { masked($0, key: key) }.reduce(Data(), +))
      while let event = try reader.next() { events.append(event) }
    } catch {
      throw Violation("the server's own frames don't read: \(error)")
    }
    guard events.count == 3, events[0] == .text(text), events[1] == .ping(ping), case .close(let code, let said) = events[2], code == 1000,
      reason.utf8.starts(with: said.utf8), said.utf8.count <= 123
    else { throw Violation("the server's frames read back as \(events.count) other events") }
  }

  /// A frame of the server's with a mask, as a browser's has one.
  static func masked(_ frame: Data, key: [UInt8]) -> Data {
    var bytes = [UInt8](frame)
    guard bytes.count >= 2 else { return frame }
    let short = Int(bytes[1] & 0x7F)
    let head = short == 126 ? 4 : short == 127 ? 10 : 2
    bytes[1] |= 0x80
    let payload = bytes[head...].enumerated().map { $0.element ^ key[$0.offset % 4] }
    return Data(Array(bytes[..<head]) + key + payload)
  }

  /// The upgrade that opens the socket, from the input's lines that look like headers: taken only as a GET with a key of 16
  /// bytes, version 13 and the page's protocol, and answered with that key's accept value.
  private static func upgrade(_ input: Data, method: String) throws {
    var headers: [String: String] = [:]
    for line in String(decoding: input.dropFirst(), as: UTF8.self).components(separatedBy: "\r\n").prefix(32) {
      guard let colon = line.firstIndex(of: ":") else { continue }
      headers[line[..<colon].lowercased()] = String(line[line.index(after: colon)...]).trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
    }
    guard let accept = try? WebSocket.accept(method: method, headers: headers) else { return }
    guard method == "GET", let key = headers["sec-websocket-key"]?.trimmingCharacters(in: .whitespaces), Data(base64Encoded: key)?.count == 16,
      accept == WebSocket.acceptValue(key), Data(base64Encoded: accept)?.count == 20,
      headers["sec-websocket-version"]?.trimmingCharacters(in: .whitespaces) == "13"
    else { throw Violation("an upgrade was taken that isn't the page's") }
  }

  // MARK: Seeds

  static var cborSeeds: [Data] {
    let key = Signer.coseKey ?? Data([0xA0])
    let nested: WebAuthn.CBOR = .array([.unsigned(1), .negative(99), .text("é"), .bytes(Data([1, 2, 3])), .boolean(true), .null, .map([.text("a"): .boolean(false)])])
    return [
      key, Data(encode(nested)), Data([0x18, 0x05]), Data([0x1B] + [UInt8](repeating: 0xFF, count: 8)), Data([0xA2, 0x01, 0x00, 0x01, 0x01]),
      Data([UInt8](repeating: 0x81, count: 15) + [0x80]), Data([UInt8](repeating: 0x81, count: 17) + [0x80]), key + Data([0xA1, 0x61, 0x78, 0x02]),
      Data([0x5F, 0x40, 0xFF]), Data([0xC0, 0x00]), Data([0x62, 0xC3, 0x28]),
    ]
  }

  static func authenticatorData(
    flags: UInt8, signCount: UInt32 = 0, rpID: String = ServerWebFuzz.party.id, credential: Data? = nil, extensions: Data? = nil
  ) -> Data {
    var bytes = Data(SHA256.hash(data: Data(rpID.utf8)))
    bytes.append(flags)
    bytes.append(contentsOf: (0..<4).reversed().map { UInt8(truncatingIfNeeded: signCount >> UInt32(8 * $0)) })
    if let credential { bytes.append(credential) }
    if let extensions { bytes.append(extensions) }
    return bytes
  }

  /// An AAGUID of zeros, as with attestation "none", the id's length, the id and the key.
  static func credentialData(id: Data = ServerWebFuzz.Signer.id, key: Data? = ServerWebFuzz.Signer.coseKey) -> Data {
    Data(count: 16) + Data([UInt8(id.count >> 8), UInt8(id.count & 0xFF)]) + id + (key ?? Data([0xA0]))
  }

  static var authenticatorSeeds: [Data] {
    let extensions = Data(encode(.map([.text("credProtect"): .unsigned(2)])))
    return [
      authenticatorData(flags: 0x45, credential: credentialData()), authenticatorData(flags: 0x05, signCount: 7),
      authenticatorData(flags: 0xDD, signCount: 0x0102_0304, credential: credentialData(id: Data(repeating: 1, count: 1023)), extensions: extensions),
      authenticatorData(flags: 0x15), authenticatorData(flags: 0x45, rpID: "other.example", credential: credentialData()),
      authenticatorData(flags: 0x45, credential: credentialData(id: Data()), extensions: Data([0x80])), Data(repeating: 0x05, count: 36),
    ]
  }

  static func clientData(_ type: String, challenge: Data, more: String = "") -> Data {
    Data(#"{"type":"\#(type)","challenge":"\#(Base64URL.encode(challenge))","origin":"\#(party.origin)"\#(more)}"#.utf8)
  }

  static var clientDataSeeds: [Data] {
    [
      clientData("webauthn.get", challenge: signInChallenge), clientData("webauthn.get", challenge: signInChallenge, more: #","crossOrigin":false,"x":[1,-0.5e+10,{}]"#),
      clientData("webauthn.get", challenge: signInChallenge, more: #","tokenBinding":{"status":"supported"},"other":"\u00e9\ud83d\ude00""#),
      clientData("webauthn.create", challenge: makeChallenge), clientData("webauthn.get", challenge: signInChallenge, more: #","type":"webauthn.get""#),
      Data(("{\"x\":" + String(repeating: "[", count: 20) + String(repeating: "]", count: 20) + "}").utf8),
    ]
  }

  static var ceremonySeeds: [Data] {
    let made = authenticatorData(flags: 0x45, credential: credentialData())
    let object = Data(encode(.map([.text("fmt"): .text("none"), .text("attStmt"): .map([:]), .text("authData"): .bytes(made)])))
    let register = Data([0]) + FuzzBytes.chunk(clientData("webauthn.create", challenge: makeChallenge)) + FuzzBytes.chunk(Data("internal,hybrid,USB,internal".utf8))
    let client = clientData("webauthn.get", challenge: signInChallenge)
    let signed = authenticatorData(flags: 0x05, signCount: 9)
    let signature = Signer.sign(signed + Data(SHA256.hash(data: client)))
    let signIn = Data([1]) + FuzzBytes.chunk(client) + FuzzBytes.chunk(signed) + FuzzBytes.chunk(signature)
    return [register + object, signIn + Data([0, 3]), signIn + Data([1, 9]), signIn + Data([2]) + FuzzBytes.chunk(Data("someone".utf8)) + Data([0])]
  }

  static var socketSeeds: [Data] {
    let key: [UInt8] = [0x11, 0x22, 0x33, 0x44]
    func browser(_ opcode: WebSocket.Opcode, _ payload: Data, final: Bool = true) -> Data {
      var frame = masked(WebSocket.frame(opcode, payload), key: key)
      if !final { frame[frame.startIndex] &= 0x7F }
      return frame
    }
    let call = Data(#"{"id":1,"method":"torrent.list"}"#.utf8)
    let upgrade = "GET /socket HTTP/1.1\r\nUpgrade: websocket\r\nConnection: keep-alive, Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
      + "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Protocol: swirl-web.1\r\n\r\n"
    return [
      Data([4]) + browser(.text, call) + browser(.ping, Data("hi".utf8)) + browser(.pong, Data()) + WebSocket.close(.goingAway, reason: "bye"),
      Data([2]) + browser(.text, Data("{\"a\":".utf8), final: false) + browser(.continuation, Data("1}".utf8)) + browser(.close, Data([0x03, 0xE8])),
      Data([0]) + browser(.binary, Data([1, 2, 3])) + browser(.text, call), Data([200]) + browser(.text, Data(repeating: 0x61, count: 300)),
      Data([1]) + Data([0x81, 0xFF, 0, 0, 0, 0, 0, 0, 0x01, 0]), Data([6]) + Data(upgrade.utf8),
    ]
  }
}
