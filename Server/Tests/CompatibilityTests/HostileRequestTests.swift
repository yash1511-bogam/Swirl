import Foundation
import RemoteKit
import ServerCore
import Testing

@testable import Compatibility

/// What a program, or anyone who reaches the interfaces, can send instead of a call: bodies that aren't JSON or are too deep,
/// methods of the wrong kind, forms and cookies beyond their limits, and a proxy's headers from someone who isn't one. Each is
/// refused or cut to its limit, and what's refused never reaches the engine.
@Suite("Damaged requests to the interfaces", .timeLimit(.minutes(1)))
struct HostileRequestTests {
  @Test func rpcBodiesThatArentCalls() async throws {
    let engine = await Fixture.engine()
    let service = TransmissionService(
      settings: Fixture.interface(.transmission), engine: engine, ownNames: ["nas"], networks: { [] }, clock: { Fixture.time })
    let deep = String(repeating: "{\"a\":", count: 40) + "1" + String(repeating: "}", count: 40)
    let bodies = [
      "", "not json", "[]", "\"text\"", "null", "{\"method\":5}", "{\"method\":[\"torrent-get\"]}", "{\"method\":\"torrent-nothing\"}",
      "{\"method\":\"session-close\"}", deep, "{\"method\":\"torrent-get\"" + String(repeating: " ", count: 10),
    ]
    for body in bodies {
      let answer = await service.rpc(Data(body.utf8))
      let result = try #require(answer["result"]?.stringValue, "\(body.prefix(40))")
      #expect(result != "success", "\(body.prefix(40))")
      #expect(answer["arguments"] == nil || answer["arguments"] == .object([:]))
      #expect(answer["tag"] == nil)
    }
    #expect(await engine.methods().isEmpty)
    // A tag is sent back only when it's a number.
    #expect(await service.rpc(Data(#"{"method":"session-get","tag":"x"}"#.utf8))["tag"] == nil)
    #expect(await service.rpc(Data(#"{"method":"session-get","tag":7}"#.utf8))["tag"] == .integer(7))
  }

  @Test func formsKeepToTheirLimits() throws {
    let many = (0..<300).map { "f\($0)=\($0)" }.joined(separator: "&")
    #expect(Form.decode(many).count == 256)
    #expect(Form.decode("=1&&=&a=%&b=%E2%82").keys.sorted() == ["a", "b"])
    let parts = (0..<70).map { (name: "f\($0)", value: "\($0)") }
    let body = Multipart.make(boundary: "b", fields: parts.map { ($0.name, $0.value) }, files: [])
    #expect(Multipart.parse(body, type: "multipart/form-data; boundary=b")?.count == 64)
    // A part's head beyond 2 KB, a boundary beyond 70 characters or without any, and a last part that never ends.
    let head = "--b\r\nContent-Disposition: form-data; name=\"a\"\r\nX-Pad: \(String(repeating: "p", count: 2_100))\r\n\r\n1\r\n--b--\r\n"
    #expect(Multipart.parse(Data(head.utf8), type: "multipart/form-data; boundary=b") == nil)
    #expect(Multipart.boundary(of: "multipart/form-data; boundary=\"\(String(repeating: "x", count: 71))\"") == nil)
    #expect(Multipart.boundary(of: "multipart/form-data; boundary=") == nil)
    #expect(Multipart.parse(Data("--b\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nno end".utf8), type: "multipart/form-data; boundary=b") == nil)
    #expect(Multipart.parse(Data("--b\r\nContent-Type: text/plain\r\n\r\n1\r\n--b--".utf8), type: "multipart/form-data; boundary=b") == nil)
    // Names as long as a part's head allows, which are kept to 1,024 characters, and cookies beyond the 32 that are read.
    let long = Multipart.make(boundary: "b", fields: [(String(repeating: "n", count: 1_500), "1")], files: [])
    #expect(Multipart.parse(long, type: "multipart/form-data; boundary=b")?.first?.name.count == 1_024)
    let cookies = (0..<40).map { "c\($0)=\($0)" }.joined(separator: "; ")
    let request = HTTPRequest(head: Fixture.head("GET /api/v2/app/version HTTP/1.1\nCookie: \(cookies)\n\n"), peer: "192.168.1.20")
    #expect(request.cookies.count == 32)
  }

  @Test func proxiesHeadersFromSomeoneWhoIsntOne() {
    let gate = Gate(Fixture.interface(.qbittorrent), ownNames: ["nas"], networks: { [] })
    let home = ["host": "nas.local:8080"]
    // Only the trusted proxy may say whom a request is for, and only by an address.
    #expect(gate.decide(peer: "203.0.113.9", headers: home.merging(["x-forwarded-for": "192.168.1.20", "x-forwarded-proto": "https"]) { $1 }) == .outside)
    #expect(gate.decide(peer: "127.0.0.1", headers: home) == .unnamedProxy)
    #expect(gate.decide(peer: "127.0.0.1", headers: home.merging(["forwarded": "for=unknown;proto=https"]) { $1 }) == .unnamedProxy)
    #expect(gate.decide(peer: "127.0.0.1", headers: home.merging(["x-forwarded-for": "not an address"]) { $1 }) == .unnamedProxy)
    #expect(gate.decide(peer: "not an address", headers: home) == .outside)
    // Names that aren't the interface's, however they're written.
    for host in [String(repeating: "a", count: 301), "nas.local:80x", "[::1", "[::1]x", "evil.example", "nas.local.evil.example", ""] {
      #expect(gate.decide(peer: "192.168.1.20", headers: ["host": host]) == .wrongHost, "\(host.prefix(40))")
    }
    #expect(gate.decide(peer: "192.168.1.20", headers: [:]) == .wrongHost)
  }
}
