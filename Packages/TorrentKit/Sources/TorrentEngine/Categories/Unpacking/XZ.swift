#if os(Android)
import Android
import Crypto
#elseif os(Linux)
import Crypto
import Glibc
#else
import CryptoKit
import Darwin
#endif
import Foundation

/// Reads xz files: one stream after another, each block with LZMA2, which is what `xz` and `tar -J` make. Blocks
/// with other filters, such as the ones for programs, aren't read. Every block is checked with what the stream says:
/// CRC-32, CRC-64 or SHA-256.
enum XZ {
  static let magic: [UInt8] = [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]
  /// More than `xz -9` uses. A larger dictionary would be memory that a stranger asks for.
  static let maximumDictionary = 64 << 20
  /// Far more blocks than `xz` makes of the largest files.
  static let maximumBlocks = 1 << 20

  static func decode(_ reader: ByteReader, output: @escaping (UnsafeRawBufferPointer) throws -> Void) throws {
    var streams = 0
    while true {
      if streams > 0 {
        // Between streams and at the end there may be zeros, four at a time.
        var zeros = 0
        while true {
          let byte = try reader.next()
          if byte < 0 {
            guard zeros % 4 == 0 else { throw ArchiveProblem.damaged }
            return
          }
          if byte == 0 {
            zeros += 1
            continue
          }
          guard zeros % 4 == 0 else { throw ArchiveProblem.damaged }
          reader.giveBack([UInt8(byte)])
          break
        }
      }
      try stream(reader, output: output)
      streams += 1
    }
  }

  private static func stream(_ reader: ByteReader, output: @escaping (UnsafeRawBufferPointer) throws -> Void) throws {
    let header = try reader.bytes(12)
    guard Array(header[0..<6]) == magic, header[6] == 0, header[7] & 0xF0 == 0 else { throw ArchiveProblem.damaged }
    guard CRC32.of(Data(header[6..<8])) == header.uint32(at: 8) else { throw ArchiveProblem.damaged }
    let check = Int(header[7] & 0x0F)
    var records: [(unpadded: UInt64, uncompressed: UInt64)] = []
    while true {
      let first = try reader.byte()
      if first == 0 { break }
      // Each block is noted until the index: a stranger's file of countless empty ones would take the memory.
      guard records.count < maximumBlocks else { throw ArchiveProblem.damaged }
      try records.append(block(reader, firstByte: first, check: check, output: output))
    }
    // The index lists the blocks again. It has to say the same.
    var index: [UInt8] = [0]
    func number() throws -> UInt64 {
      var value: UInt64 = 0
      for shift in stride(from: 0, to: 63, by: 7) {
        let byte = try reader.byte()
        index.append(byte)
        if shift > 0, byte == 0 { throw ArchiveProblem.damaged }
        value |= UInt64(byte & 0x7F) << UInt64(shift)
        if byte & 0x80 == 0 { return value }
      }
      throw ArchiveProblem.damaged
    }
    guard try number() == UInt64(records.count) else { throw ArchiveProblem.damaged }
    for record in records {
      guard try number() == record.unpadded, try number() == record.uncompressed else { throw ArchiveProblem.damaged }
    }
    while index.count % 4 != 0 {
      let byte = try reader.byte()
      guard byte == 0 else { throw ArchiveProblem.damaged }
      index.append(byte)
    }
    let indexCheck = try reader.bytes(4)
    guard CRC32.of(Data(index)) == indexCheck.uint32(at: 0) else { throw ArchiveProblem.damaged }
    let footer = try reader.bytes(12)
    guard CRC32.of(Data(footer[4..<10])) == footer.uint32(at: 0) else { throw ArchiveProblem.damaged }
    guard (UInt64(footer.uint32(at: 4)) + 1) * 4 == UInt64(index.count + 4) else { throw ArchiveProblem.damaged }
    guard footer[8] == header[6], footer[9] == header[7], footer[10] == 0x59, footer[11] == 0x5A else { throw ArchiveProblem.damaged }
  }

