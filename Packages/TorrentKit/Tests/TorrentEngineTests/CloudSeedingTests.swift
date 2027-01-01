import Foundation
import Synchronization
import Testing
@testable import TorrentEngine

/// Sharing what goes to the cloud: another client downloads a whole torrent from a Swirl whose files are only at a
/// destination, what changed there is withdrawn, and a player reads across where the device's part ends and the service's
/// begins.
@Suite("Seeding from the cloud", .serialized, .timeLimit(.minutes(3)))
struct CloudSeedingTests {
  /// A cloud folder that keeps files in memory, gives them back, and counts what's read from it. Writes to `held` wait
  /// until it's let go, so a test knows where the upload is however fast the Mac is. Each file has a version that every
  /// change of it counts up, which reads say as most services do, unless `statesVersions` is off, as for FTP and SFTP.
  final class Shelf: ReadableTorrentDestination {
    struct State {
      var files: [String: Data] = [:]
      var versions: [String: Int] = [:]
      var statesVersions = true
      var unfinished: [String: Data] = [:]
      var read: Int64 = 0
      var held: String?
    }

    let state = Mutex(State())
    var readingAccount: String { "shelf" }
    var read: Int64 { state.withLock { $0.read } }

    func put(_ name: String, _ data: Data) {
      state.withLock { s in
        s.files[name] = data
        s.versions[name, default: 0] += 1
      }
    }

    func open(_ path: [String], size: Int64, resuming checkpoint: Data?) async throws -> any TorrentFileSink {
      Sink(self, path.joined(separator: "/"))
    }

    func delete(_ path: [String], size: Int64, place: String?) async throws {
      state.withLock { _ = $0.files.removeValue(forKey: place ?? path.joined(separator: "/")) }
    }

    func look(at path: [String], place: String?) async throws -> DestinationFile? {
      let name = place ?? path.joined(separator: "/")
      return state.withLock { $0.files[name] }.map { DestinationFile(place: name, size: Int64($0.count)) }
    }

    func read(_ file: DestinationFile, range: Range<Int64>) async throws -> DestinationBytes {
      try state.withLock { s in
        guard let data = s.files[file.place], range.lowerBound >= 0, range.upperBound <= Int64(data.count) else { throw CocoaError(.fileNoSuchFile) }
        s.read += Int64(range.count)
        let version = s.statesVersions ? DestinationVersion(tag: "\(s.versions[file.place] ?? 0)", size: Int64(data.count)) : nil
        return DestinationBytes(data: data.subdata(in: Int(range.lowerBound)..<Int(range.upperBound)), version: version)
      }
    }

    private final class Sink: TorrentFileSink {
      let start: Int64 = 0
      var place: String { name }
      private let owner: Shelf
      private let name: String

      init(_ owner: Shelf, _ name: String) {
        self.owner = owner
        self.name = name
      }

      func write(_ data: Data) async throws {
        while owner.state.withLock({ $0.held == name }) { try await Task.sleep(for: .milliseconds(10)) }
        let isTaken = owner.state.withLock { state in
          guard !Task.isCancelled else { return false }
          state.unfinished[name, default: Data()] += data
          return true
        }
        guard isTaken else { throw CancellationError() }
      }

      func finish() async throws {
        owner.state.withLock { s in
          s.files[name] = s.unfinished.removeValue(forKey: name) ?? Data()
          s.versions[name, default: 0] += 1
        }
      }

      func cancel() async { _ = owner.state.withLock { $0.unfinished.removeValue(forKey: name) } }
      func checkpoint() async -> Data? { nil }
    }
  }

  struct Setup {
    let workspace = LoopbackTransferTests.Workspace()
    let content: URL
    let torrent: Data
    let info: TorrentInfo
    let id: TorrentID

    init(format: TorrentCreator.Format) throws {
      content = try workspace.makeContent()
      var options = TorrentCreator.Options()
      options.format = format
      options.pieceLength = 32 * 1024
      torrent = try TorrentCreator().create(from: content, options: options)
      info = try Metainfo(data: torrent).info
      id = info.infoHashes.id
    }

    /// A Swirl whose files go to the shelf, seeding from there if `seeds`.
    func cloud(_ shelf: Shelf, seeds: Bool) async -> TorrentSession {
      var configuration = SessionConfiguration(downloadDirectory: workspace.root.appending(path: "cloud"))
      configuration.listenPort = UInt16.random(in: 40000...60000)
      configuration.dhtEnabled = false
      configuration.lpdEnabled = false
      configuration.cloudSeeding = CloudSeedingSettings(isOn: seeds)
      let session = TorrentSession(configuration: configuration, databaseURL: workspace.root.appending(path: "cloud.sqlite"))
      session.setDestinations { name in
        guard name == "my cloud" else { return .unavailable(message: "Removed.") }
        return .ready(shelf) { _ in true }
      }
      await session.start()
      return session
    }

