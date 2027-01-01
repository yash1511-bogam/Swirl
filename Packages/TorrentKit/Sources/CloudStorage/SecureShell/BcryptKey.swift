#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation

/// OpenSSH protects private keys that have a passphrase with bcrypt_pbkdf: a key made of many slow rounds of
/// Blowfish, so guessing takes long.
enum BcryptKey {
  static func derive(passphrase: Data, salt: Data, rounds: Int, count: Int) -> Data {
    var password = Data(SHA512.hash(data: passphrase))
    defer { password.wipe() }
    let stride = (count + 31) / 32
    var key = Data(count: count)
    for block in 1...stride {
      var salted = Data(SHA512.hash(data: salt + withUnsafeBytes(of: UInt32(block).bigEndian) { Data($0) }))
      var output = hash(password, salted), sum = output
      for _ in 1..<max(rounds, 1) {
        salted = Data(SHA512.hash(data: output))
        output.wipe()
        output = hash(password, salted)
        for index in sum.indices { sum[index] ^= output[index] }
      }
      // Spread over the whole key, so no part of it is cheaper to guess.
      for index in 0..<32 {
        let position = index * stride + block - 1
        if position < count { key[position] = sum[index] }
      }
      salted.wipe()
      output.wipe()
      sum.wipe()
    }
    return key
  }

  private static func hash(_ password: Data, _ salt: Data) -> Data {
    var cipher = Blowfish()
    defer { cipher.wipe() }
    cipher.expand(key: password, salt: salt)
    for _ in 0..<64 {
      cipher.expand(key: salt)
      cipher.expand(key: password)
    }
    var words = Blowfish.words(Data("OxychromaticBlowfishSwatDynamite".utf8))
    defer { words.withUnsafeMutableBytes { Secrets.wipe($0) } }
    for _ in 0..<64 {
      for pair in stride(from: 0, to: 8, by: 2) { (words[pair], words[pair + 1]) = cipher.encrypt(words[pair], words[pair + 1]) }
    }
    var result = Data(capacity: 32)
    for word in words { withUnsafeBytes(of: word.littleEndian) { result.append(contentsOf: $0) } }
    return result
  }
}

/// Blowfish, whose tables bcrypt changes with the passphrase. Not private, so its test values can be checked.
struct Blowfish {
  private var state: [UInt32]

  /// Starts with the digits of pi: 18 words for the rounds, then four tables of 256.
  init() { state = Self.pi }

  /// The tables depend on the passphrase, so they don't stay in memory.
  mutating func wipe() { state.withUnsafeMutableBytes { Secrets.wipe($0) } }

  static func words(_ data: Data) -> [UInt32] {
    stride(from: 0, to: data.count, by: 4).map { start in data[start..<start + 4].reduce(0) { $0 << 8 | UInt32($1) } }
  }

  mutating func expand(key: Data, salt: Data? = nil) {
    let key = Self.words(key), salt = salt.map(Self.words)
    for index in 0..<18 { state[index] ^= key[index % key.count] }
    var left: UInt32 = 0, right: UInt32 = 0, next = 0
    for index in stride(from: 0, to: state.count, by: 2) {
      if let salt {
        left ^= salt[next % salt.count]
        right ^= salt[(next + 1) % salt.count]
        next += 2
      }
      (left, right) = encrypt(left, right)
      state[index] = left
      state[index + 1] = right
    }
  }

  func encrypt(_ left: UInt32, _ right: UInt32) -> (UInt32, UInt32) {
    state.withUnsafeBufferPointer { s in
      var l = left, r = right
      for round in stride(from: 0, to: 16, by: 2) {
        l ^= s[round]
        r ^= Self.mix(s, l)
        r ^= s[round + 1]
        l ^= Self.mix(s, r)
      }
      return (r ^ s[17], l ^ s[16])
    }
  }

  private static func mix(_ s: UnsafeBufferPointer<UInt32>, _ x: UInt32) -> UInt32 {
    let a = s[18 + Int(x >> 24)], b = s[274 + Int(x >> 16 & 0xFF)], c = s[530 + Int(x >> 8 & 0xFF)], d = s[786 + Int(x & 0xFF)]
    return ((a &+ b) ^ c) &+ d
  }

  /// The fraction of pi in binary, worked out with Machin's formula instead of kept as a table.
  private static let pi: [UInt32] = {
    let count = 18 + 1024 + 2  // Two more, whose last digits aren't exact.
    func divide(_ number: inout [UInt32], by divisor: UInt64) {
      var rest: UInt64 = 0
      for index in number.indices {
        let value = rest << 32 | UInt64(number[index])
        number[index] = UInt32(value / divisor)
        rest = value % divisor
      }
    }
    func add(_ number: [UInt32], to sum: inout [UInt32], negative: Bool) {
      var carry: Int64 = 0
      for index in sum.indices.reversed() {
        let value = Int64(sum[index]) + (negative ? -Int64(number[index]) : Int64(number[index])) + carry
        sum[index] = UInt32(truncatingIfNeeded: value)
        carry = value >> 32
      }
    }
    // pi = 16 arctan(1/5) - 4 arctan(1/239)
    var sum = [UInt32](repeating: 0, count: count + 1)
    for (factor, inverse, isNegative) in [(UInt32(16), UInt64(5), false), (4, 239, true)] {
      var power = [UInt32](repeating: 0, count: count + 1)
      power[0] = factor
      divide(&power, by: inverse)
      var odd: UInt64 = 1
      while power.contains(where: { $0 != 0 }) {
        var term = power
        divide(&term, by: odd)
        add(term, to: &sum, negative: isNegative != (odd % 4 == 3))
        divide(&power, by: inverse * inverse)
        odd += 2
      }
    }
    return Array(sum[1...(18 + 1024)])
  }()
}