  /// One block, from its header to its check.
  private static func block(
    _ reader: ByteReader, firstByte: UInt8, check: Int, output: @escaping (UnsafeRawBufferPointer) throws -> Void
  ) throws -> (unpadded: UInt64, uncompressed: UInt64) {
    let headerSize = (Int(firstByte) + 1) * 4
    let header = try [firstByte] + reader.bytes(headerSize - 1)
    let end = headerSize - 4
    guard CRC32.of(Data(header[0..<end])) == header.uint32(at: end) else { throw ArchiveProblem.damaged }
    let flags = header[1]
    guard flags & 0x3C == 0 else { throw ArchiveProblem.damaged }
    var offset = 2
    func number() throws -> UInt64 {
      var value: UInt64 = 0
      for shift in stride(from: 0, to: 63, by: 7) {
        guard offset < end else { throw ArchiveProblem.damaged }
        let byte = header[offset]
        offset += 1
        if shift > 0, byte == 0 { throw ArchiveProblem.damaged }
        value |= UInt64(byte & 0x7F) << UInt64(shift)
        if byte & 0x80 == 0 { return value }
      }
      throw ArchiveProblem.damaged
    }
    let compressedSize: UInt64? = try flags & 0x40 != 0 ? number() : nil
    let uncompressedSize: UInt64? = try flags & 0x80 != 0 ? number() : nil
    let filters = Int(flags & 3) + 1
    var dictionary: Int?
    for filter in 0..<filters {
      let id = try number()
      let size = try number()
      guard size <= UInt64(end - offset) else { throw ArchiveProblem.damaged }
      guard id == 0x21, filter == filters - 1 else { throw ArchiveProblem.unsupported(UnpackError.otherKind) }
      guard size == 1 else { throw ArchiveProblem.damaged }
      let bits = Int(header[offset])
      guard bits <= 40 else { throw ArchiveProblem.damaged }
      dictionary = bits == 40 ? Int(UInt32.max) : (2 | (bits & 1)) << (bits / 2 + 11)
      offset += 1
    }
    guard let dictionary, header[offset..<end].allSatisfy({ $0 == 0 }) else { throw ArchiveProblem.damaged }
    guard dictionary <= maximumDictionary else { throw ArchiveProblem.unsupported(UnpackError.otherKind) }

    let start = reader.consumed
    var crc32 = CRC32(), crc64 = CRC64(), sha = SHA256()
    var produced: UInt64 = 0
    let decoder = LZMA2Decoder(reader: reader, dictionary: dictionary) { part in
      switch check {
      case 1: crc32.update(part)
      case 4: crc64.update(part)
      case 10: sha.update(bufferPointer: part)
      default: break
      }
      produced += UInt64(part.count)
      try output(part)
    }
    try decoder.run()
    let compressed = UInt64(reader.consumed - start)
    if let compressedSize, compressedSize != compressed { throw ArchiveProblem.damaged }
    if let uncompressedSize, uncompressedSize != produced { throw ArchiveProblem.damaged }
    let unpadded = UInt64(headerSize) + compressed
    for _ in 0..<Int((4 - unpadded % 4) % 4) {
      guard try reader.byte() == 0 else { throw ArchiveProblem.damaged }
    }
    let sizes = [0, 4, 4, 4, 8, 8, 8, 16, 16, 16, 32, 32, 32, 64, 64, 64]
    let stored = try reader.bytes(sizes[check])
    switch check {
    case 1: guard stored.uint32(at: 0) == crc32.value else { throw ArchiveProblem.damaged }
    case 4: guard stored.uint64(at: 0) == crc64.value else { throw ArchiveProblem.damaged }
    case 10: guard stored == Array(sha.finalize()) else { throw ArchiveProblem.damaged }
    // Kinds of check that a later xz may add are read past, as xz itself does.
    default: break
    }
    return (unpadded + UInt64(sizes[check]), produced)
  }
}

/// LZMA2 and the LZMA inside it, as `xz` writes them.
final class LZMA2Decoder {
  private let reader: ByteReader
  private let output: (UnsafeRawBufferPointer) throws -> Void

  private let dictionary: UnsafeMutablePointer<UInt8>
  private let size: Int
  private var position = 0
  private var flushed = 0
  /// How much of the dictionary holds something, and how much came out since it was last emptied.
  private var full = 0
  private var total = 0

  private var needsDictionary = true
  private var needsProperties = true
  private var lc = 0, lp = 0, pb = 0
  private var state = 0
  private var rep0 = 0, rep1 = 0, rep2 = 0, rep3 = 0

  private let probabilities: UnsafeMutablePointer<UInt16>
  // Where each group of probabilities starts.
  private static let isMatch = 0
  private static let isRep = 192
  private static let isRep0 = 204
  private static let isRep1 = 216
  private static let isRep2 = 228
  private static let isRep0Long = 240
  private static let distanceSlot = 432
  private static let distanceSpecial = 688
  private static let distanceAlign = 802
  private static let matchLength = 818
  private static let repeatLength = 1332
  private static let literals = 1846
  private static let count = literals + 0x300 * 16

  // The range decoder of the chunk being read.
  private var range: UInt32 = 0
  private var code: UInt32 = 0
  private var packedLeft = 0

