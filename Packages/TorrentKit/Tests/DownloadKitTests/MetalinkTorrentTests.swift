import Foundation
import Testing

@testable import DownloadKit

/// A file of a Metalink file that's also a torrent loads from the swarm and from its mirrors at once: the mirrors become
/// the torrent's web seeds, only a torrent that has the file is taken, and the torrent file is a stranger's like the rest.
@Suite("Metalink files with torrents", .timeLimit(.minutes(2)))
struct MetalinkTorrentTests {
  private static func file(_ body: String, name: String = "debian.iso") throws -> Metalink.File {
    let xml = "<metalink xmlns=\"urn:ietf:params:xml:ns:metalink\"><file name=\"\(name)\">\(body)</file></metalink>"
    return try #require(try Metalink(Data(xml.utf8)).files.first)
  }

  private static let single = TorrentLayout(name: "debian.iso", files: [TorrentLayout.File(path: ["debian.iso"], size: 600_000)], isMultiFile: false)

  /// A torrent of a folder with spaces in its names, padding between files, and two files of the same name.
  private static let album = TorrentLayout(
    name: "Web Album",
    files: [
      TorrentLayout.File(path: ["CD 1", "a b.bin"], size: 300_000), TorrentLayout.File(path: [".pad", "1"], size: 100, isPadding: true),
      TorrentLayout.File(path: ["notes.txt"], size: 12_345), TorrentLayout.File(path: ["CD 1", "same.txt"], size: 1),
      TorrentLayout.File(path: ["CD 2", "same.txt"], size: 2),
    ], isMultiFile: true)

  // MARK: Reading

  @Test func torrentsWithTheirNamesAndRanks() throws {
    let file = try Self.file(
      """
      <metaurl mediatype="torrent" priority="5">https://a.example/second.torrent</metaurl>
      <metaurl mediatype="torrent" priority="1" name="Album/CD 1/a.bin">https://a.example/first.torrent</metaurl>
      <metaurl mediatype="torrent" name="../../etc/passwd">https://a.example/third.torrent</metaurl>
      <metaurl mediatype="torrent">ftp://a.example/never.torrent</metaurl>
      <metaurl mediatype="torrent">file:///etc/never.torrent</metaurl>
      <metaurl mediatype="application/x-other">https://a.example/other.bin</metaurl>
      """)
    #expect(file.torrents.map(\.url.absoluteString) == ["https://a.example/first.torrent", "https://a.example/second.torrent", "https://a.example/third.torrent"])
    // A name that leads out of the torrent is no name.
    #expect(file.torrents.map(\.path) == ["Album/CD 1/a.bin", nil, nil])
    #expect(file.mirrors.isEmpty)
    #expect(file.loadsAsTorrent)
    #expect(file.request(into: .folder(URL(fileURLWithPath: "/tmp"))) == nil)
  }

  @Test func atMostEightTorrents() throws {
    let file = try Self.file((0..<20).map { "<metaurl mediatype=\"torrent\">https://a.example/\($0).torrent</metaurl>" }.joined())
    #expect(file.torrents.count == 8)
  }

  @Test func version3RanksTorrentsByPreference() throws {
    let xml = """
      <metalink version="3.0" xmlns="http://www.metalinker.org/"><files><file name="a.iso"><resources>
      <url type="bittorrent" preference="10">http://a.example/worse.torrent</url>
      <url type="bittorrent" preference="90">http://a.example/better.torrent</url>
      <url type="http">http://a.example/a.iso</url>
      </resources></file></files></metalink>
      """
    let file = try #require(try Metalink(Data(xml.utf8)).files.first)
    #expect(file.torrents.map(\.url.lastPathComponent) == ["better.torrent", "worse.torrent"])
    #expect(file.mirrors.count == 1)
  }

  @Test func whichFilesLoadAsTorrents() throws {
    #expect(try Self.file("<url>https://m.example/debian.iso</url><metaurl mediatype=\"torrent\">https://m.example/t</metaurl>").loadsAsTorrent)
    // FTP servers can't be web seeds, so their file is loaded from them.
    #expect(!(try Self.file("<url>ftp://m.example/debian.iso</url><metaurl mediatype=\"torrent\">https://m.example/t</metaurl>").loadsAsTorrent))
    #expect(!(try Self.file("<url>https://m.example/debian.iso</url>").loadsAsTorrent))
  }

  // MARK: Fitting the torrent

  @Test func aTorrentOfOneFileReadsItFromEachWebMirror() throws {
    let file = try Self.file(
      """
      <size>600000</size>
      <url priority="1">https://one.example/debian/debian.iso</url>
      <url priority="2">http://two.example/get?file=debian.iso</url>
      <url priority="3">ftp://three.example/debian.iso</url>
      <url priority="4">https://four.example/folder/</url>
      <url priority="5">https://one.example/debian/debian.iso#part</url>
      <metaurl mediatype="torrent">https://one.example/debian.iso.torrent</metaurl>
      """)
    let plan = try #require(file.torrentPlan(Self.single, for: file.torrents[0]))
    #expect(plan.file == 0)
    // An FTP server and a folder can't be the file itself, and one address comes once.
    #expect(plan.webSeeds.map(\.absoluteString) == ["https://one.example/debian/debian.iso", "http://two.example/get?file=debian.iso"])
  }

