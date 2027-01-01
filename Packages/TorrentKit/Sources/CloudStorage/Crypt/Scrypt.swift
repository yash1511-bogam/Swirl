#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation

// The engine has the same scrypt for backups (TorrentEngine/Backup/Scrypt.swift). Neither module depends on the other, and
// depending on it only for this would bring the whole engine into cloud storage, so each keeps its own, tested with RFC 7914's
// vectors.

/// scrypt (RFC 7914), which turns a password into keys in a way that needs a lot of memory, so guessing passwords on
/// special hardware costs as much as on a computer. rclone derives its keys with N = 16384, r = 8 and p = 1, which takes
/// 16 MiB for a moment. Swirl Server keeps the web page's passwords with it too.
public enum Scrypt {
  public enum Failure: Error { case parameters }

  /// - Parameters:
  ///   - cost: N, a power of two greater than one.
  ///   - blockSize: r.
  ///   - parallelism: p.
  public static func derive(password: [UInt8], salt: [UInt8], cost: Int, blockSize: Int, parallelism: Int, length: Int) throws -> [UInt8] {
    // The limits of RFC 7914, and what one device should ever be asked for.
    guard cost > 1, cost & (cost - 1) == 0, cost <= 1 << 20, blockSize > 0, parallelism > 0, blockSize * parallelism < 1 << 16,
      length > 0, length <= 1 << 16, cost * blockSize <= 1 << 21
    else { throw Failure.parameters }
    let words = 32 * blockSize
    var b = PBKDF2.sha256(password: password, salt: salt, iterations: 1, length: 128 * blockSize * parallelism)
    var x = [UInt32](repeating: 0, count: words)
    var v = [UInt32](repeating: 0, count: words * cost)
    var y = [UInt32](repeating: 0, count: words)
    for lane in 0..<parallelism {
      let start = lane * 128 * blockSize
      for index in 0..<words {
        let offset = start + index * 4
        x[index] = UInt32(b[offset]) | UInt32(b[offset + 1]) << 8 | UInt32(b[offset + 2]) << 16 | UInt32(b[offset + 3]) << 24
      }
      x.withUnsafeMutableBufferPointer { x in
        v.withUnsafeMutableBufferPointer { v in
          y.withUnsafeMutableBufferPointer { y in roMix(x, v, y, cost: cost, r: blockSize) }
        }
      }
      for index in 0..<words {
        let offset = start + index * 4
        for byte in 0..<4 { b[offset + byte] = UInt8(truncatingIfNeeded: x[index] >> (byte * 8)) }
      }
    }
    return PBKDF2.sha256(password: password, salt: b, iterations: 1, length: length)
  }

  /// scryptROMix: fills `v` with N states, then visits them in an order that depends on the state.
  private static func roMix(_ x: UnsafeMutableBufferPointer<UInt32>, _ v: UnsafeMutableBufferPointer<UInt32>, _ y: UnsafeMutableBufferPointer<UInt32>, cost: Int, r: Int) {
    let words = 32 * r
    for index in 0..<cost {
      _ = UnsafeMutableBufferPointer(rebasing: v[index * words..<(index + 1) * words]).update(fromContentsOf: x)
      blockMix(x, y, r: r)
    }
    for _ in 0..<cost {
      // Integerify: the first word of the last 64-byte block, which is enough for N of at most 2^32.
      let j = Int(x[(2 * r - 1) * 16]) & (cost - 1)
      let base = j * words
      for index in 0..<words { x[index] ^= v[base + index] }
      blockMix(x, y, r: r)
    }
  }

  /// scryptBlockMix with Salsa20/8: each 64-byte block is mixed with the one before, and the results are put in a new order,
  /// the even ones first.
  private static func blockMix(_ b: UnsafeMutableBufferPointer<UInt32>, _ y: UnsafeMutableBufferPointer<UInt32>, r: Int) {
    var state = load(b, at: (2 * r - 1) * 16)
    for block in 0..<(2 * r) {
      state = xorred(state, b, at: block * 16).hashed(rounds: 8)
      // Even blocks go to the first half, odd ones to the second.
      let place = (block / 2 + (block % 2) * r) * 16
      store(state, y, at: place)
    }
    _ = b.update(fromContentsOf: y)
  }

  @inline(__always)
  private static func load(_ words: UnsafeMutableBufferPointer<UInt32>, at i: Int) -> SalsaState {
    SalsaState(
      words[i], words[i + 1], words[i + 2], words[i + 3], words[i + 4], words[i + 5], words[i + 6], words[i + 7], words[i + 8], words[i + 9],
      words[i + 10], words[i + 11], words[i + 12], words[i + 13], words[i + 14], words[i + 15])
  }

  @inline(__always)
  private static func xorred(_ s: SalsaState, _ words: UnsafeMutableBufferPointer<UInt32>, at i: Int) -> SalsaState {
    SalsaState(
      s.s0 ^ words[i], s.s1 ^ words[i + 1], s.s2 ^ words[i + 2], s.s3 ^ words[i + 3], s.s4 ^ words[i + 4], s.s5 ^ words[i + 5],
      s.s6 ^ words[i + 6], s.s7 ^ words[i + 7], s.s8 ^ words[i + 8], s.s9 ^ words[i + 9], s.s10 ^ words[i + 10], s.s11 ^ words[i + 11],
      s.s12 ^ words[i + 12], s.s13 ^ words[i + 13], s.s14 ^ words[i + 14], s.s15 ^ words[i + 15])
  }

  @inline(__always)
  private static func store(_ s: SalsaState, _ words: UnsafeMutableBufferPointer<UInt32>, at i: Int) {
    (words[i], words[i + 1], words[i + 2], words[i + 3], words[i + 4], words[i + 5], words[i + 6], words[i + 7]) =
      (s.s0, s.s1, s.s2, s.s3, s.s4, s.s5, s.s6, s.s7)
    (words[i + 8], words[i + 9], words[i + 10], words[i + 11], words[i + 12], words[i + 13], words[i + 14], words[i + 15]) =
      (s.s8, s.s9, s.s10, s.s11, s.s12, s.s13, s.s14, s.s15)
  }

  /// Salsa20/8 of 64 bytes, as RFC 7914 defines it for its test vector.
  static func salsa8(_ bytes: [UInt8]) -> [UInt8] {
    precondition(bytes.count == 64, "Salsa20/8 hashes 64 bytes")
    let w = SalsaKey.words(bytes)
    return SalsaState(w[0], w[1], w[2], w[3], w[4], w[5], w[6], w[7], w[8], w[9], w[10], w[11], w[12], w[13], w[14], w[15])
      .hashed(rounds: 8).bytes
  }
}

/// PBKDF2 with HMAC-SHA256 (RFC 8018), the first and last step of scrypt.
enum PBKDF2 {
  static func sha256(password: [UInt8], salt: [UInt8], iterations: Int, length: Int) -> [UInt8] {
    let keyed = HMAC<SHA256>(key: SymmetricKey(data: password))
    var output = [UInt8]()
    output.reserveCapacity(length)
    var block: UInt32 = 1
    while output.count < length {
      var mac = keyed
      mac.update(data: salt)
      mac.update(data: withUnsafeBytes(of: block.bigEndian) { Array($0) })
      var u = Array(mac.finalize())
      var t = u
      if iterations > 1 {
        for _ in 1..<iterations {
          var next = keyed
          next.update(data: u)
          u = Array(next.finalize())
          for index in t.indices { t[index] ^= u[index] }
        }
      }
      output += t.prefix(length - output.count)
      block += 1
    }
    return output
  }
}