    /// The files at the shelf already, where the torrent would put them.
    func fill(_ shelf: Shelf) throws {
      for file in info.files where !file.isPadding {
        shelf.put(([info.name] + file.path).joined(separator: "/"), try Data(contentsOf: content.appending(path: file.path.joined(separator: "/"))))
      }
    }

    func index(of path: String) throws -> Int { try #require(info.files.first { $0.relativePath == path }).index }

    func bytes(of path: String) throws -> Data { try Data(contentsOf: content.appending(path: path)) }
  }

  static func toCloud(usingFilesThere: Bool) -> AddTorrentOptions {
    var options = AddTorrentOptions()
    options.destination = "my cloud"
    options.usesFilesThere = usingFilesThere
    return options
  }

  /// Reads a stretch of a file the way a player does, a piece at a time, until all of it is there.
  static func play(_ controller: TorrentController, file: Int, from offset: Int64, length: Int) async throws -> Data {
    var result = Data()
    for _ in 0..<600 where result.count < length {
      let at = offset + Int64(result.count), wanted = length - result.count
      if await controller.canPlay(file: file, offset: at, length: Int64(wanted)),
        let part = await controller.cloudFileBytes(file: file, offset: at, length: wanted), !part.isEmpty
      {
        result += part
      } else {
        await controller.focusStreaming(file: file, offset: at)
        try await Task.sleep(for: .milliseconds(50))
      }
    }
    return result
  }

  @Test(arguments: [TorrentCreator.Format.v1, .v2, .hybrid])
  func anotherClientGetsEverythingFromTheCloud(_ format: TorrentCreator.Format) async throws {
    let setup = try Setup(format: format), shelf = Shelf()
    defer { setup.workspace.cleanup() }
    try setup.fill(shelf)
    let cloud = await setup.cloud(shelf, seeds: true)
    defer { Task { await cloud.shutdown() } }
    // The files are checked there and taken, and nothing is downloaded or sent.
    _ = try await cloud.add(torrentFile: setup.torrent, options: Self.toCloud(usingFilesThere: true))
    let seeding = try await DestinationTests.wait(cloud, setup.id) {
      $0.activity == .seeding && $0.cloudSeeding?.offered == setup.info.pieceCount
    }
    #expect(seeding.downloadedTotal == 0 && seeding.cloudSeeding?.isOn == true)
    let checked = shelf.read
    #expect(checked >= setup.info.totalSize)

    let leech = setup.workspace.session("leech", directory: setup.workspace.leechDirectory, encryption: .prefer)
    defer { Task { await leech.shutdown() } }
    await leech.start()
    _ = try await leech.add(torrentFile: setup.torrent)
    await leech.addPeer(setup.id, address: PeerAddress(host: "127.0.0.1", port: await cloud.listeningPort))
    try await LoopbackTransferTests.waitForCompletion(leech, id: setup.id)
    try LoopbackTransferTests.assertIdentical(setup.content, setup.workspace.leechDirectory.appending(path: setup.info.name))

    let uploaded = try #require(await cloud.details(for: setup.id)?.snapshot.uploadedTotal)
    let readForPeers = shelf.read - checked
    #expect(uploaded >= setup.info.totalSize)
    // What the service was asked for is hardly more than what went to the other client.
    #expect(Double(readForPeers) < 1.3 * Double(uploaded), "read \(readForPeers) for \(uploaded) uploaded")
    #expect(await cloud.details(for: setup.id)?.snapshot.cloudSeeding?.readThisMonth ?? 0 >= readForPeers)
    await leech.shutdown()
    await cloud.shutdown()
  }

