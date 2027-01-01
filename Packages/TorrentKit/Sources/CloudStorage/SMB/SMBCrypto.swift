#if os(Android) || os(Linux)
import Crypto
import CryptoExtras
#else
import CommonCrypto
import CryptoKit
#endif
import Foundation

/// AES in CBC mode with a zero IV, over whole blocks, which CryptoKit doesn't offer. Its last block is a CBC-MAC, which
/// CMAC and CCM are made of.
enum AESCBC {
  #if os(Android) || os(Linux)
  static func cbc(_ key: Data, _ data: Data) throws -> Data {
    guard data.count.isMultiple(of: 16) else { throw SMBError.malformed }
    if data.isEmpty { return Data() }
    return try AES._CBC.encrypt(data, using: SymmetricKey(data: key), iv: AES._CBC.IV(ivBytes: [UInt8](repeating: 0, count: 16)), noPadding: true)
  }
  #else
  static func cbc(_ key: Data, _ data: Data) throws -> Data {
    guard data.count.isMultiple(of: 16), key.count == 16 || key.count == 32 else { throw SMBError.malformed }
    if data.isEmpty { return Data() }
    var output = Data(count: data.count)
    var moved = 0
    let iv = Data(count: 16)
    let status = output.withUnsafeMutableBytes { output in
      data.withUnsafeBytes { input in
        key.withUnsafeBytes { key in
          iv.withUnsafeBytes { iv in
            CCCrypt(
              CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(0), key.baseAddress, key.count, iv.baseAddress, input.baseAddress,
              input.count, output.baseAddress, output.count, &moved)
          }
        }
      }
    }
    guard status == kCCSuccess, moved == data.count else { throw SMBError.malformed }
    return output
  }
  #endif

  /// One block, encrypted.
  static func encrypt(_ key: Data, _ block: Data) throws -> Data { try cbc(key, block) }
}

/// AES-CMAC (RFC 4493), which signs SMB 3.0 and 3.0.2.
enum AESCMAC {
  static func tag(_ key: Data, _ message: Data) throws -> Data {
    let first = double(try AESCBC.encrypt(key, Data(count: 16)))
    let isWhole = !message.isEmpty && message.count.isMultiple(of: 16)
    let lastStart = isWhole ? message.count - 16 : message.count / 16 * 16
    var last = [UInt8](message.dropFirst(lastStart))
    if !isWhole {
      last.append(0x80)
      while last.count < 16 { last.append(0) }
    }
    let subkey = isWhole ? first : double(first)
    for index in 0..<16 { last[index] ^= subkey[index] }
    var input = Data(capacity: lastStart + 16)
    input.append(message.prefix(lastStart))
    input.append(contentsOf: last)
    return Data(try AESCBC.cbc(key, input).suffix(16))
  }

  /// Multiplies by x in GF(2^128).
  static func double(_ block: Data) -> Data {
    var bytes = [UInt8](block)
    let carry = bytes[0] & 0x80 != 0
    for index in 0..<15 { bytes[index] = bytes[index] << 1 | bytes[index + 1] >> 7 }
    bytes[15] <<= 1
    if carry { bytes[15] ^= 0x87 }
    return Data(bytes)
  }
}

/// AES-CCM (RFC 3610, NIST SP 800-38C), which encrypts SMB 3.0 and 3.0.2, and SMB 3.1.1 where the server prefers it.
enum AESCCM {
  static func seal(_ key: Data, nonce: Data, _ plaintext: Data, aad: Data, tagSize: Int = 16) throws -> (ciphertext: Data, tag: Data) {
    let stream = AESCounter(key: key, counter: counter(nonce))
    let mask = try stream.apply(Data(count: 16))
    let ciphertext = try stream.apply(plaintext)
    let tag = try mac(key, nonce: nonce, plaintext, aad: aad, tagSize: tagSize)
    return (ciphertext, Data(zip(tag, mask).prefix(tagSize).map { $0 ^ $1 }))
  }

  static func open(_ key: Data, nonce: Data, _ ciphertext: Data, tag: Data, aad: Data) throws -> Data {
    let stream = AESCounter(key: key, counter: counter(nonce))
    let mask = try stream.apply(Data(count: 16))
    let plaintext = try stream.apply(ciphertext)
    let expected = Data(zip(try mac(key, nonce: nonce, plaintext, aad: aad, tagSize: tag.count), mask).prefix(tag.count).map { $0 ^ $1 })
    guard SMBSigner.same(expected, tag) else { throw SMBError.malformed }
    return plaintext
  }

