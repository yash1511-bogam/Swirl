import Foundation
import RemoteKit
import Testing
import TorrentEngine
@testable import RemoteModel

/// A server's web downloads and the answers about links (ServerWebDownloads.swift), as the bridge writes them
/// (Android/Bridge/Sources/SwirlBridge/Engine+Web.swift), with what a damaged or hostile server could send instead.
@Suite struct ServerWebTests {
  static let account = UUID(uuidString: "0E7A1B2C-0000-4000-8000-000000000001")!
  static let id = "4F1C2D3E-0000-4000-8000-00000000000A"

  static func parse(_ text: String) throws -> JSONValue { try JSONValue(parsing: Data(text.utf8)) }

  @Test func downloadsMemberForMember() throws {
    let state = try Self.parse(
      """
      {"downloads":[{"id":"\(Self.id)","url":"https://example.org/debian.iso","name":"debian.iso","state":"downloading","size":4000,"received":1000,
      "speed":512.5,"timeLeft":6,"progress":0.25,"connections":2,"transport":"h2","lanes":[{"host":"example.org","speed":256,"position":0,"end":1999,
      "transport":"h2"},{"host":"mirror.example.net","speed":256.5,"position":2000}],"sources":[{"host":"example.org","state":"inUse","connections":1,
      "speed":256,"received":600,"errors":1,"problem":"Timed out","etag":"\\"abc\\"","lastModified":1700000000}],"canContinue":true,
      "path":"/srv/Downloads/debian.iso","check":"pending","warnings":["The server can’t continue a download."],"asksForSignIn":false,
      "reason":"Waiting for its turn.","added":1700000100,"position":3,"category":"isos","hasSignIn":true,"isHeld":false,"serviceFetches":false,
      "speedLimit":524288,"results":[],"problems":["Couldn’t unpack"]},
      {"id":"B2","url":"https://example.org/report.pdf","name":"report.pdf","state":"done","size":10,"received":10,"speed":0,"lanes":[],"sources":[],
      "canContinue":true,"cloud":{"account":"\(Self.account.uuidString)","path":"Reports/report.pdf"},"check":"matched","checkMessage":"It matches.",
      "checkLine":"Checked","warnings":[],"asksForSignIn":false,"added":1700000000,"finished":1700000500,"position":0,"hasSignIn":false,"isHeld":false,
      "serviceFetches":true,"results":["Copied"],"problems":[]}],
      "waiting":{"kind":"heat","message":"Too warm"},"hasLoaded":true,"pageOffer":{"page":"https://example.org/","links":[],"kinds":[]},"fromTheFuture":1}
      """)
    let web = try RemoteStates.web(state)
    #expect(web.downloads.map(\.id) == [Self.id, "B2"])
    #expect(web.hasLoaded)
    #expect(web.waiting == .heat)
    #expect(web.unreadable == 0)
    let first = try #require(web.downloads.first)
    #expect(first.url.absoluteString == "https://example.org/debian.iso")
    #expect(first.state == "downloading")
    #expect(first.size == 4000)
    #expect(first.received == 1000)
    #expect(first.speed == 512.5)
    #expect(first.timeLeft == 6)
    #expect(first.lanes.count == 2)
    #expect(first.lanes[0].end == 1999)
    #expect(first.lanes[1].end == nil)
    #expect(first.lanes[1].host == "mirror.example.net")
    #expect(first.sources.first?.problem == "Timed out")
    #expect(first.sources.first?.etag == "\"abc\"")
    #expect(first.sources.first?.lastModified == Date(timeIntervalSince1970: 1_700_000_000))
    #expect(first.path == "/srv/Downloads/debian.iso")
    #expect(first.cloudAccount == nil)
    #expect(first.warnings == ["The server can’t continue a download."])
    #expect(first.reason == "Waiting for its turn.")
    #expect(first.position == 3)
    #expect(first.category == "isos")
    #expect(first.hasSignIn)
    #expect(first.speedLimit == 524_288)
    #expect(first.problems == ["Couldn’t unpack"])
    let second = try #require(web.downloads.last)
    #expect(second.speedLimit == nil)
    #expect(second.cloudAccount == Self.account)
    #expect(second.cloudPath == "Reports/report.pdf")
    #expect(second.check == "matched")
    #expect(second.checkMessage == "It matches.")
    #expect(second.finished == Date(timeIntervalSince1970: 1_700_000_500))
    #expect(second.serviceFetches)
  }

