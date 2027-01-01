#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation

/// The web page's socket (RFC 6455) as the server speaks it: the answer to the upgrade, frames that go out, and a strict reader
/// for what the browser sends (Docs/REMOTE.md, "Calls and live updates").
public enum WebSocket {
  /// The protocol the page asks for, and the only one there is.
  public static let subprotocol = "swirl-web.1"
  static let guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

  public enum Opcode: UInt8, Sendable {
    case continuation = 0, text = 1, binary = 2, close = 8, ping = 9, pong = 10
  }

  /// The codes of a close frame that the server sends.
  public enum CloseCode: UInt16, Sendable {
    case normal = 1000, goingAway = 1001, protocolError = 1002, unsupported = 1003, invalidData = 1007, policy = 1008, tooLarge = 1009
  }

  /// Why an upgrade isn't one.
  public enum Refusal: Error, Sendable, Equatable {
    /// Not a WebSocket's upgrade at all, or one with a key that isn't 16 bytes.
    case notUpgrade
    /// Another version than 13, the only one browsers speak: the answer says which one the server has.
    case version
    /// Without the page's protocol.
    case subprotocol
  }

  /// Checks an upgrade, by its headers with lowercase names, and gives the `Sec-WebSocket-Accept` that answers it.
  public static func accept(method: String, headers: [String: String]) throws(Refusal) -> String {
    guard method == "GET", headers["upgrade"]?.lowercased() == "websocket",
      tokens(headers["connection"]).contains("upgrade"), let key = headers["sec-websocket-key"]?.trimmingCharacters(in: .whitespaces),
      key.utf8.count == 24, Data(base64Encoded: key)?.count == 16
    else { throw Refusal.notUpgrade }
    guard headers["sec-websocket-version"]?.trimmingCharacters(in: .whitespaces) == "13" else { throw Refusal.version }
    guard tokens(headers["sec-websocket-protocol"], lowercased: false).contains(subprotocol) else { throw Refusal.subprotocol }
    return acceptValue(key)
  }

  /// RFC 6455, section 4.2.2: base64 of the SHA-1 of the key and the protocol's GUID.
  public static func acceptValue(_ key: String) -> String {
    Data(Insecure.SHA1.hash(data: Data((key + guid).utf8))).base64EncodedString()
  }

  /// The items of a header that lists them with commas.
  static func tokens(_ value: String?, lowercased: Bool = true) -> [String] {
    (value ?? "").split(separator: ",").prefix(32).map { item in
      let token = item.trimmingCharacters(in: .whitespaces)
      return lowercased ? token.lowercased() : token
    }
  }

  /// One frame from the server: whole (FIN), never masked, with the shortest length there is.
  public static func frame(_ opcode: Opcode, _ payload: Data) -> Data {
    var frame = Data(capacity: payload.count + 10)
    frame.append(0x80 | opcode.rawValue)
    switch payload.count {
    case 0..<126: frame.append(UInt8(payload.count))
    case 126...0xFFFF:
      frame.append(126)
      frame.append(contentsOf: [UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)])
    default:
      frame.append(127)
      let length = UInt64(payload.count)
      for shift in stride(from: 56, through: 0, by: -8) { frame.append(UInt8(length >> UInt64(shift) & 0xFF)) }
    }
    frame.append(payload)
    return frame
  }

  /// A close frame with its code, and a reason of at most 123 bytes.
  public static func close(_ code: CloseCode, reason: String = "") -> Data {
    var payload = Data([UInt8(code.rawValue >> 8), UInt8(code.rawValue & 0xFF)])
    var bytes = Array(reason.utf8.prefix(123))
    // A reason cut in the middle of a character wouldn't be UTF-8 any more.
    while !bytes.isEmpty, String(validatingUTF8Bytes: bytes) == nil { bytes.removeLast() }
    payload.append(contentsOf: bytes)
    return frame(.close, payload)
  }
}

