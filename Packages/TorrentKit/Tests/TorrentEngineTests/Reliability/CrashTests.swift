import Foundation
import Synchronization
import Testing
@testable import TorrentEngine

/// A seeder in a folder of its own, and the side that's tested in another: what a crash puts aside and brings back is only
/// that side's library and files, while the seeder carries on.
struct CrashScene {
  let seedSide = LoopbackTransferTests.Workspace()
  let side = LoopbackTransferTests.Workspace()
  let content: URL
  let torrent: Data
  let info: TorrentInfo
  let seeder: TorrentSession
  let id: TorrentID

  init() async throws {
    content = try seedSide.makeContent()
    var options = TorrentCreator.Options()
    options.format = .hybrid
    options.pieceLength = 32 * 1024
    torrent = try TorrentCreator().create(from: content, options: options)
    info = try Metainfo(data: torrent).info
    seeder = seedSide.session("seed", directory: seedSide.seedDirectory, encryption: .prefer)
    await seeder.start()
    do {
      id = try await seeder.add(torrentFile: torrent)
      try await LoopbackTransferTests.waitForCompletion(seeder, id: id)
    } catch {
      await seeder.shutdown()
      seedSide.cleanup()
      side.cleanup()
      throw error
    }
  }

  func receiver(cloud: CrashCloud? = nil) async -> TorrentSession {
    let session = side.session("leech", directory: side.leechDirectory, encryption: .prefer)
    if let cloud {
      session.setDestinations { name in
        guard name == "my cloud" else { return .unavailable(message: "The connection was removed.") }
        return .ready(cloud) { _ in true }
      }
    }
    await session.start()
    return session
  }

  func connect(_ session: TorrentSession) async {
    await session.addPeer(id, address: PeerAddress(host: "127.0.0.1", port: await seeder.listeningPort))
  }

  var album: URL { side.leechDirectory.appending(path: "Holiday Album") }

  /// What the library has of the transfer now, read without a session.
  func stored() async throws -> StoredTorrent? {
    let database = ResumeDatabase(url: side.root.appending(path: "leech.sqlite"))
    let all = try await database.loadAll()
    await database.close()
    return all.first { $0.id == id }
  }

  /// The bytes of the pieces it confirmed.
  func confirmedBytes(_ stored: StoredTorrent?) -> Int64 {
    guard let data = stored?.resume.have, let have = Bitfield(bytes: data, count: info.pieceCount) else { return 0 }
    return (0..<info.pieceCount).reduce(Int64(0)) { $0 + (have[$1] ? Int64(info.pieceSize($1)) : 0) }
  }

  var size: Int64 { (0..<info.pieceCount).reduce(Int64(0)) { $0 + Int64(info.pieceSize($1)) } }

  func finish() async {
    await seeder.shutdown()
    seedSide.cleanup()
    side.cleanup()
  }
}

/// A cloud service as the real ones behave when an app crashes: an upload that was begun goes on from a checkpoint that
/// names it, more parts than the checkpoint says are simply sent again, and once a file is complete its upload is gone, so
/// a checkpoint for it from before is refused and the file starts again.
final class CrashCloud: TorrentDestination {
  struct Upload {
    var token: String
    var data = Data()
  }

  struct State {
    var files: [String: Data] = [:]
    var uploads: [String: Upload] = [:]
    /// How often each file was completed.
    var completions: [String: Int] = [:]
  }

  static let part = 50_000
  let state = Mutex(State())

  func open(_ path: [String], size: Int64, resuming checkpoint: Data?) async throws -> any TorrentFileSink {
    let name = path.joined(separator: "/")
    if let checkpoint, let text = String(data: checkpoint, encoding: .utf8) {
      let parts = text.split(separator: ":")
      if parts.count == 2, let offset = Int(parts[1]) {
        let token = String(parts[0])
        let isKnown = state.withLock { state -> Bool in
          guard var upload = state.uploads[name], upload.token == token, upload.data.count >= offset else { return false }
          upload.data = Data(upload.data.prefix(offset))
          state.uploads[name] = upload
          return true
        }
        return Sink(self, name, size, start: Int64(offset), token: token, isGone: !isKnown)
      }
    }
    let token = UUID().uuidString
    state.withLock { $0.uploads[name] = Upload(token: token) }
    return Sink(self, name, size, start: 0, token: token, isGone: false)
  }