  @Test func damagedDownloadsAreLeftOut() throws {
    let state = try Self.parse(
      """
      {"downloads":[{"id":"ok","url":"https://example.org/a","state":"queued"},
      {"url":"https://example.org/no-id","state":"queued"},
      {"id":"../../etc/passwd","url":"https://example.org/b","state":"queued"},
      {"id":"\(String(repeating: "x", count: 200))","url":"https://example.org/c","state":"queued"},
      {"id":"no-url","state":"queued"},
      {"id":"bad-url","url":"not an address","state":"queued"},
      {"id":"control","url":"https://example.org/\\u0000","state":"queued"},
      {"id":"no-state","url":"https://example.org/d"},
      {"id":"number","url":"https://example.org/e","state":"queued","size":"large"},
      {"id":"lanes","url":"https://example.org/f","state":"queued","lanes":"many"},
      {"id":"cloud","url":"https://example.org/g","state":"queued","cloud":{"account":"nobody","path":"x"}},
      {"id":"ok","url":"https://example.org/twice","state":"queued"},
      7, null]}
      """)
    let web = try RemoteStates.web(state)
    #expect(web.downloads.map(\.id) == ["ok"])
    #expect(web.downloads.first?.url.absoluteString == "https://example.org/a")
    #expect(web.unreadable == 13)
    // What isn't there is what the bridge leaves out: nothing waits, nothing has loaded yet.
    #expect(web.waiting == nil)
    #expect(!web.hasLoaded)
  }

  @Test func numbersOutOfRangeAreKeptInBounds() throws {
    let state = try Self.parse(
      """
      {"downloads":[{"id":"big","url":"https://example.org/a","state":"downloading","size":-5,"received":99,"speed":-1,"timeLeft":-3,"checked":7,
      "position":-2,"lanes":[{"host":"h\\nidden","speed":1e300,"position":-9}],"name":"two\\nlines\\u202e"}],
      "waiting":{"kind":"something new","message":"?"}}
      """)
    let web = try RemoteStates.web(state)
    let one = try #require(web.downloads.first)
    #expect(one.size == 0)
    // Never more than the whole file.
    #expect(one.received == 0)
    #expect(one.speed == 0)
    #expect(one.timeLeft == nil)
    #expect(one.checked == 1)
    #expect(one.position == 0)
    #expect(one.lanes.first?.position == 0)
    #expect(one.lanes.first?.host == "hidden")
    #expect(!one.name.contains("\n"))
    // A reason this version doesn't know holds nothing back here.
    #expect(web.waiting == nil)
  }

  @Test func aSpeedLimitOfItsOwnIsKeptInBounds() throws {
    let state = try Self.parse(
      """
      {"downloads":[{"id":"limited","url":"https://example.org/a","state":"downloading","speedLimit":1024},
      {"id":"none","url":"https://example.org/b","state":"queued"},
      {"id":"null","url":"https://example.org/c","state":"queued","speedLimit":null},
      {"id":"zero","url":"https://example.org/d","state":"queued","speedLimit":0},
      {"id":"negative","url":"https://example.org/e","state":"queued","speedLimit":-9223372036854775808},
      {"id":"huge","url":"https://example.org/f","state":"queued","speedLimit":9223372036854775807},
      {"id":"text","url":"https://example.org/g","state":"queued","speedLimit":"fast"},
      {"id":"fraction","url":"https://example.org/h","state":"queued","speedLimit":1.5},
      {"id":"beyond","url":"https://example.org/i","state":"queued","speedLimit":1e300},
      {"id":"list","url":"https://example.org/j","state":"queued","speedLimit":[1024]},
      {"id":"flag","url":"https://example.org/k","state":"queued","speedLimit":true}]}
      """)
    let web = try RemoteStates.web(state)
    func limit(_ id: String) -> Int? { web.downloads.first { $0.id == id }?.speedLimit }
    #expect(web.downloads.map(\.id) == ["limited", "none", "null", "zero", "negative", "huge"])
    #expect(limit("limited") == 1_024)
    // Missing, null, nothing and less are no limit of its own.
    #expect(limit("none") == nil)
    #expect(limit("null") == nil)
    #expect(limit("zero") == nil)
    #expect(limit("negative") == nil)
    // More than any line carries is taken as the most there is, so that nothing that counts with it can overflow.
    #expect(limit("huge") == Int(RemoteStates.largestSpeedLimit))
    // Anything but a whole number leaves the download out, as for its other numbers.
    #expect(web.unreadable == 5)
  }

