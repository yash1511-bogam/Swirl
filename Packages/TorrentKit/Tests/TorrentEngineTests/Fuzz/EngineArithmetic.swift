import Foundation
@testable import TorrentEngine

/// Whole numbers of any size, as plainly as possible: digits in base 2^32, schoolbook multiplication, and long division one
/// digit at a time. It shares nothing with `MontgomeryModulus`, which it checks: this one is slow and obviously right, that
/// one fast and clever. The engine's tests use it, and the attack tests through a link in Packages/TorrentKit/Fuzz.
struct ReferenceNumber: Equatable, Comparable, CustomStringConvertible {
  /// Little-endian digits, without zeros at the top, so that zero has none.
  private(set) var digits: [UInt32]

  init(digits: [UInt32]) {
    var digits = digits
    while digits.last == 0 { digits.removeLast() }
    self.digits = digits
  }

  init(_ value: UInt64) { self.init(digits: [UInt32(truncatingIfNeeded: value), UInt32(truncatingIfNeeded: value >> 32)]) }

  /// From big-endian bytes, the way the engine writes numbers.
  init(bigEndian bytes: Data) {
    var digits = [UInt32](repeating: 0, count: (bytes.count + 3) / 4)
    for (index, byte) in bytes.reversed().enumerated() { digits[index / 4] |= UInt32(byte) << UInt32(8 * (index % 4)) }
    self.init(digits: digits)
  }

  /// 2^bits − 1.
  static func allOnes(_ bits: Int) -> ReferenceNumber {
    var digits = [UInt32](repeating: .max, count: bits / 32)
    if bits % 32 > 0 { digits.append(UInt32.max >> UInt32(32 - bits % 32)) }
    return ReferenceNumber(digits: digits)
  }

  /// `count` big-endian bytes, with zeros in front. The number has to fit.
  func bigEndian(count: Int) -> Data {
    precondition(bitWidth <= count * 8, "\(self) doesn't fit in \(count) bytes")
    var bytes = [UInt8](repeating: 0, count: count)
    for index in 0..<count where index / 4 < digits.count {
      bytes[count - 1 - index] = UInt8(truncatingIfNeeded: digits[index / 4] >> UInt32(8 * (index % 4)))
    }
    return Data(bytes)
  }

  var isZero: Bool { digits.isEmpty }
  var bitWidth: Int { digits.last.map { digits.count * 32 - $0.leadingZeroBitCount } ?? 0 }
  func bit(_ index: Int) -> Bool { index / 32 < digits.count && digits[index / 32] >> UInt32(index % 32) & 1 == 1 }
  var description: String { "0x" + bigEndian(count: max((bitWidth + 7) / 8, 1)).map { String(format: "%02x", $0) }.joined() }

  private func digit(_ index: Int) -> UInt32 { index < digits.count ? digits[index] : 0 }

  static func < (a: ReferenceNumber, b: ReferenceNumber) -> Bool {
    guard a.digits.count == b.digits.count else { return a.digits.count < b.digits.count }
    for index in a.digits.indices.reversed() where a.digits[index] != b.digits[index] { return a.digits[index] < b.digits[index] }
    return false
  }

  static func + (a: ReferenceNumber, b: ReferenceNumber) -> ReferenceNumber {
    var sum = [UInt32](repeating: 0, count: max(a.digits.count, b.digits.count) + 1)
    var carry: UInt64 = 0
    for index in 0..<sum.count - 1 {
      let total = UInt64(a.digit(index)) + UInt64(b.digit(index)) + carry
      sum[index] = UInt32(truncatingIfNeeded: total)
      carry = total >> 32
    }
    sum[sum.count - 1] = UInt32(carry)
    return ReferenceNumber(digits: sum)
  }

