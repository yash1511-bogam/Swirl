import Foundation
import TorrentCore

/// RC4, as Message Stream Encryption uses it.
struct SwarmRC4: Sendable {
  private var state: [UInt8]
  private var i: UInt8 = 0
  private var j: UInt8 = 0

  init(key: [UInt8]) {
    var state = (0...255).map { UInt8($0) }
    var j: UInt8 = 0
    for i in 0..<256 {
      j = j &+ state[i] &+ key[i % key.count]
      state.swapAt(i, Int(j))
    }
    self.state = state
  }

  mutating func process(_ buffer: UnsafeMutableRawBufferPointer) {
    guard !buffer.isEmpty else { return }
    var i = self.i, j = self.j
    state.withUnsafeMutableBufferPointer { s in
      for index in 0..<buffer.count {
        i = i &+ 1
        j = j &+ s[Int(i)]
        s.swapAt(Int(i), Int(j))
        buffer[index] ^= s[Int(s[Int(i)] &+ s[Int(j)])]
      }
    }
    self.i = i
    self.j = j
  }

  mutating func process(_ bytes: [UInt8]) -> [UInt8] {
    var output = bytes
    output.withUnsafeMutableBytes { process($0) }
    return output
  }

  mutating func discard(_ count: Int) { _ = process([UInt8](repeating: 0, count: count)) }
}

/// Modular exponentiation for the 768-bit Diffie-Hellman of Message Stream Encryption, with Montgomery multiplication on
/// 64-bit limbs. The engine has its own; this one is written separately, so that both have to agree with the standard.
struct Montgomery64: Sendable {
  /// Little-endian limbs.
  private let n: [UInt64]
  private let nPrime: UInt64
  private let r2: [UInt64]
  var limbs: Int { n.count }

  /// - Parameter modulus: Big-endian bytes of an odd number.
  init(modulus: [UInt8]) {
    let n = Self.limbs(fromBigEndian: modulus, count: (modulus.count + 7) / 8)
    self.n = n
    // Newton's iteration doubles the correct bits of n⁻¹ mod 2⁶⁴ each time, from the one bit that's right for any odd n.
    var inverse: UInt64 = 1
    for _ in 0..<6 { inverse = inverse &* (2 &- n[0] &* inverse) }
    nPrime = 0 &- inverse
    // R² mod n, by doubling 1 for 2 × 64 × limbs times.
    var r = [UInt64](repeating: 0, count: n.count + 1)
    r[0] = 1
    for _ in 0..<(2 * 64 * n.count) {
      var carry: UInt64 = 0
      for index in r.indices {
        let next = r[index] >> 63
        r[index] = r[index] << 1 | carry
        carry = next
      }
      if Self.compare(r, n) >= 0 { Self.subtract(&r, n) }
    }
    r2 = Array(r.prefix(n.count))
  }

  /// base^exponent mod n, with big-endian bytes in and out.
  func power(_ base: [UInt8], _ exponent: [UInt8]) -> [UInt8] {
    var b = Self.limbs(fromBigEndian: Array(base.suffix(limbs * 8)), count: limbs + 1)
    while Self.compare(b, n) >= 0 { Self.subtract(&b, n) }
    let baseM = multiply(Array(b.prefix(limbs)), r2)
    var one = [UInt64](repeating: 0, count: limbs)
    one[0] = 1
    var x = multiply(one, r2)
    for byte in exponent {
      for bit in (0..<8).reversed() {
        x = multiply(x, x)
        if byte >> UInt8(bit) & 1 == 1 { x = multiply(x, baseM) }
      }
    }
    return Self.bigEndianBytes(multiply(x, one), byteCount: limbs * 8)
  }

  /// a × b × R⁻¹ mod n (CIOS), for a and b below n.
  private func multiply(_ a: [UInt64], _ b: [UInt64]) -> [UInt64] {
    let s = limbs
    var t = [UInt64](repeating: 0, count: s + 2)
    for i in 0..<s {
      var carry: UInt64 = 0
      for j in 0..<s {
        let (high, low) = a[j].multipliedFullWidth(by: b[i])
        let (sum1, overflow1) = low.addingReportingOverflow(t[j])
        let (sum2, overflow2) = sum1.addingReportingOverflow(carry)
        t[j] = sum2
        // The whole sum fits in 128 bits, so this can't overflow.
        carry = high &+ (overflow1 ? 1 : 0) &+ (overflow2 ? 1 : 0)
      }
      let (top, topOverflow) = t[s].addingReportingOverflow(carry)
      t[s] = top
      t[s + 1] = topOverflow ? 1 : 0

      let m = t[0] &* nPrime
      let (high0, low0) = m.multipliedFullWidth(by: n[0])
      carry = high0 &+ (low0.addingReportingOverflow(t[0]).overflow ? 1 : 0)
      for j in 1..<s {
        let (high, low) = m.multipliedFullWidth(by: n[j])
        let (sum1, overflow1) = low.addingReportingOverflow(t[j])
        let (sum2, overflow2) = sum1.addingReportingOverflow(carry)
        t[j - 1] = sum2
        carry = high &+ (overflow1 ? 1 : 0) &+ (overflow2 ? 1 : 0)
      }
      let (last, lastOverflow) = t[s].addingReportingOverflow(carry)
      t[s - 1] = last
      t[s] = t[s + 1] &+ (lastOverflow ? 1 : 0)
      t[s + 1] = 0
    }
    var result = Array(t.prefix(s + 1))
    if Self.compare(result, n) >= 0 { Self.subtract(&result, n) }
    return Array(result.prefix(s))
  }

