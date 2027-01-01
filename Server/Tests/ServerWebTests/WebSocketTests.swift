import Foundation
import Testing

@testable import ServerWeb

@Suite("The web page's socket")
struct WebSocketTests {
  /// A frame as a browser sends it: masked, with the shortest length, or another one where a test asks for it.
  static func frame(_ opcode: UInt8, _ payload: [UInt8], final: Bool = true, mask: [UInt8] = [0x37, 0xFA, 0x21, 0x3D], length: [UInt8]? = nil) -> [UInt8] {
    var bytes: [UInt8] = [(final ? 0x80 : 0) | opcode]
    if let length {
      bytes += length
      bytes[1] |= 0x80
    } else if payload.count < 126 {
      bytes.append(0x80 | UInt8(payload.count))
    } else if payload.count <= 0xFFFF {
      bytes += [0x80 | 126, UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)]
    } else {
      bytes.append(0x80 | 127)
      bytes += (0..<8).reversed().map { UInt8(truncatingIfNeeded: UInt64(payload.count) >> UInt64($0 * 8)) }
    }
    bytes += mask
    bytes += payload.enumerated().map { $0.element ^ mask[$0.offset % 4] }
    return bytes
  }

  static func text(_ text: String, final: Bool = true) -> [UInt8] { frame(1, Array(text.utf8), final: final) }

  /// Every event that bytes make, all at once or a byte at a time.
  static func events(_ bytes: [UInt8], limit: Int = 1 << 20, byteByByte: Bool = false) throws(WebSocketReader.Failure) -> [WebSocketReader.Event] {
    var reader = WebSocketReader(limit: limit)
    var events: [WebSocketReader.Event] = []
    let pieces = byteByByte ? bytes.map { [$0] } : [bytes]
    for piece in pieces {
      try reader.append(Data(piece))
      while let event = try reader.next() { events.append(event) }
    }
    return events
  }

  /// Why bytes break the protocol, or nil when they don't.
  static func failure(_ bytes: [UInt8], limit: Int = 1 << 20) -> WebSocketReader.Failure? {
    do throws(WebSocketReader.Failure) {
      _ = try events(bytes, limit: limit)
      return nil
    } catch {
      return error
    }
  }

  // MARK: The upgrade

  static let upgrade: [String: String] = [
    "host": "nas.local:7444", "upgrade": "websocket", "connection": "keep-alive, Upgrade", "sec-websocket-key": "dGhlIHNhbXBsZSBub25jZQ==",
    "sec-websocket-version": "13", "sec-websocket-protocol": "chat, swirl-web.1",
  ]

  @Test("RFC 6455's example of Sec-WebSocket-Accept")
  func acceptValue() throws {
    #expect(WebSocket.acceptValue("dGhlIHNhbXBsZSBub25jZQ==") == "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
    #expect(try WebSocket.accept(method: "GET", headers: Self.upgrade) == "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
  }

  @Test("Upgrades that aren't the page's are refused, each with its reason")
  func refusedUpgrades() {
    func refusal(_ change: (inout [String: String]) -> Void, method: String = "GET") -> WebSocket.Refusal? {
      var headers = Self.upgrade
      change(&headers)
      do throws(WebSocket.Refusal) {
        _ = try WebSocket.accept(method: method, headers: headers)
        return nil
      } catch {
        return error
      }
    }
    #expect(refusal({ _ in }, method: "POST") == .notUpgrade)
    #expect(refusal { $0["upgrade"] = nil } == .notUpgrade)
    #expect(refusal { $0["upgrade"] = "h2c" } == .notUpgrade)
    #expect(refusal { $0["connection"] = "keep-alive" } == .notUpgrade)
    #expect(refusal { $0["sec-websocket-key"] = "c2hvcnQ=" } == .notUpgrade)
    #expect(refusal { $0["sec-websocket-key"] = "not base64 at all!!!!!!!" } == .notUpgrade)
    #expect(refusal { $0["sec-websocket-version"] = "8" } == .version)
    #expect(refusal { $0["sec-websocket-version"] = nil } == .version)
    #expect(refusal { $0["sec-websocket-protocol"] = nil } == .subprotocol)
    #expect(refusal { $0["sec-websocket-protocol"] = "swirl-web.2, SWIRL-WEB.1" } == .subprotocol)
    #expect(refusal { $0["upgrade"] = "WebSocket" } == nil)
  }

  // MARK: Frames from the server

  @Test("The server's frames are whole, unmasked and of the shortest length")
  func outgoing() {
    #expect([UInt8](WebSocket.frame(.text, Data("hi".utf8))) == [0x81, 0x02, 0x68, 0x69])
    let medium = WebSocket.frame(.text, Data(repeating: 0x41, count: 126))
    #expect([UInt8](medium.prefix(4)) == [0x81, 126, 0x00, 126])
    #expect(medium.count == 4 + 126)
    let large = WebSocket.frame(.binary, Data(repeating: 0, count: 65_536))
    #expect([UInt8](large.prefix(10)) == [0x82, 127, 0, 0, 0, 0, 0, 1, 0, 0])
    #expect([UInt8](WebSocket.frame(.pong, Data())) == [0x8A, 0x00])
  }

  @Test("A close frame has its code and a reason that stays UTF-8")
  func closing() {
    #expect([UInt8](WebSocket.close(.normal, reason: "bye")) == [0x88, 0x05, 0x03, 0xE8, 0x62, 0x79, 0x65])
    #expect([UInt8](WebSocket.close(.tooLarge)) == [0x88, 0x02, 0x03, 0xF1])
    // 62 letters of two bytes each are 124 bytes: the last one doesn't fit, and isn't cut in half.
    let frame = WebSocket.close(.policy, reason: String(repeating: "é", count: 62))
    #expect(frame.count == 2 + 2 + 122)
    #expect(String(data: frame.dropFirst(4), encoding: .utf8) == String(repeating: "é", count: 61))
  }

  // MARK: Frames from the browser

  @Test("A text message, whole, in pieces, and a byte at a time")
  func textMessages() throws {
    let expected = [WebSocketReader.Event.text(Data("{\"type\":\"hello\"}".utf8))]
    #expect(try Self.events(Self.text("{\"type\":\"hello\"}")) == expected)
    #expect(try Self.events(Self.text("{\"type\":\"hello\"}"), byteByByte: true) == expected)
    // A ping may come between the pieces of a message.
    let pieces = Self.text("{\"type\":", final: false) + Self.frame(9, [1, 2]) + Self.frame(0, Array("\"hello\"}".utf8))
    #expect(try Self.events(pieces) == [.ping(Data([1, 2]))] + expected)
    #expect(try Self.events(pieces, byteByByte: true) == [.ping(Data([1, 2]))] + expected)
    // Messages one after another, and an empty one.
    #expect(try Self.events(Self.text("a") + Self.text("") + Self.frame(10, [])) == [.text(Data("a".utf8)), .text(Data()), .pong])
  }

  @Test("Long lengths are read, if they're the shortest")
  func lengths() throws {
    let medium = String(repeating: "x", count: 300), large = String(repeating: "y", count: 70_000)
    #expect(try Self.events(Self.text(medium)) == [.text(Data(medium.utf8))])
    #expect(try Self.events(Self.text(large)) == [.text(Data(large.utf8))])
    #expect(Self.failure(Self.frame(1, Array("short".utf8), length: [126, 0, 5]))?.code == .protocolError)
    #expect(Self.failure(Self.frame(1, Array("short".utf8), length: [127, 0, 0, 0, 0, 0, 0, 0, 5]))?.code == .protocolError)
    #expect(Self.failure(Self.frame(1, [], length: [127, 0x80, 0, 0, 0, 0, 0, 0, 1]))?.code == .protocolError)
  }

  @Test("A message larger than the limit is refused as soon as its head is there")
  func tooLarge() {
    var reader = WebSocketReader(limit: 4 << 20)
    let head: [UInt8] = [0x81, 0x80 | 127, 0, 0, 0, 0, 0, 0x50, 0, 0, 1, 2, 3, 4]
    var caught: WebSocketReader.Failure?
    do throws(WebSocketReader.Failure) { try reader.append(Data(head)) } catch { caught = error }
    #expect(caught == .tooLarge)
    #expect(reader.buffered == head.count)
    // In pieces, the sum counts.
    let pieces = Self.frame(1, Array(repeating: 0x61, count: 600), final: false) + Self.frame(0, Array(repeating: 0x61, count: 600))
    #expect(Self.failure(pieces, limit: 1_000) == .tooLarge)
    #expect(Self.failure(Self.text(String(repeating: "z", count: 1_001)), limit: 1_000) == .tooLarge)
  }

  @Test("Frames that break the protocol end the socket")
  func broken() {
    let unmasked: [UInt8] = [0x81, 0x02, 0x68, 0x69]
    #expect(Self.failure(unmasked)?.code == .protocolError)
    var reserved = Self.text("hi")
    reserved[0] |= 0x40
    #expect(Self.failure(reserved)?.code == .protocolError)
    #expect(Self.failure(Self.frame(3, [1]))?.code == .protocolError)
    #expect(Self.failure(Self.frame(0x0B, []))?.code == .protocolError)
    // Control frames are whole and short.
    #expect(Self.failure(Self.frame(9, [1], final: false))?.code == .protocolError)
    #expect(Self.failure(Self.frame(9, Array(repeating: 1, count: 126)))?.code == .protocolError)
    // A continuation needs a message, and a message waits for its end.
    #expect(Self.failure(Self.frame(0, Array("x".utf8)))?.code == .protocolError)
    #expect(Self.failure(Self.text("a", final: false) + Self.text("b"))?.code == .protocolError)
  }

  @Test("Text has to be UTF-8 as RFC 3629 has it")
  func invalidText() {
    for bytes: [UInt8] in [[0xFF], [0xC0, 0x80], [0xE0, 0x80, 0x80], [0xED, 0xA0, 0x80], [0xF4, 0x90, 0x80, 0x80], [0xE2, 0x82], [0x80]] {
      #expect(Self.failure(Self.frame(1, bytes)) == .invalidText)
    }
    #expect(Self.failure(Self.frame(1, [0xE2, 0x82], final: false) + Self.frame(0, [0xAC])) == nil)
    #expect(Self.failure(Self.frame(1, Array("€ ok 𝄞".utf8))) == nil)
  }

  @Test("A binary message is said once, and nothing after it is read")
  func binary() throws {
    #expect(try Self.events(Self.frame(2, [1, 2, 3]) + Self.text("after")) == [.binary])
    #expect(try Self.events(Self.frame(2, [1], final: false)) == [.binary])
  }

  @Test("Close frames: with or without a code, and broken ones")
  func closeFrames() throws {
    #expect(try Self.events(Self.frame(8, [])) == [.close(nil, "")])
    #expect(try Self.events(Self.frame(8, [0x03, 0xE8] + Array("bye".utf8)) + Self.text("later")) == [.close(1000, "bye")])
    #expect(try Self.events(Self.frame(8, [0x0F, 0xA0])) == [.close(4000, "")])
    #expect(Self.failure(Self.frame(8, [0x03]))?.code == .protocolError)
    for code: UInt16 in [0, 999, 1004, 1005, 1006, 1015, 2999, 5000] {
      #expect(Self.failure(Self.frame(8, [UInt8(code >> 8), UInt8(code & 0xFF)]))?.code == .protocolError)
    }
    #expect(Self.failure(Self.frame(8, [0x03, 0xE8, 0xFF])) == .invalidText)
  }

  @Test("Garbage of any length never traps")
  func noise() {
    var state: UInt32 = 0x2545_F491
    for length in 0..<300 {
      var bytes: [UInt8] = []
      for _ in 0..<length {
        state ^= state << 13
        state ^= state >> 17
        state ^= state << 5
        bytes.append(UInt8(truncatingIfNeeded: state))
      }
      _ = Self.failure(bytes, limit: 4_096)
    }
  }
}
