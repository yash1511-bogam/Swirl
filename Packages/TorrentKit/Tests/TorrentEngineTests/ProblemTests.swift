import Foundation
import Network
import SQLite3
import Testing
@testable import TorrentEngine

/// When something goes wrong, everything stays as it was, and people hear about it.
@Suite("When something goes wrong", .serialized, .timeLimit(.minutes(3)))
struct ProblemTests {
  private let workspace = LoopbackTransferTests.Workspace()
  private let fm = FileManager.default
  private var album: URL { workspace.leechDirectory.appending(path: "Holiday Album") }

  private func write(_ text: String, to url: URL) throws {
    try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
  }

  private func text(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }

  private func torrent() throws -> Data { try TorrentCreator().create(from: try workspace.makeContent(), options: TorrentCreator.Options()) }

  private func open(_ name: String = "leech", _ directory: URL? = nil) async -> TorrentSession {
    let session = workspace.session(name, directory: directory ?? workspace.leechDirectory, encryption: .disabled)
    await session.start()
    return session
  }

  private func wait(_ session: TorrentSession, _ id: TorrentID, until condition: (TorrentDetails) -> Bool) async throws {
    for _ in 0..<300 {
      if let details = await session.details(for: id), condition(details) { return }
      try await Task.sleep(for: .milliseconds(100))
    }
    Issue.record("Never happened: \(String(describing: await session.details(for: id)?.snapshot))")
    throw CancellationError()
  }

  /// Moves its files the way the apps do, as a batch, and waits until that's done. Throws why they weren't moved.
  private func move(_ session: TorrentSession, _ id: TorrentID, to folder: URL) async throws {
    let batch = await session.move([id], to: folder)
    try await CategoryJournalTests.until("the move") { await session.batches().first { $0.id == batch }?.isFinished == true }
    if let failure = await session.batches().first(where: { $0.id == batch })?.failures[id.rawValue] { throw StorageError.io(failure, path: folder.path) }
  }

  /// The messages about the library that arrive within a moment.
  private func messages(_ session: TorrentSession) async -> [String] {
    let events = session.events
    let listening = Task {
      var found: [String] = []
      for await event in events { if case .libraryFailed(let message) = event { found.append(message) } }
      return found
    }
    try? await Task.sleep(for: .milliseconds(500))
    listening.cancel()
    return await listening.value
  }

  // MARK: Renaming

  /// The name used to change even if the file couldn't, and then someone else's file was written to and deleted.
  @Test func keepsItsNameWhenAnotherOneIsTaken() async throws {
    defer { workspace.cleanup() }
    let info = try Metainfo(data: try torrent()).info
    let storage = DiskStorage(info: info, saveDirectory: workspace.seedDirectory)
    let notes = try #require(info.files.first { $0.path.last == "notes.txt" }).index
    let photo = try #require(info.files.first { $0.path.last == "a.raw" }).index
    let folder = workspace.seedDirectory.appending(path: "Holiday Album")
    try write("Mine", to: folder.appending(path: "mine.txt"))
    try write("Mine", to: workspace.seedDirectory.appending(path: "Other/mine.txt"))

    await #expect(throws: StorageError.self) { try await storage.renameFile(notes, to: "mine.txt") }
    #expect(await storage.fileURL(notes).lastPathComponent == "notes.txt")
    await #expect(throws: StorageError.self) { try await storage.renameTorrent(to: "Other") }
    #expect(await storage.contentURL.lastPathComponent == "Holiday Album")
    // Another file of the torrent, which isn't there yet.
    try fm.removeItem(at: folder.appending(path: "photos/b.raw"))
    await #expect(throws: StorageError.self) { try await storage.renameFile(photo, to: "B.raw") }
    #expect(await storage.renames.isEmpty)

    // Everything else still works, also changing only capital letters.
    try await storage.renameFile(notes, to: "Notes.txt")
    #expect(try fm.contentsOfDirectory(atPath: folder.path).contains("Notes.txt"))
    try await storage.renameTorrent(to: "Summer")
    #expect(fm.fileExists(atPath: workspace.seedDirectory.appending(path: "Summer/Notes.txt").path))
    #expect(try text(workspace.seedDirectory.appending(path: "Summer/mine.txt")) == "Mine")
    #expect(try text(workspace.seedDirectory.appending(path: "Other/mine.txt")) == "Mine")
  }

