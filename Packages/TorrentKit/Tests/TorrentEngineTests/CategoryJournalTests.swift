import Foundation
import Testing
@testable import TorrentEngine

/// Moves of files survive the app closing in the middle, many transfers change at once and back again, and what a
/// category says happens once a download is finished.
@Suite("Categories at work", .serialized, .timeLimit(.minutes(3)))
struct CategoryJournalTests {
  private let workspace = LoopbackTransferTests.Workspace()

  static func until(_ what: String, seconds: Int = 30, _ condition: () async -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while ContinuousClock.now < deadline {
      if await condition() { return }
      try await Task.sleep(for: .milliseconds(100))
    }
    Issue.record("Waited in vain for \(what)")
  }

  static func folder(_ url: URL) -> String { url.standardizedFileURL.resolvingSymlinksInPath().path }

  /// A seeding transfer whose files are in the seed folder.
  private func seeding() async throws -> (TorrentSession, TorrentID, URL) {
    let content = try workspace.makeContent()
    let torrent = try TorrentCreator().create(from: content, options: TorrentCreator.Options())
    let session = workspace.session("library", directory: workspace.seedDirectory, encryption: .disabled)
    await session.start()
    do {
      let id = try await session.add(torrentFile: torrent)
      try await LoopbackTransferTests.waitForCompletion(session, id: id)
      return (session, id, content)
    } catch {
      await session.shutdown()
      throw error
    }
  }

  // MARK: Relocations

  @Test func interruptedMovesAreFinishedOrForgotten() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "SwirlMove-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: root) }
    let from = root.appending(path: "from", directoryHint: .isDirectory), to = root.appending(path: "to", directoryHint: .isDirectory)
    func content(_ folder: URL, _ text: String = "photo") throws {
      try FileManager.default.createDirectory(at: folder.appending(path: "Album"), withIntermediateDirectories: true)
      try Data(text.utf8).write(to: folder.appending(path: "Album/a.raw"))
    }
    let move = Relocation(id: TorrentID(rawValue: "abc"), from: from, name: "Album", to: to, newName: "Album")

    // Nothing happened yet, except an unfinished copy, which goes.
    try content(from)
    try FileManager.default.createDirectory(at: move.workURL, withIntermediateDirectories: true)
    #expect(move.recover(isRecorded: false) == .notMoved)
    #expect(!Relocation.exists(move.workURL))
    #expect(Relocation.exists(move.source))

    // The rename happened, and the library didn't hear of it.
    try move.perform()
    #expect(!Relocation.exists(move.source) && Relocation.exists(move.target))
    #expect(move.recover(isRecorded: false) == .moved)

    // The copy between disks was complete, and the original was still there.
    try content(from)
    #expect(move.recover(isRecorded: false) == .moved)
    #expect(!Relocation.exists(move.source))

    // Something else of that name and another size is never taken for it, and nothing is deleted.
    try content(from, "a longer photo")
    #expect(move.recover(isRecorded: false) == .notMoved)
    #expect(Relocation.exists(move.source) && Relocation.exists(move.target))

