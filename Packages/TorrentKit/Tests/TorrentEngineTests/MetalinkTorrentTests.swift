import DownloadKit
import Foundation
import Testing

@testable import TorrentCore
@testable import TorrentEngine

/// A file of a Metalink file that's also a torrent loads from the swarm and from the file's mirrors at once: the mirrors are
/// the torrent's web seeds, every piece is checked with the torrent's hashes, and of a torrent of several files only that
/// file is wanted.
@Suite("Metalink files with torrents", .serialized, .timeLimit(.minutes(2)))
struct MetalinkTorrentTests {
  /// A Metalink file for one of the fixture's files, with these mirrors, naming the fixture's torrent.
  private static func metalink(_ fixture: WebSeedTests.Fixture, file wanted: Int, mirrors: [String]) throws -> Metalink.File {
    let info = fixture.metainfo.info
    let path = ([info.name] + info.files[wanted].path).joined(separator: "/")
    let xml = """
      <metalink xmlns="urn:ietf:params:xml:ns:metalink"><file name="\(info.files[wanted].name)"><size>\(info.files[wanted].length)</size>
      \(mirrors.map { "<url>\($0)</url>" }.joined())
      <metaurl mediatype="torrent" name="\(path)">http://mirror.example/album.torrent</metaurl></file></metalink>
      """
    return try #require(try Metalink(Data(xml.utf8)).files.first)
  }

  @Test func theTorrentsOwnNames() async throws {
    let fixture = try await WebSeedTests.Fixture(webSeeds: [])
    defer { fixture.cleanup() }
    let info = fixture.metainfo.info
    let layout = TorrentLayout(info)
    #expect(layout.name == "Web Album" && layout.isMultiFile && !layout.isPrivate)
    #expect(layout.files.map(\.size) == info.files.map(\.length))
    #expect(layout.files.map(\.isPadding) == info.files.map(\.isPadding))
    // As the torrent writes them, which is how a web server has them.
    #expect(layout.files.contains { $0.path == ["CD 1", "01 – Ünïcode #1?.bin"] })
  }

  @Test func theMirrorsAreTheTorrentsWebSeeds() async throws {
    let fixture = try await WebSeedTests.Fixture(webSeeds: [])
    defer { fixture.cleanup() }
    fixture.serveFiles("mirror.example")
    let info = fixture.metainfo.info
    let wanted = try #require(info.files.firstIndex { $0.path == ["big.raw"] })
    let file = try Self.metalink(fixture, file: wanted, mirrors: ["http://mirror.example/pub/Web%20Album/big.raw", "ftp://mirror.example/big.raw"])
    let session = await fixture.leecher()
    defer { Task { await session.shutdown() } }
    let id = try await session.add(torrentFile: fixture.torrent, of: file, from: file.torrents[0])
    let details = try #require(await session.details(for: id))
    // The folder above the torrent's, which the torrent's name and the file's path follow; an FTP server can't be one.
    #expect(details.webSeeds.map(\.url) == ["http://mirror.example/pub/"])
    #expect(details.webSeeds.first?.origin == .link)
    for snapshot in details.files where !info.files[snapshot.index].isPadding {
      #expect(snapshot.priority == (snapshot.index == wanted ? FilePriority.normal : FilePriority.skip))
    }
    let deadline = ContinuousClock.now + .seconds(45)
    while ContinuousClock.now < deadline {
      let progress = await session.details(for: id)?.files.first(where: { $0.index == wanted })?.progress ?? 0
      if progress >= 1 { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    let path = "Web Album/big.raw"
    #expect(try Data(contentsOf: fixture.workspace.leechDirectory.appending(path: path)) == fixture.files[path])
    #expect(fixture.server.requests(to: "mirror.example").contains { $0.path.hasPrefix("/pub/Web%20Album/big.raw") })
    // Adding it again says it's there, and leaves its web seeds as they are.
    await #expect(throws: SessionError.self) { try await session.add(torrentFile: fixture.torrent, of: file, from: file.torrents[0]) }
    #expect(await session.details(for: id)?.webSeeds.count == 1)
    await session.shutdown()
  }

  @Test func aTorrentWithoutTheFileIsntAdded() async throws {
    let fixture = try await WebSeedTests.Fixture(webSeeds: [])
    defer { fixture.cleanup() }
    let xml = """
      <metalink xmlns="urn:ietf:params:xml:ns:metalink"><file name="other.iso"><size>5</size><url>http://mirror.example/other.iso</url>
      <metaurl mediatype="torrent">http://mirror.example/album.torrent</metaurl></file></metalink>
      """
    let file = try #require(try Metalink(Data(xml.utf8)).files.first)
    let session = await fixture.leecher()
    defer { Task { await session.shutdown() } }
    await #expect(throws: SessionError.self) { try await session.add(torrentFile: fixture.torrent, of: file, from: file.torrents[0]) }
    #expect(await session.details(for: fixture.metainfo.info.infoHashes.id) == nil)
    await #expect(throws: SessionError.self) { try await session.add(torrentFile: Data("d4:infoe".utf8), of: file, from: file.torrents[0]) }
    await session.shutdown()
  }
}
