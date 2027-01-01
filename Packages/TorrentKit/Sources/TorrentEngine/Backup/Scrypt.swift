#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation

// CloudStorage has the same scrypt (Crypt/Scrypt.swift). Neither module depends on the other, and depending on it only for
// this would bring all of cloud storage and libcurl into the engine, so each keeps its own, tested with RFC 7914's vectors.

/// scrypt (RFC 7914): a key from a password that takes much memory and time to work out. Whoever guesses the password of a
/// backup that isn't theirs pays that for every guess, also with hardware made for guessing.
///
/// PBKDF2 with HMAC-SHA-256 spreads the password over `p` blocks of `128 · r` bytes. Each block then fills `N` such blocks of
/// memory and reads them back in an order only known while it runs (ROMix), with Salsa20/8 mixing them (BlockMix).
enum Scrypt {
  /// - Parameters:
  ///   - logN: N is 2^logN, the number of blocks in memory.
  ///   - r: The size of a block, in 128 bytes.
  ///   - p: How many blocks fill the memory, one after another.
  ///   - length: The bytes of the key.
  static func derive(password: Data, salt: Data, logN: Int, r: Int, p: Int, length: Int) -> Data {
    precondition((1...24).contains(logN) && (1...64).contains(r) && (1...64).contains(p) && length > 0)
    let n = 1 << logN, words = 32 * r
    let bytes = PBKDF2.sha256(password: password, salt: salt, iterations: 1, length: p * 128 * r)
    var b = [UInt32](repeating: 0, count: p * words)
    bytes.withUnsafeBytes { raw in
      for index in b.indices { b[index] = raw.loadUnaligned(fromByteOffset: index * 4, as: UInt32.self).littleEndian }
    }
    let memory = UnsafeMutablePointer<UInt32>.allocate(capacity: n * words)
    let scratch = UnsafeMutablePointer<UInt32>.allocate(capacity: 2 * words + 16)
    defer {
      // The memory held what the password became, so nothing of it stays behind.
      memory.update(repeating: 0, count: n * words)
      memory.deallocate()
      scratch.update(repeating: 0, count: 2 * words + 16)
      scratch.deallocate()
    }
    b.withUnsafeMutableBufferPointer { all in
      for block in 0..<p { roMix(all.baseAddress! + block * words, r: r, n: n, memory: memory, scratch: scratch) }
    }
    var mixed = Data(count: b.count * 4)
    mixed.withUnsafeMutableBytes { raw in
      for (index, word) in b.enumerated() { raw.storeBytes(of: word.littleEndian, toByteOffset: index * 4, as: UInt32.self) }
    }
    return PBKDF2.sha256(password: password, salt: mixed, iterations: 1, length: length)
  }

  /// Fills the memory with `n` blocks, then mixes `block` with them in an order that each step decides.
  static func roMix(_ block: UnsafeMutablePointer<UInt32>, r: Int, n: Int, memory: UnsafeMutablePointer<UInt32>, scratch: UnsafeMutablePointer<UInt32>) {
    let words = 32 * r
    var x = scratch, y = scratch + words
    let salsa = scratch + 2 * words
    x.update(from: block, count: words)
    for index in 0..<n {
      (memory + index * words).update(from: x, count: words)
      blockMix(x, into: y, r: r, scratch: salsa)
      swap(&x, &y)
    }
    let mask = UInt32(truncatingIfNeeded: n - 1)
    for _ in 0..<n {
      // The first word of the last 64 bytes, as RFC 7914 calls it Integerify. N is a power of two, so its low bits do.
      let j = Int(x[(2 * r - 1) * 16] & mask)
      let earlier = memory + j * words
      for word in 0..<words { x[word] ^= earlier[word] }
      blockMix(x, into: y, r: r, scratch: salsa)
      swap(&x, &y)
    }
    block.update(from: x, count: words)
  }

  /// Mixes `2 · r` blocks of 64 bytes with Salsa20/8, the even results first and the odd ones after them.
  static func blockMix(_ input: UnsafePointer<UInt32>, into output: UnsafeMutablePointer<UInt32>, r: Int, scratch x: UnsafeMutablePointer<UInt32>) {
    x.update(from: input + (2 * r - 1) * 16, count: 16)
    for index in 0..<(2 * r) {
      let part = input + index * 16
      for word in 0..<16 { x[word] ^= part[word] }
      salsa8(x)
      let place = index & 1 == 0 ? index / 2 : r + index / 2
      (output + place * 16).update(from: x, count: 16)
    }
  }