  func delete(_ path: [String], size: Int64, place: String?) async throws {
    _ = state.withLock { $0.files.removeValue(forKey: path.joined(separator: "/")) }
  }

  private final class Sink: TorrentFileSink {
    var place: String { name }
    let start: Int64
    private let owner: CrashCloud
    private let name: String
    private let size: Int64
    private let token: String
    private let gone: Mutex<Bool>

    init(_ owner: CrashCloud, _ name: String, _ size: Int64, start: Int64, token: String, isGone: Bool) {
      self.owner = owner
      self.name = name
      self.size = size
      self.start = start
      self.token = token
      gone = Mutex(isGone)
    }

    func write(_ data: Data) async throws {
      if gone.withLock({ $0 }) { throw UnfinishedFileIsGone(CocoaError(.fileNoSuchFile)) }
      let isKnown = owner.state.withLock { state -> Bool in
        guard var upload = state.uploads[name], upload.token == token else { return false }
        upload.data += data
        state.uploads[name] = upload
        return true
      }
      if !isKnown { throw UnfinishedFileIsGone(CocoaError(.fileNoSuchFile)) }
    }

    func finish() async throws {
      try owner.state.withLock { state in
        guard let upload = state.uploads[name], upload.token == token else { throw UnfinishedFileIsGone(CocoaError(.fileNoSuchFile)) }
        state.uploads[name] = nil
        state.files[name] = upload.data
        state.completions[name, default: 0] += 1
      }
    }

    func cancel() async {
      owner.state.withLock { state in
        if state.uploads[name]?.token == token { state.uploads[name] = nil }
      }
    }

    func checkpoint() async -> Data? {
      let arrived = owner.state.withLock { state in state.uploads[name].flatMap { $0.token == token ? $0.data.count : nil } ?? 0 }
      let whole = arrived / CrashCloud.part * CrashCloud.part
      return whole == 0 ? nil : Data("\(token):\(whole)".utf8)
    }
  }
}

/// Crashes on purpose at every important step of writing, moving, uploading and saving: the engine stops as if the
/// app died there, what the disk had at that moment is all that the next start gets, and then nothing confirmed is lost,
/// nothing is counted twice, and every move is finished or undone.
@Suite("Crashes on purpose", .serialized, .timeLimit(.minutes(3)))
struct CrashTests {
  /// Every step that's tested here, so that a new one can't be added without a test.
  @Test func everyPointHasATest() {
    let tested: Set<CrashPoint> = Set(Self.downloading.map { $0.0 } + Self.moving.map { $0.0 } + Self.uploading.map { $0.0 } + [.transferRemoved])
    #expect(tested == Set(CrashPoint.allCases))
  }

  static let downloading: [(CrashPoint, Int)] = [(.blocksWritten, 10), (.dataSynced, 2), (.progressRecorded, 2), (.transferAdded, 1)]