  /// Neither has any files yet, so looking at the disk isn't enough.
  @Test func keepsTransfersWithoutFilesApart() async throws {
    defer { workspace.cleanup() }
    let first = try torrent(), second = try torrent()
    let session = await open(), elsewhere = workspace.root.appending(path: "elsewhere")
    defer { Task { await session.shutdown() } }
    var options = AddTorrentOptions()
    options.startPaused = true
    let one = try await session.add(torrentFile: first, options: options)
    options.saveDirectory = elsewhere
    let two = try await session.add(torrentFile: second, options: options)
    // Moved to where the other one has its place, it gets a name of its own there rather than the other's.
    try await move(session, two, to: workspace.leechDirectory)
    #expect(await session.details(for: two)?.contentURL?.lastPathComponent == "Holiday Album 2")
    await #expect(throws: StorageError.self) { try await session.rename(two, to: "holiday album") }
    try await session.rename(two, to: "Winter")
    #expect(await session.details(for: two)?.contentURL?.lastPathComponent == "Winter")
    #expect(await session.details(for: one)?.contentURL?.lastPathComponent == "Holiday Album")
    await session.shutdown()
  }

  // MARK: Moving

  @Test func movesAsideForSomethingElseInTheNewFolder() async throws {
    defer { workspace.cleanup() }
    let session = await open(), elsewhere = workspace.root.appending(path: "elsewhere")
    defer { Task { await session.shutdown() } }
    var options = AddTorrentOptions()
    options.startPaused = true
    let id = try await session.add(torrentFile: try torrent(), options: options)
    try write("My own notes", to: elsewhere.appending(path: "Holiday Album/notes.txt"))
    try await move(session, id, to: elsewhere)
    try await wait(session, id) { $0.contentURL?.lastPathComponent == "Holiday Album 2" }
    await session.remove([id], deleteData: true)
    #expect(try text(elsewhere.appending(path: "Holiday Album/notes.txt")) == "My own notes")
    await session.shutdown()
  }

  @Test func findsFilesThatWereMovedByHand() async throws {
    defer { workspace.cleanup() }
    let torrent = try torrent(), elsewhere = workspace.root.appending(path: "elsewhere")
    let session = await open()
    defer { Task { await session.shutdown() } }
    var options = AddTorrentOptions()
    options.startPaused = true
    let id = try await session.add(torrentFile: torrent, options: options)
    try fm.createDirectory(at: elsewhere, withIntermediateDirectories: true)
    try fm.moveItem(at: workspace.seedDirectory.appending(path: "Holiday Album"), to: elsewhere.appending(path: "Holiday Album"))
    try await move(session, id, to: elsewhere)
    try await wait(session, id) { $0.snapshot.isComplete }
    #expect(await session.details(for: id)?.contentURL?.lastPathComponent == "Holiday Album")
    await session.shutdown()
  }

  /// While it isn't clear yet whose files they are, they were moved and renamed along.
  @Test(arguments: [false, true]) func waitsForTheFirstCheck(renaming: Bool) async throws {
    defer { workspace.cleanup() }
    try write("My own notes", to: album.appending(path: "notes.txt"))
    let session = await open(), elsewhere = workspace.root.appending(path: "elsewhere")
    defer { Task { await session.shutdown() } }
    var options = AddTorrentOptions()
    options.startPaused = true
    let id = try await session.add(torrentFile: try torrent(), options: options)
    if renaming { try await session.rename(id, to: "Summer") } else { try await move(session, id, to: elsewhere) }
    #expect(try text(album.appending(path: "notes.txt")) == "My own notes")
    #expect(!fm.fileExists(atPath: elsewhere.appending(path: "Holiday Album").path))
    let content = await session.details(for: id)?.contentURL
    #expect(content?.lastPathComponent == (renaming ? "Summer" : "Holiday Album 2"))
    await session.shutdown()
  }

  // MARK: Links

