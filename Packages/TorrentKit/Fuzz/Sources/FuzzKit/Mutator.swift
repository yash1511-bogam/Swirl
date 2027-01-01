import Foundation

/// The same numbers for the same seed on every machine: xoshiro256**, started with SplitMix64.
struct FuzzRandom: RandomNumberGenerator {
  private var state: (UInt64, UInt64, UInt64, UInt64)

  init(seed: UInt64) {
    var x = seed
    func next() -> UInt64 {
      x &+= 0x9E37_79B9_7F4A_7C15
      var z = x
      z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
      z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
      return z ^ (z >> 31)
    }
    state = (next(), next(), next(), next())
  }

  mutating func next() -> UInt64 {
    let result = rotate(state.1 &* 5, 7) &* 9
    let shifted = state.1 << 17
    state.2 ^= state.0
    state.3 ^= state.1
    state.1 ^= state.2
    state.0 ^= state.3
    state.2 ^= shifted
    state.3 = rotate(state.3, 45)
    return result
  }

  private func rotate(_ value: UInt64, _ count: UInt64) -> UInt64 { value << count | value >> (64 - count) }

  /// A number below `bound`, which must be positive.
  mutating func below(_ bound: Int) -> Int { Int(next() % UInt64(bound)) }
  mutating func chance(_ outOf: Int) -> Bool { below(outOf) == 0 }
  mutating func byte() -> UInt8 { UInt8(truncatingIfNeeded: next()) }
}

/// Changes inputs the way libFuzzer does: small steps, often several at once, some of them with the words of a dictionary
/// or with other inputs of the corpus.
struct Mutator {
  var random: FuzzRandom
  let dictionary: [[UInt8]]
  let maxLength: Int

  /// Values that sit at the edges of what numbers can hold, where mistakes hide.
  private static let interesting: [UInt64] = [
    0, 1, 2, 16, 32, 64, 100, 127, 128, 255, 256, 512, 1000, 1024, 4096, 16_383, 16_384, 16_385, 32_767, 32_768, 65_535, 65_536,
    100_000, 1 << 20, 1 << 24, 0x7FFF_FFFF, 0x8000_0000, 0xFFFF_FFFF, 1 << 32, 0x7FFF_FFFF_FFFF_FFFF, 0x8000_0000_0000_0000, .max,
  ]

  init(seed: UInt64, dictionary: [[UInt8]], maxLength: Int) {
    random = FuzzRandom(seed: seed)
    self.dictionary = dictionary.filter { !$0.isEmpty }
    self.maxLength = max(maxLength, 1)
  }

  mutating func mutate(_ input: [UInt8], crossingWith other: [UInt8]?) -> [UInt8] {
    var data = input
    let steps = 1 << random.below(4)
    for _ in 0..<steps { step(&data, other: other) }
    if data.count > maxLength { data.removeLast(data.count - maxLength) }
    return data
  }

  private mutating func step(_ data: inout [UInt8], other: [UInt8]?) {
    guard !data.isEmpty else {
      data.append(random.byte())
      return
    }
    switch random.below(16) {
    case 0: erase(&data)
    case 1: data.insert(random.byte(), at: random.below(data.count + 1))
    case 2: insertRepeated(&data)
    case 3: data[random.below(data.count)] = random.byte()
    case 4: data[random.below(data.count)] ^= 1 << UInt8(random.below(8))
    case 5: shuffle(&data)
    case 6: changeDigits(&data)
    case 7: changeInteger(&data)
    case 8: copyPart(&data)
    case 9, 10: if let other, !other.isEmpty { cross(&data, other) } else { copyPart(&data) }
    case 11, 12: if dictionary.isEmpty { changeInteger(&data) } else { useWord(&data) }
    case 13: writeInteresting(&data)
    case 14: if data.count > 1 { data.removeLast(1 + random.below(data.count / 2 + 1)) }
    default:
      let count = 1 + random.below(16)
      for _ in 0..<count where data.count < maxLength { data.append(random.byte()) }
    }
  }

  private mutating func erase(_ data: inout [UInt8]) {
    let count = 1 + random.below(min(data.count, 32))
    let start = random.below(data.count - count + 1)
    data.removeSubrange(start..<start + count)
  }

  private mutating func insertRepeated(_ data: inout [UInt8]) {
    guard data.count < maxLength else { return }
    let count = 1 + random.below(min(128, maxLength - data.count))
    let value: UInt8 = random.chance(2) ? (random.chance(2) ? 0 : 0xFF) : random.byte()
    data.insert(contentsOf: repeatElement(value, count: count), at: random.below(data.count + 1))
  }

  private mutating func shuffle(_ data: inout [UInt8]) {
    guard data.count > 1 else { return }
    let count = min(data.count, 2 + random.below(7))
    let start = random.below(data.count - count + 1)
    for index in stride(from: count - 1, to: 0, by: -1) {
      data.swapAt(start + index, start + random.below(index + 1))
    }
  }

