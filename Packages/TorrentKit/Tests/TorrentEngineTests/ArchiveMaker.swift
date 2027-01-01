import Foundation
@testable import TorrentEngine

/// Makes archives byte by byte, also broken and hostile ones, so that the tests know exactly what's in them.
enum ArchiveMaker {
  // MARK: DEFLATE

  /// Stored blocks, which every inflater has to read.
  static func stored(_ data: Data) -> Data {
    var out = Data()
    var rest = data[...]
    repeat {
      let part = rest.prefix(65_535)
      rest = rest.dropFirst(part.count)
      let length = UInt16(part.count)
      out.append(rest.isEmpty ? 1 : 0)
      out.append(contentsOf: [UInt8(length & 0xFF), UInt8(length >> 8), UInt8(~length & 0xFF), UInt8(~length >> 8)])
      out.append(part)
    } while !rest.isEmpty
    return out
  }

  enum Symbol {
    case literal(UInt8)
    /// Length 3…258, distance 1…32768.
    case match(length: Int, distance: Int)
  }

  /// One block with the fixed codes of RFC 1951.
  static func fixed(_ symbols: [Symbol]) -> Data {
    var bits = BitWriter()
    bits.write(1, count: 1)
    bits.write(1, count: 2)
    func code(_ symbol: Int) {
      switch symbol {
      case 0...143: bits.writeCode(0x30 + symbol, length: 8)
      case 144...255: bits.writeCode(0x190 + symbol - 144, length: 9)
      case 256...279: bits.writeCode(symbol - 256, length: 7)
      default: bits.writeCode(0xC0 + symbol - 280, length: 8)
      }
    }
    for symbol in symbols {
      switch symbol {
      case .literal(let byte): code(Int(byte))
      case .match(let length, let distance):
        let index = Inflater.lengthBase.lastIndex { $0 <= length }!
        code(257 + index)
        bits.write(length - Inflater.lengthBase[index], count: Inflater.lengthExtra[index])
        let distanceIndex = Inflater.distanceBase.lastIndex { $0 <= distance }!
        bits.writeCode(distanceIndex, length: 5)
        bits.write(distance - Inflater.distanceBase[distanceIndex], count: Inflater.distanceExtra[distanceIndex])
      }
    }
    code(256)
    return bits.finish()
  }

  struct BitWriter {
    var bytes: [UInt8] = []
    var buffer: UInt64 = 0
    var count = 0

    mutating func write(_ value: Int, count bits: Int) {
      guard bits > 0 else { return }
      buffer |= UInt64(value & ((1 << bits) - 1)) << UInt64(count)
      count += bits
      while count >= 8 {
        bytes.append(UInt8(buffer & 0xFF))
        buffer >>= 8
        count -= 8
      }
    }

    /// Huffman codes go first bit first.
    mutating func writeCode(_ code: Int, length: Int) {
      var reversed = 0
      for bit in 0..<length where code & (1 << bit) != 0 { reversed |= 1 << (length - 1 - bit) }
      write(reversed, count: length)
    }

    mutating func finish() -> Data {
      if count > 0 { bytes.append(UInt8(buffer & 0xFF)) }
      return Data(bytes)
    }
  }

  // MARK: gzip

  static func gzip(_ original: Data, deflated: Data? = nil, crc: UInt32? = nil) -> Data {
    var out = Data([0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 3])
    out.append(deflated ?? stored(original))
    out.append(little(crc ?? CRC32.of(original)))
    out.append(little(UInt32(truncatingIfNeeded: original.count)))
    return out
  }

  static func little(_ value: UInt32) -> Data { Data([UInt8(value & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value >> 16 & 0xFF), UInt8(value >> 24)]) }
  static func little(_ value: UInt16) -> Data { Data([UInt8(value & 0xFF), UInt8(value >> 8)]) }
  static func little(_ value: UInt64) -> Data { little(UInt32(value & 0xFFFF_FFFF)) + little(UInt32(value >> 32)) }

  // MARK: ZIP

  struct ZipFile {
    var name: String
    var data: Data
    var deflated: Data?
    /// Unix permissions and type, such as 0o120777 for a link.
    var mode: UInt32 = 0o100644
    var flags: UInt16 = 0x0800
    /// What the directory says, if not the truth.
    var size: UInt32?
    var crc: UInt32?

    init(_ name: String, _ data: Data, deflated: Data? = nil) {
      self.name = name
      self.data = data
      self.deflated = deflated
    }
  }