  /// a − b, for a at least b.
  static func - (a: ReferenceNumber, b: ReferenceNumber) -> ReferenceNumber {
    precondition(!(a < b), "\(a) − \(b) is below zero")
    var difference = a.digits
    var borrow: UInt64 = 0
    for index in difference.indices {
      let taken = UInt64(b.digit(index)) + borrow
      let digit = UInt64(difference[index])
      if digit >= taken {
        difference[index] = UInt32(digit - taken)
        borrow = 0
      } else {
        difference[index] = UInt32(digit + (1 << 32) - taken)
        borrow = 1
      }
    }
    return ReferenceNumber(digits: difference)
  }

  /// Schoolbook multiplication: every digit with every digit.
  static func * (a: ReferenceNumber, b: ReferenceNumber) -> ReferenceNumber {
    guard !a.isZero, !b.isZero else { return ReferenceNumber(digits: []) }
    var product = [UInt32](repeating: 0, count: a.digits.count + b.digits.count)
    for i in a.digits.indices {
      var carry: UInt64 = 0
      for j in b.digits.indices {
        let total = UInt64(a.digits[i]) * UInt64(b.digits[j]) + UInt64(product[i + j]) + carry
        product[i + j] = UInt32(truncatingIfNeeded: total)
        carry = total >> 32
      }
      product[i + b.digits.count] = UInt32(carry)
    }
    return ReferenceNumber(digits: product)
  }

  static func % (a: ReferenceNumber, b: ReferenceNumber) -> ReferenceNumber { a.quotientAndRemainder(dividingBy: b).remainder }

  /// The digits moved up by fewer than 32 bits, always with one digit more for what moves out at the top.
  private func shiftedDigits(up bits: Int) -> [UInt32] {
    var result = [UInt32](repeating: 0, count: digits.count + 1)
    for index in digits.indices {
      result[index] |= bits == 0 ? digits[index] : digits[index] << UInt32(bits)
      result[index + 1] = bits == 0 ? 0 : digits[index] >> UInt32(32 - bits)
    }
    return result
  }

  /// Digits moved down by fewer than 32 bits.
  private static func shiftedDown(_ digits: [UInt32], by bits: Int) -> [UInt32] {
    guard bits > 0 else { return digits }
    var result = [UInt32](repeating: 0, count: digits.count)
    for index in digits.indices {
      result[index] = digits[index] >> UInt32(bits)
      if index + 1 < digits.count { result[index] |= digits[index + 1] << UInt32(32 - bits) }
    }
    return result
  }

  /// Long division as on paper, one digit of the quotient at a time: a guess from the top digits, made smaller while the
  /// divisor times it is more than what's left. Both are first moved up until the divisor's top bit is set, which keeps the
  /// guess at most two too large.
  func quotientAndRemainder(dividingBy divisor: ReferenceNumber) -> (quotient: ReferenceNumber, remainder: ReferenceNumber) {
    precondition(!divisor.isZero, "division by zero")
    guard !(self < divisor) else { return (ReferenceNumber(digits: []), self) }
    let n = divisor.digits.count
    let shift = divisor.digits[n - 1].leadingZeroBitCount
    let v = Array(divisor.shiftedDigits(up: shift).prefix(n))
    var u = shiftedDigits(up: shift)
    var quotient = [UInt32](repeating: 0, count: u.count - n)
    for j in stride(from: u.count - n - 1, through: 0, by: -1) {
      let top = UInt64(u[j + n]) << 32 | UInt64(u[j + n - 1])
      var guess = min(top / UInt64(v[n - 1]), UInt64(UInt32.max))
      while true {
        var product = [UInt32](repeating: 0, count: n + 1)
        var carry: UInt64 = 0
        for i in 0..<n {
          let total = UInt64(v[i]) * guess + carry
          product[i] = UInt32(truncatingIfNeeded: total)
          carry = total >> 32
        }
        product[n] = UInt32(carry)
        if !Self.exceeds(product, u, at: j) {
          var borrow: UInt64 = 0
          for i in 0...n {
            let taken = UInt64(product[i]) + borrow
            let digit = UInt64(u[j + i])
            if digit >= taken {
              u[j + i] = UInt32(digit - taken)
              borrow = 0
            } else {
              u[j + i] = UInt32(digit + (1 << 32) - taken)
              borrow = 1
            }
          }
          break
        }
        guess -= 1
      }
      quotient[j] = UInt32(guess)
    }
    return (ReferenceNumber(digits: quotient), ReferenceNumber(digits: Self.shiftedDown(Array(u.prefix(n)), by: shift)))
  }

