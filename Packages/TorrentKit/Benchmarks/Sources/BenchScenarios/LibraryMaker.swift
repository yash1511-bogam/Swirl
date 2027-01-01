import BenchKit
import BenchSwarm
import Foundation
import TorrentEngine

/// Makes the libraries that some scenarios open, with the engine itself, so that they're exactly what the apps would have.
/// Runs in a process of its own: what making them costs mustn't count for the run that opens them.
enum LibraryMaker {
  static func make(_ kind: LibraryKind, plan: SubjectPlan, configuration: SessionConfiguration, workspace: Workspace) async throws {
    var configuration = configuration
    // Everything checks at once, and nothing waits in the queue.
    configuration.maxActiveSeeds = 100_000
    configuration.maxActiveTorrents = 100_000
    configuration.maxActiveDownloads = 100_000
    let session = TorrentSession(configuration: configuration, databaseURL: URL(filePath: plan.database))
    await session.start()
    let store = FixtureStore(workspace: workspace)
    let downloads = URL(filePath: plan.downloads)
    var count = 0
    switch kind {
    case .idleSeeds(let seeds):
      for index in 0..<seeds {
        let spec = Catalog.idleSeed(index)
        try Workspace.makeSparseFile(at: downloads.appending(path: spec.torrentName), length: spec.totalSize)
        var options = AddTorrentOptions()
        options.saveDirectory = downloads
        try await session.add(torrentFile: try await FixtureBuilder.torrent(for: spec), options: options)
      }
      count = seeds
      try await complete(session, count: seeds, timeout: plan.timeout)
    case .seed(let spec):
      var options = AddTorrentOptions()
      options.saveDirectory = try store.materialized(spec)
      try await session.add(torrentFile: try Data(contentsOf: try await store.torrent(spec)), options: options)
      count = 1
      try await complete(session, count: 1, timeout: plan.timeout)
    case .check(let spec):
      // Trusted without a check, and paused, so that the run that opens it does the check and nothing else.
      var options = AddTorrentOptions()
      options.saveDirectory = try store.materialized(spec)
      options.skipHashCheck = true
      options.startPaused = true
      try await session.add(torrentFile: try Data(contentsOf: try await store.torrent(spec)), options: options)
      count = 1
    case .transfers(let transfers):
      var generator = SeededGenerator(seed: 5_000)
      for index in 0..<transfers {
        var options = AddTorrentOptions()
        options.saveDirectory = downloads
        options.startPaused = true
        options.labels = index % 5 == 0 ? ["Linux"] : index % 7 == 0 ? ["Video", "Films"] : []
        options.priority = [TransferPriority.normal, .normal, .high, .low][index % 4]
        try await session.add(torrentFile: transfer(index, using: &generator), options: options)
      }
      count = transfers
      _ = try await SubjectProcess.library(session, expected: transfers, timeout: plan.timeout)
    }
    await session.shutdown()
    SubjectProcess.mark("prepared", ["torrents": Double(count)])
  }

  /// Waits until every transfer was checked and has all of its data.
  private static func complete(_ session: TorrentSession, count: Int, timeout: Double) async throws {
    let updates = await session.updates()
    let done = await withTaskGroup(of: Bool.self) { group in
      group.addTask {
        for await update in updates where update.torrents.count >= count && update.torrents.allSatisfy({ $0.progress >= 1 && $0.activity != .checking }) {
          return true
        }
        return false
      }
      group.addTask {
        try? await Task.sleep(for: .seconds(timeout))
        return false
      }
      let first = await group.next() ?? false
      group.cancelAll()
      return first
    }
    guard done else { throw SubjectProcess.Failure("The library's data didn't check out within \(Int(timeout)) seconds") }
  }

  /// A torrent as people have them: from a hundred megabytes to forty gigabytes, a quarter of them with many files. Its hashes
  /// are made up, because nothing of it is ever downloaded.
  static func transfer(_ index: Int, using generator: inout SeededGenerator) -> Data {
    let size = Int64(exp(log(1e8) + Double.random(in: 0..<1, using: &generator) * (log(4e10) - log(1e8))))
    let pieceLength = TorrentCreator.recommendedPieceLength(totalSize: size)
    let pieceCount = Int((size + Int64(pieceLength) - 1) / Int64(pieceLength))
    var pieces = Data(capacity: pieceCount * 20)
    for _ in 0..<((pieceCount * 20 + 7) / 8) { withUnsafeBytes(of: generator.next()) { pieces.append(contentsOf: $0) } }
    let name = String(format: "Library transfer %05ld", index + 1)
    var info: [Data: BencodeValue] = [
      Data("name".utf8): .string(name), Data("piece length".utf8): .int(pieceLength), Data("pieces".utf8): .bytes(pieces.prefix(pieceCount * 20)),
    ]
    if index % 4 == 3 {
      let fileCount = Int.random(in: 2...60, using: &generator)
      var left = size
      var files: [BencodeValue] = []
      for file in 0..<fileCount {
        let length = file == fileCount - 1 ? left : Int64(Double(left) * Double.random(in: 0.05...0.6, using: &generator))
        left -= length
        files.append(["length": .integer(length), "path": .list([.string(String(format: "Part %02ld", file + 1)), .string(String(format: "File %03ld.bin", file + 1))])])
      }
      info[Data("files".utf8)] = .list(files)
    } else {
      info[Data("length".utf8)] = .integer(size)
    }
    return Bencode.encode(.dictionary([Data("info".utf8): .dictionary(info), Data("created by".utf8): .string(FixtureBuilder.createdBy)]))
  }
}