/// Reads the browser's frames strictly (RFC 6455, section 5): every frame masked, no extensions, control frames whole and short,
/// messages in pieces only one after another, at most `limit` bytes for a message, and text that's UTF-8. A frame's length is
/// checked as soon as its head is there, before anything of it is kept, and it keeps at most one frame and one message.
public struct WebSocketReader: Sendable {
  public enum Event: Sendable, Equatable {
    /// A whole text message, valid UTF-8.
    case text(Data)
    /// The first frame of a binary message, which the page never sends; what's in it isn't kept.
    case binary
    case ping(Data)
    case pong
    /// The browser closes: its code, if it gave one, and its reason.
    case close(UInt16?, String)
  }

  /// What breaks the protocol, with the code the connection closes with.
  public enum Failure: Error, Sendable, Equatable {
    case protocolError(String)
    case invalidText
    case tooLarge

    public var code: WebSocket.CloseCode {
      switch self {
      case .protocolError: .protocolError
      case .invalidText: .invalidData
      case .tooLarge: .tooLarge
      }
    }
  }

  /// The largest message.
  public let limit: Int
  private var buffer: [UInt8] = []
  private var start = 0
  private var message: [UInt8] = []
  private var messageKind: WebSocket.Opcode?
  private var isClosed = false

  public init(limit: Int) { self.limit = limit }

  /// Bytes that came and weren't read yet.
  public var buffered: Int { buffer.count - start }

  public mutating func append(_ bytes: Data) throws(Failure) {
    guard !isClosed else { return }
    buffer.append(contentsOf: bytes)
    _ = try nextHead()
  }

  /// The next event, or nil until a whole frame is there. After a close, nothing more.
  public mutating func next() throws(Failure) -> Event? {
    while !isClosed {
      guard let head = try nextHead() else { return nil }
      guard buffered >= head.size + head.length else { return nil }
      let maskStart = start + head.size - 4
      let mask = (buffer[maskStart], buffer[maskStart + 1], buffer[maskStart + 2], buffer[maskStart + 3])
      var payload = [UInt8](repeating: 0, count: head.length)
      let payloadStart = start + head.size
      for index in 0..<head.length {
        let key: UInt8
        switch index & 3 {
        case 0: key = mask.0
        case 1: key = mask.1
        case 2: key = mask.2
        default: key = mask.3
        }
        payload[index] = buffer[payloadStart + index] ^ key
      }
      start = payloadStart + head.length
      compact()
      switch head.opcode {
      case .text, .binary:
        if head.opcode == .binary {
          isClosed = true
          return .binary
        }
        if head.isFinal { return .text(try Self.text(payload)) }
        messageKind = head.opcode
        message = payload
      case .continuation:
        message.append(contentsOf: payload)
        if head.isFinal {
          defer {
            message = []
            messageKind = nil
          }
          return .text(try Self.text(message))
        }
      case .ping: return .ping(Data(payload))
      case .pong: return .pong
      case .close:
        isClosed = true
        guard !payload.isEmpty else { return .close(nil, "") }
        guard payload.count >= 2 else { throw Failure.protocolError("a close frame of one byte") }
        let code = UInt16(payload[0]) << 8 | UInt16(payload[1])
        guard Self.isValid(code) else { throw Failure.protocolError("close code \(code)") }
        guard let reason = String(validatingUTF8Bytes: Array(payload[2...])) else { throw Failure.invalidText }
        return .close(code, reason)
      }
    }
    return nil
  }

  private struct Head {
    var opcode: WebSocket.Opcode
    var isFinal: Bool
    var length: Int
    /// Of the head with its mask.
    var size: Int
  }

