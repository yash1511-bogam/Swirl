import Foundation

/// A QR code (ISO/IEC 18004) of bytes, for the pairing link that `swirl-server pair` shows in the terminal. Byte mode only, any
/// version from 1 to 40, and the error correction that keeps the code smallest: M where it fits in the same size as L.
public struct QRCode: Sendable, Equatable {
  public enum Correction: Int, Sendable, CaseIterable {
    case low, medium, quartile, high

    /// The two bits in the format information.
    var formatBits: Int {
      switch self {
      case .low: 1
      case .medium: 0
      case .quartile: 3
      case .high: 2
      }
    }
  }

  public let version: Int
  public let correction: Correction
  public let mask: Int
  /// The modules by row, true for dark.
  public let modules: [[Bool]]

  public var size: Int { modules.count }

  /// The smallest code for the bytes, or nil when they're too many for any version (2,953 bytes at most).
  public init?(_ bytes: [UInt8], correction preferred: Correction? = nil) {
    let choices: [Correction] = preferred.map { [$0] } ?? [.medium, .low]
    var chosen: (version: Int, correction: Correction)?
    for correction in choices {
      guard let version = (1...40).first(where: { Self.fits(bytes.count, version: $0, correction: correction) }) else { continue }
      if let best = chosen, best.version <= version { continue }
      chosen = (version, correction)
    }
    guard let chosen else { return nil }
    let codewords = Self.interleave(Self.data(bytes, version: chosen.version, correction: chosen.correction), version: chosen.version, correction: chosen.correction)
    var grid = Grid(version: chosen.version)
    grid.drawFunctionPatterns(correction: chosen.correction)
    grid.drawCodewords(codewords)
    // The mask with the lowest penalty makes the code easiest to read.
    var best: (mask: Int, penalty: Int, grid: Grid)?
    for mask in 0..<8 {
      var candidate = grid
      candidate.apply(mask: mask)
      candidate.drawFormat(correction: chosen.correction, mask: mask)
      let penalty = candidate.penalty()
      if best == nil || penalty < best!.penalty { best = (mask, penalty, candidate) }
    }
    guard let best else { return nil }
    version = chosen.version
    correction = chosen.correction
    mask = best.mask
    modules = best.grid.modules
  }

  // MARK: Rendering

  /// Lines for a terminal, two rows of modules in each, with a light border of `border` modules. With `colors`, the dark and
  /// light modules are drawn in black and white whatever the terminal's own colors are; without, light modules are blocks,
  /// which suits a dark terminal.
  public func lines(border: Int = 2, colors: Bool) -> [String] {
    let side = size + 2 * border
    func isDark(_ row: Int, _ column: Int) -> Bool {
      let y = row - border, x = column - border
      guard y >= 0, x >= 0, y < size, x < size else { return false }
      return modules[y][x]
    }
    var lines: [String] = []
    var row = 0
    while row < side {
      var line = ""
      var previous: (Bool, Bool)?
      for column in 0..<side {
        let top = isDark(row, column), bottom = row + 1 < side ? isDark(row + 1, column) : false
        // Past the last row, the lower half is the terminal's own.
        let hasBottom = row + 1 < side
        if colors {
          if previous == nil || previous! != (top, bottom) {
            let foreground = top ? "30" : "97"
            let background = hasBottom ? (bottom ? "40" : "107") : "49"
            line += "\u{1B}[\(foreground);\(background)m"
            previous = (top, bottom)
          }
          line += "▀"
        } else {
          switch (!top, hasBottom && !bottom) {
          case (true, true): line += "█"
          case (true, false): line += "▀"
          case (false, true): line += "▄"
          case (false, false): line += " "
          }
        }
      }
      if colors { line += "\u{1B}[0m" }
      lines.append(line)
      row += 2
    }
    return lines
  }

  // MARK: Capacity

  /// Error correction codewords in each block, by correction and version (index 0 unused).
  static let eccPerBlock: [[Int]] = [
    [-1, 7, 10, 15, 20, 26, 18, 20, 24, 30, 18, 20, 24, 26, 30, 22, 24, 28, 30, 28, 28, 28, 28, 30, 30, 26, 28, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30],
    [-1, 10, 16, 26, 18, 24, 16, 18, 22, 22, 26, 30, 22, 22, 24, 24, 28, 28, 26, 26, 26, 26, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28],
    [-1, 13, 22, 18, 26, 18, 24, 18, 22, 20, 24, 28, 26, 24, 20, 30, 24, 28, 28, 26, 30, 28, 30, 30, 30, 30, 28, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30],
    [-1, 17, 28, 22, 16, 22, 28, 26, 26, 24, 28, 24, 28, 22, 24, 24, 30, 28, 28, 26, 28, 30, 24, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30],
  ]