  /// Finds a number written in digits and writes another one in its place.
  private mutating func changeDigits(_ data: inout [UInt8]) {
    let isDigit = { (byte: UInt8) in byte >= 0x30 && byte <= 0x39 }
    let from = random.below(data.count)
    guard let start = data[from...].firstIndex(where: isDigit) ?? data[..<from].firstIndex(where: isDigit) else { return changeInteger(&data) }
    var end = start
    while end < data.count, isDigit(data[end]), end - start < 19 { end += 1 }
    let negative = start > 0 && data[start - 1] == UInt8(ascii: "-")
    let old = Int64(String(decoding: data[start..<end], as: UTF8.self)).map { negative ? -$0 : $0 } ?? 0
    let new: Int64 =
      switch random.below(8) {
      case 0: old &+ 1
      case 1: old &- 1
      case 2: old &* 2
      case 3: old / 2
      case 4: Int64(bitPattern: random.next())
      case 5: Int64(truncatingIfNeeded: Self.interesting[random.below(Self.interesting.count)])
      case 6: -old
      default: Int64(random.below(1000))
      }
    let first = negative ? start - 1 : start
    data.replaceSubrange(first..<end, with: Array(String(new).utf8))
  }

  /// Reads a binary number of 1, 2, 4 or 8 bytes, either way round, and changes it a little or a lot.
  private mutating func changeInteger(_ data: inout [UInt8]) {
    let width = [1, 2, 4, 8][random.below(4)]
    guard data.count >= width else {
      data[random.below(data.count)] = random.byte()
      return
    }
    let start = random.below(data.count - width + 1)
    let isBig = random.chance(2)
    var value: UInt64 = 0
    for index in 0..<width { value |= UInt64(data[start + (isBig ? width - 1 - index : index)]) << (8 * UInt64(index)) }
    if random.chance(4) {
      value = Self.interesting[random.below(Self.interesting.count)]
    } else {
      let delta = UInt64(1 + random.below(16))
      value = random.chance(2) ? value &+ delta : value &- delta
    }
    for index in 0..<width { data[start + (isBig ? width - 1 - index : index)] = UInt8(truncatingIfNeeded: value >> (8 * UInt64(index))) }
  }

  private mutating func writeInteresting(_ data: inout [UInt8]) {
    let width = [1, 2, 4, 8][random.below(4)]
    let value = Self.interesting[random.below(Self.interesting.count)]
    let isBig = random.chance(2)
    let bytes = (0..<width).map { index in UInt8(truncatingIfNeeded: value >> (8 * UInt64(isBig ? width - 1 - index : index))) }
    if data.count >= width, random.chance(2) {
      let start = random.below(data.count - width + 1)
      data.replaceSubrange(start..<start + width, with: bytes)
    } else if data.count + width <= maxLength {
      data.insert(contentsOf: bytes, at: random.below(data.count + 1))
    }
  }

  private mutating func copyPart(_ data: inout [UInt8]) {
    let count = 1 + random.below(min(data.count, 64))
    let from = random.below(data.count - count + 1)
    let part = Array(data[from..<from + count])
    if random.chance(2) || data.count + count > maxLength {
      let to = random.below(data.count - count + 1)
      data.replaceSubrange(to..<to + count, with: part)
    } else {
      data.insert(contentsOf: part, at: random.below(data.count + 1))
    }
  }

  /// Takes part of another input: either a piece of it, or its end after the start of this one.
  private mutating func cross(_ data: inout [UInt8], _ other: [UInt8]) {
    if random.chance(2) {
      let cut = random.below(data.count + 1), from = random.below(other.count + 1)
      data = Array(data[..<cut]) + Array(other[from...])
    } else {
      let count = 1 + random.below(min(other.count, 256))
      let from = random.below(other.count - count + 1)
      data.insert(contentsOf: other[from..<from + count], at: random.below(data.count + 1))
    }
  }

  private mutating func useWord(_ data: inout [UInt8]) {
    let word = dictionary[random.below(dictionary.count)]
    if data.count >= word.count, random.chance(2) {
      let start = random.below(data.count - word.count + 1)
      data.replaceSubrange(start..<start + word.count, with: word)
    } else {
      data.insert(contentsOf: word, at: random.below(data.count + 1))
    }
  }
}

/// Reads the dictionaries libFuzzer and AFL use: one quoted word per line, with `\\`, `\"` and `\xAB` escapes, and `#`
/// for comments.
enum FuzzDictionary {
  static func load(_ path: String) throws -> [[UInt8]] {
    parse(try String(contentsOf: URL(filePath: path), encoding: .utf8))
  }

  static func parse(_ text: String) -> [[UInt8]] {
    var words: [[UInt8]] = []
    for line in text.split(whereSeparator: \.isNewline) {
      let line = line.trimmingCharacters(in: .whitespaces)
      guard !line.hasPrefix("#"), let open = line.firstIndex(of: "\""), let close = line.lastIndex(of: "\""), open < close else { continue }
      let inside = Array(line[line.index(after: open)..<close].utf8)
      var word: [UInt8] = []
      var index = 0
      while index < inside.count {
        let byte = inside[index]
        index += 1
        guard byte == UInt8(ascii: "\\"), index < inside.count else {
          word.append(byte)
          continue
        }
        let escaped = inside[index]
        index += 1
        switch escaped {
        case UInt8(ascii: "x") where index + 1 < inside.count:
          if let value = UInt8(String(decoding: inside[index...index + 1], as: UTF8.self), radix: 16) {
            word.append(value)
            index += 2
          } else {
            word.append(escaped)
          }
        case UInt8(ascii: "n"): word.append(0x0A)
        case UInt8(ascii: "r"): word.append(0x0D)
        case UInt8(ascii: "t"): word.append(0x09)
        default: word.append(escaped)
        }
      }
      if !word.isEmpty { words.append(word) }
    }
    return words
  }
}