  /// - Parameter sharing: Entries of the directory that point at the first file's data again.
  static func zip(_ files: [ZipFile], sharing: Int = 0) -> Data {
    var out = Data()
    var directory = Data()
    var offsets: [UInt32] = []
    var count = 0
    func header(_ file: ZipFile, central: Bool, offset: UInt32) -> Data {
      let name = Data(file.name.utf8)
      let payload = file.deflated ?? file.data
      var h = Data()
      h.append(little(central ? UInt32(0x0201_4B50) : UInt32(0x0403_4B50)))
      if central { h.append(little(UInt16(3 << 8 | 20))) }
      h.append(little(UInt16(20)))
      h.append(little(file.flags))
      h.append(little(UInt16(file.deflated == nil ? 0 : 8)))
      h.append(little(UInt16(0)))
      h.append(little(UInt16(0x21)))
      h.append(little(file.crc ?? CRC32.of(file.data)))
      h.append(little(UInt32(payload.count)))
      h.append(little(file.size ?? UInt32(file.data.count)))
      h.append(little(UInt16(name.count)))
      h.append(little(UInt16(0)))
      if central {
        h.append(little(UInt16(0)))
        h.append(little(UInt16(0)))
        h.append(little(UInt16(0)))
        h.append(little(file.mode << 16))
        h.append(little(offset))
      }
      h.append(name)
      return h
    }
    for file in files {
      let offset = UInt32(out.count)
      offsets.append(offset)
      out.append(header(file, central: false, offset: offset))
      out.append(file.deflated ?? file.data)
      directory.append(header(file, central: true, offset: offset))
      count += 1
    }
    if let first = files.first {
      for number in 0..<sharing {
        var copy = first
        copy.name = "copy \(number) \(first.name)"
        directory.append(header(copy, central: true, offset: offsets[0]))
        count += 1
      }
    }
    let directoryOffset = UInt32(out.count)
    out.append(directory)
    out.append(little(UInt32(0x0605_4B50)))
    out.append(little(UInt16(0)))
    out.append(little(UInt16(0)))
    out.append(little(UInt16(count)))
    out.append(little(UInt16(count)))
    out.append(little(UInt32(directory.count)))
    out.append(little(directoryOffset))
    out.append(little(UInt16(0)))
    return out
  }

  // MARK: tar

  struct TarEntry {
    var name: String
    var type: Character = "0"
    var data = Data()
    var link = ""
  }

  static func tar(_ entries: [TarEntry], ending: Bool = true) -> Data {
    var out = Data()
    for entry in entries {
      out.append(tarHeader(name: entry.name, size: entry.data.count, type: entry.type, link: entry.link))
      out.append(entry.data)
      out.append(Data(count: (512 - entry.data.count % 512) % 512))
    }
    if ending { out.append(Data(count: 1024)) }
    return out
  }

  static func tarHeader(name: String, size: Int, type: Character, link: String = "") -> Data {
    var header = [UInt8](repeating: 0, count: 512)
    func put(_ text: String, at offset: Int, length: Int) {
      for (index, byte) in text.utf8.prefix(length).enumerated() { header[offset + index] = byte }
    }
    put(name, at: 0, length: 100)
    put("0000644", at: 100, length: 8)
    put("0000000", at: 108, length: 8)
    put("0000000", at: 116, length: 8)
    put(String(repeating: "0", count: 11 - String(size, radix: 8).count) + String(size, radix: 8), at: 124, length: 12)
    put("00000000000", at: 136, length: 12)
    header[156] = type.asciiValue ?? 0x30
    put(link, at: 157, length: 100)
    put("ustar", at: 257, length: 6)
    put("00", at: 263, length: 2)
    for index in 148..<156 { header[index] = 0x20 }
    let sum = header.reduce(0) { $0 + Int($1) }
    let digits = String(sum, radix: 8)
    put(String(repeating: "0", count: 6 - digits.count) + digits, at: 148, length: 6)
    header[154] = 0
    header[155] = 0x20
    return Data(header)
  }

  /// A pax header that gives the next entry its name.
  static func paxPath(_ path: String) -> TarEntry {
    let body = " path=\(path)\n"
    var length = body.utf8.count + 1
    while "\(length)\(body)".utf8.count != length { length = "\(length)\(body)".utf8.count }
    return TarEntry(name: "PaxHeaders/x", type: "x", data: Data("\(length)\(body)".utf8))
  }

  // MARK: xz

  /// Chunks that are stored as they are.
  static func lzma2Stored(_ data: Data) -> Data {
    var out = Data()
    var rest = data[...]
    var first = true
    while !rest.isEmpty {
      let part = rest.prefix(65_536)
      rest = rest.dropFirst(part.count)
      out.append(first ? 0x01 : 0x02)
      first = false
      out.append(contentsOf: [UInt8((part.count - 1) >> 8), UInt8((part.count - 1) & 0xFF)])
      out.append(part)
    }
    out.append(0x00)
    return out
  }