  /// The Salsa20/8 core on 16 words, in place.
  @inline(__always)
  static func salsa8(_ b: UnsafeMutablePointer<UInt32>) {
    @inline(__always) func rotate(_ value: UInt32, _ count: UInt32) -> UInt32 { (value &<< count) | (value &>> (32 - count)) }
    var x0 = b[0], x1 = b[1], x2 = b[2], x3 = b[3], x4 = b[4], x5 = b[5], x6 = b[6], x7 = b[7]
    var x8 = b[8], x9 = b[9], x10 = b[10], x11 = b[11], x12 = b[12], x13 = b[13], x14 = b[14], x15 = b[15]
    for _ in 0..<4 {
      // Columns.
      x4 ^= rotate(x0 &+ x12, 7); x8 ^= rotate(x4 &+ x0, 9); x12 ^= rotate(x8 &+ x4, 13); x0 ^= rotate(x12 &+ x8, 18)
      x9 ^= rotate(x5 &+ x1, 7); x13 ^= rotate(x9 &+ x5, 9); x1 ^= rotate(x13 &+ x9, 13); x5 ^= rotate(x1 &+ x13, 18)
      x14 ^= rotate(x10 &+ x6, 7); x2 ^= rotate(x14 &+ x10, 9); x6 ^= rotate(x2 &+ x14, 13); x10 ^= rotate(x6 &+ x2, 18)
      x3 ^= rotate(x15 &+ x11, 7); x7 ^= rotate(x3 &+ x15, 9); x11 ^= rotate(x7 &+ x3, 13); x15 ^= rotate(x11 &+ x7, 18)
      // Rows.
      x1 ^= rotate(x0 &+ x3, 7); x2 ^= rotate(x1 &+ x0, 9); x3 ^= rotate(x2 &+ x1, 13); x0 ^= rotate(x3 &+ x2, 18)
      x6 ^= rotate(x5 &+ x4, 7); x7 ^= rotate(x6 &+ x5, 9); x4 ^= rotate(x7 &+ x6, 13); x5 ^= rotate(x4 &+ x7, 18)
      x11 ^= rotate(x10 &+ x9, 7); x8 ^= rotate(x11 &+ x10, 9); x9 ^= rotate(x8 &+ x11, 13); x10 ^= rotate(x9 &+ x8, 18)
      x12 ^= rotate(x15 &+ x14, 7); x13 ^= rotate(x12 &+ x15, 9); x14 ^= rotate(x13 &+ x12, 13); x15 ^= rotate(x14 &+ x13, 18)
    }
    b[0] &+= x0; b[1] &+= x1; b[2] &+= x2; b[3] &+= x3; b[4] &+= x4; b[5] &+= x5; b[6] &+= x6; b[7] &+= x7
    b[8] &+= x8; b[9] &+= x9; b[10] &+= x10; b[11] &+= x11; b[12] &+= x12; b[13] &+= x13; b[14] &+= x14; b[15] &+= x15
  }
}

/// PBKDF2 with HMAC-SHA-256 (RFC 8018), which scrypt uses before and after its own work.
enum PBKDF2 {
  static func sha256(password: Data, salt: Data, iterations: Int, length: Int) -> Data {
    let key = SymmetricKey(data: password)
    var output = Data()
    output.reserveCapacity(length + 32)
    var index: UInt32 = 1
    while output.count < length {
      var first = HMAC<SHA256>(key: key)
      first.update(data: salt)
      first.update(data: withUnsafeBytes(of: index.bigEndian) { Data($0) })
      var u = Data(first.finalize())
      var t = u
      if iterations > 1 {
        for _ in 1..<iterations {
          u = Data(HMAC<SHA256>.authenticationCode(for: u, using: key))
          for position in 0..<t.count { t[position] ^= u[position] }
        }
      }
      output.append(t)
      index += 1
    }
    return output.prefix(length)
  }
}