  /// The first counter block, whose key stream hides the tag. The data starts with the next one.
  private static func counter(_ nonce: Data) -> Data {
    var block = Data([UInt8(14 - nonce.count)])
    block.append(nonce)
    block.append(Data(count: 15 - nonce.count))
    return block
  }

  private static func mac(_ key: Data, nonce: Data, _ plaintext: Data, aad: Data, tagSize: Int) throws -> Data {
    let lengthSize = 15 - nonce.count
    guard (7...13).contains(nonce.count), aad.count < 0xFF00, tagSize >= 4, tagSize <= 16, tagSize.isMultiple(of: 2) else { throw SMBError.malformed }
    // Shifts bind more tightly than division in Swift.
    var input = Data([UInt8((aad.isEmpty ? 0 : 0x40) | (((tagSize - 2) / 2) << 3) | (lengthSize - 1))])
    input.append(nonce)
    for index in (0..<lengthSize).reversed() { input.append(UInt8(truncatingIfNeeded: UInt64(plaintext.count) >> (8 * UInt64(index)))) }
    if !aad.isEmpty {
      input.append(contentsOf: [UInt8(aad.count >> 8), UInt8(aad.count & 0xFF)])
      input.append(aad)
      input.append(Data(count: (16 - input.count % 16) % 16))
    }
    input.append(plaintext)
    input.append(Data(count: (16 - input.count % 16) % 16))
    return Data(try AESCBC.cbc(key, input).suffix(16))
  }
}

/// The keys of a session, made from the one that signing in agreed on (MS-SMB2 3.1.4.2).
enum SMBKeys {
  /// SP 800-108 in counter mode with HMAC-SHA256. The label ends with a zero, then comes the separating zero.
  static func derive(_ key: Data, label: String, context: Data, bits: Int = 128) -> Data {
    var input = Data([0, 0, 0, 1])
    input.append(Data(label.utf8))
    input.append(contentsOf: [0, 0])
    input.append(context)
    input.append(contentsOf: [UInt8(truncatingIfNeeded: bits >> 24), UInt8(truncatingIfNeeded: bits >> 16), UInt8(truncatingIfNeeded: bits >> 8), UInt8(truncatingIfNeeded: bits)])
    return Data(Data(HMAC<SHA256>.authenticationCode(for: input, using: SymmetricKey(data: key))).prefix(bits / 8))
  }

  /// A context that's text ends with a zero too.
  static func text(_ value: String) -> Data { Data(value.utf8) + [0] }

  /// SMB 3.1.1 hashes everything that was said before the keys, so nobody can have changed it on the way.
  static func preauth(_ hash: Data, _ message: Data) -> Data { Data(SHA512.hash(data: hash + message)) }
}

enum SMBSigning: UInt16, Sendable {
  case hmacSHA256 = 0, aesCMAC = 1, aesGMAC = 2
}

/// Signs requests and checks the signatures of answers.
struct SMBSigner: Sendable {
  let algorithm: SMBSigning
  let key: Data

