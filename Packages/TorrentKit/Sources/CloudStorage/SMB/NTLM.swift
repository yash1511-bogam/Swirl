#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation

/// MD4 (RFC 1320). Nothing but NTLM's password hash uses it, and CryptoKit doesn't have it.
enum MD4 {
  static func hash(_ message: Data) -> Data {
    var state: [UInt32] = [0x6745_2301, 0xEFCD_AB89, 0x98BA_DCFE, 0x1032_5476]
    var bytes = [UInt8](message)
    let bits = UInt64(message.count) &* 8
    bytes.append(0x80)
    while bytes.count % 64 != 56 { bytes.append(0) }
    for index in 0..<8 { bytes.append(UInt8(truncatingIfNeeded: bits >> (8 * UInt64(index)))) }
    func rotate(_ value: UInt32, _ shift: UInt32) -> UInt32 { value << shift | value >> (32 - shift) }
    let rounds: [(order: [Int], shifts: [UInt32], constant: UInt32)] = [
      (Array(0..<16), [3, 7, 11, 19], 0),
      ([0, 4, 8, 12, 1, 5, 9, 13, 2, 6, 10, 14, 3, 7, 11, 15], [3, 5, 9, 13], 0x5A82_7999),
      ([0, 8, 4, 12, 2, 10, 6, 14, 1, 9, 5, 13, 3, 11, 7, 15], [3, 9, 11, 15], 0x6ED9_EBA1),
    ]
    for chunk in stride(from: 0, to: bytes.count, by: 64) {
      let words = (0..<16).map { index in
        (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[chunk + 4 * index + $1]) << (8 * UInt32($1)) }
      }
      var (a, b, c, d) = (state[0], state[1], state[2], state[3])
      for (round, (order, shifts, constant)) in rounds.enumerated() {
        for step in 0..<16 {
          let mixed: UInt32 =
            switch round {
            case 0: (b & c) | (~b & d)
            case 1: (b & c) | (b & d) | (c & d)
            default: b ^ c ^ d
            }
          // The registers turn by one each step, so every step works on "a".
          let next = rotate(a &+ mixed &+ words[order[step]] &+ constant, shifts[step % 4])
          (a, b, c, d) = (d, next, b, c)
        }
      }
      state[0] &+= a
      state[1] &+= b
      state[2] &+= c
      state[3] &+= d
    }
    var output = Data(capacity: 16)
    for word in state { Swift.withUnsafeBytes(of: word.littleEndian) { output.append(contentsOf: $0) } }
    return output
  }
}

/// RC4, which NTLM uses to send the session key and to hide its checksums. Nothing else is encrypted with it.
struct RC4 {
  private var state = [UInt8](0...255)
  private var i: UInt8 = 0
  private var j: UInt8 = 0

  init(key: Data) {
    let key = [UInt8](key)
    var j: UInt8 = 0
    for index in 0..<256 {
      j = j &+ state[index] &+ key[index % max(key.count, 1)]
      state.swapAt(index, Int(j))
    }
  }

  mutating func process(_ data: Data) -> Data {
    var bytes = [UInt8](data)
    for index in bytes.indices {
      i &+= 1
      j &+= state[Int(i)]
      state.swapAt(Int(i), Int(j))
      bytes[index] ^= state[Int(state[Int(i)] &+ state[Int(j)])]
    }
    return Data(bytes)
  }
}

/// NTLMv2 (MS-NLMP), how SMB signs in where there's no Kerberos. LM and NTLMv1 are never sent: their answers can be
/// turned back into the password.
enum NTLM {
  static let signature = Data("NTLMSSP".utf8) + [0]

  static let unicode: UInt32 = 0x0000_0001
  static let requestTarget: UInt32 = 0x0000_0004
  static let sign: UInt32 = 0x0000_0010
  static let ntlm: UInt32 = 0x0000_0200
  static let anonymous: UInt32 = 0x0000_0800
  static let alwaysSign: UInt32 = 0x0000_8000
  static let extendedSecurity: UInt32 = 0x0008_0000
  static let targetInfo: UInt32 = 0x0080_0000
  static let version: UInt32 = 0x0200_0000
  static let bits128: UInt32 = 0x2000_0000
  static let keyExchange: UInt32 = 0x4000_0000
  static let bits56: UInt32 = 0x8000_0000
  /// What Swirl asks for. Without LM_KEY, and without anything that would only be needed for NTLMv1.
  static let wanted = unicode | requestTarget | sign | ntlm | alwaysSign | extendedSecurity | version | bits128 | keyExchange | bits56

