import Foundation

/// Numbers modulo p = 2^255 - 19, the field of Curve25519, in five limbs of 51 bits.
///
/// CryptoKit does the X25519 itself. What it doesn't have is the map from a hash to a point that CPace needs (Elligator 2),
/// so that map is here. Its input comes from the pairing code, so nothing branches on the values: only the exponents, which
/// are constants, decide the order of the operations.
struct Field25519 {
  private(set) var l0, l1, l2, l3, l4: UInt64

  private static let mask: UInt64 = (1 << 51) - 1

  static let zero = Field25519(0, 0, 0, 0, 0)
  static let one = Field25519(1, 0, 0, 0, 0)

  init(_ l0: UInt64, _ l1: UInt64, _ l2: UInt64, _ l3: UInt64, _ l4: UInt64) {
    self.l0 = l0
    self.l1 = l1
    self.l2 = l2
    self.l3 = l3
    self.l4 = l4
  }

  /// A number below 2^51.
  init(small value: UInt64) { self.init(value & Self.mask, 0, 0, 0, 0) }

  /// 32 bytes, little-endian, without their highest bit, as RFC 7748 reads a u-coordinate. A value from p to 2^255 - 1 is
  /// the same as that value minus p.
  init(bytes: [UInt8]) {
    precondition(bytes.count == 32)
    func load(_ offset: Int) -> UInt64 {
      var value: UInt64 = 0
      for index in 0..<8 { value |= UInt64(bytes[offset + index]) << (8 * index) }
      return value
    }
    self.init(
      load(0) & Self.mask, (load(6) >> 3) & Self.mask, (load(12) >> 6) & Self.mask, (load(19) >> 1) & Self.mask, (load(24) >> 12) & Self.mask)
  }

  /// Every limb below 2^51 again (the second may be one more), with the same value.
  private mutating func carry() {
    var c = l0 >> 51
    l0 &= Self.mask
    l1 += c
    c = l1 >> 51
    l1 &= Self.mask
    l2 += c
    c = l2 >> 51
    l2 &= Self.mask
    l3 += c
    c = l3 >> 51
    l3 &= Self.mask
    l4 += c
    c = l4 >> 51
    l4 &= Self.mask
    // 2^255 is 19 modulo p.
    l0 += c * 19
    c = l0 >> 51
    l0 &= Self.mask
    l1 += c
  }

  static func + (a: Field25519, b: Field25519) -> Field25519 {
    var sum = Field25519(a.l0 + b.l0, a.l1 + b.l1, a.l2 + b.l2, a.l3 + b.l3, a.l4 + b.l4)
    sum.carry()
    return sum
  }

  /// 4p is added first, so no limb goes below zero.
  static func - (a: Field25519, b: Field25519) -> Field25519 {
    let low: UInt64 = 0x1F_FFFF_FFFF_FFB4, high: UInt64 = 0x1F_FFFF_FFFF_FFFC
    var difference = Field25519(a.l0 + low - b.l0, a.l1 + high - b.l1, a.l2 + high - b.l2, a.l3 + high - b.l3, a.l4 + high - b.l4)
    difference.carry()
    return difference
  }

  static func * (a: Field25519, b: Field25519) -> Field25519 {
    func product(_ x: UInt64, _ y: UInt64) -> UInt128 { UInt128(x) * UInt128(y) }
    let b1 = b.l1 * 19, b2 = b.l2 * 19, b3 = b.l3 * 19, b4 = b.l4 * 19
    var t0 = product(a.l0, b.l0) + product(a.l1, b4) + product(a.l2, b3) + product(a.l3, b2) + product(a.l4, b1)
    var t1 = product(a.l0, b.l1) + product(a.l1, b.l0) + product(a.l2, b4) + product(a.l3, b3) + product(a.l4, b2)
    var t2 = product(a.l0, b.l2) + product(a.l1, b.l1) + product(a.l2, b.l0) + product(a.l3, b4) + product(a.l4, b3)
    var t3 = product(a.l0, b.l3) + product(a.l1, b.l2) + product(a.l2, b.l1) + product(a.l3, b.l0) + product(a.l4, b4)
    var t4 = product(a.l0, b.l4) + product(a.l1, b.l3) + product(a.l2, b.l2) + product(a.l3, b.l1) + product(a.l4, b.l0)
    let mask = UInt128(Self.mask)
    var c = t0 >> 51
    t0 &= mask
    t1 += c
    c = t1 >> 51
    t1 &= mask
    t2 += c
    c = t2 >> 51
    t2 &= mask
    t3 += c
    c = t3 >> 51
    t3 &= mask
    t4 += c
    c = t4 >> 51
    t4 &= mask
    t0 += c * 19
    c = t0 >> 51
    t0 &= mask
    t1 += c
    return Field25519(UInt64(t0), UInt64(t1), UInt64(t2), UInt64(t3), UInt64(t4))
  }