  init(reader: ByteReader, dictionary: Int, output: @escaping (UnsafeRawBufferPointer) throws -> Void) {
    self.reader = reader
    self.output = output
    size = max(dictionary, 4096)
    self.dictionary = .allocate(capacity: size)
    probabilities = .allocate(capacity: Self.count)
    probabilities.initialize(repeating: 1024, count: Self.count)
  }

  deinit {
    dictionary.deallocate()
    probabilities.deallocate()
  }

  func run() throws {
    while true {
      let control = try Int(reader.byte())
      if control == 0 {
        try flush()
        return
      }
      if control >= 0xE0 || control == 0x01 {
        needsProperties = true
        needsDictionary = false
        position = 0
        flushed = 0
        full = 0
        total = 0
      } else if needsDictionary {
        throw ArchiveProblem.damaged
      }
      if control >= 0x80 {
        let unpacked = try (control & 0x1F) << 16 + Int(reader.byte()) << 8 + Int(reader.byte()) + 1
        let packed = try Int(reader.byte()) << 8 + Int(reader.byte()) + 1
        if control >= 0xC0 {
          try setProperties(Int(reader.byte()))
          needsProperties = false
          resetState()
        } else if needsProperties {
          throw ArchiveProblem.damaged
        } else if control >= 0xA0 {
          resetState()
        }
        try chunk(unpacked: unpacked, packed: packed)
      } else {
        guard control <= 0x02 else { throw ArchiveProblem.damaged }
        let length = try Int(reader.byte()) << 8 + Int(reader.byte()) + 1
        try copy(length)
      }
      try flush()
    }
  }

  private func setProperties(_ value: Int) throws {
    guard value < 9 * 5 * 5 else { throw ArchiveProblem.damaged }
    lc = value % 9
    lp = (value / 9) % 5
    pb = value / 45
    guard lc + lp <= 4 else { throw ArchiveProblem.damaged }
  }

  private func resetState() {
    state = 0
    rep0 = 0
    rep1 = 0
    rep2 = 0
    rep3 = 0
    probabilities.update(repeating: 1024, count: Self.count)
  }

  // MARK: Dictionary

  @inline(__always)
  private func put(_ byte: UInt8) throws {
    dictionary[position] = byte
    position += 1
    total += 1
    if full < size { full += 1 }
    if position == size {
      try flush()
      position = 0
      flushed = 0
    }
  }

  /// The byte this far back, where 0 is the last one.
  @inline(__always)
  private func byte(back distance: Int) -> UInt8 {
    let index = position - distance - 1
    return dictionary[index < 0 ? index + size : index]
  }

  private func flush() throws {
    guard position > flushed else { return }
    try output(UnsafeRawBufferPointer(start: dictionary + flushed, count: position - flushed))
    flushed = position
  }

  /// A chunk that was stored as it is.
  private func copy(_ length: Int) throws {
    var left = length
    while left > 0 {
      let room = min(left, size - position)
      let read = try reader.read(into: UnsafeMutableRawBufferPointer(start: dictionary + position, count: room))
      guard read > 0 else { throw ArchiveProblem.damaged }
      position += read
      total += read
      full = min(full + read, size)
      left -= read
      if position == size {
        try flush()
        position = 0
        flushed = 0
      }
    }
  }

  // MARK: Range decoder

  @inline(__always)
  private func nextPacked() throws -> UInt32 {
    guard packedLeft > 0 else { throw ArchiveProblem.damaged }
    packedLeft -= 1
    return try UInt32(reader.byte())
  }

  @inline(__always)
  private func normalize() throws {
    if range < 1 << 24 {
      range <<= 8
      code = try (code << 8) | nextPacked()
    }
  }

  @inline(__always)
  private func bit(_ index: Int) throws -> Int {
    try normalize()
    let probability = UInt32(probabilities[index])
    let bound = (range >> 11) &* probability
    if code < bound {
      range = bound
      probabilities[index] = UInt16(probability + ((2048 - probability) >> 5))
      return 0
    }
    range -= bound
    code -= bound
    probabilities[index] = UInt16(probability - (probability >> 5))
    return 1
  }

  /// Reads a symbol of a tree from its highest bit; the result is between `limit` and twice that.
  @inline(__always)
  private func tree(_ base: Int, limit: Int) throws -> Int {
    var symbol = 1
    repeat { symbol = try (symbol << 1) + bit(base + symbol) } while symbol < limit
    return symbol
  }

  /// Adds the bits of a tree that's read from its lowest bit to `value`.
  private func reverseTree(_ base: Int, bits: Int, into value: inout Int) throws {
    var symbol = 1
    for index in 0..<bits {
      let got = try bit(base + symbol)
      symbol = (symbol << 1) + got
      value += got << index
    }
  }