  /// Blocks, by correction and version.
  static let blocks: [[Int]] = [
    [-1, 1, 1, 1, 1, 1, 2, 2, 2, 2, 4, 4, 4, 4, 4, 6, 6, 6, 6, 7, 8, 8, 9, 9, 10, 12, 12, 12, 13, 14, 15, 16, 17, 18, 19, 19, 20, 21, 22, 24, 25],
    [-1, 1, 1, 1, 2, 2, 4, 4, 4, 5, 5, 5, 8, 9, 9, 10, 10, 11, 13, 14, 16, 17, 17, 18, 20, 21, 23, 25, 26, 28, 29, 31, 33, 35, 37, 38, 40, 43, 45, 47, 49],
    [-1, 1, 1, 2, 2, 4, 4, 6, 6, 8, 8, 8, 10, 12, 16, 12, 17, 16, 18, 21, 20, 23, 23, 25, 27, 29, 34, 34, 35, 38, 40, 43, 45, 48, 51, 53, 56, 59, 62, 65, 68],
    [-1, 1, 1, 2, 4, 4, 4, 5, 6, 8, 8, 11, 11, 16, 16, 18, 16, 19, 21, 25, 25, 25, 34, 30, 32, 35, 37, 40, 42, 45, 48, 51, 54, 57, 60, 63, 66, 70, 74, 77, 81],
  ]

  /// Modules that carry data and error correction, after the function patterns.
  static func rawDataModules(_ version: Int) -> Int {
    var result = (16 * version + 128) * version + 64
    if version >= 2 {
      let alignments = version / 7 + 2
      result -= (25 * alignments - 10) * alignments - 55
      if version >= 7 { result -= 36 }
    }
    return result
  }

  static func dataCodewords(_ version: Int, _ correction: Correction) -> Int {
    rawDataModules(version) / 8 - eccPerBlock[correction.rawValue][version] * blocks[correction.rawValue][version]
  }

  /// Bits of the length in byte mode.
  static func lengthBits(_ version: Int) -> Int { version <= 9 ? 8 : 16 }

  static func fits(_ count: Int, version: Int, correction: Correction) -> Bool {
    guard count < 1 << lengthBits(version) else { return false }
    return 4 + lengthBits(version) + 8 * count <= dataCodewords(version, correction) * 8
  }

  // MARK: Codewords

  /// Mode, length, the bytes, the end and the padding, as codewords.
  static func data(_ bytes: [UInt8], version: Int, correction: Correction) -> [UInt8] {
    var bits: [Bool] = []
    func append(_ value: Int, _ count: Int) {
      for shift in stride(from: count - 1, through: 0, by: -1) { bits.append((value >> shift) & 1 == 1) }
    }
    append(0b0100, 4)
    append(bytes.count, lengthBits(version))
    for byte in bytes { append(Int(byte), 8) }
    let capacity = dataCodewords(version, correction) * 8
    append(0, min(4, capacity - bits.count))
    append(0, (8 - bits.count % 8) % 8)
    var pad = 0xEC
    while bits.count < capacity {
      append(pad, 8)
      pad ^= 0xEC ^ 0x11
    }
    return stride(from: 0, to: bits.count, by: 8).map { start in
      bits[start..<start + 8].reduce(UInt8(0)) { $0 << 1 | ($1 ? 1 : 0) }
    }
  }

  /// The data split into blocks, each with its error correction, and the blocks woven together.
  static func interleave(_ data: [UInt8], version: Int, correction: Correction) -> [UInt8] {
    let count = blocks[correction.rawValue][version], ecc = eccPerBlock[correction.rawValue][version]
    let raw = rawDataModules(version) / 8
    let short = count - raw % count, shortLength = raw / count
    let divisor = ReedSolomon.divisor(degree: ecc)
    var parts: [[UInt8]] = []
    var start = 0
    for index in 0..<count {
      let length = shortLength - ecc + (index < short ? 0 : 1)
      var block = Array(data[start..<start + length])
      start += length
      let check = ReedSolomon.remainder(block, divisor: divisor)
      // Short blocks get a place holder, so that all have the same length while they're woven.
      if index < short { block.append(0) }
      parts.append(block + check)
    }
    var result: [UInt8] = []
    for column in 0..<parts[0].count {
      for (index, part) in parts.enumerated() where column != shortLength - ecc || index >= short { result.append(part[column]) }
    }
    return result
  }