  @Test func aFileThatChangedThereIsWithdrawn() async throws {
    let setup = try Setup(format: .hybrid), shelf = Shelf()
    defer { setup.workspace.cleanup() }
    try setup.fill(shelf)
    let cloud = await setup.cloud(shelf, seeds: true)
    defer { Task { await cloud.shutdown() } }
    _ = try await cloud.add(torrentFile: setup.torrent, options: Self.toCloud(usingFilesThere: true))
    _ = try await DestinationTests.wait(cloud, setup.id) { $0.activity == .seeding && $0.cloudSeeding?.offered == setup.info.pieceCount }
    // One byte changes at the service, as when someone edits the file there. Its size stays the same.
    var notes = try setup.bytes(of: "notes.txt")
    notes[100] ^= 0xFF
    shelf.put("\(setup.info.name)/notes.txt", notes)

    let leech = setup.workspace.session("leech", directory: setup.workspace.leechDirectory, encryption: .prefer)
    defer { Task { await leech.shutdown() } }
    await leech.start()
    _ = try await leech.add(torrentFile: setup.torrent)
    await leech.addPeer(setup.id, address: PeerAddress(host: "127.0.0.1", port: await cloud.listeningPort))
    let notesPieces = try #require(StorageLayout(info: setup.info).pieceRange(ofFile: try setup.index(of: "notes.txt")))
    // Noticed at its first piece that was read for the other client, and only its own pieces aren't offered anymore.
    let changed = try await DestinationTests.wait(cloud, setup.id) {
      $0.cloudSeeding?.changedFiles == 1 && $0.cloudSeeding?.offered == setup.info.pieceCount - notesPieces.count
    }
    #expect(changed.cloudSeeding?.notice != nil)
    // The other client heard that those pieces are gone (BEP 54), and was never sent anything wrong.
    for _ in 0..<200 {
      if let peer = await leech.details(for: setup.id)?.peers.first, peer.progress < 1 { break }
      try await Task.sleep(for: .milliseconds(50))
    }
    let details = try #require(await leech.details(for: setup.id))
    #expect(details.hashFailures == 0)
    #expect((details.peers.first?.progress ?? 0) < 1)
    #expect(details.files.first { $0.name == "notes.txt" }?.progress ?? 1 < 1)
    // The transfer says which file it was.
    let events = try #require(await cloud.details(for: setup.id)?.events.map(\.message))
    #expect(events.contains { $0.contains("notes.txt") })
    await leech.shutdown()
    await cloud.shutdown()
  }

  @Test func aPlayerReadsAcrossTheDeviceAndTheService() async throws {
    let setup = try Setup(format: .hybrid), shelf = Shelf()
    defer { setup.workspace.cleanup() }
    let seeder = setup.workspace.session("seed", directory: setup.workspace.seedDirectory, encryption: .prefer)
    defer { Task { await seeder.shutdown() } }
    await seeder.start()
    _ = try await seeder.add(torrentFile: setup.torrent)
    try await LoopbackTransferTests.waitForCompletion(seeder, id: setup.id)
    // The upload stops at b.raw, so its pieces wait on this device while a.raw is complete at the service.
    let a = try setup.index(of: "photos/a.raw"), b = try setup.index(of: "photos/b.raw")
    shelf.state.withLock { $0.held = "\(setup.info.name)/photos/b.raw" }
    let cloud = await setup.cloud(shelf, seeds: false)
    defer { Task { await cloud.shutdown() } }
    _ = try await cloud.add(torrentFile: setup.torrent, options: Self.toCloud(usingFilesThere: false))
    await cloud.addPeer(setup.id, address: PeerAddress(host: "127.0.0.1", port: await seeder.listeningPort))
    for _ in 0..<600 where shelf.state.withLock({ $0.files["\(setup.info.name)/photos/a.raw"] == nil }) { try await Task.sleep(for: .milliseconds(50)) }
    let controller = try #require(await cloud.controllers[setup.id])
    let aSize = Int(setup.info.files[a].length)

    // The end of a.raw comes from the service, which has all of it.
    let before = shelf.read
    let end = try await Self.play(controller, file: a, from: Int64(aSize - 100_000), length: 100_000)
    #expect(end == (try setup.bytes(of: "photos/a.raw")).suffix(100_000))
    #expect(shelf.read > before)

    // b.raw comes from this device: its first piece is with the service's writer, the ones after it wait here.
    let after = shelf.read
    let start = Int(setup.info.pieceLength), length = 64 * 1024
    let middle = try await Self.play(controller, file: b, from: Int64(start), length: length)
    #expect(middle == (try setup.bytes(of: "photos/b.raw")).subdata(in: start..<start + length))
    #expect(shelf.read == after)

    // Once b.raw has arrived, the same bytes come from the service, and they're the same.
    shelf.state.withLock { $0.held = nil }
    _ = try await DestinationTests.wait(cloud, setup.id) { $0.isComplete }
    let again = try await Self.play(controller, file: b, from: Int64(start), length: length)
    #expect(again == middle)
    #expect(shelf.read > after)
    await cloud.shutdown()
    await seeder.shutdown()
  }