  @Test func neverFollowsLinksOutOfTheFolder() async throws {
    defer { workspace.cleanup() }
    let info = try Metainfo(data: try torrent()).info, outside = workspace.root.appending(path: "outside")
    try write("Mine", to: outside.appending(path: "a.raw"))
    try fm.createDirectory(at: album, withIntermediateDirectories: true)
    try fm.createSymbolicLink(at: album.appending(path: "photos"), withDestinationURL: outside)
    try write("Mine", to: workspace.root.appending(path: "secret.txt"))
    try fm.createSymbolicLink(at: album.appending(path: "notes.txt"), withDestinationURL: workspace.root.appending(path: "secret.txt"))

    let storage = DiskStorage(info: info, saveDirectory: workspace.leechDirectory)
    for name in ["a.raw", "notes.txt"] {
      let file = try #require(info.files.first { $0.path.last == name })
      let piece = Int(file.offset / Int64(info.pieceLength)), offset = Int(file.offset % Int64(info.pieceLength))
      let failure = await #expect(throws: DiskWriteFailure.self) { try await storage.write(piece: piece, offset: offset, data: Data(repeating: 1, count: 100)) }
      guard case .outsideRoot? = failure?.underlying as? StorageError else {
        Issue.record("Refused for another reason: \(String(describing: failure))")
        continue
      }
      #expect(try await storage.read(piece: piece, offset: offset, length: 4) == nil)
    }
    await storage.deleteData()
    #expect(try text(outside.appending(path: "a.raw")) == "Mine")
    #expect(try text(workspace.root.appending(path: "secret.txt")) == "Mine")
  }

  /// The person chose that one.
  @Test func acceptsADownloadFolderThatIsALink() async throws {
    defer { workspace.cleanup() }
    let info = try Metainfo(data: try torrent()).info, real = workspace.root.appending(path: "real")
    try fm.createDirectory(at: real, withIntermediateDirectories: true)
    try fm.createSymbolicLink(at: workspace.leechDirectory, withDestinationURL: real)
    let storage = DiskStorage(info: info, saveDirectory: workspace.leechDirectory)
    try await storage.write(piece: 0, offset: 0, data: Data(repeating: 1, count: 100))
    #expect(await storage.flush().failures == 0)
    #expect(try await storage.read(piece: 0, offset: 0, length: 100) == Data(repeating: 1, count: 100))
    await storage.closeAll()
    #expect(fm.fileExists(atPath: real.appending(path: "Holiday Album").path))
  }

  // MARK: The library

  @Test func saysThatTheLibraryIsDamaged() async throws {
    defer { workspace.cleanup() }
    let url = workspace.root.appending(path: "leech.sqlite"), damaged = String(repeating: "This isn't a database. ", count: 500)
    try write(damaged, to: url)
    let session = await open()
    defer { Task { await session.shutdown() } }
    let torrent = try torrent()
    await #expect(throws: StorageError.self) { try await session.add(torrentFile: torrent) }
    await #expect(throws: StorageError.self) { try await session.add(magnet: "magnet:?xt=urn:btih:\(String(repeating: "ab", count: 20))") }
    #expect(await session.details(for: try Metainfo(data: torrent).info.infoHashes.id) == nil)
    #expect(await messages(session).count == 1)
    await session.shutdown()
    #expect(try text(url) == damaged)
  }

  @Test func namesATransferThatCannotBeReadOnce() async throws {
    defer { workspace.cleanup() }
    var session = await open()
    defer { Task { [session] in await session.shutdown() } }
    var options = AddTorrentOptions()
    options.startPaused = true
    let id = try await session.add(torrentFile: try torrent(), options: options)
    #expect(await messages(session).isEmpty)
    await session.shutdown()

    var library: OpaquePointer?
    #expect(sqlite3_open(workspace.root.appending(path: "leech.sqlite").path, &library) == SQLITE_OK)
    #expect(sqlite3_exec(library, "UPDATE torrents SET resume = CAST('nonsense' AS BLOB)", nil, nil, nil) == SQLITE_OK)
    sqlite3_close(library)

    session = await open()
    let first = await messages(session)
    #expect(first.count == 1 && first[0].contains("Holiday Album"))
    #expect(await session.details(for: id) == nil)
    await session.shutdown()
    session = await open()
    #expect(await messages(session).isEmpty)
    await session.shutdown()
  }

  // MARK: A disk that fails

  #if os(macOS)
  private func disk(_ arguments: String...) throws {
    let process = Process()
    process.executableURL = URL(filePath: "/usr/bin/hdiutil")
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    #expect(process.terminationStatus == 0)
  }