  private func direct(_ bits: Int, into value: inout Int) throws {
    for _ in 0..<bits {
      try normalize()
      range >>= 1
      code &-= range
      let mask = 0 &- (code >> 31)
      code &+= range & mask
      value = (value << 1) + Int(mask &+ 1)
    }
  }

  // MARK: LZMA

  private func chunk(unpacked: Int, packed: Int) throws {
    packedLeft = packed
    guard try nextPacked() == 0 else { throw ArchiveProblem.damaged }
    range = 0xFFFF_FFFF
    code = 0
    for _ in 0..<4 { code = try (code << 8) | nextPacked() }
    let end = total + unpacked
    let positionMask = (1 << pb) - 1
    while total < end {
      let posState = total & positionMask
      if try bit(Self.isMatch + state * 16 + posState) == 0 {
        try literal()
        continue
      }
      var length: Int
      if try bit(Self.isRep + state) == 1 {
        length = try repeatMatch(posState)
      } else {
        length = try match(posState)
      }
      // Matches never reach past a chunk, or before what's there.
      guard rep0 < full, length <= end - total else { throw ArchiveProblem.damaged }
      while length > 0 {
        try put(byte(back: rep0))
        length -= 1
      }
    }
    // The encoder's last normalization, which no further bit asks for, takes the chunk's last byte.
    try normalize()
    guard packedLeft == 0, code == 0 else { throw ArchiveProblem.damaged }
  }

  private func literal() throws {
    let previous = full > 0 ? Int(byte(back: 0)) : 0
    let base = Self.literals + 0x300 * (((total & ((1 << lp) - 1)) << lc) + (previous >> (8 - lc)))
    var symbol = 1
    if state < 7 {
      symbol = try tree(base, limit: 0x100)
    } else {
      guard rep0 < full else { throw ArchiveProblem.damaged }
      var matchByte = Int(byte(back: rep0)) << 1
      var offset = 0x100
      repeat {
        let matchBit = matchByte & offset
        matchByte <<= 1
        if try bit(base + offset + matchBit + symbol) == 1 {
          symbol = (symbol << 1) + 1
          offset &= matchBit
        } else {
          symbol <<= 1
          offset &= ~matchBit
        }
      } while symbol < 0x100
    }
    try put(UInt8(truncatingIfNeeded: symbol))
    state = state <= 3 ? 0 : state <= 9 ? state - 3 : state - 6
  }

  private func match(_ posState: Int) throws -> Int {
    state = state < 7 ? 7 : 10
    rep3 = rep2
    rep2 = rep1
    rep1 = rep0
    let length = try self.length(Self.matchLength, posState)
    let slotBase = Self.distanceSlot + 64 * min(length - 2, 3)
    let slot = try tree(slotBase, limit: 64) - 64
    if slot < 4 {
      rep0 = slot
    } else {
      let bits = (slot >> 1) - 1
      var distance = 2 | (slot & 1)
      if slot < 14 {
        distance <<= bits
        let base = Self.distanceSpecial + distance - slot - 1
        try reverseTree(base, bits: bits, into: &distance)
      } else {
        try direct(bits - 4, into: &distance)
        distance <<= 4
        try reverseTree(Self.distanceAlign, bits: 4, into: &distance)
      }
      // The end marker, which LZMA2 never has, and distances beyond any dictionary.
      guard distance < Int(UInt32.max) else { throw ArchiveProblem.damaged }
      rep0 = distance
    }
    return length
  }

  private func repeatMatch(_ posState: Int) throws -> Int {
    if try bit(Self.isRep0 + state) == 0 {
      if try bit(Self.isRep0Long + state * 16 + posState) == 0 {
        state = state < 7 ? 9 : 11
        return 1
      }
    } else {
      let distance: Int
      if try bit(Self.isRep1 + state) == 0 {
        distance = rep1
      } else {
        if try bit(Self.isRep2 + state) == 0 {
          distance = rep2
        } else {
          distance = rep3
          rep3 = rep2
        }
        rep2 = rep1
      }
      rep1 = rep0
      rep0 = distance
    }
    state = state < 7 ? 8 : 11
    return try length(Self.repeatLength, posState)
  }

  private func length(_ base: Int, _ posState: Int) throws -> Int {
    if try bit(base) == 0 { return try 2 + tree(base + 2 + posState * 8, limit: 8) - 8 }
    if try bit(base + 1) == 0 { return try 10 + tree(base + 130 + posState * 8, limit: 8) - 8 }
    return try 18 + tree(base + 258, limit: 256) - 256
  }
}