  /// One chunk of LZMA that resets everything, and the end.
  static func lzma2(_ data: Data) -> Data {
    var encoder = LZMAEncoder()
    let packed = encoder.encode(Array(data))
    precondition(data.count > 0 && data.count <= 1 << 21 && packed.count <= 1 << 16)
    var out = Data([UInt8(0xE0 | ((data.count - 1) >> 16)), UInt8(((data.count - 1) >> 8) & 0xFF), UInt8((data.count - 1) & 0xFF)])
    out.append(contentsOf: [UInt8((packed.count - 1) >> 8), UInt8((packed.count - 1) & 0xFF), 0x5D])
    out.append(contentsOf: packed)
    out.append(0x00)
    return out
  }

  /// - Parameters:
  ///   - check: 0 for none, 1 for CRC-32, 4 for CRC-64, 10 for SHA-256.
  ///   - dictionary: The property byte; 0 is 4 KiB.
  static func xz(_ original: Data, lzma2: Data, check: UInt8 = 4, dictionary: UInt8 = 0, damagesCheck: Bool = false) -> Data {
    var out = Data([0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00, 0x00, check])
    out.append(little(CRC32.of(Data([0x00, check]))))
    var block = Data([2, 0x00, 0x21, 0x01, dictionary, 0, 0, 0])
    block.append(little(CRC32.of(block)))
    out.append(block)
    out.append(lzma2)
    let unpadded = block.count + lzma2.count
    out.append(Data(count: (4 - unpadded % 4) % 4))
    var stored: Data
    switch check {
    case 1: stored = little(CRC32.of(original))
    case 4: stored = little(CRC64.of(original))
    case 10: stored = Hashing.sha256(original)
    default: stored = Data()
    }
    if damagesCheck, !stored.isEmpty { stored[stored.startIndex] ^= 0xFF }
    out.append(stored)
    var index = Data([0x00, 0x01])
    index.append(varint(UInt64(unpadded + stored.count)))
    index.append(varint(UInt64(original.count)))
    index.append(Data(count: (4 - index.count % 4) % 4))
    index.append(little(CRC32.of(index)))
    out.append(index)
    var footer = little(UInt32(index.count / 4 - 1)) + Data([0x00, check])
    footer = little(CRC32.of(footer)) + footer + Data([0x59, 0x5A])
    out.append(footer)
    return out
  }

  static func varint(_ value: UInt64) -> Data {
    var value = value
    var out = Data()
    while value >= 0x80 {
      out.append(UInt8(value & 0x7F) | 0x80)
      value >>= 7
    }
    out.append(UInt8(value))
    return out
  }
}

/// The range coder of LZMA, the encoding side.
struct RangeEncoder {
  private var low: UInt64 = 0
  private var range: UInt32 = 0xFFFF_FFFF
  private var cache: UInt8 = 0
  private var cacheSize = 1
  private(set) var out: [UInt8] = []

  mutating func bit(_ probability: inout UInt16, _ value: Int) {
    let bound = (range >> 11) &* UInt32(probability)
    if value == 0 {
      range = bound
      probability += (2048 - probability) >> 5
    } else {
      low += UInt64(bound)
      range -= bound
      probability -= probability >> 5
    }
    normalize()
  }

  mutating func direct(_ value: Int, bits: Int) {
    for index in (0..<bits).reversed() {
      range >>= 1
      if (value >> index) & 1 == 1 { low += UInt64(range) }
      normalize()
    }
  }

  mutating func flush() {
    for _ in 0..<5 { shiftLow() }
  }

  private mutating func normalize() {
    if range < 1 << 24 {
      range <<= 8
      shiftLow()
    }
  }

  private mutating func shiftLow() {
    if UInt32(truncatingIfNeeded: low) < 0xFF00_0000 || low >> 32 != 0 {
      let carry = UInt8(truncatingIfNeeded: low >> 32)
      var temp = cache
      repeat {
        out.append(temp &+ carry)
        temp = 0xFF
        cacheSize -= 1
      } while cacheSize != 0
      cache = UInt8(truncatingIfNeeded: low >> 24)
    }
    cacheSize += 1
    low = (low & 0x00FF_FFFF) << 8
  }

  static func tree(_ coder: inout RangeEncoder, _ probabilities: inout [UInt16], base: Int, bits: Int, _ symbol: Int) {
    var index = 1
    for position in (0..<bits).reversed() {
      let value = (symbol >> position) & 1
      coder.bit(&probabilities[base + index], value)
      index = index << 1 | value
    }
  }

