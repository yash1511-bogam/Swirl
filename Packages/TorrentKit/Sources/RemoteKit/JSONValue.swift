import Foundation

/// A JSON value as it travels between Swirl's devices.
///
/// What arrives is read by a parser of its own, with limits that Foundation's doesn't promise on every system: how deeply
/// values nest, no key twice in one object, and only valid UTF-8. Whole numbers stay integers, so a value is the same after any
/// number of trips, and a patch between two states only has what really changed.
public enum JSONValue: Sendable, Hashable {
  case null
  case bool(Bool)
  case integer(Int64)
  /// Never whole and never infinite: those are integers, or null.
  case double(Double)
  case string(String)
  case array([JSONValue])
  case object([String: JSONValue])

  /// A number, as an integer when it's whole.
  public init(_ number: Double) {
    if let whole = Int64(exactly: number) {
      self = .integer(whole)
    } else if number.isFinite {
      self = .double(number)
    } else {
      // JSON has no words for these.
      self = .null
    }
  }

  public init(_ number: Int) { self = .integer(Int64(number)) }

  /// Bytes, as base64.
  public init(bytes: Data) { self = .string(bytes.base64EncodedString()) }

  public var stringValue: String? { if case .string(let text) = self { text } else { nil } }
  public var boolValue: Bool? { if case .bool(let value) = self { value } else { nil } }
  public var arrayValue: [JSONValue]? { if case .array(let items) = self { items } else { nil } }
  public var objectValue: [String: JSONValue]? { if case .object(let members) = self { members } else { nil } }
  public var isNull: Bool { self == .null }

  public var intValue: Int? {
    switch self {
    case .integer(let number): Int(exactly: number)
    default: nil
    }
  }

  public var doubleValue: Double? {
    switch self {
    case .integer(let number): Double(number)
    case .double(let number): number
    default: nil
    }
  }

  /// Bytes that were sent as base64, which is how keys and shares travel.
  public var bytesValue: Data? { stringValue.flatMap { Data(base64Encoded: $0) } }

  public subscript(key: String) -> JSONValue? { objectValue?[key] }

  /// The same value without members that are null. The bridge leaves out what's missing in the same way, and a merge patch
  /// can't tell a null from a removal.
  public var withoutNulls: JSONValue {
    switch self {
    case .object(let members): .object(members.compactMapValues { $0 == .null ? nil : $0.withoutNulls })
    case .array(let items): .array(items.map(\.withoutNulls))
    default: self
    }
  }
}

extension JSONValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral, ExpressibleByBooleanLiteral,
  ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral
{
  public init(stringLiteral value: String) { self = .string(value) }
  public init(integerLiteral value: Int64) { self = .integer(value) }
  public init(floatLiteral value: Double) { self.init(value) }
  public init(booleanLiteral value: Bool) { self = .bool(value) }
  public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
  public init(dictionaryLiteral elements: (String, JSONValue)...) { self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last })) }
}

// MARK: Reading

extension JSONValue {
  public struct ParseError: Error, Sendable, Hashable, CustomStringConvertible {
    public let offset: Int
    public let reason: String
    public var description: String { "Not usable JSON at byte \(offset): \(reason)" }
  }

  /// Reads one JSON text (RFC 8259), strictly.
  /// - Parameter depth: How deeply arrays and objects may nest.
  public init(parsing data: Data, depth: Int = 32) throws {
    var parser = JSONParser(bytes: [UInt8](data), depthLimit: depth)
    self = try parser.document()
  }
}

private struct JSONParser {
  let bytes: [UInt8]
  let depthLimit: Int
  var index = 0

  init(bytes: [UInt8], depthLimit: Int) {
    self.bytes = bytes
    self.depthLimit = depthLimit
  }

  private static let quote = UInt8(ascii: "\""), backslash = UInt8(ascii: "\\"), slash = UInt8(ascii: "/")
  private static let comma = UInt8(ascii: ","), colon = UInt8(ascii: ":"), minus = UInt8(ascii: "-"), plus = UInt8(ascii: "+")
  private static let dot = UInt8(ascii: "."), zero = UInt8(ascii: "0")

  func fail(_ reason: String) -> JSONValue.ParseError { JSONValue.ParseError(offset: index, reason: reason) }

  mutating func document() throws -> JSONValue {
    skipSpace()
    let result = try value(depth: 0)
    skipSpace()
    guard index == bytes.count else { throw fail("text after the value") }
    return result
  }

  private var current: UInt8? { index < bytes.count ? bytes[index] : nil }

  private mutating func skipSpace() {
    while let byte = current, byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D { index += 1 }
  }

