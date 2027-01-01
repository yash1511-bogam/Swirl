import Foundation
import Testing
@testable import TorrentEngine

/// "Move Files To…" with 200 transfers at once, to another drive, and Swirl ending in the middle. Two folders stand for the
/// two drives: moves between them copy, read back and compare, and only then remove the original, as between two disks.
@Suite("Moving many transfers to another drive", .serialized, .timeLimit(.minutes(10)))
struct MoveFilesTests {
  private let workspace = LoopbackTransferTests.Workspace()
  private static let count = 200

  /// What was made: the transfers, the name of each one's files in the drive, and what every file holds.
  private struct Library {
    var ids: [TorrentID] = []
    var names: [TorrentID: String] = [:]
    var files: [String: Data] = [:]
  }

  /// Swirl ends at the worst moment, as a crash would leave the disk: the copy of the 100th has its name on the second drive
  /// and its original is still on the first. Later it's quit normally while the rest moves. After each start the move that
  /// was under way is finished, the batch goes on from there, every file is whole in exactly one place, and the library knows
  /// which. Undoing the batch then puts all of them back, also the one that was half-way.
  @Test func twoHundredTransfersSurviveQuittingInTheMiddle() async throws {
    defer { workspace.cleanup() }
    let first = workspace.root.appending(path: "Drive A", directoryHint: .isDirectory)
    let second = workspace.root.appending(path: "Drive B", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
    var session = workspace.session("library", directory: first, encryption: .disabled)
    defer { Task { [session] in await session.shutdown() } }
    await session.start()
    let library = try await make(in: first, session)
    for id in library.ids {
      try await CategoryJournalTests.until("the check of \(id.rawValue)", seconds: 120) { await session.details(for: id)?.snapshot.isComplete == true }
    }

    let crash = CrashPoints.arm(.moveNamed, under: workspace.root, hit: Self.count / 2, actsAsOtherDisk: true)
    defer { crash.disarm() }
    let batch = await session.move(library.ids, to: second)
    #expect(await crash.waitUntilFired(atMost: .seconds(300)), "the move never got half-way")
    #expect(crash.problem == nil)
    // What the first session did after that moment goes with its folder, once it has let go of it.
    await session.shutdown()
    try await CategoryJournalTests.until("the first session to let go", seconds: 120) { !(await session.isWorkingOnBatches) }
    try crash.restore()

    session = workspace.session("library", directory: first, encryption: .disabled)
    await session.start()
    try await CategoryJournalTests.until("the batch to go on", seconds: 300) {
      guard let status = await session.batches().first(where: { $0.id == batch }) else { return false }
      return status.isFinished || status.done >= Self.count * 3 / 4
    }
    // Quit normally while it's under way: it stops after the transfer it's at.
    await session.shutdown()

    session = workspace.session("library", directory: first, encryption: .disabled)
    await session.start()
    try await CategoryJournalTests.until("the batch", seconds: 300) { await session.batches().first { $0.id == batch }?.isFinished == true }
    let status = try #require(await session.batches().first { $0.id == batch })
    #expect(status.total == Self.count && status.done == Self.count && status.failures.isEmpty)
    #expect(status.canUndo && !status.wasCancelled && status.movesFiles)
    try await expectAll(library, in: second, notIn: first, session)

    let undo = try #require(await session.undoBatch(batch))
    try await CategoryJournalTests.until("the move back", seconds: 300) { await session.batches().first { $0.id == undo }?.isFinished == true }
    #expect(await session.batches().first { $0.id == undo }?.failures.isEmpty == true)
    try await expectAll(library, in: first, notIn: second, session)
    await session.shutdown()
  }

  // MARK: Helpers

  /// 200 transfers whose files are complete in `drive`, paused, so that nothing but moving touches them: every other one a
  /// folder with two files, the others a single file.
  private func make(in drive: URL, _ session: TorrentSession) async throws -> Library {
    var library = Library()
    var creating = TorrentCreator.Options()
    creating.pieceLength = 16 * 1024
    var adding = AddTorrentOptions()
    adding.saveDirectory = drive
    adding.startPaused = true
    for index in 0..<Self.count {
      let name = "Item \(1_000 + index)"
      let content: URL
      if index.isMultiple(of: 2) {
        content = drive.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: content, withIntermediateDirectories: true)
        for (file, size) in [("a.bin", 3_000 + index), ("b.bin", 1_500 + index)] {
          let data = Self.bytes(size)
          try data.write(to: content.appending(path: file))
          library.files["\(name)/\(file)"] = data
        }
      } else {
        content = drive.appending(path: "\(name).bin")
        let data = Self.bytes(4_000 + index)
        try data.write(to: content)
        library.files["\(name).bin"] = data
      }
      let torrent = try TorrentCreator().create(from: content, options: creating)
      let id = try await session.add(torrentFile: torrent, options: adding)
      library.ids.append(id)
      library.names[id] = content.lastPathComponent
    }
    return library
  }

  private static func bytes(_ count: Int) -> Data { Data((0..<count).map { _ in UInt8.random(in: .min ... .max) }) }

  /// Every file is whole in `drive` and gone from `other`, the library has each transfer there under its own name, and
  /// nothing is left of a move: no copy under a hidden name, and no note of one.
  private func expectAll(_ library: Library, in drive: URL, notIn other: URL, _ session: TorrentSession) async throws {
    let files = FileManager.default
    for (path, data) in library.files.sorted(by: { $0.key < $1.key }) {
      #expect(files.contents(atPath: drive.appending(path: path).path) == data, "\(path) is whole in \(drive.lastPathComponent)")
      #expect(!files.fileExists(atPath: other.appending(path: path).path), "\(path) is in one place")
    }
    for id in library.ids {
      let details = try #require(await session.details(for: id))
      #expect(CategoryJournalTests.folder(URL(filePath: details.snapshot.savePath)) == CategoryJournalTests.folder(drive))
      #expect(details.contentURL?.lastPathComponent == library.names[id])
      #expect(details.snapshot.isComplete && details.snapshot.errorMessage == nil)
    }
    let hidden = try files.subpathsOfDirectory(atPath: workspace.root.path).filter { $0.contains(".swirl-moving-") }
    #expect(hidden.isEmpty, "no copy under a hidden name is left")
    let notes = try await session.database.value(for: TorrentSession.relocationsKey)
    #expect(try notes.map { try JSONDecoder().decode([String: Relocation].self, from: $0).isEmpty } ?? true, "no note of a move is left")
  }
}