  static func reverseTree(_ coder: inout RangeEncoder, _ probabilities: inout [UInt16], base: Int, bits: Int, _ symbol: Int) {
    var index = 1
    var rest = symbol
    for _ in 0..<bits {
      let value = rest & 1
      coder.bit(&probabilities[base + index], value)
      index = index << 1 | value
      rest >>= 1
    }
  }
}

/// Just enough of an LZMA encoder for the tests: literals, and matches found by looking back a little. It never uses the
/// repeated distances, which the decoder reads all the same.
struct LZMAEncoder {
  private var coder = RangeEncoder()
  private var isMatch = [UInt16](repeating: 1024, count: 12 * 16)
  private var isRep = [UInt16](repeating: 1024, count: 12)
  private var literal = [UInt16](repeating: 1024, count: 0x300 * 8)
  private var slots = [UInt16](repeating: 1024, count: 4 * 64)
  private var special = [UInt16](repeating: 1024, count: 114)
  private var align = [UInt16](repeating: 1024, count: 16)
  private var choice = [UInt16](repeating: 1024, count: 2)
  private var low3 = [UInt16](repeating: 1024, count: 16 * 8)
  private var mid3 = [UInt16](repeating: 1024, count: 16 * 8)
  private var high8 = [UInt16](repeating: 1024, count: 256)
  private var state = 0
  private var lastDistance = 0

  mutating func encode(_ data: [UInt8]) -> [UInt8] {
    var position = 0
    while position < data.count {
      let posState = position & 3
      var best = (length: 0, distance: 0)
      if position > 0 {
        for distance in 1...min(position, 255) {
          var length = 0
          while position + length < data.count, length < 273, data[position + length] == data[position + length - distance] { length += 1 }
          if length > best.length { best = (length, distance) }
        }
      }
      if best.length >= 3 {
        coder.bit(&isMatch[state * 16 + posState], 1)
        coder.bit(&isRep[state], 0)
        encodeLength(best.length - 2, posState)
        encodeDistance(best.distance - 1, lengthState: min(best.length - 2, 3))
        state = state < 7 ? 7 : 10
        lastDistance = best.distance - 1
        position += best.length
        continue
      }
      coder.bit(&isMatch[state * 16 + posState], 0)
      let previous = position > 0 ? Int(data[position - 1]) : 0
      let base = 0x300 * (previous >> 5)
      let byte = Int(data[position])
      var symbol = 1
      if state < 7 {
        for index in (0..<8).reversed() {
          let value = (byte >> index) & 1
          coder.bit(&literal[base + symbol], value)
          symbol = symbol << 1 | value
        }
      } else {
        // Like the decoder: the byte at the last match's distance guides the first bits.
        var matchByte = Int(data[position - lastDistance - 1]) << 1
        var offset = 0x100
        for index in (0..<8).reversed() {
          let value = (byte >> index) & 1
          let matchBit = matchByte & offset
          matchByte <<= 1
          coder.bit(&literal[base + offset + matchBit + symbol], value)
          symbol = symbol << 1 | value
          offset &= value == 1 ? matchBit : ~matchBit
        }
      }
      state = state <= 3 ? 0 : state <= 9 ? state - 3 : state - 6
      position += 1
    }
    coder.flush()
    return coder.out
  }

  private mutating func encodeLength(_ length: Int, _ posState: Int) {
    if length < 8 {
      coder.bit(&choice[0], 0)
      RangeEncoder.tree(&coder, &low3, base: posState * 8, bits: 3, length)
    } else if length < 16 {
      coder.bit(&choice[0], 1)
      coder.bit(&choice[1], 0)
      RangeEncoder.tree(&coder, &mid3, base: posState * 8, bits: 3, length - 8)
    } else {
      coder.bit(&choice[0], 1)
      coder.bit(&choice[1], 1)
      RangeEncoder.tree(&coder, &high8, base: 0, bits: 8, length - 16)
    }
  }

  private mutating func encodeDistance(_ distance: Int, lengthState: Int) {
    let slot: Int
    if distance < 4 {
      slot = distance
    } else {
      let top = Int.bitWidth - 1 - distance.leadingZeroBitCount
      slot = 2 * top + ((distance >> (top - 1)) & 1)
    }
    RangeEncoder.tree(&coder, &slots, base: lengthState * 64, bits: 6, slot)
    guard slot >= 4 else { return }
    let footer = (slot >> 1) - 1
    let base = (2 | (slot & 1)) << footer
    let reduced = distance - base
    if slot < 14 {
      RangeEncoder.reverseTree(&coder, &special, base: base - slot - 1, bits: footer, reduced)
    } else {
      coder.direct(reduced >> 4, bits: footer - 4)
      RangeEncoder.reverseTree(&coder, &align, base: 0, bits: 4, reduced & 15)
    }
  }
}