  @Test func aTorrentOfAnotherFileIsntTaken() throws {
    let file = try Self.file("<size>700000</size><url>https://m.example/debian.iso</url><metaurl mediatype=\"torrent\">https://m.example/t</metaurl>")
    #expect(file.torrentPlan(Self.single, for: file.torrents[0]) == nil)
    let several = TorrentLayout(name: "x", files: [TorrentLayout.File(path: ["x"], size: 1), TorrentLayout.File(path: ["y"], size: 2)], isMultiFile: false)
    #expect(file.torrentPlan(several, for: file.torrents[0]) == nil)
  }

  @Test func privateTorrentsKeepToThemselves() throws {
    let mirrored = try Self.file("<url>https://m.example/debian.iso</url><metaurl mediatype=\"torrent\">https://m.example/t</metaurl>")
    var layout = Self.single
    layout.isPrivate = true
    // With mirrors, the mirrors are the surer way, since a private torrent may use none of them.
    #expect(mirrored.torrentPlan(layout, for: mirrored.torrents[0]) == nil)
    let alone = try Self.file("<metaurl mediatype=\"torrent\">https://m.example/t</metaurl>")
    #expect(alone.torrentPlan(layout, for: alone.torrents[0]) == MetalinkTorrentPlan(file: 0, webSeeds: []))
  }

  @Test func aTorrentOfSeveralFilesReadsTheFolderAboveIt() throws {
    let file = try Self.file(
      """
      <size>300000</size>
      <url>http://m.example/pub/Web%20Album/CD%201/a%20b.bin</url>
      <url>https://n.example/Web%20Album/CD%201/a%20b.bin</url>
      <url>https://q.example/pub/Web%20Album/CD%201/a%20b.bin?token=1</url>
      <url>https://o.example/elsewhere/a%20b.bin</url>
      <metaurl mediatype="torrent" name="CD 1/a b.bin">https://m.example/album.torrent</metaurl>
      """, name: "a b.bin")
    let plan = try #require(file.torrentPlan(Self.album, for: file.torrents[0]))
    #expect(plan.file == 0)
    // An address with a query, or that doesn't end with the torrent's names, can't be followed by the torrent's paths.
    #expect(plan.webSeeds.map(\.absoluteString) == ["http://m.example/pub/", "https://n.example/"])
  }

  @Test func theFileIsFoundByItsPathOrName() throws {
    func plan(_ name: String, _ path: String?) throws -> Int? {
      let attribute = path.map { " name=\"\($0)\"" } ?? ""
      let file = try Self.file("<metaurl mediatype=\"torrent\"\(attribute)>https://m.example/album.torrent</metaurl>", name: name)
      return file.torrentPlan(Self.album, for: file.torrents[0])?.file
    }
    // The metaurl's name, with or without the torrent's folder.
    #expect(try plan("x.bin", "Web Album/notes.txt") == 2)
    #expect(try plan("x.bin", "notes.txt") == 2)
    // That name has to be exact, and padding is never the file.
    #expect(try plan("notes.txt", "notes") == nil)
    #expect(try plan("x", ".pad/1") == nil)
    // Without one, the file's own name, or its last part where only one file has it.
    #expect(try plan("CD 1/a b.bin", nil) == 0)
    #expect(try plan("a b.bin", nil) == 0)
    #expect(try plan("same.txt", nil) == nil)
    #expect(try plan("CD 2/same.txt", nil) == 4)
    #expect(try plan("missing.bin", nil) == nil)
  }

  @Test(arguments: ["", "/", "/a b.bin", "/Web Album/a b.bin"])
  func foldersThatDontFit(_ path: String) throws {
    let url = try #require(URL(string: "https://m.example" + (path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "")))
    #expect(Metalink.File.folder(of: url, holding: ["Web Album", "CD 1", "a b.bin"]) == nil)
  }

  // MARK: Loading the torrent file

  @Test func theTorrentFileIsAStrangers() async throws {
    let server = try await TestServer.start()
    defer { server.stop() }
    let torrent = Data("d8:announce14:http://t.test/4:infod4:name1:aee".utf8)
    server.route("t.example") { request in
      switch request.path {
      case "/a.torrent": TestServer.Response(status: 200, headers: ["Content-Type": "application/x-bittorrent"], body: .data(torrent))
      case "/page.torrent": TestServer.Response(status: 200, headers: ["Content-Type": "text/html"], body: .data(Data("<html>Not here</html>".utf8)))
      case "/html.torrent": TestServer.Response(status: 200, headers: ["Content-Type": "text/html"], body: .data(Data("d<html>e".utf8)))
      case "/huge.torrent": TestServer.Response(status: 200, body: .generated(0..<Int64(Metalink.torrentLimit + 1), TestServer.byte))
      default: TestServer.Response(status: 404)
      }
    }
    let inspector = LinkInspector(network: server.network(names: ["lan.example": ["192.168.1.20"]]))
    #expect(try await inspector.torrentFile(URL(string: "http://t.example/a.torrent")!) == torrent)
    for path in ["/page.torrent", "/html.torrent", "/huge.torrent", "/gone.torrent"] {
      await #expect(throws: DownloadError.self) { _ = try await inspector.torrentFile(URL(string: "http://t.example" + path)!) }
    }
    // A Metalink file's address never leads into the same network.
    await #expect(throws: DownloadError.self) { _ = try await inspector.torrentFile(URL(string: "http://lan.example/a.torrent")!) }
    #expect(server.requests(to: "lan.example").isEmpty)
  }
}