  /// The next frame's head once all of it is there, checked against every rule that doesn't need its payload.
  private func nextHead() throws(Failure) -> Head? {
    guard buffered >= 2 else { return nil }
    let first = buffer[start], second = buffer[start + 1]
    guard first & 0x70 == 0 else { throw Failure.protocolError("reserved bits without an extension") }
    guard second & 0x80 != 0 else { throw Failure.protocolError("a frame from the browser without a mask") }
    guard let opcode = WebSocket.Opcode(rawValue: first & 0x0F) else { throw Failure.protocolError("opcode \(first & 0x0F)") }
    let isFinal = first & 0x80 != 0
    let short = Int(second & 0x7F)
    var size = 2
    var length = short
    if short == 126 {
      guard buffered >= 4 else { return nil }
      length = Int(buffer[start + 2]) << 8 | Int(buffer[start + 3])
      guard length >= 126 else { throw Failure.protocolError("a length that isn't the shortest") }
      size = 4
    } else if short == 127 {
      guard buffered >= 10 else { return nil }
      var value: UInt64 = 0
      for index in 0..<8 { value = value << 8 | UInt64(buffer[start + 2 + index]) }
      guard value >> 63 == 0 else { throw Failure.protocolError("a length with its highest bit set") }
      guard value > 0xFFFF else { throw Failure.protocolError("a length that isn't the shortest") }
      // Anything this long is larger than any message may be, so it's refused before its size is even an Int.
      guard value <= UInt64(limit) else { throw Failure.tooLarge }
      length = Int(value)
      size = 10
    }
    size += 4
    switch opcode {
    case .close, .ping, .pong:
      guard isFinal, length <= 125 else { throw Failure.protocolError("a control frame in pieces or longer than 125 bytes") }
    case .continuation:
      guard messageKind != nil else { throw Failure.protocolError("a continuation without a message") }
      guard message.count + length <= limit else { throw Failure.tooLarge }
    case .text, .binary:
      guard messageKind == nil else { throw Failure.protocolError("a new message before the last one ended") }
      guard length <= limit else { throw Failure.tooLarge }
    }
    return Head(opcode: opcode, isFinal: isFinal, length: length, size: size)
  }

  private mutating func compact() {
    if start == buffer.count {
      buffer.removeAll(keepingCapacity: buffer.capacity <= 1 << 20)
      start = 0
    } else if start >= 1 << 16 {
      buffer.removeFirst(start)
      start = 0
    }
  }

  private static func text(_ bytes: [UInt8]) throws(Failure) -> Data {
    guard String(validatingUTF8Bytes: bytes) != nil else { throw Failure.invalidText }
    return Data(bytes)
  }

  /// The codes a browser may close with (RFC 6455, section 7.4, and IANA's list), and those for applications.
  static func isValid(_ code: UInt16) -> Bool {
    switch code {
    case 1000...1003, 1007...1014, 3000...4999: true
    default: false
    }
  }
}

extension String {
  /// The text of bytes that are UTF-8 as RFC 3629 has it, or nil: no overlong forms, no surrogates, nothing above U+10FFFF.
  init?(validatingUTF8Bytes bytes: [UInt8]) {
    var index = 0
    while index < bytes.count {
      let byte = bytes[index]
      let length: Int
      var lowest: UInt8 = 0x80, highest: UInt8 = 0xBF
      switch byte {
      case 0x00...0x7F: length = 1
      case 0xC2...0xDF: length = 2
      case 0xE0:
        length = 3
        lowest = 0xA0
      case 0xE1...0xEC, 0xEE...0xEF: length = 3
      case 0xED:
        length = 3
        highest = 0x9F
      case 0xF0:
        length = 4
        lowest = 0x90
      case 0xF1...0xF3: length = 4
      case 0xF4:
        length = 4
        highest = 0x8F
      default: return nil
      }
      guard index + length <= bytes.count else { return nil }
      for offset in 1..<length {
        let next = bytes[index + offset]
        // Only the second byte has the narrower range; the others are plain continuation bytes.
        let range: ClosedRange<UInt8> = offset == 1 ? lowest...highest : 0x80...0xBF
        guard range.contains(next) else { return nil }
      }
      index += length
    }
    self = String(decoding: bytes, as: UTF8.self)
  }
}