  /// The pairs in the server's target information (MS-NLMP 2.2.2.1).
  enum Pair {
    static let end: UInt16 = 0, computer: UInt16 = 1, domain: UInt16 = 2, dnsComputer: UInt16 = 3, flags: UInt16 = 6, timestamp: UInt16 = 7
    static let targetName: UInt16 = 9, channelBindings: UInt16 = 10
  }

  static func hmacMD5(_ key: Data, _ data: Data) -> Data { Data(HMAC<Insecure.MD5>.authenticationCode(for: data, using: SymmetricKey(data: key))) }
  static func md5(_ data: Data) -> Data { Data(Insecure.MD5.hash(data: data)) }

  /// Upper case the way Windows does it, one character for one, so that the hash is the server's.
  static func upper(_ text: String) -> String {
    var scalars = String.UnicodeScalarView()
    for scalar in text.unicodeScalars {
      let mapped = scalar.properties.uppercaseMapping.unicodeScalars
      if mapped.count == 1, let first = mapped.first { scalars.append(first) } else { scalars.append(scalar) }
    }
    return String(scalars)
  }

  /// NTOWFv2 (MS-NLMP 3.3.2). The domain is used as it's written.
  static func ntowfv2(password: String, user: String, domain: String) -> Data {
    hmacMD5(MD4.hash(SMBText.utf16(password)), SMBText.utf16(upper(user) + domain))
  }

  /// The answers to the server's challenge, and the key that both sides now know.
  static func v2Response(key: Data, serverChallenge: Data, clientChallenge: Data, time: UInt64, targetInfo: Data)
    -> (nt: Data, lm: Data, sessionBaseKey: Data)
  {
    var blob = SMBFields(capacity: 32 + targetInfo.count)
    blob.bytes([1, 1, 0, 0, 0, 0, 0, 0])
    blob.u64(time)
    blob.bytes(clientChallenge)
    blob.zeros(4)
    blob.bytes(targetInfo)
    blob.zeros(4)
    let proof = hmacMD5(key, serverChallenge + blob.data)
    return (proof + blob.data, hmacMD5(key, serverChallenge + clientChallenge) + clientChallenge, hmacMD5(key, proof))
  }

  static func pairs(_ info: Data) throws -> [(id: UInt16, value: Data)] {
    var reader = SMBReader(info), result: [(id: UInt16, value: Data)] = []
    while true {
      guard result.count < 64 else { throw SMBError.malformed }
      let id = try reader.u16(), length = Int(try reader.u16())
      let value = try reader.data(length)
      if id == Pair.end { return result }
      result.append((id, value))
    }
  }

  static func encode(_ pairs: [(id: UInt16, value: Data)]) -> Data {
    var fields = SMBFields()
    for pair in pairs + [(Pair.end, Data())] {
      fields.u16(pair.id)
      fields.u16(UInt16(pair.value.count))
      fields.bytes(pair.value)
    }
    return fields.data
  }

  /// A signature of NTLM's own (MS-NLMP 3.4.4.2), which SPNEGO's MIC is.
  static func mac(_ message: Data, signingKey: Data, sealingKey: Data, sealing: Bool, sequence: UInt32 = 0) -> Data {
    var number = SMBFields()
    number.u32(sequence)
    var checksum = Data(hmacMD5(signingKey, number.data + message).prefix(8))
    if sealing {
      var stream = RC4(key: sealingKey)
      checksum = stream.process(checksum)
    }
    return Data([1, 0, 0, 0]) + checksum + number.data
  }

  /// SIGNKEY and SEALKEY with extended session security (MS-NLMP 3.4.5).
  static func keys(_ exported: Data, flags: UInt32, isClient: Bool) -> (signing: Data, sealing: Data) {
    let direction = isClient ? "client-to-server" : "server-to-client"
    let base = flags & bits128 != 0 ? exported : flags & bits56 != 0 ? exported.prefix(7) : exported.prefix(5)
    return (
      md5(exported + Data("session key to \(direction) signing key magic constant".utf8) + [0]),
      md5(Data(base) + Data("session key to \(direction) sealing key magic constant".utf8) + [0])
    )
  }
}

/// The server's challenge (MS-NLMP 2.2.1.2).
struct NTLMChallenge {
  let message: Data
  let flags: UInt32
  let serverChallenge: Data
  let info: [(id: UInt16, value: Data)]

  init(_ message: Data) throws {
    let reader = SMBReader(message)
    guard reader.count >= 48, reader.count <= 65_536, try reader.data(at: 0, count: 8) == NTLM.signature, try reader.u32(at: 8) == 2 else {
      throw SMBError.malformed
    }
    self.message = Data(message)
    flags = try reader.u32(at: 20)
    serverChallenge = try reader.data(at: 24, count: 8)
    if flags & NTLM.targetInfo != 0 {
      info = try NTLM.pairs(try reader.data(at: Int(try reader.u32(at: 44)), count: Int(try reader.u16(at: 40))))
    } else {
      info = []
    }
  }

