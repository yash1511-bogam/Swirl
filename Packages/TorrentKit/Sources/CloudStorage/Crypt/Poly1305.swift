import Foundation

/// Poly1305, the one-time authenticator of NaCl's secretbox (RFC 8439, section 2.5). The accumulator is kept in five 26-bit
/// limbs, so every product fits in 64 bits, and the final reduction selects with masks instead of branches: it takes the same
/// time whatever the key and message are.
struct Poly1305 {
  static let tagSize = 16

  private let r0, r1, r2, r3, r4: UInt32
  private let s1, s2, s3, s4: UInt32
  private let pad0, pad1, pad2, pad3: UInt32
  private var h0: UInt32 = 0, h1: UInt32 = 0, h2: UInt32 = 0, h3: UInt32 = 0, h4: UInt32 = 0
  /// What's left over of the last update, less than a block.
  private var leftover = [UInt8]()

  /// - Parameter key: 32 bytes, used for one message only.
  init(key: [UInt8]) {
    precondition(key.count == 32, "A Poly1305 key has 32 bytes")
    // r is clamped as the algorithm requires.
    r0 = Self.load(key, 0) & 0x3FF_FFFF
    r1 = (Self.load(key, 3) >> 2) & 0x3FF_FF03
    r2 = (Self.load(key, 6) >> 4) & 0x3FF_C0FF
    r3 = (Self.load(key, 9) >> 6) & 0x3F0_3FFF
    r4 = (Self.load(key, 12) >> 8) & 0x00F_FFFF
    s1 = r1 &* 5
    s2 = r2 &* 5
    s3 = r3 &* 5
    s4 = r4 &* 5
    pad0 = Self.load(key, 16)
    pad1 = Self.load(key, 20)
    pad2 = Self.load(key, 24)
    pad3 = Self.load(key, 28)
  }

  @inline(__always)
  private static func load(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
    UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
  }

  @inline(__always)
  private static func load(_ bytes: UnsafeRawBufferPointer, _ offset: Int) -> UInt32 {
    UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
  }

  mutating func update(_ data: UnsafeRawBufferPointer) {
    var offset = 0
    if !leftover.isEmpty {
      let take = min(16 - leftover.count, data.count)
      leftover += data[0..<take]
      offset = take
      guard leftover.count == 16 else { return }
      let block = leftover
      leftover = []
      block.withUnsafeBytes { process($0, at: 0, isPadded: false) }
    }
    while data.count - offset >= 16 {
      process(data, at: offset, isPadded: false)
      offset += 16
    }
    if offset < data.count { leftover = Array(data[offset...]) }
  }

  mutating func update(_ data: some ContiguousBytes) { data.withUnsafeBytes { update($0) } }

  /// One 16-byte block. The last one of a message that isn't a multiple of 16 is padded with a 1 and zeros, and gets no
  /// high bit of its own.
  @inline(__always)
  private mutating func process(_ m: UnsafeRawBufferPointer, at offset: Int, isPadded: Bool) {
    let high: UInt32 = isPadded ? 0 : 1 << 24
    var h0 = self.h0, h1 = self.h1, h2 = self.h2, h3 = self.h3, h4 = self.h4
    h0 &+= Self.load(m, offset) & 0x3FF_FFFF
    h1 &+= (Self.load(m, offset + 3) >> 2) & 0x3FF_FFFF
    h2 &+= (Self.load(m, offset + 6) >> 4) & 0x3FF_FFFF
    h3 &+= (Self.load(m, offset + 9) >> 6) & 0x3FF_FFFF
    h4 &+= (Self.load(m, offset + 12) >> 8) | high

    let d0 = mul(h0, r0) &+ mul(h1, s4) &+ mul(h2, s3) &+ mul(h3, s2) &+ mul(h4, s1)
    var d1 = mul(h0, r1) &+ mul(h1, r0) &+ mul(h2, s4) &+ mul(h3, s3) &+ mul(h4, s2)
    var d2 = mul(h0, r2) &+ mul(h1, r1) &+ mul(h2, r0) &+ mul(h3, s4) &+ mul(h4, s3)
    var d3 = mul(h0, r3) &+ mul(h1, r2) &+ mul(h2, r1) &+ mul(h3, r0) &+ mul(h4, s4)
    var d4 = mul(h0, r4) &+ mul(h1, r3) &+ mul(h2, r2) &+ mul(h3, r1) &+ mul(h4, r0)

    var carry = d0 >> 26
    h0 = UInt32(truncatingIfNeeded: d0) & 0x3FF_FFFF
    d1 &+= carry
    carry = d1 >> 26
    h1 = UInt32(truncatingIfNeeded: d1) & 0x3FF_FFFF
    d2 &+= carry
    carry = d2 >> 26
    h2 = UInt32(truncatingIfNeeded: d2) & 0x3FF_FFFF
    d3 &+= carry
    carry = d3 >> 26
    h3 = UInt32(truncatingIfNeeded: d3) & 0x3FF_FFFF
    d4 &+= carry
    carry = d4 >> 26
    h4 = UInt32(truncatingIfNeeded: d4) & 0x3FF_FFFF
    h0 &+= UInt32(truncatingIfNeeded: carry) &* 5
    let small = h0 >> 26
    h0 &= 0x3FF_FFFF
    h1 &+= small
    (self.h0, self.h1, self.h2, self.h3, self.h4) = (h0, h1, h2, h3, h4)
  }

