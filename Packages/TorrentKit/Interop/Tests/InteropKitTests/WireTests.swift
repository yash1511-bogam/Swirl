import Foundation
import Testing
import TorrentCore
@testable import InteropKit

/// What the clients' interfaces and swirl-node answer is read with limits; these try the readers with damaged input.
@Suite("XML-RPC and swirl-node messages")
struct WireTests {
  func response(_ value: String) -> Data {
    Data("<?xml version=\"1.0\"?><methodResponse><params><param><value>\(value)</value></param></params></methodResponse>".utf8)
  }

  @Test func encodesCalls() {
    let call = String(decoding: XMLRPC.call("d.multicall2", [.string(""), .string("a<b&c"), .int(1), .base64(Data([1, 2]))]), as: UTF8.self)
    #expect(call.contains("<methodName>d.multicall2</methodName>"))
    #expect(call.contains("<string>a&lt;b&amp;c</string>"))
    #expect(call.contains("<i8>1</i8>"))
    #expect(call.contains("<base64>AQI=</base64>"))
  }

  @Test func readsWhatRTorrentSends() throws {
    let rows = try XMLRPC.parseResponse(
      response(
        """
        <array><data>
          <value><array><data><value><string>ABCDEF</string></value><value><i8>1</i8></value><value>untyped</value></data></array></value>
          <value><array><data><value><string> spaced </string></value><value><i4>-2</i4></value></data></array></value>
        </data></array>
        """))
    let first = try #require(rows.arrayValue?.first?.arrayValue)
    #expect(first[0] == .string("ABCDEF"))
    #expect(first[1].intValue == 1)
    #expect(first[2] == .string("untyped"))
    let second = try #require(rows.arrayValue?.last?.arrayValue)
    #expect(second[0] == .string(" spaced "))
    #expect(second[1].intValue == -2)
    let structure = try XMLRPC.parseResponse(
      response("<struct><member><name>a</name><value><boolean>1</boolean></value></member><member><name>b</name><value><base64>AQI=</base64></value></member></struct>"))
    #expect(structure == .structure(["a": .bool(true), "b": .base64(Data([1, 2]))]))
  }

  @Test func faultsBecomeErrors() {
    let fault = Data(
      "<?xml version=\"1.0\"?><methodResponse><fault><value><struct><member><name>faultCode</name><value><i4>-506</i4></value></member><member><name>faultString</name><value><string>Method 'x' not defined</string></value></member></struct></value></fault></methodResponse>".utf8)
    #expect(throws: InteropError.self) { try XMLRPC.parseResponse(fault) }
  }

  @Test(arguments: [
    // Entities that would expand into something huge, or read a file.
    "<?xml version=\"1.0\"?><!DOCTYPE x [<!ENTITY a \"aaaaaaaaaa\"><!ENTITY b \"&a;&a;&a;&a;&a;&a;&a;&a;\">]><methodResponse><params><param><value>&b;</value></param></params></methodResponse>",
    "<?xml version=\"1.0\"?><!DOCTYPE x [<!ENTITY f SYSTEM \"file:///etc/passwd\">]><methodResponse><params><param><value>&f;</value></param></params></methodResponse>",
    // Not XML, cut short, unbalanced, empty.
    "not xml at all",
    "<?xml version=\"1.0\"?><methodResponse><params><param><value><string>cut",
    "<methodResponse><params><param><value></array></value></param></params></methodResponse>",
    "",
    // Values that aren't what their type says, and a member without a name.
    "<methodResponse><params><param><value><i8>twelve</i8></value></param></params></methodResponse>",
    "<methodResponse><params><param><value><boolean>2</boolean></value></param></params></methodResponse>",
    "<methodResponse><params><param><value><struct><member><value><i4>1</i4></value></member></struct></value></param></params></methodResponse>",
    "<methodResponse><params></params></methodResponse>",
  ])
  func refusesDamagedAnswers(_ text: String) {
    #expect(throws: InteropError.self) { try XMLRPC.parseResponse(Data(text.utf8)) }
  }