  /// A download that crashes, and goes on from what the disk had.
  @Test(arguments: CrashTests.downloading)
  func aDownloadLosesNothingThatWasConfirmed(_ point: CrashPoint, _ hit: Int) async throws {
    let scene = try await CrashScene()
    defer { Task { await scene.finish() } }
    let crash = CrashPoints.arm(point, under: scene.side.root, hit: hit)
    defer { crash.disarm() }
    let first = await scene.receiver()
    defer { Task { await first.shutdown() } }
    let id = try await first.add(torrentFile: scene.torrent)
    // Slowly, so that it crashes halfway, whatever the speed of the machine.
    await first.setLimits(id, download: 100_000, upload: nil)
    await scene.connect(first)
    #expect(await crash.waitUntilFired(), "\(point.rawValue) was never reached")
    #expect(crash.problem == nil)
    await first.shutdown()
    try crash.restore()

    let confirmed = try await scene.stored()
    #expect(confirmed != nil, "the transfer was in the library before the crash")
    let second = await scene.receiver()
    defer { Task { await second.shutdown() } }
    await scene.connect(second)
    try await LoopbackTransferTests.waitForCompletion(second, id: id)
    try LoopbackTransferTests.assertIdentical(scene.content, scene.album)
    let snapshot = try #require(await second.details(for: id)?.snapshot)
    // Only what wasn't confirmed came again, with a few blocks that two peers sent at the end.
    let slack = Int64(4 * 32 * 1024)
    let fetched = snapshot.downloadedTotal - (confirmed?.resume.downloadedTotal ?? 0)
    #expect(fetched <= scene.size - scene.confirmedBytes(confirmed) + slack)
    // And what's counted as downloaded is the torrent once, not what came before the crash on top of it.
    #expect(snapshot.downloadedTotal <= scene.size + slack)
    await second.shutdown()
    let final = try #require(try await scene.stored())
    #expect(scene.confirmedBytes(final) == scene.size)
    #expect(final.resume.cleanlyStopped == true)
    await scene.finish()
  }

  /// A transfer that was removed is gone after the crash, and the library still opens.
  @Test func aRemovalIsDoneOrNotStarted() async throws {
    let scene = try await CrashScene()
    defer { Task { await scene.finish() } }
    let crash = CrashPoints.arm(.transferRemoved, under: scene.side.root)
    defer { crash.disarm() }
    let first = await scene.receiver()
    defer { Task { await first.shutdown() } }
    let id = try await first.add(torrentFile: scene.torrent)
    await scene.connect(first)
    try await LoopbackTransferTests.waitForCompletion(first, id: id)
    await first.remove([id], deleteData: true)
    #expect(await crash.waitUntilFired())
    await first.shutdown()
    try crash.restore()
    #expect(try await scene.stored() == nil)
    let second = await scene.receiver()
    defer { Task { await second.shutdown() } }
    #expect(await second.details(for: id) == nil)
    // What wasn't deleted yet is only files: nothing in the library points to them, and adding it again finds them.
    let again = try await second.add(torrentFile: scene.torrent)
    try await LoopbackTransferTests.waitForCompletion(second, id: again)
    #expect(try #require(await second.details(for: again)).snapshot.downloadedTotal == 0)
    await second.shutdown()
    await scene.finish()
  }

  static let moving: [(CrashPoint, Bool)] = [
    (.moveNoted, false), (.moveNoted, true), (.moveCopied, true), (.moveNamed, true), (.moveOriginalRemoved, true), (.moveRecorded, true),
    (.moveRecorded, false),
  ]