  @inline(__always)
  private func mul(_ a: UInt32, _ b: UInt32) -> UInt64 { UInt64(a) &* UInt64(b) }

  /// The 16-byte tag. The authenticator can't be used after this.
  mutating func finalize() -> [UInt8] {
    if !leftover.isEmpty {
      var block = leftover + [1]
      block += [UInt8](repeating: 0, count: 16 - block.count)
      leftover = []
      block.withUnsafeBytes { process($0, at: 0, isPadded: true) }
    }
    var h0 = self.h0, h1 = self.h1, h2 = self.h2, h3 = self.h3, h4 = self.h4
    var carry = h1 >> 26
    h1 &= 0x3FF_FFFF
    h2 &+= carry
    carry = h2 >> 26
    h2 &= 0x3FF_FFFF
    h3 &+= carry
    carry = h3 >> 26
    h3 &= 0x3FF_FFFF
    h4 &+= carry
    carry = h4 >> 26
    h4 &= 0x3FF_FFFF
    h0 &+= carry &* 5
    carry = h0 >> 26
    h0 &= 0x3FF_FFFF
    h1 &+= carry

    // h - p, which is h + 5 - 2^130.
    var g0 = h0 &+ 5
    carry = g0 >> 26
    g0 &= 0x3FF_FFFF
    var g1 = h1 &+ carry
    carry = g1 >> 26
    g1 &= 0x3FF_FFFF
    var g2 = h2 &+ carry
    carry = g2 >> 26
    g2 &= 0x3FF_FFFF
    var g3 = h3 &+ carry
    carry = g3 >> 26
    g3 &= 0x3FF_FFFF
    var g4 = h4 &+ carry &- (1 << 26)

    // h if it's less than p, otherwise h - p, chosen without a branch.
    var mask = (g4 >> 31) &- 1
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

    // The lowest 128 bits, plus the second half of the key.
    let w0 = h0 | (h1 << 26)
    let w1 = (h1 >> 6) | (h2 << 20)
    let w2 = (h2 >> 12) | (h3 << 14)
    let w3 = (h3 >> 18) | (h4 << 8)
    var f = UInt64(w0) &+ UInt64(pad0)
    let t0 = UInt32(truncatingIfNeeded: f)
    f = UInt64(w1) &+ UInt64(pad1) &+ (f >> 32)
    let t1 = UInt32(truncatingIfNeeded: f)
    f = UInt64(w2) &+ UInt64(pad2) &+ (f >> 32)
    let t2 = UInt32(truncatingIfNeeded: f)
    f = UInt64(w3) &+ UInt64(pad3) &+ (f >> 32)
    let t3 = UInt32(truncatingIfNeeded: f)
    return [t0, t1, t2, t3].flatMap { word in (0..<4).map { UInt8(truncatingIfNeeded: word >> ($0 * 8)) } }
  }

  /// The tag of one message.
  static func tag(_ message: some ContiguousBytes, key: [UInt8]) -> [UInt8] {
    var mac = Poly1305(key: key)
    mac.update(message)
    return mac.finalize()
  }

  /// Compares two tags in a time that doesn't depend on where they differ.
  static func same(_ a: some Collection<UInt8>, _ b: some Collection<UInt8>) -> Bool {
    guard a.count == b.count else { return false }
    var difference: UInt8 = 0
    for (x, y) in zip(a, b) { difference |= x ^ y }
    return difference == 0
  }
}
