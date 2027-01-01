import Foundation

/// Salsa20's state: sixteen 32-bit words, after D. J. Bernstein's specification. XSalsa20 encrypts the contents of files
/// that are encrypted like rclone's (`CryptCipher`), and the 8-round core is what scrypt mixes with (`Scrypt`).
///
/// Everything here works on words in registers: no tables, no branches on secret data, so it takes the same time for
/// every key.
struct SalsaState: Sendable, Equatable {
  var s0, s1, s2, s3, s4, s5, s6, s7, s8, s9, s10, s11, s12, s13, s14, s15: UInt32

  /// "expand 32-byte k", the constant of 256-bit keys.
  static let sigma: (UInt32, UInt32, UInt32, UInt32) = (0x6170_7865, 0x3320_646E, 0x7962_2D32, 0x6B20_6574)

  init(
    _ s0: UInt32, _ s1: UInt32, _ s2: UInt32, _ s3: UInt32, _ s4: UInt32, _ s5: UInt32, _ s6: UInt32, _ s7: UInt32,
    _ s8: UInt32, _ s9: UInt32, _ s10: UInt32, _ s11: UInt32, _ s12: UInt32, _ s13: UInt32, _ s14: UInt32, _ s15: UInt32
  ) {
    (self.s0, self.s1, self.s2, self.s3, self.s4, self.s5, self.s6, self.s7) = (s0, s1, s2, s3, s4, s5, s6, s7)
    (self.s8, self.s9, self.s10, self.s11, self.s12, self.s13, self.s14, self.s15) = (s8, s9, s10, s11, s12, s13, s14, s15)
  }

  /// The state for a 256-bit key and 16 bytes of input: the nonce and block counter for Salsa20, or what HSalsa20 hashes.
  init(key: SalsaKey, input n0: UInt32, _ n1: UInt32, _ n2: UInt32, _ n3: UInt32) {
    let k = key
    self.init(
      Self.sigma.0, k.k0, k.k1, k.k2, k.k3, Self.sigma.1, n0, n1, n2, n3, Self.sigma.2, k.k4, k.k5, k.k6, k.k7, Self.sigma.3)
  }

  @inline(__always)
  private static func rotate(_ value: UInt32, _ count: UInt32) -> UInt32 { (value << count) | (value >> (32 - count)) }

  /// The state after `rounds` rounds (an even number), without adding the input back.
  @inline(__always)
  func permuted(rounds: Int) -> SalsaState {
    var x0 = s0, x1 = s1, x2 = s2, x3 = s3, x4 = s4, x5 = s5, x6 = s6, x7 = s7
    var x8 = s8, x9 = s9, x10 = s10, x11 = s11, x12 = s12, x13 = s13, x14 = s14, x15 = s15
    var round = 0
    while round < rounds {
      // Columns.
      x4 ^= Self.rotate(x0 &+ x12, 7)
      x8 ^= Self.rotate(x4 &+ x0, 9)
      x12 ^= Self.rotate(x8 &+ x4, 13)
      x0 ^= Self.rotate(x12 &+ x8, 18)
      x9 ^= Self.rotate(x5 &+ x1, 7)
      x13 ^= Self.rotate(x9 &+ x5, 9)
      x1 ^= Self.rotate(x13 &+ x9, 13)
      x5 ^= Self.rotate(x1 &+ x13, 18)
      x14 ^= Self.rotate(x10 &+ x6, 7)
      x2 ^= Self.rotate(x14 &+ x10, 9)
      x6 ^= Self.rotate(x2 &+ x14, 13)
      x10 ^= Self.rotate(x6 &+ x2, 18)
      x3 ^= Self.rotate(x15 &+ x11, 7)
      x7 ^= Self.rotate(x3 &+ x15, 9)
      x11 ^= Self.rotate(x7 &+ x3, 13)
      x15 ^= Self.rotate(x11 &+ x7, 18)
      // Rows.
      x1 ^= Self.rotate(x0 &+ x3, 7)
      x2 ^= Self.rotate(x1 &+ x0, 9)
      x3 ^= Self.rotate(x2 &+ x1, 13)
      x0 ^= Self.rotate(x3 &+ x2, 18)
      x6 ^= Self.rotate(x5 &+ x4, 7)
      x7 ^= Self.rotate(x6 &+ x5, 9)
      x4 ^= Self.rotate(x7 &+ x6, 13)
      x5 ^= Self.rotate(x4 &+ x7, 18)
      x11 ^= Self.rotate(x10 &+ x9, 7)
      x8 ^= Self.rotate(x11 &+ x10, 9)
      x9 ^= Self.rotate(x8 &+ x11, 13)
      x10 ^= Self.rotate(x9 &+ x8, 18)
      x12 ^= Self.rotate(x15 &+ x14, 7)
      x13 ^= Self.rotate(x12 &+ x15, 9)
      x14 ^= Self.rotate(x13 &+ x12, 13)
      x15 ^= Self.rotate(x14 &+ x13, 18)
      round += 2
    }
    return SalsaState(x0, x1, x2, x3, x4, x5, x6, x7, x8, x9, x10, x11, x12, x13, x14, x15)
  }

  /// Salsa20's hash of the state: the permutation with the input added back, word by word.
  @inline(__always)
  func hashed(rounds: Int) -> SalsaState {
    let x = permuted(rounds: rounds)
    return SalsaState(
      x.s0 &+ s0, x.s1 &+ s1, x.s2 &+ s2, x.s3 &+ s3, x.s4 &+ s4, x.s5 &+ s5, x.s6 &+ s6, x.s7 &+ s7,
      x.s8 &+ s8, x.s9 &+ s9, x.s10 &+ s10, x.s11 &+ s11, x.s12 &+ s12, x.s13 &+ s13, x.s14 &+ s14, x.s15 &+ s15)
  }

