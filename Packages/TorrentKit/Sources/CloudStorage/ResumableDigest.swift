#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation

/// MD5 (RFC 1321), SHA-1 and SHA-256 (FIPS 180-4) of a whole file, written out here because a checkpoint has to keep how far
/// they got, and the system's own don't tell. A file that goes on after Swirl was started again is then still compared with
/// what the service states of it. They're slower than the system's, so parts and files that go at once use those instead.
struct ResumableDigest: Sendable, Equatable {
  enum Kind: Sendable, Equatable {
    case md5, sha1, sha256

    init?(_ checksum: Checksum) {
      switch checksum {
      case .md5: self = .md5
      case .sha1: self = .sha1
      case .sha256: self = .sha256
      case .crc32, .crc32c: return nil
      }
    }

    var checksum: Checksum {
      switch self {
      case .md5: .md5
      case .sha1: .sha1
      case .sha256: .sha256
      }
    }

    /// The words each starts with, from its definition.
    fileprivate var initial: [UInt32] {
      switch self {
      case .md5: [0x6745_2301, 0xEFCD_AB89, 0x98BA_DCFE, 0x1032_5476]
      case .sha1: [0x6745_2301, 0xEFCD_AB89, 0x98BA_DCFE, 0x1032_5476, 0xC3D2_E1F0]
      case .sha256: [0x6A09_E667, 0xBB67_AE85, 0x3C6E_F372, 0xA54F_F53A, 0x510E_527F, 0x9B05_688C, 0x1F83_D9AB, 0x5BE0_CD19]
      }
    }
  }

  /// All three take their input in blocks of 64 bytes.
  static let block = 64

  let kind: Kind
  /// All that's left of the blocks so far.
  private var words: [UInt32]
  /// The start of the next block, fewer than 64 bytes.
  private var pending: [UInt8] = []
  /// How many bytes went in.
  private(set) var length: Int64 = 0

  init(_ kind: Kind) {
    self.kind = kind
    words = kind.initial
  }