  /// Of a whole message whose signature field is zero.
  func signature(of message: Data) throws -> Data {
    switch algorithm {
    case .hmacSHA256: return Data(Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key))).prefix(16))
    case .aesCMAC: return try AESCMAC.tag(key, message)
    case .aesGMAC:
      // The message's number, and whether it's an answer or a cancel, make the nonce (MS-SMB2 3.1.4.1).
      let reader = SMBReader(message)
      var nonce = try reader.data(at: 24, count: 8)
      let flags = try reader.u32(at: 16), command = try reader.u16(at: 12)
      nonce.append(contentsOf: [UInt8(flags & 1) | (command == SMBCommand.cancel ? 2 : 0), 0, 0, 0])
      let box = try AES.GCM.seal(Data(), using: SymmetricKey(data: key), nonce: AES.GCM.Nonce(data: nonce), authenticating: message)
      return Data(box.tag)
    }
  }

  /// Puts the signature into a request, and says so in its header.
  func sign(_ message: inout Data) throws {
    guard message.count >= 64 else { throw SMBError.malformed }
    let base = message.startIndex
    let flags = try SMBReader(message).u32(at: 16) | SMBHeader.signed
    message.replaceSubrange(base + 16..<base + 20, with: Swift.withUnsafeBytes(of: flags.littleEndian) { Data($0) })
    message.replaceSubrange(base + 48..<base + 64, with: Data(count: 16))
    let computed = try self.signature(of: message)
    message.replaceSubrange(base + 48..<base + 64, with: computed)
  }

  func verify(_ message: Data) throws -> Bool {
    guard message.count >= 64 else { return false }
    var copy = Data(message)
    let given = copy.subdata(in: 48..<64)
    copy.replaceSubrange(48..<64, with: Data(count: 16))
    return Self.same(try signature(of: copy), given)
  }

  /// Compares without saying where they differ.
  static func same(_ first: Data, _ second: Data) -> Bool {
    guard first.count == second.count else { return false }
    return zip(first, second).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
  }
}

enum SMBCipher: UInt16, Sendable, CaseIterable {
  case aes128CCM = 1, aes128GCM = 2, aes256CCM = 3, aes256GCM = 4

  var isGCM: Bool { self == .aes128GCM || self == .aes256GCM }
  var keyBits: Int { self == .aes256CCM || self == .aes256GCM ? 256 : 128 }
  var nonceSize: Int { isGCM ? 12 : 11 }
}

/// Encrypts requests into transform headers, and opens the answers (MS-SMB2 2.2.41, 3.1.4.3).
struct SMBSealer: Sendable {
  let cipher: SMBCipher
  /// From this device to the server, and back.
  let outgoing: Data
  let incoming: Data
  let session: UInt64

  static let protocolID = Data([0xFD, 0x53, 0x4D, 0x42])
  static let headerSize = 52

  /// - Parameter number: Never the same twice with these keys.
  func seal(_ message: Data, number: UInt64) throws -> Data {
    var nonce = SMBFields(capacity: 16)
    nonce.u64(number)
    nonce.zeros(cipher.nonceSize - 8)
    var header = SMBFields(capacity: Self.headerSize)
    header.bytes(Self.protocolID)
    header.zeros(16)
    header.bytes(nonce.data)
    header.zeros(16 - cipher.nonceSize)
    header.u32(UInt32(message.count))
    header.u16(0)
    header.u16(1)
    header.u64(session)
    let aad = header.data.subdata(in: 20..<52)
    let (ciphertext, tag) = try encrypt(message, nonce: nonce.data, aad: aad)
    var frame = header.data
    frame.replaceSubrange(4..<20, with: tag)
    frame.append(ciphertext)
    return frame
  }

  func open(_ frame: Data) throws -> Data {
    let reader = SMBReader(frame)
    guard reader.count > Self.headerSize, try reader.data(at: 0, count: 4) == Self.protocolID else { throw SMBError.malformed }
    let size = Int(try reader.u32(at: 36))
    guard size == reader.count - Self.headerSize, size >= SMBHeader.size, try reader.u16(at: 42) == 1, try reader.u64(at: 44) == session else {
      throw SMBError.malformed
    }
    let tag = try reader.data(at: 4, count: 16), nonce = try reader.data(at: 20, count: cipher.nonceSize)
    let aad = try reader.data(at: 20, count: 32), ciphertext = try reader.data(at: Self.headerSize, count: size)
    do {
      return cipher.isGCM
        ? try AES.GCM.open(AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce), ciphertext: ciphertext, tag: tag), using: SymmetricKey(data: incoming), authenticating: aad)
        : try AESCCM.open(incoming, nonce: nonce, ciphertext, tag: tag, aad: aad)
    } catch {
      throw CloudError.server(SMBWords.badSignature)
    }
  }

  private func encrypt(_ message: Data, nonce: Data, aad: Data) throws -> (Data, Data) {
    if cipher.isGCM {
      let box = try AES.GCM.seal(message, using: SymmetricKey(data: outgoing), nonce: AES.GCM.Nonce(data: nonce), authenticating: aad)
      return (box.ciphertext, box.tag)
    }
    return try AESCCM.seal(outgoing, nonce: nonce, message, aad: aad)
  }
}
