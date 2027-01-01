import Foundation

extension WebAuthn {
  /// Client data (WebAuthn §5.8.1): what the browser says it had the authenticator sign. Sections 7.1 and 7.2 check its type,
  /// challenge and origin, and Swirl's page is never in a frame of another site.
  enum ClientData {
    static let maximumSize = 16 * 1024
    /// WebAuthn asks for at least 16 random bytes; the server's have 32.
    static let minimumChallenge = 16

    static func check(_ data: Data, type: String, challenge: Data, origin: String) throws(Failure) {
      // Without a challenge of its own the server has nothing to check against: one that's empty would match an empty one.
      guard challenge.count >= minimumChallenge else { throw .expired }
      guard !data.isEmpty, data.count <= maximumSize else { throw .invalid }
      var reader = JSONReader(data)
      let members = try reader.document()
      guard case .string(let kind)? = members["type"], case .string(let sent)? = members["challenge"], case .string(let from)? = members["origin"] else {
        throw .invalid
      }
      guard kind.utf8.elementsEqual(type.utf8) else { throw .wrong }
      guard WebAuthn.isEqual(Array(sent.utf8), Array(Base64URL.encode(challenge).utf8)) else { throw .wrong }
      guard from.utf8.elementsEqual(origin.utf8) else { throw .wrong }
      switch members["crossOrigin"] {
      case nil, .boolean(false)?: break
      case .boolean(true)?: throw .wrong
      default: throw .invalid
      }
      // Token Binding (Level 2, step 10 of 7.1 and 14 of 7.2): the server's TLS never offers it, so no browser used it.
      if let binding = members["tokenBinding"] {
        guard case .object(let fields) = binding, case .string(let status)? = fields["status"] else { throw .invalid }
        guard status != "present" else { throw .wrong }
      }
    }
  }

  /// A JSON value, with only what the checks look at kept.
  enum JSON: Equatable {
    case string(String)
    case boolean(Bool)
    case object([String: JSON])
    /// A number, an array or null, which no check looks into.
    case other
  }

  /// Reads JSON (RFC 8259) from strangers: UTF-8 only, at most 16 deep, each name once in an object, and nothing after the
  /// value but white space.
  struct JSONReader {
    static let maximumDepth = 16

    private let bytes: [UInt8]
    private var position = 0

    init(_ data: Data) { bytes = [UInt8](data) }

    /// The object that the whole text is.
    mutating func document() throws(Failure) -> [String: JSON] {
      skipSpace()
      guard case .object(let members) = try value(level: 1) else { throw .invalid }
      skipSpace()
      guard position == bytes.count else { throw .invalid }
      return members
    }

    private mutating func value(level: Int) throws(Failure) -> JSON {
      guard level <= Self.maximumDepth else { throw .invalid }
      switch try peek() {
      case UInt8(ascii: "{"): return try object(level: level)
      case UInt8(ascii: "["):
        try array(level: level)
        return .other
      case UInt8(ascii: "\""): return try .string(string())
      case UInt8(ascii: "t"):
        try word("true")
        return .boolean(true)
      case UInt8(ascii: "f"):
        try word("false")
        return .boolean(false)
      case UInt8(ascii: "n"):
        try word("null")
        return .other
      default:
        try number()
        return .other
      }
    }

    private mutating func object(level: Int) throws(Failure) -> JSON {
      position += 1
      var members: [String: JSON] = [:]
      skipSpace()
      if try peek() == UInt8(ascii: "}") {
        position += 1
        return .object(members)
      }
      while true {
        skipSpace()
        guard try peek() == UInt8(ascii: "\"") else { throw .invalid }
        let name = try string()
        skipSpace()
        guard try take() == UInt8(ascii: ":") else { throw .invalid }
        skipSpace()
        let member = try value(level: level + 1)
        // Two readers could each take another one of them.
        guard members.updateValue(member, forKey: name) == nil else { throw .invalid }
        skipSpace()
        switch try take() {
        case UInt8(ascii: ","): continue
        case UInt8(ascii: "}"): return .object(members)
        default: throw .invalid
        }
      }
    }

