#if os(Android)
import Android
#elseif os(Linux)
import Glibc
#else
import Darwin
#endif
import Foundation

/// Decodes DEFLATE (RFC 1951), as ZIP and gzip have it. Written for Swirl, so that every system unpacks the same way,
/// with the same limits; Android has nothing of the kind.
///
/// What comes out is handed on a part at a time, and whoever takes it can stop it by throwing.
final class Inflater {
  private let reader: ByteReader
  private let output: (UnsafeRawBufferPointer) throws -> Void

  private var bits: UInt64 = 0
  private var count = 0
  /// Zero bits added after the end of the input, so that the last codes can be looked up. Using them is an error.
  private var padding = 0

  /// The last 32 KB that matches can reach back into, and what's new behind them.
  private let window: UnsafeMutablePointer<UInt8>
  private static let history = 32 * 1024
  private static let capacity = 256 * 1024
  private var position = 0
  private var flushed = 0
  /// Everything that came out so far.
  private(set) var produced: Int64 = 0

  private var literals = Huffman()
  private var distances = Huffman()

  init(reader: ByteReader, output: @escaping (UnsafeRawBufferPointer) throws -> Void) {
    self.reader = reader
    self.output = output
    window = .allocate(capacity: Self.capacity)
  }

  deinit { window.deallocate() }

  /// Decodes one stream to its last block, and gives back to the reader what it read beyond that.
  func run() throws {
    var isLast = false
    while !isLast {
      isLast = try take(1) == 1
      switch try take(2) {
      case 0: try stored()
      case 1: try compressed(Self.fixedLiterals, Self.fixedDistances)
      case 2:
        try readTables()
        try compressed(literals, distances)
      default: throw ArchiveProblem.damaged
      }
    }
    try flush()
    // The rest of the byte, then whole bytes that belong to what follows.
    drop(count % 8)
    var extra: [UInt8] = []
    while count - padding >= 8 {
      extra.append(UInt8(truncatingIfNeeded: bits))
      drop(8)
    }
    reader.giveBack(extra)
  }

  // MARK: Bits

  @inline(__always)
  private func need(_ wanted: Int) throws {
    while count < wanted {
      let byte = try reader.next()
      if byte < 0 {
        // Codes are looked up a few bits at a time, so the last one may reach past the end without using it.
        padding += 8
      } else {
        bits |= UInt64(byte) << UInt64(count)
      }
      count += 8
    }
  }

  @inline(__always)
  private func drop(_ used: Int) {
    bits >>= UInt64(used)
    count -= used
  }

  @inline(__always)
  private func take(_ wanted: Int) throws -> Int {
    guard wanted > 0 else { return 0 }
    try need(wanted)
    let value = Int(bits & ((1 << UInt64(wanted)) - 1))
    drop(wanted)
    if count < padding { throw ArchiveProblem.damaged }
    return value
  }

  @inline(__always)
  private func decode(_ code: Huffman) throws -> Int {
    try need(code.width)
    let entry = Int(code.table[Int(bits & UInt64(code.mask))])
    let length = entry & 15
    guard length > 0 else { throw ArchiveProblem.damaged }
    drop(length)
    if count < padding { throw ArchiveProblem.damaged }
    return entry >> 4
  }

  // MARK: Blocks

  private func stored() throws {
    drop(count % 8)
    let length = try take(16)
    let complement = try take(16)
    guard length == ~complement & 0xFFFF else { throw ArchiveProblem.damaged }
    var left = length
    // Whole bytes that are already in the bit buffer come first.
    while left > 0, count - padding >= 8 {
      try put(UInt8(truncatingIfNeeded: bits))
      drop(8)
      left -= 1
    }
    while left > 0 {
      try makeRoom(1)
      let room = min(left, Self.capacity - position)
      let read = try reader.read(into: UnsafeMutableRawBufferPointer(start: window + position, count: room))
      guard read > 0 else { throw ArchiveProblem.damaged }
      position += read
      produced += Int64(read)
      left -= read
    }
  }

  private func compressed(_ literals: Huffman, _ distances: Huffman) throws {
    while true {
      let symbol = try decode(literals)
      if symbol < 256 {
        try put(UInt8(symbol))
        continue
      }
      if symbol == 256 { return }
      let index = symbol - 257
      guard index < Self.lengthBase.count else { throw ArchiveProblem.damaged }
      let length = try Self.lengthBase[index] + take(Self.lengthExtra[index])
      let code = try decode(distances)
      guard code < Self.distanceBase.count else { throw ArchiveProblem.damaged }
      let distance = try Self.distanceBase[code] + take(Self.distanceExtra[code])
      guard Int64(distance) <= produced else { throw ArchiveProblem.damaged }
      try makeRoom(length)
      var from = position - distance
      for _ in 0..<length {
        window[position] = window[from]
        position += 1
        from += 1
      }
      produced += Int64(length)
    }
  }