  /// The positions of the alignment patterns' centres, in both directions.
  static func alignmentPositions(_ version: Int) -> [Int] {
    guard version > 1 else { return [] }
    let count = version / 7 + 2, size = version * 4 + 17
    let step = (version * 8 + count * 3 + 5) / (count * 4 - 4) * 2
    var result = [Int](repeating: 6, count: count)
    var position = size - 7
    for index in stride(from: count - 1, through: 1, by: -1) {
      result[index] = position
      position -= step
    }
    return result
  }

  /// The 15 bits of the format information: correction, mask and their BCH code.
  static func formatBits(_ correction: Correction, mask: Int) -> Int {
    let data = correction.formatBits << 3 | mask
    var remainder = data
    for _ in 0..<10 { remainder = (remainder << 1) ^ ((remainder >> 9) * 0x537) }
    return (data << 10 | remainder) ^ 0x5412
  }

  /// The 18 bits of the version information, from version 7 on.
  static func versionBits(_ version: Int) -> Int {
    var remainder = version
    for _ in 0..<12 { remainder = (remainder << 1) ^ ((remainder >> 11) * 0x1F25) }
    return version << 12 | remainder
  }

  /// The modules while the code is drawn, and which of them are function patterns.
  struct Grid: Sendable {
    let version: Int
    let size: Int
    var modules: [[Bool]]
    var isFunction: [[Bool]]

    init(version: Int) {
      self.version = version
      size = version * 4 + 17
      modules = Array(repeating: Array(repeating: false, count: size), count: size)
      isFunction = modules
    }

    mutating func set(_ x: Int, _ y: Int, _ isDark: Bool) {
      modules[y][x] = isDark
      isFunction[y][x] = true
    }

    mutating func drawFunctionPatterns(correction: Correction) {
      for index in 0..<size {
        set(6, index, index % 2 == 0)
        set(index, 6, index % 2 == 0)
      }
      for (x, y) in [(3, 3), (size - 4, 3), (3, size - 4)] {
        for dy in -4...4 {
          for dx in -4...4 where x + dx >= 0 && x + dx < size && y + dy >= 0 && y + dy < size {
            let distance = max(abs(dx), abs(dy))
            set(x + dx, y + dy, distance != 2 && distance != 4)
          }
        }
      }
      let positions = QRCode.alignmentPositions(version), last = positions.count - 1
      for (i, x) in positions.enumerated() {
        for (j, y) in positions.enumerated() {
          // Not where the finder patterns are.
          if (i == 0 && j == 0) || (i == 0 && j == last) || (i == last && j == 0) { continue }
          for dy in -2...2 {
            for dx in -2...2 { set(x + dx, y + dy, max(abs(dx), abs(dy)) != 1) }
          }
        }
      }
      // Reserved now, written once the mask is known.
      drawFormat(correction: correction, mask: 0)
      if version >= 7 {
        let bits = QRCode.versionBits(version)
        for index in 0..<18 {
          let isDark = (bits >> index) & 1 == 1
          let a = size - 11 + index % 3, b = index / 3
          set(a, b, isDark)
          set(b, a, isDark)
        }
      }
    }

    mutating func drawFormat(correction: Correction, mask: Int) {
      let bits = QRCode.formatBits(correction, mask: mask)
      func bit(_ index: Int) -> Bool { (bits >> index) & 1 == 1 }
      for index in 0...5 { set(8, index, bit(index)) }
      set(8, 7, bit(6))
      set(8, 8, bit(7))
      set(7, 8, bit(8))
      for index in 9..<15 { set(14 - index, 8, bit(index)) }
      for index in 0..<8 { set(size - 1 - index, 8, bit(index)) }
      for index in 8..<15 { set(8, size - 15 + index, bit(index)) }
      // Always dark.
      set(8, size - 8, true)
    }