    private mutating func array(level: Int) throws(Failure) {
      position += 1
      skipSpace()
      if try peek() == UInt8(ascii: "]") {
        position += 1
        return
      }
      while true {
        skipSpace()
        _ = try value(level: level + 1)
        skipSpace()
        switch try take() {
        case UInt8(ascii: ","): continue
        case UInt8(ascii: "]"): return
        default: throw .invalid
        }
      }
    }

    private mutating func string() throws(Failure) -> String {
      position += 1
      var text: [UInt8] = []
      while true {
        let byte = try take()
        switch byte {
        case UInt8(ascii: "\""):
          guard let decoded = String(validating: text, as: UTF8.self) else { throw .invalid }
          return decoded
        case UInt8(ascii: "\\"):
          let escape = try take()
          switch escape {
          case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): text.append(escape)
          case UInt8(ascii: "b"): text.append(0x08)
          case UInt8(ascii: "f"): text.append(0x0C)
          case UInt8(ascii: "n"): text.append(0x0A)
          case UInt8(ascii: "r"): text.append(0x0D)
          case UInt8(ascii: "t"): text.append(0x09)
          case UInt8(ascii: "u"):
            var code = try hex()
            if (0xD800...0xDBFF).contains(code) {
              guard try take() == UInt8(ascii: "\\"), try take() == UInt8(ascii: "u") else { throw .invalid }
              let low = try hex()
              guard (0xDC00...0xDFFF).contains(low) else { throw .invalid }
              code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
            } else if (0xDC00...0xDFFF).contains(code) {
              throw .invalid
            }
            guard let scalar = Unicode.Scalar(code) else { throw .invalid }
            text.append(contentsOf: String(Character(scalar)).utf8)
          default: throw .invalid
          }
        // Control characters only come escaped.
        case 0x00..<0x20: throw .invalid
        default: text.append(byte)
        }
      }
    }

    private mutating func hex() throws(Failure) -> UInt32 {
      var code: UInt32 = 0
      for _ in 0..<4 {
        let byte = try take()
        let digit: UInt8
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): digit = byte - UInt8(ascii: "0")
        case UInt8(ascii: "A")...UInt8(ascii: "F"): digit = byte - UInt8(ascii: "A") + 10
        case UInt8(ascii: "a")...UInt8(ascii: "f"): digit = byte - UInt8(ascii: "a") + 10
        default: throw .invalid
        }
        code = code << 4 | UInt32(digit)
      }
      return code
    }

    /// A number as RFC 8259 writes it, only checked: no check needs its value.
    private mutating func number() throws(Failure) {
      if position < bytes.count, bytes[position] == UInt8(ascii: "-") { position += 1 }
      if position < bytes.count, bytes[position] == UInt8(ascii: "0") {
        position += 1
      } else {
        guard digits() > 0 else { throw .invalid }
      }
      if position < bytes.count, bytes[position] == UInt8(ascii: ".") {
        position += 1
        guard digits() > 0 else { throw .invalid }
      }
      if position < bytes.count, bytes[position] == UInt8(ascii: "e") || bytes[position] == UInt8(ascii: "E") {
        position += 1
        if position < bytes.count, bytes[position] == UInt8(ascii: "+") || bytes[position] == UInt8(ascii: "-") { position += 1 }
        guard digits() > 0 else { throw .invalid }
      }
    }

    /// Moves past decimal digits, and says how many there were.
    private mutating func digits() -> Int {
      let start = position
      while position < bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[position]) { position += 1 }
      return position - start
    }

    private mutating func word(_ text: String) throws(Failure) {
      for expected in text.utf8 {
        guard try take() == expected else { throw .invalid }
      }
    }

    private mutating func skipSpace() {
      while position < bytes.count, bytes[position] == 0x20 || bytes[position] == 0x09 || bytes[position] == 0x0A || bytes[position] == 0x0D {
        position += 1
      }
    }

    private func peek() throws(Failure) -> UInt8 {
      guard position < bytes.count else { throw .invalid }
      return bytes[position]
    }

    private mutating func take() throws(Failure) -> UInt8 {
      guard position < bytes.count else { throw .invalid }
      defer { position += 1 }
      return bytes[position]
    }
  }
}