  private func readTables() throws {
    let literalCount = try take(5) + 257
    let distanceCount = try take(5) + 1
    let lengthCodes = try take(4) + 4
    guard literalCount <= 286, distanceCount <= 30 else { throw ArchiveProblem.damaged }
    var codeLengths = [UInt8](repeating: 0, count: 19)
    for index in 0..<lengthCodes { codeLengths[Self.lengthOrder[index]] = try UInt8(take(3)) }
    let lengthCode = try Huffman(lengths: codeLengths, isComplete: true)
    var lengths = [UInt8](repeating: 0, count: literalCount + distanceCount)
    var index = 0
    while index < lengths.count {
      let symbol = try decode(lengthCode)
      var repeated: UInt8 = 0
      let times: Int
      switch symbol {
      case 0...15:
        lengths[index] = UInt8(symbol)
        index += 1
        continue
      case 16:
        guard index > 0 else { throw ArchiveProblem.damaged }
        repeated = lengths[index - 1]
        times = try 3 + take(2)
      case 17: times = try 3 + take(3)
      case 18: times = try 11 + take(7)
      default: throw ArchiveProblem.damaged
      }
      guard index + times <= lengths.count else { throw ArchiveProblem.damaged }
      for _ in 0..<times {
        lengths[index] = repeated
        index += 1
      }
    }
    // Without an end, a block would never stop.
    guard lengths[256] > 0 else { throw ArchiveProblem.damaged }
    literals = try Huffman(lengths: Array(lengths[0..<literalCount]))
    distances = try Huffman(lengths: Array(lengths[literalCount...]))
  }

  // MARK: Output

  @inline(__always)
  private func put(_ byte: UInt8) throws {
    if position == Self.capacity { try makeRoom(1) }
    window[position] = byte
    position += 1
    produced += 1
  }

  /// Hands on what's new, and keeps the last 32 KB, so that `wanted` more bytes fit.
  private func makeRoom(_ wanted: Int) throws {
    guard position + wanted > Self.capacity else { return }
    try flush()
    let kept = min(position, Self.history)
    _ = memmove(window, window + (position - kept), kept)
    position = kept
    flushed = kept
  }

  private func flush() throws {
    guard position > flushed else { return }
    try output(UnsafeRawBufferPointer(start: window + flushed, count: position - flushed))
    flushed = position
  }

  // MARK: Tables

  struct Huffman {
    /// Indexed by the next `width` bits, as they arrive; each entry is the symbol and the length of its code.
    var table: [UInt16] = []
    var width = 1
    var mask: UInt64 { (1 << UInt64(width)) - 1 }

    init() {}

    /// - Parameter isComplete: The code for code lengths has to use every combination. Others may leave some out only
    ///   when there's one code of one bit, as zlib allows.
    init(lengths: [UInt8], isComplete: Bool = false) throws {
      var counts = [Int](repeating: 0, count: 16)
      for length in lengths { counts[Int(length)] += 1 }
      counts[0] = 0
      let longest = (1...15).last { counts[$0] > 0 } ?? 0
      guard longest > 0 else {
        // No codes at all: fine for distances in a block that has only literals, but then nothing can be looked up.
        width = 1
        table = [0, 0]
        return
      }
      var left = 1
      for length in 1...15 {
        left = (left << 1) - counts[length]
        guard left >= 0 else { throw ArchiveProblem.damaged }
      }
      if left > 0, isComplete || longest != 1 { throw ArchiveProblem.damaged }
      var next = [Int](repeating: 0, count: 16)
      var code = 0
      for length in 1...15 {
        code = (code + counts[length - 1]) << 1
        next[length] = code
      }
      width = longest
      table = [UInt16](repeating: 0, count: 1 << longest)
      for (symbol, size) in lengths.enumerated() where size > 0 {
        let length = Int(size)
        let assigned = next[length]
        next[length] += 1
        var reversed = 0
        for bit in 0..<length where assigned & (1 << bit) != 0 { reversed |= 1 << (length - 1 - bit) }
        let entry = UInt16(symbol << 4 | length)
        var slot = reversed
        while slot < table.count {
          table[slot] = entry
          slot += 1 << length
        }
      }
    }
  }

  static let fixedLiterals: Huffman = {
    var lengths = [UInt8](repeating: 8, count: 288)
    for index in 144..<256 { lengths[index] = 9 }
    for index in 256..<280 { lengths[index] = 7 }
    return (try? Huffman(lengths: lengths)) ?? Huffman()
  }()

  // 32 codes, of which the last two are never valid.
  static let fixedDistances: Huffman = (try? Huffman(lengths: [UInt8](repeating: 5, count: 32))) ?? Huffman()

  static let lengthOrder = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]
  static let lengthBase = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258]
  static let lengthExtra = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0]
  static let distanceBase = [
    1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577,
  ]
  static let distanceExtra = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13]
}