  @Test func listsThatAreTooLongAreNotRead() throws {
    let many = JSONValue.object(["downloads": .array(Array(repeating: .integer(1), count: RemoteStates.maximumWebDownloads + 1))])
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.web(many) }
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.web(Self.parse("{\"downloads\":{\"a\":1}}")) }
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.web(Self.parse("[1,2]")) }
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.web(Self.parse("{\"hasLoaded\":\"yes\"}")) }
    // One download with too many warnings is left out, and the others stay.
    let warnings = (0...RemoteStates.maximumNotes).map { "\"w\($0)\"" }.joined(separator: ",")
    let state = try Self.parse(
      "{\"downloads\":[{\"id\":\"a\",\"url\":\"https://e.org/a\",\"state\":\"queued\",\"warnings\":[\(warnings)]},{\"id\":\"b\",\"url\":\"https://e.org/b\",\"state\":\"queued\"}]}")
    let web = try RemoteStates.web(state)
    #expect(web.downloads.map(\.id) == ["b"])
    #expect(web.unreadable == 1)
    #expect(try RemoteStates.web(Self.parse("{}")).downloads.isEmpty)
  }

  @Test func whatALinkIs() throws {
    let facts = try RemoteStates.linkFacts(
      Self.parse(
        """
        {"kind":"file","alternatives":["videoPage","fromTheFuture"],"handler":"webDownloads","url":"https://example.org/a.zip","name":"a.zip",
        "type":"application/zip","size":1234,"canContinue":true,"isConfirmed":true,"problem":"Slow\\u0007"}
        """))
    #expect(facts.kind == "file")
    #expect(facts.alternatives == ["videoPage", "fromTheFuture"])
    #expect(facts.url.absoluteString == "https://example.org/a.zip")
    #expect(facts.size == 1234)
    #expect(facts.canContinue == true)
    #expect(facts.isConfirmed)
    #expect(facts.problem == "Slow")
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.linkFacts(Self.parse("{\"kind\":\"file\"}")) }
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.linkFacts(Self.parse("{\"url\":\"https://e.org\"}")) }
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.linkFacts(Self.parse("{\"kind\":\"\(String(repeating: "k", count: 40))\",\"url\":\"https://e.org\"}")) }
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.linkFacts(Self.parse("{\"kind\":\"file\",\"url\":\"https://e.org\",\"size\":\"big\"}")) }
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.linkFacts(Self.parse("\"file\"")) }
  }

  @Test func aPagesLinks() throws {
    let links = try RemoteStates.pageLinks(
      Self.parse(
        """
        {"links":[{"url":"https://example.org/a.zip","name":"a.zip","kind":"archive"},{"url":"https://example.org/a.zip","name":"again","kind":"archive"},
        {"name":"no address","kind":"video"},{"url":"https://example.org/b.mp4","kind":"video","text":"The film"},5],"kinds":["archive","video"]}
        """))
    #expect(links.values.map(\.name) == ["a.zip", ""])
    #expect(links.values.last?.text == "The film")
    #expect(links.unreadable == 3)
    let many = JSONValue.object(["links": .array(Array(repeating: .integer(1), count: RemoteStates.maximumPageLinks + 1))])
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.pageLinks(many) }
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.pageLinks(Self.parse("[]")) }
  }

  @Test func addedIDsAreOnlyPlainOnes() throws {
    #expect(RemoteStates.addedIDs(try Self.parse("{\"ids\":[\"\(Self.id)\",\"../x\",7,\"b\"]}")) == [Self.id, "b"])
    #expect(RemoteStates.addedIDs(try Self.parse("{\"ids\":\"all\"}")).isEmpty)
    #expect(RemoteStates.addedIDs(try Self.parse("null")).isEmpty)
  }
}
