#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation

/// ChaCha20 as D. J. Bernstein defined it, with a 64-bit nonce and a 64-bit block counter, the way
/// chacha20-poly1305@openssh.com uses it. CryptoKit only has RFC 8439's AEAD, whose tag covers other bytes. RFC 8439's
/// ChaCha20 is the same function with the counter's high half as the first word of a 96-bit nonce, which is how its test
/// values are checked.
enum ChaCha20 {
  /// XORs the key stream into `data`, starting at block `counter`.
  /// - Parameters:
  ///   - key: 32 bytes. Anything else leaves `data` as it is, so its tag can't match.
  ///   - nonce: The two words after the counter, as they're read from the nonce's bytes.
  static func apply(_ data: UnsafeMutableRawBufferPointer, key: UnsafeRawBufferPointer, nonce: (UInt32, UInt32), counter: UInt64) {
    guard key.count == 32 else { return }
    let k0 = key.word(0), k1 = key.word(4), k2 = key.word(8), k3 = key.word(12)
    let k4 = key.word(16), k5 = key.word(20), k6 = key.word(24), k7 = key.word(28)
    var block = counter, start = 0
    while start < data.count {
      let c12 = UInt32(truncatingIfNeeded: block), c13 = UInt32(truncatingIfNeeded: block >> 32)
      var x0: UInt32 = 0x6170_7865, x1: UInt32 = 0x3320_646E, x2: UInt32 = 0x7962_2D32, x3: UInt32 = 0x6B20_6574
      var x4 = k0, x5 = k1, x6 = k2, x7 = k3, x8 = k4, x9 = k5, x10 = k6, x11 = k7
      var x12 = c12, x13 = c13, x14 = nonce.0, x15 = nonce.1
      for _ in 0..<10 {
        quarter(&x0, &x4, &x8, &x12)
        quarter(&x1, &x5, &x9, &x13)
        quarter(&x2, &x6, &x10, &x14)
        quarter(&x3, &x7, &x11, &x15)
        quarter(&x0, &x5, &x10, &x15)
        quarter(&x1, &x6, &x11, &x12)
        quarter(&x2, &x7, &x8, &x13)
        quarter(&x3, &x4, &x9, &x14)
      }
      let count = min(64, data.count - start)
      mix(data, start, count, 0, x0 &+ 0x6170_7865)
      mix(data, start, count, 1, x1 &+ 0x3320_646E)
      mix(data, start, count, 2, x2 &+ 0x7962_2D32)
      mix(data, start, count, 3, x3 &+ 0x6B20_6574)
      mix(data, start, count, 4, x4 &+ k0)
      mix(data, start, count, 5, x5 &+ k1)
      mix(data, start, count, 6, x6 &+ k2)
      mix(data, start, count, 7, x7 &+ k3)
      mix(data, start, count, 8, x8 &+ k4)
      mix(data, start, count, 9, x9 &+ k5)
      mix(data, start, count, 10, x10 &+ k6)
      mix(data, start, count, 11, x11 &+ k7)
      mix(data, start, count, 12, x12 &+ c12)
      mix(data, start, count, 13, x13 &+ c13)
      mix(data, start, count, 14, x14 &+ nonce.0)
      mix(data, start, count, 15, x15 &+ nonce.1)
      block &+= 1
      start += 64
    }
  }

  @inline(__always) private static func quarter(_ a: inout UInt32, _ b: inout UInt32, _ c: inout UInt32, _ d: inout UInt32) {
    a &+= b
    d ^= a
    d = d &<< 16 | d &>> 16
    c &+= d
    b ^= c
    b = b &<< 12 | b &>> 20
    a &+= b
    d ^= a
    d = d &<< 8 | d &>> 24
    c &+= d
    b ^= c
    b = b &<< 7 | b &>> 25
  }

  /// XORs one word of the block, little-endian, into the bytes it covers. Only the last block can be short.
  @inline(__always) private static func mix(_ data: UnsafeMutableRawBufferPointer, _ start: Int, _ count: Int, _ index: Int, _ word: UInt32) {
    let at = index * 4
    guard at < count else { return }
    if at + 4 <= count {
      let value = data.loadUnaligned(fromByteOffset: start + at, as: UInt32.self)
      data.storeBytes(of: value ^ word.littleEndian, toByteOffset: start + at, as: UInt32.self)
    } else {
      for byte in at..<count { data[start + byte] ^= UInt8(truncatingIfNeeded: word >> UInt32(8 * (byte - at))) }
    }
  }
}