  /// The server's clock, which the answer has to use when it's there.
  var timestamp: UInt64? {
    guard let value = info.first(where: { $0.id == NTLM.Pair.timestamp })?.value, value.count == 8 else { return nil }
    return try? SMBReader(value).u64(at: 0)
  }
}

/// Signs in with NTLMv2 as one user, or as nobody for a guest share.
struct NTLMClient {
  let user: String
  let domain: String
  let password: String
  let isAnonymous: Bool
  /// Who the answer is meant for, so that it can't be passed on to another server.
  let service: String
  let negotiate: Data
  private(set) var flags: UInt32 = 0
  /// The key of the session, once the answer is made. Nil for nobody.
  private(set) var exportedKey: Data?

  init(user: String, domain: String, password: String, isAnonymous: Bool = false, host: String) {
    self.user = isAnonymous ? "" : user
    self.domain = isAnonymous ? "" : domain
    self.password = isAnonymous ? "" : password
    self.isAnonymous = isAnonymous
    service = "cifs/" + host
    var message = SMBFields(capacity: 40)
    message.bytes(NTLM.signature)
    message.u32(1)
    message.u32(isAnonymous ? NTLM.wanted | NTLM.anonymous : NTLM.wanted)
    message.zeros(16)
    message.bytes([10, 0, 0, 0, 0, 0, 0, 15])
    negotiate = message.data
  }

  /// The answer to the server's challenge (MS-NLMP 2.2.1.3, 3.1.5.1.2).
  mutating func authenticate(
    _ challenge: NTLMChallenge, time: UInt64? = nil, clientChallenge: Data = SMBText.random(8), sessionKey: Data = SMBText.random(16)
  ) throws -> Data {
    flags = challenge.flags & (NTLM.wanted | NTLM.anonymous) | NTLM.unicode
    var lm = Data(count: 1), nt = Data(), encryptedKey = Data()
    if isAnonymous {
      flags &= ~NTLM.keyExchange
      flags |= NTLM.anonymous
    } else {
      // Without it, the keys for signing would be the weak ones of NTLMv1's time.
      guard flags & NTLM.extendedSecurity != 0 else { throw SMBError.malformed }
      flags &= ~NTLM.anonymous
      var pairs = challenge.info.filter { ![NTLM.Pair.flags, NTLM.Pair.targetName, NTLM.Pair.channelBindings].contains($0.id) }
      let stated = challenge.info.first { $0.id == NTLM.Pair.flags }.flatMap { try? SMBReader($0.value).u32(at: 0) } ?? 0
      var mark = SMBFields()
      // There's a MIC at the end, so nothing in between can be changed unnoticed.
      mark.u32(stated | 2)
      pairs.append((NTLM.Pair.flags, mark.data))
      pairs.append((NTLM.Pair.channelBindings, Data(count: 16)))
      pairs.append((NTLM.Pair.targetName, SMBText.utf16(service)))
      let key = NTLM.ntowfv2(password: password, user: user, domain: domain)
      let answer = NTLM.v2Response(
        key: key, serverChallenge: challenge.serverChallenge, clientChallenge: clientChallenge,
        time: time ?? challenge.timestamp ?? SMBText.time(.now), targetInfo: NTLM.encode(pairs))
      nt = answer.nt
      // With the server's clock there, LMv2 isn't sent at all.
      lm = challenge.timestamp == nil ? answer.lm : Data(count: 24)
      if flags & NTLM.keyExchange != 0 {
        var stream = RC4(key: answer.sessionBaseKey)
        encryptedKey = stream.process(sessionKey)
        exportedKey = sessionKey
      } else {
        exportedKey = answer.sessionBaseKey
      }
    }
    let domainName = SMBText.utf16(domain), userName = SMBText.utf16(user)
    // Every length is a 16-bit field, so nothing may be larger than the whole.
    guard 88 + lm.count + nt.count + domainName.count + userName.count + encryptedKey.count <= 65_535 else { throw SMBError.malformed }
    var message = SMBFields(capacity: 88 + lm.count + nt.count + domainName.count + userName.count + 16)
    message.bytes(NTLM.signature)
    message.u32(3)
    var offset = 88
    for field in [lm, nt, domainName, userName, Data(), encryptedKey] {
      message.u16(UInt16(field.count))
      message.u16(UInt16(field.count))
      message.u32(UInt32(offset))
      offset += field.count
    }
    message.u32(flags)
    message.bytes([10, 0, 0, 0, 0, 0, 0, 15])
    message.zeros(16)
    for field in [lm, nt, domainName, userName, encryptedKey] { message.bytes(field) }
    guard message.count <= 65_535 else { throw SMBError.malformed }
    var data = message.data
    if let exportedKey {
      data.replaceSubrange(72..<88, with: NTLM.hmacMD5(exportedKey, negotiate + challenge.message + data))
    }
    return data
  }