  /// A move that crashes is finished or undone at the next start, before anything runs: the files are in one place, whole,
  /// the library knows which, and nothing of the move is left.
  @Test(arguments: CrashTests.moving)
  func aMoveIsFinishedOrUndone(_ point: CrashPoint, _ betweenDisks: Bool) async throws {
    let side = LoopbackTransferTests.Workspace()
    defer { side.cleanup() }
    let content = try side.makeContent()
    var options = TorrentCreator.Options()
    options.pieceLength = 32 * 1024
    let torrent = try TorrentCreator().create(from: content, options: options)
    let album = side.leechDirectory.appending(path: "Holiday Album")
    try FileManager.default.createDirectory(at: side.leechDirectory, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: content, to: album)
    let first = side.session("leech", directory: side.leechDirectory, encryption: .prefer)
    defer { Task { await first.shutdown() } }
    await first.start()
    let id = try await first.add(torrentFile: torrent)
    try await LoopbackTransferTests.waitForCompletion(first, id: id)

    let crash = CrashPoints.arm(point, under: side.root, actsAsOtherDisk: betweenDisks)
    defer { crash.disarm() }
    let target = side.root.appending(path: "Finished", directoryHint: .isDirectory)
    try await first.relocate(id, to: target)
    #expect(await crash.waitUntilFired(), "\(point.rawValue) was never reached")
    #expect(crash.problem == nil)
    await first.shutdown()
    try crash.restore()

    let second = side.session("leech", directory: side.leechDirectory, encryption: .prefer)
    defer { Task { await second.shutdown() } }
    await second.start()
    let moved = target.appending(path: "Holiday Album")
    let isMoved = FileManager.default.fileExists(atPath: moved.path), isThere = FileManager.default.fileExists(atPath: album.path)
    #expect(isMoved != isThere, "the files are in exactly one place")
    #expect(isMoved == [CrashPoint.moveNamed, .moveOriginalRemoved, .moveRecorded].contains(point))
    try LoopbackTransferTests.assertIdentical(content, isMoved ? moved : album)
    let hidden = (try FileManager.default.subpathsOfDirectory(atPath: side.root.path)).filter { $0.contains(".swirl-moving-") }
    #expect(hidden.isEmpty, "no copy under a hidden name is left")
    try await LoopbackTransferTests.waitForCompletion(second, id: id)
    let snapshot = try #require(await second.details(for: id)?.snapshot)
    func tidy(_ path: String) -> String { URL(filePath: path).standardizedFileURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
    #expect(tidy(snapshot.savePath) == tidy((isMoved ? target : side.leechDirectory).path))
    #expect(snapshot.downloadedTotal == 0)
    let notes = try await second.database.value(for: TorrentSession.relocationsKey)
    #expect(try notes.map { try JSONDecoder().decode([String: Relocation].self, from: $0).isEmpty } ?? true, "the note of the move is gone")
    await second.shutdown()
  }

  static let uploading: [(CrashPoint, Int)] = [(.uploadSent, 2), (.uploadRecorded, 2)]

  /// A download straight to the cloud that crashes: every file arrives there once, whole, and nothing is left half-sent.
  @Test(arguments: CrashTests.uploading)
  func anUploadArrivesWholeAndOnce(_ point: CrashPoint, _ hit: Int) async throws {
    let scene = try await CrashScene()
    defer { Task { await scene.finish() } }
    let cloud = CrashCloud()
    let crash = CrashPoints.arm(point, under: scene.side.root, hit: hit)
    defer { crash.disarm() }
    var options = AddTorrentOptions()
    options.destination = "my cloud"
    let first = await scene.receiver(cloud: cloud)
    defer { Task { await first.shutdown() } }
    let id = try await first.add(torrentFile: scene.torrent, options: options)
    await first.setLimits(id, download: 100_000, upload: nil)
    await scene.connect(first)
    #expect(await crash.waitUntilFired(), "\(point.rawValue) was never reached")
    #expect(crash.problem == nil)
    await first.shutdown()
    try crash.restore()

    let second = await scene.receiver(cloud: cloud)
    defer { Task { await second.shutdown() } }
    await scene.connect(second)
    let names = ["photos/a.raw", "photos/b.raw", "notes.txt", "empty.txt"].map { "Holiday Album/" + $0 }
    _ = try await DestinationTests.wait(second, id) { snapshot in
      snapshot.progress >= 1 && cloud.state.withLock { state in names.allSatisfy { state.files[$0] != nil } && state.uploads.isEmpty }
    }
    let files = cloud.state.withLock { $0.files }
    #expect(Set(files.keys) == Set(names))
    for name in names {
      let original = try Data(contentsOf: scene.content.appending(path: String(name.dropFirst("Holiday Album/".count))))
      #expect(files[name] == original, "\(name) differs")
    }
    #expect(cloud.state.withLock { $0.uploads.isEmpty }, "nothing is left half-sent")
    // Nothing of it was saved on this device.
    #expect((try? FileManager.default.subpathsOfDirectory(atPath: scene.side.leechDirectory.path)) ?? [] == [])
    await second.shutdown()
    await scene.finish()
  }
}
