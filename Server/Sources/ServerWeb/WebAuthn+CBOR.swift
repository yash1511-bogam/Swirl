import Foundation

extension WebAuthn {
  /// A value of CBOR (RFC 8949), as far as WebAuthn uses it: integers, byte and text strings, arrays, maps, false, true and null.
  enum CBOR: Sendable, Equatable {
    case unsigned(UInt64)
    /// -1 minus the number, as CBOR writes negative integers.
    case negative(UInt64)
    case bytes(Data)
    case text(String)
    case array([CBOR])
    case map([Key: CBOR])
    case boolean(Bool)
    case null

    /// What a map's names may be: integers, as COSE keys have them, or text, as attestation objects have them.
    enum Key: Sendable, Hashable {
      case unsigned(UInt64)
      case negative(UInt64)
      case text(String)
    }

    /// The member of a map with this integer as its name.
    subscript(label: Int) -> CBOR? {
      guard case .map(let members) = self else { return nil }
      let key: Key = label >= 0 ? .unsigned(UInt64(label)) : .negative(UInt64(-1 - label))
      return members[key]
    }

    subscript(name: String) -> CBOR? {
      guard case .map(let members) = self else { return nil }
      return members[.text(name)]
    }

    var dataValue: Data? {
      guard case .bytes(let data) = self else { return nil }
      return data
    }

    var textValue: String? {
      guard case .text(let text) = self else { return nil }
      return text
    }

    var intValue: Int? {
      switch self {
      case .unsigned(let number): return number <= UInt64(Int.max) ? Int(number) : nil
      case .negative(let number): return number <= UInt64(Int.max) ? -1 - Int(number) : nil
      default: return nil
      }
    }
  }

  /// Reads CBOR from strangers: definite lengths only, no tags, no floating point numbers or other simple values, text that's
  /// UTF-8, maps whose names are integers or text and each there once, at most 16 deep, and no length or count beyond the bytes
  /// that are there, so damaged input can't make it allocate, loop or recurse more than the input allows.
  struct CBORReader {
    static let maximumDepth = 16

    private let bytes: [UInt8]
    private(set) var position: Int

    init(_ bytes: [UInt8], at position: Int = 0) {
      self.bytes = bytes
      self.position = min(max(position, 0), bytes.count)
    }

    /// The one value that `data` is, with nothing after it.
    static func read(_ data: Data) throws(Failure) -> CBOR {
      var reader = CBORReader([UInt8](data))
      let value = try reader.value()
      guard reader.position == reader.bytes.count else { throw .invalid }
      return value
    }

    /// The value at the reader's position, which moves to the first byte after it.
    mutating func value() throws(Failure) -> CBOR { try value(level: 1) }

    private mutating func value(level: Int) throws(Failure) -> CBOR {
      guard level <= Self.maximumDepth else { throw .invalid }
      let initial = try byte()
      let major = initial >> 5, info = initial & 0x1F
      switch major {
      case 0: return try .unsigned(argument(info))
      case 1: return try .negative(argument(info))
      case 2: return try .bytes(Data(string(info)))
      case 3:
        guard let text = try String(validating: string(info), as: UTF8.self) else { throw .invalid }
        return .text(text)
      case 4:
        // Nothing is reserved ahead, so what's kept grows only with values that are really there.
        let count = try itemCount(info, bytesEach: 1)
        var items: [CBOR] = []
        for _ in 0..<count { items.append(try value(level: level + 1)) }
        return .array(items)
      case 5:
        let count = try itemCount(info, bytesEach: 2)
        var members: [CBOR.Key: CBOR] = [:]
        for _ in 0..<count {
          let key: CBOR.Key
          switch try value(level: level + 1) {
          case .unsigned(let number): key = .unsigned(number)
          case .negative(let number): key = .negative(number)
          case .text(let text): key = .text(text)
          default: throw .invalid
          }
          let member = try value(level: level + 1)
          // Two readers could each take another one of them.
          guard members.updateValue(member, forKey: key) == nil else { throw .invalid }
        }
        return .map(members)
      case 7:
        switch info {
        case 20: return .boolean(false)
        case 21: return .boolean(true)
        case 22: return .null
        default: throw .invalid
        }
      // Tags (6) would let a value stand for something else.
      default: throw .invalid
      }
    }

    private mutating func byte() throws(Failure) -> UInt8 {
      guard position < bytes.count else { throw .invalid }
      defer { position += 1 }
      return bytes[position]
    }

    /// The number after a value's first byte: the value itself, a length or a count.
    private mutating func argument(_ info: UInt8) throws(Failure) -> UInt64 {
      let size: Int
      switch info {
      case 0..<24: return UInt64(info)
      case 24: size = 1
      case 25: size = 2
      case 26: size = 4
      case 27: size = 8
      // 28 to 30 mean nothing yet, and 31 is an indefinite length.
      default: throw .invalid
      }
      var number: UInt64 = 0
      for _ in 0..<size {
        let next = try byte()
        number = number << 8 | UInt64(next)
      }
      return number
    }

    /// The bytes of a byte or text string.
    private mutating func string(_ info: UInt8) throws(Failure) -> ArraySlice<UInt8> {
      let length = try argument(info)
      guard length <= UInt64(bytes.count - position) else { throw .invalid }
      let end = position + Int(length)
      defer { position = end }
      return bytes[position..<end]
    }

    /// How many values an array or a map has: never more than the bytes left could hold, since each takes at least one.
    private mutating func itemCount(_ info: UInt8, bytesEach: Int) throws(Failure) -> Int {
      let count = try argument(info)
      guard count <= UInt64((bytes.count - position) / bytesEach) else { throw .invalid }
      return Int(count)
    }
  }
}