  /// Progress used to be saved as if the data had arrived.
  @Test func stopsWhenTheDiskIsGone() async throws {
    defer { workspace.cleanup() }
    let image = workspace.root.appending(path: "disk.dmg").path, mount = workspace.root.appending(path: "mount")
    let torrent = try torrent(), info = try Metainfo(data: torrent).info
    try fm.createDirectory(at: mount, withIntermediateDirectories: true)
    try disk("create", "-size", "20m", "-fs", "HFS+", "-volname", "SwirlTest", image)
    try disk("attach", image, "-nobrowse", "-noautoopen", "-mountpoint", mount.path)
    var isThere = true
    defer { if isThere { try? disk("detach", "-force", mount.path) } }

    let storage = DiskStorage(info: info, saveDirectory: mount)
    try await storage.write(piece: 0, offset: 0, data: Data(repeating: 1, count: 1000))
    #expect(await storage.flush().failures == 0)

    let seeder = await open("seed", workspace.seedDirectory), leecher = await open("leech", mount)
    defer { Task { await seeder.shutdown() } }
    defer { Task { await leecher.shutdown() } }
    let id = try await seeder.add(torrentFile: torrent)
    try await LoopbackTransferTests.waitForCompletion(seeder, id: id)
    var options = AddTorrentOptions()
    options.saveDirectory = mount.appending(path: "session")
    try await leecher.add(torrentFile: torrent, options: options)
    await leecher.setLimits(id, download: 100_000, upload: nil)
    await leecher.addPeer(id, address: PeerAddress(host: "127.0.0.1", port: await seeder.listeningPort))
    try await wait(leecher, id) { $0.snapshot.progress > 0.1 }
    // A computer can take long to let go of a disk. Until it has, next to nothing arrives, so that there's still something to come.
    await leecher.setLimits(id, download: 1000, upload: nil)

    try await storage.write(piece: 0, offset: 0, data: Data(repeating: 2, count: 1000))
    try disk("detach", "-force", mount.path)
    isThere = false
    await leecher.setLimits(id, download: 100_000, upload: nil)
    let result = await storage.flush()
    #expect(result.failures > 0 && result.problem != nil)
    // It says so, and doesn't claim to have everything.
    try await wait(leecher, id) { $0.snapshot.activity == .error }
    let snapshot = try #require(await leecher.details(for: id)?.snapshot)
    #expect(snapshot.errorMessage?.isEmpty == false && !snapshot.isComplete)
    await leecher.shutdown()
    await seeder.shutdown()
  }
  #endif

  // MARK: Memory and connections

  @Test func sharesMemoryBetweenTransfers() {
    // Each is promised what it needs at least, and what isn't promised goes to whoever asks first, never beyond the limit.
    let budget = MemoryBudget(limit: 64 << 20), ids = (0..<4).map { "\($0)" }
    for id in ids { #expect(budget.open(id, guaranteed: 8 << 20)) }
    #expect(!budget.open("4", guaranteed: 40 << 20))
    let taken = ids.compactMap { budget.takeNow(12 << 20, for: $0, as: .pieces) }
    #expect(taken.count == 4 && budget.reserved == 48 << 20)
    #expect(budget.takeNow(20 << 20, for: "0", as: .pieces) == nil)
    for id in ids { budget.close(id) }
    #expect(budget.reserved == 0 && budget.usage.promised == 0)
  }

  /// Any app can connect to the player's address, so it can't be allowed to use up everything.
  @Test func limitsConnectionsToThePlayer() async throws {
    let server = StreamServer { _ in nil }
    defer { Task { await server.stop() } }
    await server.start()
    let port = try #require(await server.port)
    var channels: [TCPChannel] = []
    for _ in 0..<40 {
      let channel = TCPChannel(to: PeerAddress(host: "127.0.0.1", port: port))
      try await channel.open()
      channels.append(channel)
    }
    let start = ContinuousClock.now
    let ends = await withTaskGroup(of: Duration.self) { group in
      for channel in channels {
        group.addTask {
          _ = try? await channel.receive(upTo: 1)
          return ContinuousClock.now - start
        }
      }
      return await group.reduce(into: []) { $0.append($1) }.sorted()
    }
    // Eight too many are refused at once, and the others are let go because they never ask for anything.
    #expect(ends[7] < .seconds(5) && ends[8] > .seconds(5) && ends[39] < .seconds(20), "\(ends)")
    await server.stop()
  }
}