  private mutating func value(depth: Int) throws -> JSONValue {
    guard let byte = current else { throw fail("the end came too early") }
    switch byte {
    case UInt8(ascii: "{"): return try object(depth: depth + 1)
    case UInt8(ascii: "["): return try array(depth: depth + 1)
    case Self.quote: return .string(try string())
    case UInt8(ascii: "t"):
      try word("true")
      return .bool(true)
    case UInt8(ascii: "f"):
      try word("false")
      return .bool(false)
    case UInt8(ascii: "n"):
      try word("null")
      return .null
    case Self.minus, Self.zero...UInt8(ascii: "9"): return try number()
    default: throw fail("a character that can't start a value")
    }
  }

  private mutating func word(_ text: String) throws {
    let expected = Array(text.utf8)
    guard bytes.count - index >= expected.count, bytes[index..<index + expected.count].elementsEqual(expected) else { throw fail("an unknown word") }
    index += expected.count
  }

  private mutating func object(depth: Int) throws -> JSONValue {
    guard depth <= depthLimit else { throw fail("values nested too deeply") }
    index += 1
    var members: [String: JSONValue] = [:]
    skipSpace()
    if current == UInt8(ascii: "}") {
      index += 1
      return .object(members)
    }
    while true {
      skipSpace()
      guard current == Self.quote else { throw fail("a name was expected") }
      let name = try string()
      skipSpace()
      guard current == Self.colon else { throw fail("“:” was expected") }
      index += 1
      skipSpace()
      let member = try value(depth: depth)
      // Two readers could each take another one of them.
      guard members.updateValue(member, forKey: name) == nil else { throw fail("a name that's there twice") }
      skipSpace()
      guard let next = current else { throw fail("the end came too early") }
      switch next {
      case Self.comma: index += 1
      case UInt8(ascii: "}"):
        index += 1
        return .object(members)
      default: throw fail("“,” or “}” was expected")
      }
    }
  }

  private mutating func array(depth: Int) throws -> JSONValue {
    guard depth <= depthLimit else { throw fail("values nested too deeply") }
    index += 1
    var items: [JSONValue] = []
    skipSpace()
    if current == UInt8(ascii: "]") {
      index += 1
      return .array(items)
    }
    while true {
      skipSpace()
      items.append(try value(depth: depth))
      skipSpace()
      guard let next = current else { throw fail("the end came too early") }
      switch next {
      case Self.comma: index += 1
      case UInt8(ascii: "]"):
        index += 1
        return .array(items)
      default: throw fail("“,” or “]” was expected")
      }
    }
  }

  private mutating func string() throws -> String {
    index += 1
    let start = index
    // Most strings have no escapes, and are taken as they are.
    while let byte = current {
      if byte == Self.quote {
        let text = try decode(bytes[start..<index])
        index += 1
        return text
      }
      if byte == Self.backslash { break }
      guard byte >= 0x20 else { throw fail("a control character in a string") }
      index += 1
    }
    var buffer = [UInt8](bytes[start..<index])
    while let byte = current {
      switch byte {
      case Self.quote:
        index += 1
        return try decode(buffer[...])
      case Self.backslash:
        index += 1
        guard let escape = current else { throw fail("a string without its end") }
        index += 1
        switch escape {
        case Self.quote, Self.backslash, Self.slash: buffer.append(escape)
        case UInt8(ascii: "b"): buffer.append(0x08)
        case UInt8(ascii: "f"): buffer.append(0x0C)
        case UInt8(ascii: "n"): buffer.append(0x0A)
        case UInt8(ascii: "r"): buffer.append(0x0D)
        case UInt8(ascii: "t"): buffer.append(0x09)
        case UInt8(ascii: "u"):
          var code = try hex()
          if (0xD800...0xDBFF).contains(code) {
            guard index + 1 < bytes.count, bytes[index] == Self.backslash, bytes[index + 1] == UInt8(ascii: "u") else { throw fail("half of a character") }
            index += 2
            let low = try hex()
            guard (0xDC00...0xDFFF).contains(low) else { throw fail("half of a character") }
            code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
          } else if (0xDC00...0xDFFF).contains(code) {
            throw fail("half of a character")
          }
          guard let scalar = Unicode.Scalar(code) else { throw fail("a character that doesn't exist") }
          buffer.append(contentsOf: String(Character(scalar)).utf8)
        default: throw fail("an unknown escape")
        }
      default:
        guard byte >= 0x20 else { throw fail("a control character in a string") }
        buffer.append(byte)
        index += 1
      }
    }
    throw fail("a string without its end")
  }