  /// The files a reader said changed, true for those that are gone.
  final class Heard: Sendable {
    let changed = Mutex<[Int: Bool]>([:])
  }

  /// A reader of one file at the shelf, whose pieces count as too large to hold, so that each is proven before anything of it
  /// is sent and read again in parts after that, as pieces over 16 MB are.
  static func largePieces(_ setup: Setup, _ shelf: Shelf, file: Int, heard: Heard) async -> CloudReadStorage {
    let reader = CloudReadStorage(
      info: setup.info, torrent: setup.id, destination: shelf, ledger: CloudReadLedger(), memory: nil, limit: nil, largestWhole: 16 << 10
    ) { event in
      guard case .changed(let files) = event else { return }
      heard.changed.withLock { $0.merge(files) { $1 } }
    }
    let place: String? = ([setup.info.name] + setup.info.files[file].path).joined(separator: "/")
    await reader.update(arrived: [file: place], stream: nil, limit: nil, seeds: true, changed: [:])
    return reader
  }

  /// A file that's replaced at the service by another of the same size after a piece of it was proven: what's read of that
  /// piece later isn't sent, because the service says another version, or where it says none, because the block isn't the
  /// one that was proven. Nothing more is read for that than what peers asked for.
  @Test(arguments: [true, false])
  func aReplacedFileIsNoticedBeforeAnythingOfItIsSent(_ statesVersions: Bool) async throws {
    let setup = try Setup(format: .hybrid), shelf = Shelf(), heard = Heard()
    defer { setup.workspace.cleanup() }
    try setup.fill(shelf)
    shelf.state.withLock { $0.statesVersions = statesVersions }
    let a = try setup.index(of: "photos/a.raw")
    let reader = await Self.largePieces(setup, shelf, file: a, heard: heard)
    defer { Task { await reader.close() } }
    let layout = StorageLayout(info: setup.info)
    // The second piece of a.raw, all of whose bytes are in it.
    let piece = try #require(layout.pieceRange(ofFile: a)).lowerBound + 1
    let pieceLength = Int(setup.info.pieceLength), block = 16 << 10
    let start = Int(Int64(piece) * Int64(pieceLength) - layout.files[a].offset)
    let original = try setup.bytes(of: "photos/a.raw")

    let first = try #require(await reader.bytes(of: piece, offset: 0, length: block))
    #expect(first == original.subdata(in: start..<start + block))
    let second = try #require(await reader.bytes(of: piece, offset: block, length: block))
    #expect(second == original.subdata(in: start + block..<start + 2 * block))
    // The piece was read once to prove it, and then what was asked for.
    #expect(shelf.read == Int64(pieceLength + 2 * block))

    var replaced = original
    for index in start + block..<start + 2 * block { replaced[index] ^= 0xFF }
    shelf.put("\(setup.info.name)/photos/a.raw", replaced)
    #expect(await reader.bytes(of: piece, offset: block, length: block) == nil)
    #expect(heard.changed.withLock { $0 } == [a: false])
    // None of the file is read or offered anymore.
    #expect(await reader.isUsable(file: a) == false)
    #expect(await reader.readable()[piece] == false)
    #expect(await reader.bytes(of: piece, offset: 0, length: block) == nil)
    #expect(shelf.read == Int64(pieceLength + 3 * block))
    await reader.close()
  }

  /// A service that says a file has another version, while its bytes are those of the torrent, as after it was uploaded
  /// again: the file counts as changed until it's checked, as its version is all a later read can be compared with.
  @Test func anotherVersionOfAProvenFileStopsItsPieces() async throws {
    let setup = try Setup(format: .hybrid), shelf = Shelf(), heard = Heard()
    defer { setup.workspace.cleanup() }
    try setup.fill(shelf)
    let a = try setup.index(of: "photos/a.raw")
    let reader = await Self.largePieces(setup, shelf, file: a, heard: heard)
    defer { Task { await reader.close() } }
    let piece = try #require(StorageLayout(info: setup.info).pieceRange(ofFile: a)).lowerBound
    #expect(await reader.bytes(of: piece, offset: 0, length: 16 << 10) != nil)
    shelf.put("\(setup.info.name)/photos/a.raw", try setup.bytes(of: "photos/a.raw"))
    #expect(await reader.bytes(of: piece, offset: 16 << 10, length: 16 << 10) == nil)
    #expect(heard.changed.withLock { $0 } == [a: false])
    await reader.close()
  }
}
