import Foundation
import Testing
@testable import RemoteKit

/// Frames and JSON come from other devices, and anyone in the home network can send something before pairing.
@Suite("Framing")
struct FramingTests {
  @Test func readsJSONStrictly() throws {
    let value = try JSONValue(parsing: Data(#"{"a":1,"b":[true,false,null],"c":"x\u00e9\ud83d\ude00","d":-0.5,"e":1e3,"f":9223372036854775807}"#.utf8))
    #expect(value["a"] == .integer(1))
    #expect(value["b"] == JSONValue.array([true, false, .null]))
    #expect(value["c"] == .string("xé😀"))
    #expect(value["d"] == .double(-0.5))
    #expect(value["e"] == .integer(1_000))
    #expect(value["f"] == .integer(.max))
    #expect(try JSONValue(parsing: value.serialized) == value)
    #expect(try JSONValue(parsing: Data("9223372036854775808".utf8)) == .double(9_223_372_036_854_775_808))
    #expect(JSONValue(2.0) == .integer(2))
    #expect(JSONValue(Double.nan) == .null)
  }

  @Test(arguments: [
    "", " ", "nul", "{", "{\"a\"}", "{\"a\":1,}", "[1,]", "[1 2]", "01", "-", "1.", ".5", "1e", "1e400", "+1", "\"a", "\"\\x\"", "\"\\u12\"",
    "\"\\ud800\"", "\"\\udc00\"", "\"a\u{01}\"", "{} x", "{\"a\":1,\"a\":2}", String(repeating: "1", count: 41), "true false", "'a'",
  ])
  func refusesDamagedJSON(text: String) {
    #expect(throws: JSONValue.ParseError.self) { try JSONValue(parsing: Data(text.utf8)) }
  }

  @Test func refusesDeepNestingAndBadUTF8() {
    #expect(throws: JSONValue.ParseError.self) { try JSONValue(parsing: Data((String(repeating: "[", count: 33) + String(repeating: "]", count: 33)).utf8)) }
    #expect((try? JSONValue(parsing: Data((String(repeating: "[", count: 32) + String(repeating: "]", count: 32)).utf8))) != nil)
    #expect(throws: JSONValue.ParseError.self) { try JSONValue(parsing: Data([0x22, 0xC3, 0x28, 0x22])) }
    #expect(throws: JSONValue.ParseError.self) { try JSONValue(parsing: Data([0x22, 0xED, 0xA0, 0x80, 0x22])) }
  }

  @Test func writesWhatItReads() throws {
    let value: JSONValue = ["text": "quote \" backslash \\ line\nbell\u{07}", "list": [1, 2.5, "x"], "empty": [:], "nothing": .null]
    #expect(try JSONValue(parsing: value.serialized) == value)
    // The same value is always the same text.
    #expect(String(decoding: (["b": 1, "a": 2] as JSONValue).serialized, as: UTF8.self) == #"{"a":2,"b":1}"#)
    #expect(String(decoding: JSONValue.string("\u{01}").serialized, as: UTF8.self) == #""\u0001""#)
  }

  @Test func readsFramesAsTheyArrive() throws {
    let one = Frame.encode(["type": "ping"] as JSONValue), two = Frame.encode(["type": "pong", "n": 2] as JSONValue)
    var reader = FrameReader(limit: 1_024)
    // A byte at a time.
    var payloads: [Data] = []
    for byte in one + two {
      try reader.append(Data([byte]))
      while let payload = try reader.next() { payloads.append(payload) }
    }
    #expect(try payloads.map { try Wire.parse($0).type } == ["ping", "pong"])
    // Several in one read, with one of a kind that's unknown in between.
    try reader.append(one + Frame.encode(Data([1, 2, 3]), kind: 9) + two)
    let first = try reader.next(), second = try reader.next(), third = try reader.next()
    #expect(try first.map { try Wire.parse($0).type } == "ping")
    #expect(try second.map { try Wire.parse($0).type } == "pong")
    #expect(third == nil)
    #expect(reader.buffered == 0)
  }

  @Test func refusesLargeFramesBeforeTheyArrive() throws {
    var reader = FrameReader(limit: 1_024)
    // Only the length is there, and it's already refused.
    #expect(throws: FrameError.tooLarge(2_000)) { try reader.append(Data([0, 0, 0x07, 0xD1])) }
    var empty = FrameReader(limit: 1_024)
    #expect(throws: FrameError.empty) { try empty.append(Data([0, 0, 0, 0])) }
    var growing = FrameReader(limit: 16)
    try growing.append(Frame.encode(Data(repeating: 0x20, count: 16)))
    let fits = try growing.next()
    #expect(fits != nil)
    #expect(throws: FrameError.tooLarge(17)) { try growing.append(Frame.encode(Data(repeating: 0x20, count: 17))) }
  }

  @Test(arguments: [
    Data("GET / HTTP/1.1\r\nHost: 192.168.1.5\r\n\r\n".utf8), Frame.encode(Data("not json".utf8)), Frame.encode(Data("[1,2]".utf8)),
    Frame.encode(Data(#"{"versions":[1]}"#.utf8)), Frame.encode(["type": "call", "id": 1] as JSONValue), Frame.encode(Data([0xFF, 0xFE])),
  ])
  func endsConnectionsThatSendGarbage(bytes: Data) async throws {
    let server = Harness.server()
    var raw = await Harness.raw(server)
    raw.link.send(bytes)
    let reason = await Harness.bye(&raw)
    #expect(reason == "invalid")
  }

  @Test func negotiatesTheVersion() async throws {
    let server = Harness.server()
    var none = await Harness.raw(server, address: "192.168.1.31:1")
    none.send(Harness.hello([]))
    let noneReason = await Harness.bye(&none)
    #expect(noneReason == "version")

    var future = await Harness.raw(server, address: "192.168.1.32:1")
    future.send(Harness.hello([7, 99]))
    let refusal = await Harness.rest(&future)
    #expect(refusal.last?["reason"]?.stringValue == "version")
    #expect(refusal.last?["versions"] == JSONValue.array([1]))

    // A newer device that also speaks version 1, with things this version doesn't know.
    let (paired, connector) = try await Harness.pair(server)
    let (client, far) = Harness.link(client: connector.clientKey, sees: server.key, server: server.key, address: connector.address)
    await server.accept(far)
    var newer = Exchange(client, limit: 1 << 20)
    newer.send(Harness.hello([1, 2, 5], extra: ["capabilities": ["patch", "teleport"], "colour": "blue"]))
    let welcome = try await newer.receive(within: .seconds(30))
    #expect(welcome.type == "welcome")
    #expect(welcome["version"] == 1)
    #expect(welcome["capabilities"] == JSONValue.array(["patch"]))
    #expect(welcome["device"]?["id"]?.stringValue == paired.device.id.uuidString)
    // Messages it doesn't know are left alone, and the connection goes on.
    newer.send(Wire.message("future", ["anything": [1, 2, 3]]))
    newer.send(Wire.message("ping", ["n": 5]))
    let pong = try await newer.receive(within: .seconds(30))
    #expect(pong.type == "pong")
    #expect(pong["n"] == 5)
  }
}
