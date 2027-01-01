#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation
import ServerCore
import Synchronization

/// The interfaces' password, which the settings file keeps only as a hash: scrypt (RFC 7914) with at least what OWASP asks for
/// (N = 2^17, r = 8, p = 1), the same as the server's own password for the saved passwords. Checking one takes 128 MB for a
/// moment, so only one check runs at a time, and a sign-in that worked is remembered for its session.
public enum Password {
  /// Makes the hash that goes into the settings file.
  public static func hash(_ password: String, logCost: Int = 17, blockSize: Int = 8) throws -> PasswordHash {
    guard PasswordHash.costs.contains(logCost), PasswordHash.blockSizes.contains(blockSize), 128 * blockSize << logCost <= PasswordHash.maximumMemory else {
      throw Failure.parameters
    }
    var generator = SystemRandomNumberGenerator()
    let salt = Data((0..<16).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    let derived = try scrypt(password: Array(password.utf8), salt: Array(salt), cost: 1 << logCost, blockSize: blockSize, parallelism: 1, length: 32)
    return PasswordHash(logCost: logCost, blockSize: blockSize, parallelism: 1, salt: salt, hash: Data(derived))
  }

  /// Whether a password is the one of the hash, compared in constant time. The checks run one after another on a queue of
  /// their own, so that many sign-ins at once cost memory for one, and never hold up other work; nil when 32 wait already.
  public static func check(_ password: String, against hash: PasswordHash) async -> Bool? {
    guard password.utf8.count <= 1024 else { return false }
    guard waiting.withLock({ count -> Bool in
      guard count < 32 else { return false }
      count += 1
      return true
    }) else { return nil }
    return await withCheckedContinuation { continuation in
      queue.async {
        let derived = try? scrypt(
          password: Array(password.utf8), salt: Array(hash.salt), cost: 1 << hash.logCost, blockSize: hash.blockSize, parallelism: hash.parallelism,
          length: hash.hash.count)
        waiting.withLock { $0 -= 1 }
        continuation.resume(returning: derived.map { equal($0, Array(hash.hash)) } ?? false)
      }
    }
  }

  private static let queue = DispatchQueue(label: "Swirl.passwords", qos: .utility)
  private static let waiting = Mutex(0)

  public enum Failure: Error { case parameters }

  /// Compares without stopping at the first difference.
  public static func equal(_ a: [UInt8], _ b: [UInt8]) -> Bool {
    guard a.count == b.count else { return false }
    var difference: UInt8 = 0
    for index in a.indices { difference |= a[index] ^ b[index] }
    return difference == 0
  }

  // MARK: scrypt

  /// - Parameters:
  ///   - cost: N, a power of two greater than one.
  ///   - blockSize: r.
  ///   - parallelism: p.
  public static func scrypt(password: [UInt8], salt: [UInt8], cost: Int, blockSize: Int, parallelism: Int, length: Int) throws -> [UInt8] {
    guard cost > 1, cost & (cost - 1) == 0, cost <= 1 << 20, blockSize > 0, parallelism > 0, blockSize * parallelism < 1 << 16, length > 0,
      length <= 1 << 16, cost * blockSize <= 1 << 23
    else { throw Failure.parameters }
    let words = 32 * blockSize
    var b = pbkdf2(password: password, salt: salt, iterations: 1, length: 128 * blockSize * parallelism)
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
        let word = x[index]
        b[offset] = UInt8(truncatingIfNeeded: word)
        b[offset + 1] = UInt8(truncatingIfNeeded: word >> 8)
        b[offset + 2] = UInt8(truncatingIfNeeded: word >> 16)
        b[offset + 3] = UInt8(truncatingIfNeeded: word >> 24)
      }
    }
    return pbkdf2(password: password, salt: b, iterations: 1, length: length)
  }

  private static func roMix(
    _ x: UnsafeMutableBufferPointer<UInt32>, _ v: UnsafeMutableBufferPointer<UInt32>, _ y: UnsafeMutableBufferPointer<UInt32>, cost: Int, r: Int
  ) {
    let words = 32 * r
    for index in 0..<cost {
      for word in 0..<words { v[index * words + word] = x[word] }
      blockMix(x, y, r: r)
    }
    for _ in 0..<cost {
      // Integerify: the first word of the last 64 bytes, which is enough for N up to 2^32.
      let j = Int(x[(2 * r - 1) * 16] & UInt32(cost - 1))
      for word in 0..<words { x[word] ^= v[j * words + word] }
      blockMix(x, y, r: r)
    }
  }

  /// BlockMix with Salsa20/8: the even blocks first, then the odd ones.
  private static func blockMix(_ b: UnsafeMutableBufferPointer<UInt32>, _ y: UnsafeMutableBufferPointer<UInt32>, r: Int) {
    guard let base = b.baseAddress, let out = y.baseAddress else { return }
    var block = [UInt32](repeating: 0, count: 16)
    for word in 0..<16 { block[word] = base[(2 * r - 1) * 16 + word] }
    block.withUnsafeMutableBufferPointer { block in
      guard let state = block.baseAddress else { return }
      for index in 0..<(2 * r) {
        for word in 0..<16 { state[word] ^= base[index * 16 + word] }
        salsa(state)
        let target = (index % 2 == 0 ? index / 2 : r + index / 2) * 16
        for word in 0..<16 { out[target + word] = state[word] }
      }
    }
    for word in 0..<(32 * r) { base[word] = out[word] }
  }

  @inline(__always) private static func rotate(_ a: UInt32, _ b: UInt32) -> UInt32 { (a << b) | (a >> (32 - b)) }

  /// Salsa20/8's core, in place.
  static func salsa(_ b: UnsafeMutablePointer<UInt32>) {
    var x0 = b[0], x1 = b[1], x2 = b[2], x3 = b[3], x4 = b[4], x5 = b[5], x6 = b[6], x7 = b[7]
    var x8 = b[8], x9 = b[9], x10 = b[10], x11 = b[11], x12 = b[12], x13 = b[13], x14 = b[14], x15 = b[15]
    for _ in 0..<4 {
      x4 ^= rotate(x0 &+ x12, 7)
      x8 ^= rotate(x4 &+ x0, 9)
      x12 ^= rotate(x8 &+ x4, 13)
      x0 ^= rotate(x12 &+ x8, 18)
      x9 ^= rotate(x5 &+ x1, 7)
      x13 ^= rotate(x9 &+ x5, 9)
      x1 ^= rotate(x13 &+ x9, 13)
      x5 ^= rotate(x1 &+ x13, 18)
      x14 ^= rotate(x10 &+ x6, 7)
      x2 ^= rotate(x14 &+ x10, 9)
      x6 ^= rotate(x2 &+ x14, 13)
      x10 ^= rotate(x6 &+ x2, 18)
      x3 ^= rotate(x15 &+ x11, 7)
      x7 ^= rotate(x3 &+ x15, 9)
      x11 ^= rotate(x7 &+ x3, 13)
      x15 ^= rotate(x11 &+ x7, 18)
      x1 ^= rotate(x0 &+ x3, 7)
      x2 ^= rotate(x1 &+ x0, 9)
      x3 ^= rotate(x2 &+ x1, 13)
      x0 ^= rotate(x3 &+ x2, 18)
      x6 ^= rotate(x5 &+ x4, 7)
      x7 ^= rotate(x6 &+ x5, 9)
      x4 ^= rotate(x7 &+ x6, 13)
      x5 ^= rotate(x4 &+ x7, 18)
      x11 ^= rotate(x10 &+ x9, 7)
      x8 ^= rotate(x11 &+ x10, 9)
      x9 ^= rotate(x8 &+ x11, 13)
      x10 ^= rotate(x9 &+ x8, 18)
      x12 ^= rotate(x15 &+ x14, 7)
      x13 ^= rotate(x12 &+ x15, 9)
      x14 ^= rotate(x13 &+ x12, 13)
      x15 ^= rotate(x14 &+ x13, 18)
    }
    b[0] &+= x0
    b[1] &+= x1
    b[2] &+= x2
    b[3] &+= x3
    b[4] &+= x4
    b[5] &+= x5
    b[6] &+= x6
    b[7] &+= x7
    b[8] &+= x8
    b[9] &+= x9
    b[10] &+= x10
    b[11] &+= x11
    b[12] &+= x12
    b[13] &+= x13
    b[14] &+= x14
    b[15] &+= x15
  }

  /// PBKDF2 with HMAC-SHA256 (RFC 8018).
  public static func pbkdf2(password: [UInt8], salt: [UInt8], iterations: Int, length: Int) -> [UInt8] {
    let key = SymmetricKey(data: password)
    var result: [UInt8] = []
    result.reserveCapacity(length + 32)
    var counter: UInt32 = 1
    while result.count < length {
      let number = [UInt8(truncatingIfNeeded: counter >> 24), UInt8(truncatingIfNeeded: counter >> 16), UInt8(truncatingIfNeeded: counter >> 8), UInt8(truncatingIfNeeded: counter)]
      var u = Array(HMAC<SHA256>.authenticationCode(for: salt + number, using: key))
      var t = u
      if iterations > 1 {
        for _ in 1..<iterations {
          u = Array(HMAC<SHA256>.authenticationCode(for: u, using: key))
          for index in t.indices { t[index] ^= u[index] }
        }
      }
      result += t
      counter += 1
    }
    return Array(result.prefix(length))
  }


  /// Random letters and digits, such as a session's ID.
  public static func token(_ count: Int) -> String {
    let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
    var generator = SystemRandomNumberGenerator()
    return String((0..<count).map { _ in alphabet[Int.random(in: 0..<alphabet.count, using: &generator)] })
  }
}

/// A key of this process's own, for remembering sign-ins without keeping what was typed: a sign-in is known by an HMAC of it.
public struct SignInKey: Sendable {
  private let key = SymmetricKey(size: .bits256)

  public init() {}

  public func mark(_ text: String) -> Data { Data(HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: key)) }
}