  static func limbs(fromBigEndian bytes: [UInt8], count: Int) -> [UInt64] {
    var limbs = [UInt64](repeating: 0, count: count)
    for (index, byte) in bytes.reversed().enumerated() where index / 8 < count {
      limbs[index / 8] |= UInt64(byte) << UInt64(8 * (index % 8))
    }
    return limbs
  }

  static func bigEndianBytes(_ limbs: [UInt64], byteCount: Int) -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: byteCount)
    for index in 0..<byteCount {
      let limb = index / 8 < limbs.count ? limbs[index / 8] : 0
      bytes[byteCount - 1 - index] = UInt8(truncatingIfNeeded: limb >> UInt64(8 * (index % 8)))
    }
    return bytes
  }

  /// Compares `a`, which may be a limb longer, with `b`.
  static func compare(_ a: [UInt64], _ b: [UInt64]) -> Int {
    for index in (0..<max(a.count, b.count)).reversed() {
      let x = index < a.count ? a[index] : 0, y = index < b.count ? b[index] : 0
      if x != y { return x < y ? -1 : 1 }
    }
    return 0
  }

  static func subtract(_ a: inout [UInt64], _ b: [UInt64]) {
    var borrow: UInt64 = 0
    for index in a.indices {
      let (difference1, underflow1) = a[index].subtractingReportingOverflow(index < b.count ? b[index] : 0)
      let (difference2, underflow2) = difference1.subtractingReportingOverflow(borrow)
      a[index] = difference2
      borrow = (underflow1 || underflow2) ? 1 : 0
    }
  }
}

/// The side of Message Stream Encryption that answers, as the engine's outgoing connections need it.
enum SwarmMSE {
  /// The 768-bit prime of the standard.
  static let prime: [UInt8] = hex(
    "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A63A36210000000000090563"
  )
  static let modulus = Montgomery64(modulus: prime)
  static let rc4: UInt32 = 0x02
  static let plaintext: UInt32 = 0x01
  /// The most padding the standard allows.
  static let maximumPad = 512

  static func sha1(_ parts: [UInt8]...) -> [UInt8] { [UInt8](Hashing.sha1(Data(parts.joined()))) }

  static func random(_ count: Int) -> [UInt8] {
    var generator = SystemRandomNumberGenerator()
    return (0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) }
  }

  /// Answers an encrypted handshake whose first bytes were already read. Returns what the other side sent along with it,
  /// usually its BitTorrent handshake, and the torrent it's for. Nil if anything is wrong, which ends the connection.
  static func respond(_ stream: PeerStream, first: [UInt8], torrents: [Data], allowPlaintext: Bool) -> (payload: [UInt8], torrent: Data)? {
    var ya = first
    if ya.count < 96 {
      guard let rest = stream.read(exactly: 96 - ya.count) else { return nil }
      ya += rest
    }
    let privateKey = random(20)
    let publicKey = modulus.power([2], privateKey)
    guard stream.write(publicKey + random(Int.random(in: 0...64))) else { return nil }
    let secret = modulus.power(Array(ya.prefix(96)), privateKey)

    // The other side's padding, then a hash that only someone with the secret can make.
    let req1 = sha1(Array("req1".utf8), secret)
    var window: [UInt8] = Array(ya.dropFirst(96))
    while window.count < 20 || Array(window.suffix(20)) != req1 {
      guard window.count < maximumPad + 20, let byte = stream.read(exactly: 1) else { return nil }
      window += byte
    }
    guard let obfuscated = stream.read(exactly: 20) else { return nil }
    let req3 = sha1(Array("req3".utf8), secret)
    let req2 = zip(obfuscated, req3).map { $0 ^ $1 }
    guard let torrent = torrents.first(where: { sha1(Array("req2".utf8), [UInt8]($0)) == req2 }) else { return nil }
    let skey = [UInt8](torrent)

    var decrypt = SwarmRC4(key: sha1(Array("keyA".utf8), secret, skey))
    decrypt.discard(1024)
    var encrypt = SwarmRC4(key: sha1(Array("keyB".utf8), secret, skey))
    encrypt.discard(1024)
    func take(_ count: Int) -> [UInt8]? { stream.read(exactly: count).map { decrypt.process($0) } }
    func number(_ bytes: [UInt8]) -> UInt32 { bytes.reduce(0) { $0 << 8 | UInt32($1) } }

    guard take(8) == [UInt8](repeating: 0, count: 8), let provide = take(4).map(number), let padC = take(2).map(number),
      padC <= maximumPad, take(Int(padC)) != nil, let length = take(2).map(number), length <= 4_096, let payload = take(Int(length))
    else { return nil }
    let select: UInt32
    if provide & rc4 != 0 {
      select = rc4
    } else if provide & plaintext != 0, allowPlaintext {
      select = plaintext
    } else {
      return nil
    }
    var reply = [UInt8](repeating: 0, count: 8)
    Wire.append(select, to: &reply)
    reply += [0, 0]
    guard stream.write(encrypt.process(reply)) else { return nil }
    if select == rc4 { stream.startCiphers(read: decrypt, write: encrypt) }
    return (payload, torrent)
  }

  static func hex(_ text: String) -> [UInt8] {
    var bytes: [UInt8] = []
    var high: UInt8?
    for character in text.utf8 {
      let value: UInt8
      switch character {
      case UInt8(ascii: "0")...UInt8(ascii: "9"): value = character - UInt8(ascii: "0")
      case UInt8(ascii: "A")...UInt8(ascii: "F"): value = character - UInt8(ascii: "A") + 10
      case UInt8(ascii: "a")...UInt8(ascii: "f"): value = character - UInt8(ascii: "a") + 10
      default: continue
      }
      if let first = high {
        bytes.append(first << 4 | value)
        high = nil
      } else {
        high = value
      }
    }
    return bytes
  }
}