  private mutating func hex() throws -> UInt32 {
    guard index + 4 <= bytes.count else { throw fail("a short \\u escape") }
    var code: UInt32 = 0
    for _ in 0..<4 {
      let byte = bytes[index]
      let digit: UInt32
      switch byte {
      case 0x30...0x39: digit = UInt32(byte - 0x30)
      case 0x41...0x46: digit = UInt32(byte - 0x41 + 10)
      case 0x61...0x66: digit = UInt32(byte - 0x61 + 10)
      default: throw fail("a wrong \\u escape")
      }
      code = code << 4 | digit
      index += 1
    }
    return code
  }

  private func decode(_ slice: ArraySlice<UInt8>) throws -> String {
    guard let text = String(validating: slice, as: UTF8.self) else { throw fail("text that isn't UTF-8") }
    return text
  }

  private mutating func number() throws -> JSONValue {
    let start = index
    func isDigit(_ byte: UInt8?) -> Bool { byte.map { (0x30...0x39).contains($0) } ?? false }
    if current == Self.minus { index += 1 }
    if current == Self.zero {
      index += 1
    } else if isDigit(current) {
      while isDigit(current) { index += 1 }
    } else {
      throw fail("a number without digits")
    }
    var isWhole = true
    if current == Self.dot {
      isWhole = false
      index += 1
      guard isDigit(current) else { throw fail("a number without digits after the point") }
      while isDigit(current) { index += 1 }
    }
    if current == UInt8(ascii: "e") || current == UInt8(ascii: "E") {
      isWhole = false
      index += 1
      if current == Self.plus || current == Self.minus { index += 1 }
      guard isDigit(current) else { throw fail("a number without digits in its exponent") }
      while isDigit(current) { index += 1 }
    }
    // Nothing that Swirl sends needs more, and very long ones take long to read.
    guard index - start <= 40 else { throw fail("a number that's too long") }
    let text = String(decoding: bytes[start..<index], as: UTF8.self)
    if isWhole, let whole = Int64(text) { return .integer(whole) }
    guard let number = Double(text), number.isFinite else { throw fail("a number that's too large") }
    return JSONValue(number)
  }
}

// MARK: Writing

extension JSONValue {
  /// UTF-8 JSON with the members of objects in order, so the same value is always the same text.
  public var serialized: Data {
    var output: [UInt8] = []
    output.reserveCapacity(128)
    write(into: &output)
    return Data(output)
  }

  private func write(into output: inout [UInt8]) {
    switch self {
    case .null: output.append(contentsOf: "null".utf8)
    case .bool(let value): output.append(contentsOf: (value ? "true" : "false").utf8)
    case .integer(let number): output.append(contentsOf: String(number).utf8)
    case .double(let number):
      // Swift writes the shortest text that reads back as the same number, such as 0.1 or 1e-07.
      output.append(contentsOf: (number.isFinite ? "\(number)" : "null").utf8)
    case .string(let text): Self.write(text, into: &output)
    case .array(let items):
      output.append(UInt8(ascii: "["))
      for (position, item) in items.enumerated() {
        if position > 0 { output.append(UInt8(ascii: ",")) }
        item.write(into: &output)
      }
      output.append(UInt8(ascii: "]"))
    case .object(let members):
      output.append(UInt8(ascii: "{"))
      for (position, name) in members.keys.sorted().enumerated() {
        if position > 0 { output.append(UInt8(ascii: ",")) }
        Self.write(name, into: &output)
        output.append(UInt8(ascii: ":"))
        members[name]?.write(into: &output)
      }
      output.append(UInt8(ascii: "}"))
    }
  }

  private static func write(_ text: String, into output: inout [UInt8]) {
    let digits = Array("0123456789abcdef".utf8)
    output.append(UInt8(ascii: "\""))
    for byte in text.utf8 {
      switch byte {
      case UInt8(ascii: "\""): output.append(contentsOf: "\\\"".utf8)
      case UInt8(ascii: "\\"): output.append(contentsOf: "\\\\".utf8)
      case 0x0A: output.append(contentsOf: "\\n".utf8)
      case 0x0D: output.append(contentsOf: "\\r".utf8)
      case 0x09: output.append(contentsOf: "\\t".utf8)
      case 0..<0x20: output.append(contentsOf: [UInt8(ascii: "\\"), UInt8(ascii: "u"), 0x30, 0x30, digits[Int(byte >> 4)], digits[Int(byte & 0x0F)]])
      default: output.append(byte)
      }
    }
    output.append(UInt8(ascii: "\""))
  }
}