/// Poly1305 (RFC 8439 2.5) in 26-bit pieces, as poly1305-donna does it: nothing in it depends on the key's or the message's
/// value but the result.
enum SSHPoly1305 {
  /// The 16-byte tag of `message` with the one-time `key` of 32 bytes: r, which is clamped, then s.
  static func tag(_ message: UnsafeRawBufferPointer, key: UnsafeRawBufferPointer) -> [UInt8] {
    guard key.count == 32 else { return [UInt8](repeating: 0, count: 16) }
    let r0 = UInt64(key.word(0) & 0x3FF_FFFF), r1 = UInt64((key.word(3) &>> 2) & 0x3FF_FF03)
    let r2 = UInt64((key.word(6) &>> 4) & 0x3FF_C0FF), r3 = UInt64((key.word(9) &>> 6) & 0x3F0_3FFF)
    let r4 = UInt64((key.word(12) &>> 8) & 0x00F_FFFF)
    let s1 = r1 &* 5, s2 = r2 &* 5, s3 = r3 &* 5, s4 = r4 &* 5
    var h0: UInt32 = 0, h1: UInt32 = 0, h2: UInt32 = 0, h3: UInt32 = 0, h4: UInt32 = 0

    func block(_ m: UnsafeRawBufferPointer, _ at: Int, _ high: UInt32) {
      h0 &+= m.word(at) & 0x3FF_FFFF
      h1 &+= (m.word(at + 3) &>> 2) & 0x3FF_FFFF
      h2 &+= (m.word(at + 6) &>> 4) & 0x3FF_FFFF
      h3 &+= (m.word(at + 9) &>> 6) & 0x3FF_FFFF
      h4 &+= (m.word(at + 12) &>> 8) | high
      let a0 = UInt64(h0), a1 = UInt64(h1), a2 = UInt64(h2), a3 = UInt64(h3), a4 = UInt64(h4)
      let d0 = a0 &* r0 &+ a1 &* s4 &+ a2 &* s3 &+ a3 &* s2 &+ a4 &* s1
      var d1 = a0 &* r1 &+ a1 &* r0 &+ a2 &* s4 &+ a3 &* s3 &+ a4 &* s2
      var d2 = a0 &* r2 &+ a1 &* r1 &+ a2 &* r0 &+ a3 &* s4 &+ a4 &* s3
      var d3 = a0 &* r3 &+ a1 &* r2 &+ a2 &* r1 &+ a3 &* r0 &+ a4 &* s4
      var d4 = a0 &* r4 &+ a1 &* r3 &+ a2 &* r2 &+ a3 &* r1 &+ a4 &* r0
      var carry = UInt32(truncatingIfNeeded: d0 &>> 26)
      h0 = UInt32(truncatingIfNeeded: d0) & 0x3FF_FFFF
      d1 &+= UInt64(carry)
      carry = UInt32(truncatingIfNeeded: d1 &>> 26)
      h1 = UInt32(truncatingIfNeeded: d1) & 0x3FF_FFFF
      d2 &+= UInt64(carry)
      carry = UInt32(truncatingIfNeeded: d2 &>> 26)
      h2 = UInt32(truncatingIfNeeded: d2) & 0x3FF_FFFF
      d3 &+= UInt64(carry)
      carry = UInt32(truncatingIfNeeded: d3 &>> 26)
      h3 = UInt32(truncatingIfNeeded: d3) & 0x3FF_FFFF
      d4 &+= UInt64(carry)
      carry = UInt32(truncatingIfNeeded: d4 &>> 26)
      h4 = UInt32(truncatingIfNeeded: d4) & 0x3FF_FFFF
      h0 &+= carry &* 5
      carry = h0 &>> 26
      h0 &= 0x3FF_FFFF
      h1 &+= carry
    }

    var at = 0
    while at + 16 <= message.count {
      block(message, at, 1 << 24)
      at += 16
    }
    if at < message.count {
      // The last piece, with a 1 after it instead of above it.
      var last = [UInt8](repeating: 0, count: 16)
      for index in at..<message.count { last[index - at] = message[index] }
      last[message.count - at] = 1
      last.withUnsafeBytes { block($0, 0, 0) }
      last.wipe()
    }

    var carry = h1 &>> 26
    h1 &= 0x3FF_FFFF
    h2 &+= carry
    carry = h2 &>> 26
    h2 &= 0x3FF_FFFF
    h3 &+= carry
    carry = h3 &>> 26
    h3 &= 0x3FF_FFFF
    h4 &+= carry
    carry = h4 &>> 26
    h4 &= 0x3FF_FFFF
    h0 &+= carry &* 5
    carry = h0 &>> 26
    h0 &= 0x3FF_FFFF
    h1 &+= carry

    // h - p, taken instead of h where h isn't smaller than p, without a branch.
    var g0 = h0 &+ 5
    carry = g0 &>> 26
    g0 &= 0x3FF_FFFF
    var g1 = h1 &+ carry
    carry = g1 &>> 26
    g1 &= 0x3FF_FFFF
    var g2 = h2 &+ carry
    carry = g2 &>> 26
    g2 &= 0x3FF_FFFF
    var g3 = h3 &+ carry
    carry = g3 &>> 26
    g3 &= 0x3FF_FFFF
    var g4 = h4 &+ carry &- (1 << 26)
    var mask = (g4 &>> 31) &- 1
    g0 &= mask
    g1 &= mask
    g2 &= mask
    g3 &= mask
    g4 &= mask
    mask = ~mask
    h0 = (h0 & mask) | g0
    h1 = (h1 & mask) | g1
    h2 = (h2 & mask) | g2
    h3 = (h3 & mask) | g3
    h4 = (h4 & mask) | g4

    let w0 = h0 | h1 &<< 26, w1 = h1 &>> 6 | h2 &<< 20, w2 = h2 &>> 12 | h3 &<< 14, w3 = h3 &>> 18 | h4 &<< 8
    var sum = UInt64(w0) &+ UInt64(key.word(16))
    let t0 = UInt32(truncatingIfNeeded: sum)
    sum = UInt64(w1) &+ UInt64(key.word(20)) &+ (sum &>> 32)
    let t1 = UInt32(truncatingIfNeeded: sum)
    sum = UInt64(w2) &+ UInt64(key.word(24)) &+ (sum &>> 32)
    let t2 = UInt32(truncatingIfNeeded: sum)
    sum = UInt64(w3) &+ UInt64(key.word(28)) &+ (sum &>> 32)
    let t3 = UInt32(truncatingIfNeeded: sum)
    var tag = [UInt8](repeating: 0, count: 16)
    for (index, word) in [t0, t1, t2, t3].enumerated() {
      for byte in 0..<4 { tag[index * 4 + byte] = UInt8(truncatingIfNeeded: word >> UInt32(8 * byte)) }
    }
    return tag
  }
}