  /// From what `state` gave, for a file that's `length` bytes long so far. Nil for anything that doesn't fit: a wrong checksum
  /// would make a good upload look damaged.
  init?(_ kind: Kind, state: String, length: Int64) {
    let parts = state.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 2, parts[0].utf8.count == kind.initial.count * 8, let stated = Int64(parts[1]), stated == length, length >= 0,
      length % Int64(Self.block) == 0, let bytes = Data(hexString: parts[0])
    else { return nil }
    let all = [UInt8](bytes)
    self.kind = kind
    words = stride(from: 0, to: all.count, by: 4).map { index in all[index..<index + 4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) } }
    self.length = length
  }

  /// What a checkpoint keeps: the words in hexadecimal, and how many bytes went in. Nil in the middle of a block, whose start
  /// it would have to keep, and a checkpoint keeps nothing of the file itself. Parts are whole blocks, so that's rare.
  var state: String? {
    guard pending.isEmpty else { return nil }
    return words.map { String(format: "%08x", $0) }.joined() + ".\(length)"
  }

  mutating func update(_ data: Data) {
    guard !data.isEmpty else { return }
    length += Int64(data.count)
    let kind = self.kind
    var words = self.words, pending = self.pending
    data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
      var offset = 0
      if !pending.isEmpty {
        // The block that was begun before is completed first.
        offset = min(Self.block - pending.count, bytes.count)
        pending.append(contentsOf: bytes[0..<offset])
        guard pending.count == Self.block else { return }
        pending.withUnsafeBytes { Self.compress(kind, &words, $0) }
        pending.removeAll(keepingCapacity: true)
      }
      let whole = (bytes.count - offset) / Self.block * Self.block
      if whole > 0 { Self.compress(kind, &words, UnsafeRawBufferPointer(rebasing: bytes[offset..<offset + whole])) }
      pending.append(contentsOf: bytes[(offset + whole)...])
    }
    self.words = words
    self.pending = pending
  }

  /// The checksum of everything so far.
  func finalize() -> Data {
    var words = self.words, tail = self.pending
    // A one bit, zeros up to 8 bytes before the end of a block, and the length in bits in those.
    tail.append(0x80)
    tail.append(contentsOf: repeatElement(UInt8(0), count: (Self.block + 56 - tail.count % Self.block) % Self.block))
    let bits = UInt64(bitPattern: length) &* 8
    for index in 0..<8 {
      // MD5 writes its numbers with the least significant byte first, the SHAs with the most significant one.
      let shift = kind == .md5 ? index * 8 : (7 - index) * 8
      tail.append(UInt8(truncatingIfNeeded: bits >> UInt64(shift)))
    }
    tail.withUnsafeBytes { Self.compress(kind, &words, $0) }
    var result = Data(capacity: words.count * 4)
    for word in words {
      let ordered = kind == .md5 ? word.littleEndian : word.bigEndian
      withUnsafeBytes(of: ordered) { result.append(contentsOf: $0) }
    }
    return result
  }

  /// Whether all three give the same as the system's own, for lengths around the ends of blocks and in two steps. A wrong
  /// checksum would make a good upload look damaged, and those are removed: so Swirl's own are only used once they agree.
  static let isSound: Bool = {
    let sample = Data((0..<300).map { UInt8(truncatingIfNeeded: $0 &* 167 &+ 13) })
    return [0, 1, 55, 56, 63, 64, 65, 119, 120, 128, 300].allSatisfy { count in
      let bytes = sample.prefix(count)
      func own(_ kind: Kind) -> Data {
        var digest = ResumableDigest(kind)
        digest.update(bytes.prefix(count / 3))
        digest.update(bytes.dropFirst(count / 3))
        return digest.finalize()
      }
      return own(.md5) == Data(Insecure.MD5.hash(data: bytes)) && own(.sha1) == Data(Insecure.SHA1.hash(data: bytes))
        && own(.sha256) == Data(SHA256.hash(data: bytes))
    }
  }()

  // MARK: Blocks

  /// Takes in whole blocks.
  private static func compress(_ kind: Kind, _ words: inout [UInt32], _ blocks: UnsafeRawBufferPointer) {
    switch kind {
    case .md5: md5(&words, blocks)
    case .sha1: sha1(&words, blocks)
    case .sha256: sha256(&words, blocks)
    }
  }

  @inline(__always) private static func left(_ value: UInt32, _ count: UInt32) -> UInt32 { value &<< count | value &>> (32 &- count) }
  @inline(__always) private static func right(_ value: UInt32, _ count: UInt32) -> UInt32 { value &>> count | value &<< (32 &- count) }

  /// RFC 1321's table, the integer part of 2^32 times the sine of 1 to 64.
  private static let sines: [UInt32] = [
    0xD76A_A478, 0xE8C7_B756, 0x2420_70DB, 0xC1BD_CEEE, 0xF57C_0FAF, 0x4787_C62A, 0xA830_4613, 0xFD46_9501,
    0x6980_98D8, 0x8B44_F7AF, 0xFFFF_5BB1, 0x895C_D7BE, 0x6B90_1122, 0xFD98_7193, 0xA679_438E, 0x49B4_0821,
    0xF61E_2562, 0xC040_B340, 0x265E_5A51, 0xE9B6_C7AA, 0xD62F_105D, 0x0244_1453, 0xD8A1_E681, 0xE7D3_FBC8,
    0x21E1_CDE6, 0xC337_07D6, 0xF4D5_0D87, 0x455A_14ED, 0xA9E3_E905, 0xFCEF_A3F8, 0x676F_02D9, 0x8D2A_4C8A,
    0xFFFA_3942, 0x8771_F681, 0x6D9D_6122, 0xFDE5_380C, 0xA4BE_EA44, 0x4BDE_CFA9, 0xF6BB_4B60, 0xBEBF_BC70,
    0x289B_7EC6, 0xEAA1_27FA, 0xD4EF_3085, 0x0488_1D05, 0xD9D4_D039, 0xE6DB_99E5, 0x1FA2_7CF8, 0xC4AC_5665,
    0xF429_2244, 0x432A_FF97, 0xAB94_23A7, 0xFC93_A039, 0x655B_59C3, 0x8F0C_CC92, 0xFFEF_F47D, 0x8584_5DD1,
    0x6FA8_7E4F, 0xFE2C_E6E0, 0xA301_4314, 0x4E08_11A1, 0xF753_7E82, 0xBD3A_F235, 0x2AD7_D2BB, 0xEB86_D391,
  ]

  /// How far MD5 turns in each of its 64 steps: four amounts for each of its four rounds.
  private static let turns: [UInt32] = {
    let rounds: [[UInt32]] = [[7, 12, 17, 22], [5, 9, 14, 20], [4, 11, 16, 23], [6, 10, 15, 21]]
    return (0..<64).map { rounds[$0 >> 4][$0 & 3] }
  }()

  private static func md5(_ words: inout [UInt32], _ blocks: UnsafeRawBufferPointer) {
    var a0 = words[0], b0 = words[1], c0 = words[2], d0 = words[3]
    sines.withUnsafeBufferPointer { sines in
      turns.withUnsafeBufferPointer { turns in
        var start = 0
        while start < blocks.count {
          var a = a0, b = b0, c = c0, d = d0
          for step in 0..<64 {
            var f: UInt32
            let word: Int
            switch step >> 4 {
            case 0:
              f = (b & c) | (~b & d)
              word = step
            case 1:
              f = (d & b) | (~d & c)
              word = (5 &* step &+ 1) & 15
            case 2:
              f = b ^ c ^ d
              word = (3 &* step &+ 5) & 15
            default:
              f = c ^ (b | ~d)
              word = (7 &* step) & 15
            }
            f = f &+ a &+ sines[step] &+ UInt32(littleEndian: blocks.loadUnaligned(fromByteOffset: start &+ word &* 4, as: UInt32.self))
            a = d
            d = c
            c = b
            b = b &+ left(f, turns[step])
          }
          a0 = a0 &+ a
          b0 = b0 &+ b
          c0 = c0 &+ c
          d0 = d0 &+ d
          start += block
        }
      }
    }
    words = [a0, b0, c0, d0]
  }

  private static func sha1(_ words: inout [UInt32], _ blocks: UnsafeRawBufferPointer) {
    var h0 = words[0], h1 = words[1], h2 = words[2], h3 = words[3], h4 = words[4]
    withUnsafeTemporaryAllocation(of: UInt32.self, capacity: 80) { w in
      var start = 0
      while start < blocks.count {
        for t in 0..<16 { w[t] = UInt32(bigEndian: blocks.loadUnaligned(fromByteOffset: start &+ t &* 4, as: UInt32.self)) }
        for t in 16..<80 { w[t] = left(w[t &- 3] ^ w[t &- 8] ^ w[t &- 14] ^ w[t &- 16], 1) }
        var a = h0, b = h1, c = h2, d = h3, e = h4
        for t in 0..<80 {
          let f: UInt32, k: UInt32
          switch t {
          case 0..<20:
            f = (b & c) | (~b & d)
            k = 0x5A82_7999
          case 20..<40:
            f = b ^ c ^ d
            k = 0x6ED9_EBA1
          case 40..<60:
            f = (b & c) | (b & d) | (c & d)
            k = 0x8F1B_BCDC
          default:
            f = b ^ c ^ d
            k = 0xCA62_C1D6
          }
          let next = left(a, 5) &+ f &+ e &+ k &+ w[t]
          e = d
          d = c
          c = left(b, 30)
          b = a
          a = next
        }
        h0 = h0 &+ a
        h1 = h1 &+ b
        h2 = h2 &+ c
        h3 = h3 &+ d
        h4 = h4 &+ e
        start += block
      }
    }
    words = [h0, h1, h2, h3, h4]
  }

  /// FIPS 180-4's constants for SHA-256, the first 32 bits of the fractional parts of the cube roots of the first 64 primes.
  private static let roots: [UInt32] = [
    0x428A_2F98, 0x7137_4491, 0xB5C0_FBCF, 0xE9B5_DBA5, 0x3956_C25B, 0x59F1_11F1, 0x923F_82A4, 0xAB1C_5ED5,
    0xD807_AA98, 0x1283_5B01, 0x2431_85BE, 0x550C_7DC3, 0x72BE_5D74, 0x80DE_B1FE, 0x9BDC_06A7, 0xC19B_F174,
    0xE49B_69C1, 0xEFBE_4786, 0x0FC1_9DC6, 0x240C_A1CC, 0x2DE9_2C6F, 0x4A74_84AA, 0x5CB0_A9DC, 0x76F9_88DA,
    0x983E_5152, 0xA831_C66D, 0xB003_27C8, 0xBF59_7FC7, 0xC6E0_0BF3, 0xD5A7_9147, 0x06CA_6351, 0x1429_2967,
    0x27B7_0A85, 0x2E1B_2138, 0x4D2C_6DFC, 0x5338_0D13, 0x650A_7354, 0x766A_0ABB, 0x81C2_C92E, 0x9272_2C85,
    0xA2BF_E8A1, 0xA81A_664B, 0xC24B_8B70, 0xC76C_51A3, 0xD192_E819, 0xD699_0624, 0xF40E_3585, 0x106A_A070,
    0x19A4_C116, 0x1E37_6C08, 0x2748_774C, 0x34B0_BCB5, 0x391C_0CB3, 0x4ED8_AA4A, 0x5B9C_CA4F, 0x682E_6FF3,
    0x748F_82EE, 0x78A5_636F, 0x84C8_7814, 0x8CC7_0208, 0x90BE_FFFA, 0xA450_6CEB, 0xBEF9_A3F7, 0xC671_78F2,
  ]

  private static func sha256(_ words: inout [UInt32], _ blocks: UnsafeRawBufferPointer) {
    var h0 = words[0], h1 = words[1], h2 = words[2], h3 = words[3], h4 = words[4], h5 = words[5], h6 = words[6], h7 = words[7]
    roots.withUnsafeBufferPointer { k in
      withUnsafeTemporaryAllocation(of: UInt32.self, capacity: 64) { w in
        var start = 0
        while start < blocks.count {
          for t in 0..<16 { w[t] = UInt32(bigEndian: blocks.loadUnaligned(fromByteOffset: start &+ t &* 4, as: UInt32.self)) }
          for t in 16..<64 {
            let x = w[t &- 15], y = w[t &- 2]
            let s0 = right(x, 7) ^ right(x, 18) ^ (x &>> 3)
            let s1 = right(y, 17) ^ right(y, 19) ^ (y &>> 10)
            w[t] = w[t &- 16] &+ s0 &+ w[t &- 7] &+ s1
          }
          var a = h0, b = h1, c = h2, d = h3, e = h4, f = h5, g = h6, h = h7
          for t in 0..<64 {
            let t1 = h &+ (right(e, 6) ^ right(e, 11) ^ right(e, 25)) &+ ((e & f) ^ (~e & g)) &+ k[t] &+ w[t]
            let t2 = (right(a, 2) ^ right(a, 13) ^ right(a, 22)) &+ ((a & b) ^ (a & c) ^ (b & c))
            h = g
            g = f
            f = e
            e = d &+ t1
            d = c
            c = b
            b = a
            a = t1 &+ t2
          }
          h0 = h0 &+ a
          h1 = h1 &+ b
          h2 = h2 &+ c
          h3 = h3 &+ d
          h4 = h4 &+ e
          h5 = h5 &+ f
          h6 = h6 &+ g
          h7 = h7 &+ h
          start += block
        }
      }
    }
    words = [h0, h1, h2, h3, h4, h5, h6, h7]
  }
}