    /// Up and down in columns of two, from the right, leaving out the function patterns.
    mutating func drawCodewords(_ codewords: [UInt8]) {
      var index = 0
      var right = size - 1
      while right >= 1 {
        if right == 6 { right = 5 }
        for vertical in 0..<size {
          for offset in 0..<2 {
            let x = right - offset
            let isUpward = (right + 1) & 2 == 0
            let y = isUpward ? size - 1 - vertical : vertical
            guard !isFunction[y][x], index < codewords.count * 8 else { continue }
            modules[y][x] = (codewords[index >> 3] >> (7 - (index & 7))) & 1 == 1
            index += 1
          }
        }
        right -= 2
      }
    }

    mutating func apply(mask: Int) {
      for y in 0..<size {
        for x in 0..<size where !isFunction[y][x] {
          let flips: Bool
          switch mask {
          case 0: flips = (x + y) % 2 == 0
          case 1: flips = y % 2 == 0
          case 2: flips = x % 3 == 0
          case 3: flips = (x + y) % 3 == 0
          case 4: flips = (x / 3 + y / 2) % 2 == 0
          case 5: flips = x * y % 2 + x * y % 3 == 0
          case 6: flips = (x * y % 2 + x * y % 3) % 2 == 0
          default: flips = ((x + y) % 2 + x * y % 3) % 2 == 0
          }
          if flips { modules[y][x].toggle() }
        }
      }
    }

    /// The standard's penalty: long runs, blocks of one color, patterns that look like finders, and an unequal balance.
    func penalty() -> Int {
      var result = 0
      let finder: [Bool] = [true, false, true, true, true, false, true]
      let light = [Bool](repeating: false, count: 4)
      for line in 0..<2 {
        for a in 0..<size {
          var run = 0
          var color = false
          var sequence: [Bool] = []
          sequence.reserveCapacity(size)
          for b in 0..<size {
            let module = line == 0 ? modules[a][b] : modules[b][a]
            sequence.append(module)
            if b > 0, module == color {
              run += 1
            } else {
              if run >= 5 { result += 3 + run - 5 }
              run = 1
              color = module
            }
          }
          if run >= 5 { result += 3 + run - 5 }
          // 1:1:3:1:1 with four light modules on one side.
          if size >= 11 {
            for start in 0...(size - 11) {
              let window = sequence[start..<start + 11]
              if window.elementsEqual(finder + light) || window.elementsEqual(light + finder) { result += 40 }
            }
          }
        }
      }
      for y in 0..<(size - 1) {
        for x in 0..<(size - 1) {
          let color = modules[y][x]
          if color == modules[y][x + 1], color == modules[y + 1][x], color == modules[y + 1][x + 1] { result += 3 }
        }
      }
      let dark = modules.reduce(0) { $0 + $1.filter { $0 }.count }, total = size * size
      // How many steps of 5 % from half.
      let steps = (abs(dark * 20 - total * 10) + total - 1) / total - 1
      result += max(steps, 0) * 10
      return result
    }
  }
}

/// Reed–Solomon codes over GF(256) with the polynomial x^8 + x^4 + x^3 + x^2 + 1, as QR codes have them.
enum ReedSolomon {
  static func multiply(_ x: UInt8, _ y: UInt8) -> UInt8 {
    var product = 0
    for shift in stride(from: 7, through: 0, by: -1) {
      product = (product << 1) ^ ((product >> 7) * 0x11D)
      product ^= Int((y >> UInt8(shift)) & 1) * Int(x)
    }
    return UInt8(product & 0xFF)
  }

  /// The generator polynomial of this degree, without its leading 1, highest power first.
  static func divisor(degree: Int) -> [UInt8] {
    var result = [UInt8](repeating: 0, count: degree)
    result[degree - 1] = 1
    var root: UInt8 = 1
    for _ in 0..<degree {
      for index in 0..<degree {
        result[index] = multiply(result[index], root)
        if index + 1 < degree { result[index] ^= result[index + 1] }
      }
      root = multiply(root, 0x02)
    }
    return result
  }

  /// The error correction codewords of the data.
  static func remainder(_ data: [UInt8], divisor: [UInt8]) -> [UInt8] {
    var result = [UInt8](repeating: 0, count: divisor.count)
    for byte in data {
      let factor = byte ^ result.removeFirst()
      result.append(0)
      for index in result.indices { result[index] ^= multiply(divisor[index], factor) }
    }
    return result
  }
}
