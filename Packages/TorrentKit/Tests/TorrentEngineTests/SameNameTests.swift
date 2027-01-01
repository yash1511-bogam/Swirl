import Foundation
import Testing
@testable import TorrentEngine

/// Files of something else are never written to or deleted.
@Suite("Files with the same name", .serialized, .timeLimit(.minutes(3)))
struct SameNameTests {
  private let workspace = LoopbackTransferTests.Workspace()
  private var album: URL { workspace.leechDirectory.appending(path: "Holiday Album") }

  private func write(_ text: String, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
  }

  private func download(link: Bool = false) async throws -> (seeder: TorrentSession, leecher: TorrentSession, TorrentID) {
    let torrent = try TorrentCreator().create(from: try workspace.makeContent(), options: TorrentCreator.Options())
    let seeder = workspace.session("seed", directory: workspace.seedDirectory, encryption: .disabled)
    let leecher = workspace.session("leech", directory: workspace.leechDirectory, encryption: .disabled)
    var isHandedOver = false
    defer {
      if !isHandedOver {
        Task { await seeder.shutdown() }
        Task { await leecher.shutdown() }
      }
    }
    await seeder.start()
    await leecher.start()
    let id = try await seeder.add(torrentFile: torrent)
    try await LoopbackTransferTests.waitForCompletion(seeder, id: id)
    _ = link ? try await leecher.add(magnet: MagnetLink.magnetURI(for: try Metainfo(data: torrent).info, trackers: [])) : try await leecher.add(torrentFile: torrent)
    await leecher.addPeer(id, address: PeerAddress(host: "127.0.0.1", port: await seeder.listeningPort))
    try await LoopbackTransferTests.waitForCompletion(leecher, id: id)
    isHandedOver = true
    return (seeder, leecher, id)
  }

  @Test(arguments: [false, true]) func leavesOtherFilesAlone(link: Bool) async throws {
    defer { workspace.cleanup() }
    try write("My own notes", to: album.appending(path: "notes.txt"))
    let (seeder, leecher, id) = try await download(link: link)
    defer { Task { await seeder.shutdown() } }
    defer { Task { await leecher.shutdown() } }
    #expect(try String(contentsOf: album.appending(path: "notes.txt"), encoding: .utf8) == "My own notes")
    let other = workspace.leechDirectory.appending(path: "Holiday Album 2")
    try LoopbackTransferTests.assertIdentical(workspace.seedDirectory.appending(path: "Holiday Album"), other)
    // It's still found after opening the app again, and only it is deleted.
    await leecher.shutdown()
    let again = workspace.session("leech", directory: workspace.leechDirectory, encryption: .disabled)
    defer { Task { await again.shutdown() } }
    await again.start()
    await again.recheck([id])
    try await LoopbackTransferTests.waitForCompletion(again, id: id)
    #expect(await again.details(for: id)?.contentURL?.lastPathComponent == "Holiday Album 2")
    await again.remove([id], deleteData: true)
    #expect(!FileManager.default.fileExists(atPath: other.path))
    #expect(FileManager.default.fileExists(atPath: album.appending(path: "notes.txt").path))
    await again.shutdown()
    await seeder.shutdown()
  }

  @Test func usesAnEarlierDownload() async throws {
    defer { workspace.cleanup() }
    let content = try workspace.makeContent()
    let torrent = try TorrentCreator().create(from: content, options: TorrentCreator.Options())
    let session = workspace.session("seed", directory: workspace.seedDirectory, encryption: .disabled)
    defer { Task { await session.shutdown() } }
    await session.start()
    let id = try await session.add(torrentFile: torrent)
    try await LoopbackTransferTests.waitForCompletion(session, id: id)
    #expect(await session.details(for: id)?.contentURL?.lastPathComponent == "Holiday Album")
    await session.shutdown()
  }

  @Test func deletesOnlyWhatItDownloaded() async throws {
    defer { workspace.cleanup() }
    let (seeder, leecher, id) = try await download()
    defer { Task { await seeder.shutdown() } }
    defer { Task { await leecher.shutdown() } }
    try write("Mine", to: album.appending(path: "photos/mine.txt"))
    await leecher.remove([id], deleteData: true)
    #expect(try FileManager.default.subpathsOfDirectory(atPath: album.path).sorted() == ["photos", "photos/mine.txt"])
    await leecher.shutdown()
    await seeder.shutdown()
  }

  @Test func removingAtOnceDeletesNothingElse() async throws {
    defer { workspace.cleanup() }
    let torrent = try TorrentCreator().create(from: try workspace.makeContent(), options: TorrentCreator.Options())
    try write("My own notes", to: album.appending(path: "notes.txt"))
    let session = workspace.session("leech", directory: workspace.leechDirectory, encryption: .disabled)
    defer { Task { await session.shutdown() } }
    await session.start()
    for pause in [0, 5, 50] {
      let id = try await session.add(torrentFile: torrent)
      try await Task.sleep(for: .milliseconds(pause))
      await session.remove([id], deleteData: true)
      #expect(FileManager.default.fileExists(atPath: album.appending(path: "notes.txt").path))
    }
    await session.shutdown()
  }

  /// Two torrents can have the same name without being the same.
  @Test func keepsTorrentsWithTheSameNameApart() async throws {
    defer { workspace.cleanup() }
    let session = workspace.session("leech", directory: workspace.leechDirectory, encryption: .disabled)
    defer { Task { await session.shutdown() } }
    await session.start()
    var names: [String?] = []
    for _ in 1...3 {
      let content = try workspace.makeContent()
      let id = try await session.add(torrentFile: try TorrentCreator().create(from: content, options: TorrentCreator.Options()))
      names.append(await session.details(for: id)?.contentURL?.lastPathComponent)
    }
    #expect(names == ["Holiday Album", "Holiday Album 2", "Holiday Album 3"])
    await session.shutdown()
  }

  @Test func remembersANewName() async throws {
    defer { workspace.cleanup() }
    let (seeder, leecher, id) = try await download()
    defer { Task { await seeder.shutdown() } }
    defer { Task { await leecher.shutdown() } }
    try await leecher.rename(id, to: "Summer")
    await leecher.shutdown()
    let again = workspace.session("leech", directory: workspace.leechDirectory, encryption: .disabled)
    defer { Task { await again.shutdown() } }
    await again.start()
    #expect(await again.details(for: id)?.contentURL?.lastPathComponent == "Summer")
    await again.recheck([id])
    try await LoopbackTransferTests.waitForCompletion(again, id: id)
    await again.shutdown()
    await seeder.shutdown()
  }
}