  @Test func refusesDeepAndLargeAnswers() {
    let deep = String(repeating: "<value><array><data>", count: 40) + String(repeating: "</data></array></value>", count: 40)
    #expect(throws: InteropError.self) { try XMLRPC.parseResponse(response("<array><data>\(deep)</data></array>")) }
    let large = Data(count: XMLRPC.maximumSize + 1)
    #expect(throws: InteropError.self) { try XMLRPC.parseResponse(large) }
  }

  @Test func nodeMessagesNeedTheirMarker() throws {
    var request = NodeRequest(id: 7, command: .addPeer)
    request.host = "127.0.0.1"
    request.port = 47_020
    let line = try NodeProtocol.encode(request)
    #expect(line.hasPrefix(NodeProtocol.marker))
    let decoded = try #require(try NodeProtocol.decode(NodeRequest.self, from: line))
    #expect(decoded.id == 7 && decoded.command == .addPeer && decoded.port == 47_020)
    // A trace or a crash report isn't a message.
    #expect(try NodeProtocol.decode(NodeRequest.self, from: "[trace] connectPeers candidates=1") == nil)
    #expect(try NodeProtocol.decode(NodeRequest.self, from: "{\"id\":1,\"command\":\"start\"}") == nil)
    #expect(throws: (any Error).self) { try NodeProtocol.decode(NodeRequest.self, from: NodeProtocol.marker + "{\"id\":") }
    #expect(throws: (any Error).self) { try NodeProtocol.decode(NodeRequest.self, from: NodeProtocol.marker + "{\"id\":1,\"command\":\"explode\"}") }
    let huge = NodeProtocol.marker + String(repeating: " ", count: NodeProtocol.maximumLine)
    #expect(try NodeProtocol.decode(NodeRequest.self, from: huge) == nil)
  }

  @Test func readsCookiesAndLooseNumbers() {
    let answer = HTTPResponse(status: 200, headers: ["set-cookie": "_session_id=abc123; Max-Age=3600; Path=/json"], body: Data())
    #expect(cookie(named: "_session_id", in: answer) == "abc123")
    #expect(cookie(named: "SID", in: answer) == nil)
    #expect(JSON.int("42") == 42)
    #expect(JSON.double(NSNumber(value: 0.5)) == 0.5)
    #expect(JSON.bool("true") == true)
    #expect(JSON.string(nil) == nil)
    #expect(throws: InteropError.self) { try JSON.object(Data("[1, 2]".utf8)) }
  }

  @Test func libtorrentsClientsNameHybridTorrentsByTheirV2Hash() {
    let v1 = Data(repeating: 1, count: 20), v2 = Data(repeating: 2, count: 32), short = Data(repeating: 2, count: 20).hexString
    let hybrid = TorrentKey(InfoHashes(v1: v1, v2: v2))
    #expect(hybrid.hex == v1.hexString)
    #expect(hybrid.libtorrentHex == short)
    #expect(hybrid.names == [short, v1.hexString])
    #expect(TorrentKey(InfoHashes(v1: v1, v2: nil)).names == [v1.hexString])
    #expect(TorrentKey(InfoHashes(v1: nil, v2: v2)).names == [short])
  }

  /// BiglyBT only finds a torrent by its hash in capitals, and says nothing when it doesn't. Transmission takes small letters.
  @Test func biglyBTIsAskedInCapitalsToo() throws {
    let key = TorrentKey(InfoHashes(v1: Data(repeating: 0xAB, count: 20), v2: nil))
    func names(_ kind: ClientKind) -> [String] {
      let endpoint = ClientEndpoint(kind: kind, apiHost: "127.0.0.1", apiPort: 1, addressV4: "127.0.0.1", addressV6: "::1", peerPort: 6881)
      return TransmissionRPC(kind: kind, endpoint: endpoint, http: HTTPClient()).names(of: key)
    }
    #expect(names(.transmission) == [key.hex])
    #expect(names(.biglybt) == [key.hex, key.hex.uppercased()])
  }
}
