import Foundation

/// Reads the pieces an SSH message is made of (RFC 4251). It keeps the message as it came and a place in it, so reading
/// copies only the pieces that are taken.
struct SSHReader {
  private let data: Data
  private var offset: Int

  init(_ data: Data) {
    self.data = data
    offset = data.startIndex
  }

  /// Everything that's left.
  var rest: Data { Data(data[offset...]) }
  var isAtEnd: Bool { offset >= data.endIndex }

  mutating func take(_ count: Int) throws -> Data {
    guard count >= 0, data.endIndex - offset >= count else { throw CloudError.offline }
    defer { offset += count }
    return Data(data[offset..<offset + count])
  }
  mutating func byte() throws -> UInt8 { try take(1)[0] }
  mutating func integer() throws -> UInt32 { try take(4).reduce(0) { $0 << 8 | UInt32($1) } }
  mutating func string() throws -> Data { try take(Int(try integer())) }
  mutating func text() throws -> String { String(decoding: try string(), as: UTF8.self) }
  mutating func names() throws -> [String] { try text().split(separator: ",").map(String.init) }
}

/// Writes them.
struct SSHWriter {
  var data = Data()
  /// - Parameter capacity: How much it will hold. A message with a secret in it gets enough, so the secret isn't copied
  ///   while the buffer grows.
  init(_ message: UInt8? = nil, capacity: Int = 0) {
    if capacity > 0 { data.reserveCapacity(capacity) }
    if let message { data.append(message) }
  }

  mutating func byte(_ value: UInt8) { data.append(value) }
  mutating func flag(_ value: Bool) { data.append(value ? 1 : 0) }
  mutating func integer(_ value: UInt32) { withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) } }
  mutating func string(_ value: some DataProtocol) {
    integer(UInt32(value.count))
    data.append(contentsOf: value)
  }
  mutating func string(_ value: String) { string(Data(value.utf8)) }
  mutating func names(_ values: [String]) { string(values.joined(separator: ",")) }
  /// A positive number, without zeros in front but with one if it would look negative. It's written straight from `value`,
  /// which can be a secret's own bytes.
  mutating func number(_ value: some DataProtocol) {
    let digits = value.drop { $0 == 0 }
    let isNegative = digits.first.map { $0 >= 0x80 } == true
    integer(UInt32(digits.count + (isNegative ? 1 : 0)))
    if isNegative { data.append(0) }
    data.append(contentsOf: digits)
  }

  /// Overwrites what it holds, for messages with a secret in them.
  mutating func wipe() { data.wipe() }
}

/// The few parts of DER that keys need.
enum DER {
  static func item(_ tag: UInt8, _ content: Data) -> Data {
    var length = Data()
    if content.count < 0x80 {
      length.append(UInt8(content.count))
    } else {
      var digits = Data(), count = content.count
      while count > 0 {
        digits.insert(UInt8(count & 0xFF), at: 0)
        count >>= 8
      }
      length = Data([0x80 | UInt8(digits.count)]) + digits
    }
    return Data([tag]) + length + content
  }

  static func number(_ value: Data) -> Data {
    let digits = Data(value.drop { $0 == 0 })
    return item(2, digits.isEmpty ? Data([0]) : digits[0] >= 0x80 ? Data([0]) + digits : digits)
  }

  static func sequence(_ items: [Data]) -> Data { item(0x30, items.reduce(Data(), +)) }

  /// The items inside another.
  static func items(_ data: Data) -> [(tag: UInt8, content: Data)] {
    var result: [(UInt8, Data)] = []
    var rest = [UInt8](data)[...]
    while rest.count >= 2 {
      let tag = rest.removeFirst()
      var length = Int(rest.removeFirst())
      if length >= 0x80 {
        let digits = length & 0x7F
        guard digits <= 4, rest.count >= digits else { return result }
        length = rest.prefix(digits).reduce(0) { $0 << 8 | Int($1) }
        rest = rest.dropFirst(digits)
      }
      guard rest.count >= length else { return result }
      result.append((tag, Data(rest.prefix(length))))
      rest = rest.dropFirst(length)
    }
    return result
  }
}

/// Just enough arithmetic on large numbers for RSA keys that come without all their parts.
enum LargeNumber {
  /// `value` modulo `divisor - 1`, both big-endian.
  static func remainder(_ value: Data, moduloOneLessThan divisor: Data) -> Data {
    var limit = [UInt8](divisor.drop { $0 == 0 })
    guard let last = limit.last, last & 1 == 1 else { return Data() }  // Primes are odd, so nothing is borrowed.
    limit[limit.count - 1] = last - 1
    limit.insert(0, at: 0)
    var rest = [UInt8](repeating: 0, count: limit.count)
    for byte in value {
      for bit in (0..<8).reversed() {
        var carry = byte >> bit & 1
        for index in rest.indices.reversed() {
          let next = rest[index] >> 7
          rest[index] = rest[index] << 1 | carry
          carry = next
        }
        if !rest.lexicographicallyPrecedes(limit) {
          var borrow = 0
          for index in rest.indices.reversed() {
            let difference = Int(rest[index]) - Int(limit[index]) - borrow
            borrow = difference < 0 ? 1 : 0
            rest[index] = UInt8(truncatingIfNeeded: difference)
          }
        }
      }
    }
    return Data(rest)
  }
}
