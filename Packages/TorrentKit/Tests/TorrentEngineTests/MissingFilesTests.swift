import Foundation
import Testing
@testable import TorrentEngine

/// Files that disappear while the app is closed, or a disk that isn't connected.
@Suite("Missing files", .serialized, .timeLimit(.minutes(3)))
struct MissingFilesTests {
  private let workspace = LoopbackTransferTests.Workspace()
  private var album: URL { workspace.leechDirectory.appending(path: "Holiday Album") }

  private func open(_ name: String, _ directory: URL) async -> TorrentSession {
    let session = workspace.session(name, directory: directory, encryption: .disabled)
    await session.start()
    return session
  }

  private func wait(_ session: TorrentSession, _ id: TorrentID, until condition: (TorrentSnapshot) -> Bool) async throws {
    for _ in 0..<300 {
      if let snapshot = await session.details(for: id)?.snapshot, condition(snapshot) { return }
      try await Task.sleep(for: .milliseconds(100))
    }
    Issue.record("Never happened: \(String(describing: await session.details(for: id)?.snapshot))")
    throw CancellationError()
  }

  @Test(arguments: ["a file", "the folder"]) func saysThatACompleteDownloadIsGone(missing: String) async throws {
    defer { workspace.cleanup() }
    let content = try workspace.makeContent()
    let torrent = try TorrentCreator().create(from: content, options: TorrentCreator.Options())
    var session = await open("seed", workspace.seedDirectory)
    defer { Task { [session] in await session.shutdown() } }
    let id = try await session.add(torrentFile: torrent)
    try await LoopbackTransferTests.waitForCompletion(session, id: id)
    await session.shutdown()
    let aside = workspace.root.appending(path: "aside")
    let gone = missing == "a file" ? content.appending(path: "photos/a.raw") : workspace.seedDirectory
    try FileManager.default.moveItem(at: gone, to: aside)
    session = await open("seed", workspace.seedDirectory)
    try await wait(session, id) { $0.activity == .error }
    // Nothing was made up in its place, and once it's back, it goes on as before.
    #expect(!FileManager.default.fileExists(atPath: gone.path))
    try FileManager.default.moveItem(at: aside, to: gone)
    await session.resume([id])
    try await LoopbackTransferTests.waitForCompletion(session, id: id)
    await session.shutdown()
  }

  /// It used to write only the rest, into a new file with holes, and call that complete.
  @Test func loadsWhatIsMissingAgain() async throws {
    defer { workspace.cleanup() }
    let content = try workspace.makeContent()
    var options = TorrentCreator.Options()
    options.pieceLength = 16 * 1024
    let torrent = try TorrentCreator().create(from: content, options: options)
    let seeder = await open("seed", workspace.seedDirectory)
    defer { Task { await seeder.shutdown() } }
    let id = try await seeder.add(torrentFile: torrent)
    try await LoopbackTransferTests.waitForCompletion(seeder, id: id)
    var leecher = await open("leech", workspace.leechDirectory)
    defer { Task { [leecher] in await leecher.shutdown() } }
    _ = try await leecher.add(torrentFile: torrent)
    await leecher.setLimits(id, download: 200_000, upload: nil)
    await leecher.addPeer(id, address: PeerAddress(host: "127.0.0.1", port: await seeder.listeningPort))
    try await wait(leecher, id) { $0.progress > 0.3 && $0.progress < 1 }
    await leecher.shutdown()
    try FileManager.default.removeItem(at: album)
    leecher = await open("leech", workspace.leechDirectory)
    await leecher.setLimits(id, download: nil, upload: nil)
    await leecher.addPeer(id, address: PeerAddress(host: "127.0.0.1", port: await seeder.listeningPort))
    try await LoopbackTransferTests.waitForCompletion(leecher, id: id)
    try LoopbackTransferTests.assertIdentical(content, album)
    await leecher.shutdown()
    await seeder.shutdown()
  }
}