  /// The value to a power whose bits, little-endian, are `exponent`.
  func power(_ exponent: [UInt8]) -> Field25519 {
    var result = Field25519.one
    for bit in stride(from: exponent.count * 8 - 1, through: 0, by: -1) {
      result = result * result
      if (exponent[bit / 8] >> UInt8(bit % 8)) & 1 == 1 { result = result * self }
    }
    return result
  }

  /// p - 2, so that x^(p-2) is 1/x.
  private static let inverseExponent: [UInt8] = [0xEB] + [UInt8](repeating: 0xFF, count: 30) + [0x7F]
  /// (p - 1) / 2, so that x to it is 1 for a square, p - 1 for any other number, and 0 for 0.
  private static let legendreExponent: [UInt8] = [0xF6] + [UInt8](repeating: 0xFF, count: 30) + [0x3F]

  /// 1/x, and 0 for 0.
  var inverse: Field25519 { power(Self.inverseExponent) }

  /// Whether the number has a square root in the field. Zero has one.
  var isSquare: Bool { !Self.isEqual(power(Self.legendreExponent).bytes, (Field25519.zero - Field25519.one).bytes) }

  /// The one of the two, without a branch.
  static func choose(_ first: Field25519, _ second: Field25519, first isFirst: Bool) -> Field25519 {
    let pick = 0 &- UInt64(isFirst ? 1 : 0), keep = ~pick
    return Field25519(
      first.l0 & pick | second.l0 & keep, first.l1 & pick | second.l1 & keep, first.l2 & pick | second.l2 & keep, first.l3 & pick | second.l3 & keep,
      first.l4 & pick | second.l4 & keep)
  }

  static func isEqual(_ a: [UInt8], _ b: [UInt8]) -> Bool {
    guard a.count == b.count else { return false }
    var difference: UInt8 = 0
    for index in a.indices { difference |= a[index] ^ b[index] }
    return difference == 0
  }

  /// The canonical 32 bytes, little-endian, of a number below p.
  var bytes: [UInt8] {
    var t = self
    t.carry()
    t.carry()
    // Now 0 <= t < 2^255. Adding 19 shows whether it was p or more: then it goes past 2^255.
    t.l0 += 19
    t.carry()
    // From here on it's offset by 19, and adding 2^255 - 19 and dropping 2^255 takes that away again.
    t.l0 += (1 << 51) - 19
    t.l1 += (1 << 51) - 1
    t.l2 += (1 << 51) - 1
    t.l3 += (1 << 51) - 1
    t.l4 += (1 << 51) - 1
    t.l1 += t.l0 >> 51
    t.l0 &= Self.mask
    t.l2 += t.l1 >> 51
    t.l1 &= Self.mask
    t.l3 += t.l2 >> 51
    t.l2 &= Self.mask
    t.l4 += t.l3 >> 51
    t.l3 &= Self.mask
    t.l4 &= Self.mask
    let words = [t.l0 | t.l1 << 51, t.l1 >> 13 | t.l2 << 38, t.l2 >> 26 | t.l3 << 25, t.l3 >> 39 | t.l4 << 12]
    var result = [UInt8]()
    result.reserveCapacity(32)
    for word in words {
      for index in 0..<8 { result.append(UInt8(truncatingIfNeeded: word >> (8 * index))) }
    }
    return result
  }
}

/// Elligator 2 for Curve25519 (RFC 9380, section 6.7.1, with Z = 2), as CPace uses it: only the u-coordinate.
enum Elligator2 {
  private static let a = Field25519(small: 486_662)

  static func map(_ r: Field25519) -> [UInt8] {
    // 1 + 2r² is never 0, since -1/2 has no square root in this field.
    let denominator = Field25519.one + Field25519(small: 2) * r * r
    let x1 = (Field25519.zero - a) * denominator.inverse
    let gx1 = x1 * x1 * x1 + a * x1 * x1 + x1
    let x2 = Field25519.zero - x1 - a
    return Field25519.choose(x1, x2, first: gx1.isSquare).bytes
  }
}