  /// Whether `product` is more than the digits of `u` from `j` on.
  private static func exceeds(_ product: [UInt32], _ u: [UInt32], at j: Int) -> Bool {
    for i in product.indices.reversed() where product[i] != u[j + i] { return product[i] > u[j + i] }
    return false
  }

  /// self^exponent mod modulus, from the exponent's lowest bit up: the other way round from Montgomery's.
  func power(_ exponent: ReferenceNumber, modulo modulus: ReferenceNumber) -> ReferenceNumber {
    var result = ReferenceNumber(1) % modulus
    var square = self % modulus
    for index in 0..<exponent.bitWidth {
      if exponent.bit(index) { result = result * square % modulus }
      square = square * square % modulus
    }
    return result
  }
}

extension EngineFuzz {
  // MARK: Arithmetic

  /// Message Stream Encryption's own arithmetic (`MontgomeryModulus`) against `ReferenceNumber`, with millions of values over
  /// a night: a modulus of 1 to 96 bytes, made odd, two numbers below it, an exponent of up to 24 bytes, and a base as wide as
  /// the modulus' limbs, also above it. Products and powers have to agree.
  static func montgomery(_ input: Data) throws {
    var bytes = Bytes(input)
    let width = 1 + bytes.number(below: MSE.keyLength)
    func number(_ count: Int) -> Data {
      let taken = bytes.bytes(count)
      return taken + Data(count: count - taken.count)
    }
    var raw = [UInt8](number(width))
    raw[width - 1] |= 1
    let modulus = ReferenceNumber(bigEndian: Data(raw))
    let montgomery = MontgomeryModulus(modulus: Data(raw))
    let size = montgomery.limbs * 4
    let a = ReferenceNumber(bigEndian: number(width)) % modulus
    let b = ReferenceNumber(bigEndian: number(width)) % modulus
    let exponentLength = bytes.number(below: 25)
    let exponent = bytes.bytes(exponentLength)
    let wide = ReferenceNumber(bigEndian: bytes.bytes(size))

    let product = ReferenceNumber(bigEndian: montgomery.product(a.bigEndian(count: size), b.bigEndian(count: size)))
    guard product == a * b % modulus else { throw Violation("\(a) · \(b) mod \(modulus) came out as \(product)") }
    for base in [a, wide] {
      let power = ReferenceNumber(bigEndian: montgomery.power(base.bigEndian(count: size), exponent))
      let expected = base.power(ReferenceNumber(bigEndian: exponent), modulo: modulus)
      guard power == expected else { throw Violation("\(base)^\(ReferenceNumber(bigEndian: exponent)) mod \(modulus) came out as \(power), not \(expected)") }
    }
  }

  static var montgomerySeeds: [Data] {
    [
      Data([0, 95]) + MSE.prime + Data(repeating: 0xFF, count: 96) + Data(repeating: 0x5A, count: 96) + Data([0, 20]) + Data(repeating: 0xC3, count: 20)
        + Data(repeating: 0xFF, count: 96),
      Data([0, 0, 23, 5, 6, 0, 1, 6, 0, 0, 0, 23]),
      Data([0, 4, 0x01, 0, 0, 0, 0x0F]) + Data(repeating: 0xFF, count: 5) + Data([0x12, 0x34, 0x56, 0x78, 0x9A]) + Data([0, 5, 1, 0, 0, 0, 0x0E])
        + Data(repeating: 0xFF, count: 8),
      Data([0, 11]) + Data(count: 11) + Data([0xC5]) + Data(repeating: 0x77, count: 24) + Data([0, 8]) + Data(repeating: 0xFF, count: 8 + 12),
    ]
  }
}