  /// SPNEGO's MIC over the mechanisms that were offered, so they can't have been changed on the way (RFC 4178).
  func mic(_ mechanisms: Data) -> Data? {
    guard let exportedKey else { return nil }
    let keys = NTLM.keys(exportedKey, flags: flags, isClient: true)
    return NTLM.mac(mechanisms, signingKey: keys.signing, sealingKey: keys.sealing, sealing: flags & NTLM.keyExchange != 0)
  }

  /// Whether the server's MIC is the one only it could have made.
  func isServerMIC(_ mic: Data, _ mechanisms: Data) -> Bool {
    guard let exportedKey else { return false }
    let keys = NTLM.keys(exportedKey, flags: flags, isClient: false)
    return SMBSigner.same(NTLM.mac(mechanisms, signingKey: keys.signing, sealingKey: keys.sealing, sealing: flags & NTLM.keyExchange != 0), mic)
  }
}

/// The little of SPNEGO (RFC 4178) that NTLM needs, in DER.
enum SPNEGO {
  static let ntlmOID = Data([0x06, 0x0A, 0x2B, 0x06, 0x01, 0x04, 0x01, 0x82, 0x37, 0x02, 0x02, 0x0A])
  static let spnegoOID = Data([0x06, 0x06, 0x2B, 0x06, 0x01, 0x05, 0x05, 0x02])
  /// The only mechanism on offer. Its MIC at the end covers this list.
  static let mechanisms = DER.item(0x30, ntlmOID)

  static func initial(_ token: Data) -> Data {
    let fields = DER.item(0xA0, mechanisms) + DER.item(0xA2, DER.item(0x04, token))
    return DER.item(0x60, spnegoOID + DER.item(0xA0, DER.item(0x30, fields)))
  }

  static func response(_ token: Data, mic: Data?) -> Data {
    var fields = DER.item(0xA2, DER.item(0x04, token))
    if let mic { fields += DER.item(0xA3, DER.item(0x04, mic)) }
    return DER.item(0xA1, DER.item(0x30, fields))
  }

  struct Answer: Equatable {
    /// 0 when it's complete, 1 while more is to come, 2 for no.
    var state: UInt8?
    var token: Data?
    var mic: Data?
  }

  /// The server's answer. Some servers send NTLM without SPNEGO around it.
  static func parse(_ data: Data) throws -> Answer {
    guard !data.starts(with: NTLM.signature) else { return Answer(state: nil, token: Data(data)) }
    var outer = DERReader(data)
    let response = try outer.next(0xA1)
    var sequence = DERReader(response)
    var fields = DERReader(try sequence.next(0x30))
    var answer = Answer()
    while !fields.isAtEnd {
      let (tag, content) = try fields.next()
      var value = DERReader(content)
      switch tag {
      case 0xA0:
        let state = try value.next(0x0A)
        guard state.count == 1 else { throw SMBError.malformed }
        answer.state = state[state.startIndex]
      case 0xA2: answer.token = try value.next(0x04)
      case 0xA3: answer.mic = try value.next(0x04)
      default: continue
      }
    }
    return answer
  }
}

/// Reads DER with definite lengths of up to three bytes, which is more than any token here may have.
struct DERReader {
  private let bytes: [UInt8]
  private var index = 0

  init(_ data: Data) { bytes = [UInt8](data) }

  var isAtEnd: Bool { index >= bytes.count }

  mutating func next() throws -> (tag: UInt8, content: Data) {
    guard index + 2 <= bytes.count else { throw SMBError.malformed }
    let tag = bytes[index], first = bytes[index + 1]
    // Tags of more than one byte aren't used here.
    guard tag & 0x1F != 0x1F else { throw SMBError.malformed }
    index += 2
    var length = Int(first)
    if first & 0x80 != 0 {
      let count = Int(first & 0x7F)
      guard (1...3).contains(count), index + count <= bytes.count else { throw SMBError.malformed }
      length = bytes[index..<index + count].reduce(0) { $0 << 8 | Int($1) }
      index += count
    }
    guard length <= bytes.count - index else { throw SMBError.malformed }
    defer { index += length }
    return (tag, Data(bytes[index..<index + length]))
  }

  mutating func next(_ expected: UInt8) throws -> Data {
    let (tag, content) = try next()
    guard tag == expected else { throw SMBError.malformed }
    return content
  }
}