/// chacha20-poly1305@openssh.com (OpenSSH's PROTOCOL.chacha20poly1305). Of the 64 bytes of key, the first 32 encrypt each
/// packet and make its Poly1305 key; the other 32 encrypt only its length, so reading the length before the tag is checked
/// tells nothing about the rest. The packet's number is the nonce.
struct ChaChaKeys: Sendable {
  private let main: SymmetricKey
  private let header: SymmetricKey

  init(_ key: Data) {
    main = SymmetricKey(data: key.prefix(32))
    header = SymmetricKey(data: key.dropFirst(32).prefix(32))
  }

  /// The packet's number as a 64-bit big-endian nonce, in the two words it fills.
  static func nonce(_ sequence: UInt32) -> (UInt32, UInt32) { (0, sequence.byteSwapped) }

  /// Encrypts or decrypts the four bytes of a packet's length.
  func length(_ bytes: inout Data, sequence: UInt32) {
    bytes.withUnsafeMutableBytes { bytes in header.withUnsafeBytes { ChaCha20.apply(bytes, key: $0, nonce: Self.nonce(sequence), counter: 0) } }
  }

  /// Encrypts or decrypts what follows the length.
  func body(_ bytes: inout Data, sequence: UInt32) {
    bytes.withUnsafeMutableBytes { bytes in main.withUnsafeBytes { ChaCha20.apply(bytes, key: $0, nonce: Self.nonce(sequence), counter: 1) } }
  }

  /// Poly1305 of the encrypted length and body, with the key from the main key's first block.
  func tag(_ sealed: Data, sequence: UInt32) -> Data {
    var key = [UInt8](repeating: 0, count: 32)
    defer { key.wipe() }
    key.withUnsafeMutableBytes { out in main.withUnsafeBytes { ChaCha20.apply(out, key: $0, nonce: Self.nonce(sequence), counter: 0) } }
    return key.withUnsafeBytes { key in sealed.withUnsafeBytes { Data(SSHPoly1305.tag($0, key: key)) } }
  }
}

extension UnsafeRawBufferPointer {
  /// Four bytes from `offset` as a little-endian number.
  fileprivate func word(_ offset: Int) -> UInt32 { UInt32(littleEndian: loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
}