    // A taken name stops a move before anything changes.
    #expect(throws: (any Error).self) { try move.perform() }
    #expect(Relocation.exists(move.source))
  }

  @Test func batchesMoveAndUndo() async throws {
    defer { workspace.cleanup() }
    let (session, id, content) = try await seeding()
    defer { Task { await session.shutdown() } }
    let elsewhere = workspace.root.appending(path: "Elsewhere", directoryHint: .isDirectory)
    var change = TransferChange()
    change.folder = elsewhere.path
    change.addLabels = ["Moved"]
    change.priority = .high
    let batch = await session.change([id, TorrentID(rawValue: "gone")], change)
    try await Self.until("the move") { await session.batches().first { $0.id == batch }?.isFinished == true }
    let status = try #require(await session.batches().first { $0.id == batch })
    #expect(status.done == 2 && status.failures.keys.sorted() == ["gone"] && status.canUndo)
    #expect(FileManager.default.fileExists(atPath: elsewhere.appending(path: "Holiday Album/notes.txt").path))
    #expect(!FileManager.default.fileExists(atPath: content.path))
    var details = try #require(await session.details(for: id))
    #expect(Self.folder(URL(filePath: details.snapshot.savePath)) == Self.folder(elsewhere))
    #expect(details.snapshot.labels == ["Moved"] && details.snapshot.priority == .high)

    let undo = try #require(await session.undoBatch(batch))
    #expect(await session.undoBatch(batch) == nil)
    try await Self.until("the move back") { await session.batches().first { $0.id == undo }?.isFinished == true }
    #expect(FileManager.default.fileExists(atPath: content.appending(path: "notes.txt").path))
    details = try #require(await session.details(for: id))
    #expect(details.snapshot.labels.isEmpty && details.snapshot.priority == .normal)
    // Its files are whole where they are now.
    try await LoopbackTransferTests.waitForCompletion(session, id: id)
    await session.shutdown()
  }

  @Test func aMoveThatTheAppDidntNoteIsFinishedAtTheNextStart() async throws {
    defer { workspace.cleanup() }
    let seeded = try await seeding()
    var session = seeded.0
    defer { Task { [session] in await session.shutdown() } }
    let id = seeded.1, content = seeded.2
    await session.shutdown()
    // The files were renamed into place, and the app ended before it noted where they are.
    let elsewhere = workspace.root.appending(path: "Elsewhere", directoryHint: .isDirectory)
    let move = Relocation(id: id, from: content.deletingLastPathComponent(), name: "Holiday Album", to: elsewhere, newName: "Holiday Album")
    let database = ResumeDatabase(url: workspace.root.appending(path: "library.sqlite"))
    try await database.setValue(try JSONEncoder().encode([id.rawValue: move]), for: TorrentSession.relocationsKey)
    await database.close()
    try move.perform()

    session = workspace.session("library", directory: workspace.seedDirectory, encryption: .disabled)
    await session.start()
    let details = try #require(await session.details(for: id))
    #expect(Self.folder(URL(filePath: details.snapshot.savePath)) == Self.folder(elsewhere))
    try await LoopbackTransferTests.waitForCompletion(session, id: id)
    #expect(await session.details(for: id)?.snapshot.errorMessage == nil)
    await session.shutdown()
  }

  @Test func aBatchGoesOnAfterTheAppClosed() async throws {
    defer { workspace.cleanup() }
    let seeded = try await seeding()
    var session = seeded.0
    defer { Task { [session] in await session.shutdown() } }
    let id = seeded.1
    await session.shutdown()
    // Closed while the batch had only begun.
    let elsewhere = workspace.root.appending(path: "Later", directoryHint: .isDirectory)
    var change = TransferChange()
    change.folder = elsewhere.path
    var journal = BatchJournal()
    journal.jobs = [BatchJob(id: "batch", change: change, ids: [id.rawValue])]
    let database = ResumeDatabase(url: workspace.root.appending(path: "library.sqlite"))
    try await database.setValue(try JSONEncoder().encode(journal), for: BatchJournal.key)
    await database.close()

    session = workspace.session("library", directory: workspace.seedDirectory, encryption: .disabled)
    await session.start()
    try await Self.until("the batch") { await session.batches().first { $0.id == "batch" }?.isFinished == true }
    #expect(FileManager.default.fileExists(atPath: elsewhere.appending(path: "Holiday Album/notes.txt").path))
    await session.shutdown()
  }

  // MARK: Adding and finishing

  @Test func torrentFilesAreSortedWhenAdded() async throws {
    defer { workspace.cleanup() }
    let content = try workspace.makeContent()
    let torrent = try TorrentCreator().create(from: content, options: TorrentCreator.Options())
    var configuration = SessionConfiguration(downloadDirectory: workspace.leechDirectory)
    configuration.dhtEnabled = false
    configuration.lpdEnabled = false
    configuration.listenPort = UInt16.random(in: 40000...60000)
    var category = TransferCategory(id: "albums", name: "Albums")
    let place = workspace.root.appending(path: "Albums", directoryHint: .isDirectory)
    category.place = .folder(place.path)
    category.downloadLimit = 100_000
    category.seeding = SeedingGoals(ratio: 3, minutes: nil)
    category.priority = .highest
    category.skip = FileSkipRules(endings: ["txt"])
    configuration.categories.categories = [category]
    configuration.categories.rules = [CategoryRule(category: "albums", conditions: [.kind(.image)])]
    let session = TorrentSession(configuration: configuration, databaseURL: workspace.root.appending(path: "sorted.sqlite"))
    defer { Task { await session.shutdown() } }
    await session.start()
    var options = AddTorrentOptions()
    options.startPaused = true
    let id = try await session.add(torrentFile: torrent, options: options)
    let details = try #require(await session.details(for: id))
    #expect(details.snapshot.category == "albums")
    #expect(Self.folder(URL(filePath: details.snapshot.savePath)) == Self.folder(place))
    #expect(details.snapshot.downloadLimit == 100_000 && details.snapshot.ratioLimit == 3 && details.snapshot.priority == .highest)
    // The text files are left out, the pictures aren't.
    let skipped = details.files.filter { $0.priority == .skip }.map(\.name).sorted()
    #expect(skipped == ["empty.txt", "notes.txt"])

    // Chosen by the person, it's in none.
    await session.remove([id], deleteData: false)
    options.category = .noCategory
    let other = try await session.add(torrentFile: torrent, options: options)
    #expect(await session.details(for: other)?.snapshot.category == nil)
    await session.shutdown()
  }

  @Test func whatHappensAfterADownloadFinishes() async throws {
    defer { workspace.cleanup() }
    let content = try workspace.makeContent()
    let archive = ArchiveMaker.zip([ArchiveMaker.ZipFile("readme.txt", UnpackTests.text)])
    try archive.write(to: content.appending(path: "extras.zip"))
    var torrentOptions = TorrentCreator.Options()
    torrentOptions.pieceLength = 16 * 1024
    let torrent = try TorrentCreator().create(from: content, options: torrentOptions)
    let magnet = MagnetLink.magnetURI(for: try Metainfo(data: torrent).info, trackers: [])

    let seeder = workspace.session("seed", directory: workspace.seedDirectory, encryption: .disabled)
    defer { Task { await seeder.shutdown() } }
    await seeder.start()
    let id = try await seeder.add(torrentFile: torrent)
    try await LoopbackTransferTests.waitForCompletion(seeder, id: id)

    var configuration = SessionConfiguration(downloadDirectory: workspace.leechDirectory)
    configuration.dhtEnabled = false
    configuration.lpdEnabled = false
    configuration.encryption = .disabled
    configuration.listenPort = UInt16.random(in: 40000...60000)
    let unfinished = workspace.root.appending(path: "Unfinished", directoryHint: .isDirectory)
    let finished = workspace.root.appending(path: "Finished", directoryHint: .isDirectory)
    var category = TransferCategory(id: "albums", name: "Albums")
    category.unfinishedFolder = unfinished.path
    category.place = .folder(finished.path)
    category.naming = "{category}/{name} (done)"
    category.afterwards.unpack = .besideArchive
    category.afterwards.notifies = true
    configuration.categories.categories = [category]
    // Only the files say what it is, and a link doesn't know them yet.
    configuration.categories.rules = [CategoryRule(category: "albums", conditions: [.kind(.image)])]
    let leecher = TorrentSession(configuration: configuration, databaseURL: workspace.root.appending(path: "leech.sqlite"))
    defer { Task { await leecher.shutdown() } }
    await leecher.start()
    let events = leecher.categoryEvents
    let requests = Task { () -> AfterwardsRequest? in
      for await event in events { if case .afterwards(let request) = event { return request } }
      return nil
    }
    let leechID = try await leecher.add(magnet: magnet)
    #expect(await leecher.details(for: leechID)?.snapshot.category == nil)
    await leecher.addPeer(leechID, address: PeerAddress(host: "127.0.0.1", port: await seeder.listeningPort))
    try await Self.until("the files of the link") { await leecher.details(for: leechID)?.snapshot.category == "albums" }
    let downloading = try #require(await leecher.details(for: leechID))
    #expect(Self.folder(URL(filePath: downloading.snapshot.savePath)) == Self.folder(unfinished))

    let request = try #require(await requests.value)
    #expect(request.action == .notify && request.category == "Albums")
    let place = finished.appending(path: "Albums/Holiday Album (done)", directoryHint: .isDirectory)
    #expect(Self.folder(try #require(request.content)) == Self.folder(place))
    #expect(try Data(contentsOf: place.appending(path: "extras/readme.txt")) == UnpackTests.text)
    #expect(try Data(contentsOf: place.appending(path: "notes.txt")).count == 12_345)
    #expect(!FileManager.default.fileExists(atPath: unfinished.appending(path: "Holiday Album").path))
    #expect(request.results.count == 2 && request.problems.isEmpty)

    await leecher.answerAfterwards(leechID, step: request.step, .done)
    try await Self.until("the end") { await leecher.details(for: leechID)?.snapshot.afterwards == nil }
    #expect(await leecher.pendingAfterwards().isEmpty)
    await seeder.shutdown()
    await leecher.shutdown()
  }
}
