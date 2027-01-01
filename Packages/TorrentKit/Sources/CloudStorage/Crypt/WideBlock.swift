#if os(Android) || os(Linux)
import Crypto
import CryptoExtras
#else
import CommonCrypto
#endif
import Foundation

/// AES-256 applied to each 16-byte block by itself. That's only safe as a part of EME, which is all it's used for.
///
/// Apple's systems do it with CommonCrypto's ECB mode, Android with swift-crypto's raw block function (`AES.permute`), which
/// is BoringSSL's AES: the processor's own AES instructions, or its constant-time code where there are none. Neither uses
/// tables that depend on the key, so how long it takes says nothing about the key.
struct AESBlocks: Sendable {
  enum Failure: Error { case failed }

  private let key: [UInt8]

  init(key: [UInt8]) {
    precondition(key.count == 32, "AES-256 takes a 32-byte key")
    self.key = key
  }

  func encrypt(_ blocks: [UInt8]) throws -> [UInt8] { try transform(blocks, encrypting: true) }
  func decrypt(_ blocks: [UInt8]) throws -> [UInt8] { try transform(blocks, encrypting: false) }

  private func transform(_ input: [UInt8], encrypting: Bool) throws -> [UInt8] {
    guard input.count.isMultiple(of: 16) else { throw Failure.failed }
    #if os(Android) || os(Linux)
    let symmetric = SymmetricKey(data: key)
    var output = [UInt8]()
    output.reserveCapacity(input.count)
    for start in stride(from: 0, to: input.count, by: 16) {
      var block = Array(input[start..<start + 16])
      if encrypting { try AES.permute(&block, key: symmetric) } else { try AES.inversePermute(&block, key: symmetric) }
      output += block
    }
    return output
    #else
    var output = [UInt8](repeating: 0, count: input.count)
    var moved = 0
    let status = key.withUnsafeBytes { key in
      input.withUnsafeBytes { input in
        output.withUnsafeMutableBytes { output in
          CCCrypt(
            CCOperation(encrypting ? kCCEncrypt : kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode), key.baseAddress, key.count,
            nil, input.baseAddress, input.count, output.baseAddress, output.count, &moved)
        }
      }
    }
    guard status == CCCryptorStatus(kCCSuccess), moved == input.count else { throw Failure.failed }
    return output
    #endif
  }
}

/// EME, the wide-block mode of Halevi and Rogaway ("A Parallelizable Enciphering Mode", 2003), as rclone encrypts names:
/// the whole name is one block, so the same name always becomes the same text, and names that start alike don't look alike.
/// Doubling in GF(2^128) treats the first byte as the lowest, as the EME-32 draft and rclone do.
enum EME {
  enum Failure: Error { case length }

  /// The most blocks it takes, 2 KiB.
  static let mostBlocks = 128

  static func encrypt(_ input: [UInt8], tweak: [UInt8], with aes: AESBlocks) throws -> [UInt8] {
    try transform(input, tweak: tweak, aes: aes, encrypting: true)
  }

  static func decrypt(_ input: [UInt8], tweak: [UInt8], with aes: AESBlocks) throws -> [UInt8] {
    try transform(input, tweak: tweak, aes: aes, encrypting: false)
  }

  /// Both directions are the same steps, with AES in that direction. Only L is always made by encrypting.
  private static func transform(_ input: [UInt8], tweak: [UInt8], aes: AESBlocks, encrypting: Bool) throws -> [UInt8] {
    let m = input.count / 16
    guard input.count.isMultiple(of: 16), (1...mostBlocks).contains(m), tweak.count == 16 else { throw Failure.length }
    func cipher(_ blocks: [UInt8]) throws -> [UInt8] { try encrypting ? aes.encrypt(blocks) : aes.decrypt(blocks) }

    // L = 2·AES(0), and 2^j·L for each block.
    var l = try aes.encrypt([UInt8](repeating: 0, count: 16))
    var table = [UInt8]()
    table.reserveCapacity(input.count)
    for _ in 0..<m {
      l = double(l)
      table += l
    }
    // PPP_j = AES(P_j ⊕ 2^(j-1)·L)
    var c = try cipher(zip(input, table).map { $0 ^ $1 })
    // MP = T ⊕ PPP_1 ⊕ … ⊕ PPP_m, MC = AES(MP), M = MP ⊕ MC
    var mp = tweak
    for j in 0..<m { for i in 0..<16 { mp[i] ^= c[j * 16 + i] } }
    let mc = try cipher(mp)
    var multiple = zip(mp, mc).map { $0 ^ $1 }
    // CCC_j = PPP_j ⊕ 2^(j-1)·M for every block after the first.
    for j in 1..<m {
      multiple = double(multiple)
      for i in 0..<16 { c[j * 16 + i] ^= multiple[i] }
    }
    // CCC_1 = MC ⊕ T ⊕ CCC_2 ⊕ … ⊕ CCC_m
    var first = zip(mc, tweak).map { $0 ^ $1 }
    for j in 1..<m { for i in 0..<16 { first[i] ^= c[j * 16 + i] } }
    c.replaceSubrange(0..<16, with: first)
    // C_j = AES(CCC_j) ⊕ 2^(j-1)·L
    let cc = try cipher(c)
    return zip(cc, table).map { $0 ^ $1 }
  }

  /// Multiplies by x in GF(2^128), without a branch on the value.
  static func double(_ block: [UInt8]) -> [UInt8] {
    var result = [UInt8](repeating: 0, count: 16)
    result[0] = (block[0] << 1) ^ (0x87 & (0 &- (block[15] >> 7)))
    for j in 1..<16 { result[j] = (block[j] << 1) | (block[j - 1] >> 7) }
    return result
  }
}

/// PKCS#7 padding to whole 16-byte blocks: always at least one byte, each the number of bytes added.
enum PKCS7 {
  static func pad(_ bytes: [UInt8], to size: Int = 16) -> [UInt8] {
    let count = size - bytes.count % size
    return bytes + [UInt8](repeating: UInt8(count), count: count)
  }

  /// Nil if the padding isn't right.
  static func unpad(_ bytes: [UInt8], from size: Int = 16) -> [UInt8]? {
    guard let last = bytes.last, bytes.count.isMultiple(of: size), last > 0, Int(last) <= size, Int(last) <= bytes.count else { return nil }
    guard bytes.suffix(Int(last)).allSatisfy({ $0 == last }) else { return nil }
    return Array(bytes.dropLast(Int(last)))
  }
}