  /// Xors the state, as 64 little-endian bytes, into `count` bytes at `offset`, starting with byte `skip` of the state.
  @inline(__always)
  func xor(into buffer: UnsafeMutableRawBufferPointer, at offset: Int, count: Int, skipping skip: Int = 0) {
    if skip == 0, count == 64 {
      xorWord(s0, buffer, offset)
      xorWord(s1, buffer, offset + 4)
      xorWord(s2, buffer, offset + 8)
      xorWord(s3, buffer, offset + 12)
      xorWord(s4, buffer, offset + 16)
      xorWord(s5, buffer, offset + 20)
      xorWord(s6, buffer, offset + 24)
      xorWord(s7, buffer, offset + 28)
      xorWord(s8, buffer, offset + 32)
      xorWord(s9, buffer, offset + 36)
      xorWord(s10, buffer, offset + 40)
      xorWord(s11, buffer, offset + 44)
      xorWord(s12, buffer, offset + 48)
      xorWord(s13, buffer, offset + 52)
      xorWord(s14, buffer, offset + 56)
      xorWord(s15, buffer, offset + 60)
      return
    }
    // A block that's cut by the start or the end of the data goes byte by byte.
    let bytes = self.bytes
    for index in 0..<count { buffer[offset + index] ^= bytes[skip + index] }
  }

  @inline(__always)
  private func xorWord(_ word: UInt32, _ buffer: UnsafeMutableRawBufferPointer, _ offset: Int) {
    let value = buffer.loadUnaligned(fromByteOffset: offset, as: UInt32.self) ^ word.littleEndian
    buffer.storeBytes(of: value, toByteOffset: offset, as: UInt32.self)
  }

  var words: [UInt32] { [s0, s1, s2, s3, s4, s5, s6, s7, s8, s9, s10, s11, s12, s13, s14, s15] }

  /// The 64 bytes, each word little-endian.
  var bytes: [UInt8] { words.flatMap { word in (0..<4).map { UInt8(truncatingIfNeeded: word >> ($0 * 8)) } } }
}

/// A 256-bit key as eight little-endian words.
struct SalsaKey: Sendable, Equatable {
  var k0, k1, k2, k3, k4, k5, k6, k7: UInt32

  init(_ k0: UInt32, _ k1: UInt32, _ k2: UInt32, _ k3: UInt32, _ k4: UInt32, _ k5: UInt32, _ k6: UInt32, _ k7: UInt32) {
    (self.k0, self.k1, self.k2, self.k3, self.k4, self.k5, self.k6, self.k7) = (k0, k1, k2, k3, k4, k5, k6, k7)
  }

  /// From exactly 32 bytes.
  init(_ bytes: some Collection<UInt8>) {
    precondition(bytes.count == 32, "A Salsa20 key has 32 bytes")
    let words = SalsaKey.words(Array(bytes))
    self.init(words[0], words[1], words[2], words[3], words[4], words[5], words[6], words[7])
  }

  /// Little-endian words of bytes whose count is a multiple of four.
  static func words(_ bytes: [UInt8]) -> [UInt32] {
    stride(from: 0, to: bytes.count, by: 4).map { index in
      UInt32(bytes[index]) | UInt32(bytes[index + 1]) << 8 | UInt32(bytes[index + 2]) << 16 | UInt32(bytes[index + 3]) << 24
    }
  }
}

enum Salsa20 {
  /// HSalsa20: hashes 16 bytes under a key into a new key, which is how XSalsa20 makes room for a 24-byte nonce.
  static func hsalsa20(key: SalsaKey, input: [UInt8]) -> SalsaKey {
    precondition(input.count == 16, "HSalsa20 hashes 16 bytes")
    let n = SalsaKey.words(input)
    let x = SalsaState(key: key, input: n[0], n[1], n[2], n[3]).permuted(rounds: 20)
    return SalsaKey(x.s0, x.s5, x.s10, x.s15, x.s6, x.s7, x.s8, x.s9)
  }

  /// Xors XSalsa20's key stream for this key and 24-byte nonce into `buffer`, starting `position` bytes into the stream.
  static func xsalsa20(_ buffer: UnsafeMutableRawBufferPointer, key: SalsaKey, nonce: [UInt8], position: UInt64 = 0) {
    precondition(nonce.count == 24, "XSalsa20 takes a 24-byte nonce")
    let subkey = hsalsa20(key: key, input: Array(nonce[0..<16]))
    let n = SalsaKey.words(Array(nonce[16..<24]))
    salsa20(buffer, key: subkey, nonce: (n[0], n[1]), position: position)
  }

  /// Xors Salsa20/20's key stream for this key and 8-byte nonce into `buffer`, starting `position` bytes into the stream.
  static func salsa20(_ buffer: UnsafeMutableRawBufferPointer, key: SalsaKey, nonce: (UInt32, UInt32), position: UInt64 = 0) {
    var block = position / 64
    var skip = Int(position % 64)
    var offset = 0
    while offset < buffer.count {
      let input = SalsaState(key: key, input: nonce.0, nonce.1, UInt32(truncatingIfNeeded: block), UInt32(truncatingIfNeeded: block >> 32))
      let count = min(64 - skip, buffer.count - offset)
      input.hashed(rounds: 20).xor(into: buffer, at: offset, count: count, skipping: skip)
      offset += count
      skip = 0
      block &+= 1
    }
  }
}
