import Foundation
import Synchronization
import Testing
@testable import TorrentEngine

/// Downloading and uploading to the cloud, separated: the download's pace, retrying a service that's down, the buffer
/// on this device, continuing after a restart, and more than one place for the files. Time and rates are simulated where
/// they matter, so nothing depends on the speed of the machine.
@Suite("Cloud transfers", .serialized, .timeLimit(.minutes(2)))
struct CloudTransferTests {
  typealias Destination = DestinationTests.Destination
  typealias Problem = DestinationTests.Problem

  /// One file of known bytes as a v1 torrent with pieces of 32 KiB.
  struct Content: Sendable {
    let info: TorrentInfo
    let bytes: Data

    init(size: Int) throws {
      var bytes = Data(count: size)
      bytes.withUnsafeMutableBytes { raw in
        for index in 0..<size { raw[index] = UInt8(truncatingIfNeeded: (index &* 2_654_435_761) >> 13) }
      }
      self.bytes = bytes
      let folder = URL.temporaryDirectory.appending(path: "CloudTransferTests-\(UUID().uuidString)", directoryHint: .isDirectory)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: folder) }
      let file = folder.appending(path: "film.bin")
      try bytes.write(to: file)
      var options = TorrentCreator.Options()
      options.format = .v1
      options.pieceLength = 32 * 1024
      info = try Metainfo(data: try TorrentCreator().create(from: file, options: options)).info
    }

    func piece(_ index: Int) -> Data {
      let start = index * info.pieceLength
      return Data(bytes[start..<min(start + info.pieceLength, bytes.count)])
    }
  }

  /// A stream to a destination, fed by a swarm that has everything at once.
  final class Run: Sendable {
    let content: Content
    let storage: StreamingStorage
    let budget: MemoryBudget?
    private let state: Locked<(isFinished: Bool, failure: String?, isTemporary: Bool)>

    init(
      _ content: Content, to destination: any TorrentDestination, progress: StreamProgress = StreamProgress(), budget: MemoryBudget? = nil,
      buffer: Int64? = nil, root: URL? = nil, sealing: KeySealing? = nil
    ) {
      let state = Locked<(isFinished: Bool, failure: String?, isTemporary: Bool)>((false, nil, false))
      self.state = state
      self.content = content
      self.budget = budget
      storage = StreamingStorage(
        info: content.info, destination: destination, progress: progress, memory: budget.map { TransferMemory(budget: $0, owner: "film") },
        spillRoot: root ?? PieceSpill.folder, buffer: buffer, sealing: sealing, isTemporary: { ($0 as? Problem)?.isTemporary == true }
      ) { event in
        switch event {
        case .finished: state.withLock { $0.isFinished = true }
        case .failed(let message, let isTemporary): state.withLock { $0 = ($0.isFinished, message, isTemporary) }
        default: break
        }
      }
    }

    var isFinished: Bool { state.withLock { $0.isFinished } }
    var failure: (message: String, isTemporary: Bool)? { state.withLock { s in s.failure.map { ($0, s.isTemporary) } } }

    func begin() async {
      if let budget, case .memory(let need) = StreamingStorage.route(pieceLength: content.info.pieceLength, in: budget) {
        _ = budget.open("film", guaranteed: need)
      }
      await storage.begin(wanted: [0])
    }

    /// Delivers every block of what the window asks for, and checks each piece, as peers and the controller would.
    func step() async {
      let window = await storage.window()
      for piece in window {
        let data = content.piece(piece)
        for offset in stride(from: 0, to: data.count, by: PiecePicker.blockSize) {
          try? await storage.write(piece: piece, offset: offset, data: Data(data[offset..<min(offset + PiecePicker.blockSize, data.count)]))
        }
        if await storage.verify(piece: piece, info: content.info) { await storage.accept(piece: piece) }
      }
      if window.isEmpty { try? await Task.sleep(for: .milliseconds(1)) }
    }

    /// Steps until it's finished, it failed, or `enough` says so.
    func run(until enough: @Sendable () async -> Bool = { false }) async {
      for _ in 0..<200_000 {
        if isFinished || failure != nil { return }
        if await enough() { return }
        await step()
      }
      Issue.record("It never got there")
    }
  }

  static func file(_ destination: Destination) -> Data? { destination.state.withLock { $0.files["film.bin"] } }

  // MARK: The download's pace

  /// With a service ten times slower than the swarm, the download keeps at least 90 % of its speed until what waits
  /// reaches its target, and then slows down smoothly to the upload's speed without ever stopping or overflowing.
  @Test func theDownloadKeepsItsSpeedUntilTheBufferIsFullAndThenFollowsTheUpload() {
    let swarm = 10_000_000.0, upload = swarm / 10, capacity: Int64 = 2 << 30
    var pace = UploadPace()
    var waiting: Int64 = 0, last = swarm, seconds = 0, downloaded = 0.0
    while Double(waiting) < UploadPace.target * Double(capacity) {
      let limit = pace.next(waiting: waiting, capacity: capacity, uploaded: upload, downloaded: last)
      last = min(swarm, limit.map(Double.init) ?? swarm)
      downloaded += last
      waiting += Int64(last - upload)
      seconds += 1
    }
    #expect(downloaded / Double(seconds) >= 0.9 * swarm)
    // An hour of being full: never more than may wait, never nothing asked for, and in the end what the upload takes.
    for _ in 0..<3600 {
      let limit = pace.next(waiting: waiting, capacity: capacity, uploaded: upload, downloaded: last)
      last = min(swarm, limit.map(Double.init) ?? swarm)
      #expect(last >= Double(UploadPace.least))
      waiting = max(waiting + Int64(last - upload), 0)
      #expect(waiting <= capacity)
    }
    #expect(abs(last - upload) < upload * 0.1)
  }

  @Test func aFastUploadNeverHoldsTheDownloadBack() {
    var pace = UploadPace()
    for _ in 0..<600 { #expect(pace.next(waiting: 4 << 20, capacity: 48 << 20, uploaded: 20_000_000, downloaded: 10_000_000) == nil) }
  }

  // MARK: Retrying

  /// A service that's down for a whole day is tried again all along, with breaks that grow to an hour, and never given up.
  @Test func aServiceThatIsDownForADayIsTriedAgainWithGrowingBreaks() throws {
    var retry = DestinationRetry()
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    var now = start
    var delays: [Double] = []
    while now < start.addingTimeInterval(24 * 3600) {
      let next = retry.failed(.temporary, now: now, jitter: 0.5)
      let delay = try #require(next)
      delays.append(delay)
      now = now.addingTimeInterval(delay)
    }
    #expect(delays.first == DestinationRetry.first)
    #expect(zip(delays, delays.dropFirst()).allSatisfy { $0 <= $1 })
    #expect(delays.max() == DestinationRetry.longest)
    #expect((24...40).contains(delays.count))
    #expect(retry.since == start)
    retry.succeeded()
    #expect(retry.failures == 0 && retry.problem == nil && retry.next == nil)
  }

  @Test func problemsThatWaitForThePersonAreToldApart() {
    var retry = DestinationRetry()
    let now = Date()
    for problem in [DestinationProblem.signIn, .full, .rights] {
      #expect(retry.failed(problem, now: now, jitter: 0) == DestinationRetry.forPerson)
      #expect(problem.needsPerson && problem.advice != nil)
      #expect(TorrentController.notice("It stopped.", problem, retryAt: now).hasSuffix(problem.advice ?? "-"))
    }
    #expect(retry.failed(.permanent, now: now, jitter: 0) == nil)
    var lost = DestinationRetry()
    let quick = (0..<DestinationRetry.quickRestarts).compactMap { _ in lost.failed(.lost, now: now, jitter: 0.5) }
    #expect(quick == Array(repeating: 1, count: DestinationRetry.quickRestarts))
    #expect((lost.failed(.lost, now: now, jitter: 0.5) ?? 0) > 1)
    #expect(TorrentController.notice("The connection was lost.", .temporary, retryAt: now).contains("Swirl"))
  }

  @Test func errorsAreSortedByTheirDestination() {
    let destination = Destination()
    let temporary: @Sendable (any Error) -> Bool = { ($0 as? Problem)?.isTemporary == true }
    #expect(DestinationProblem.of(UnfinishedFileIsGone(Problem(isTemporary: false)), at: destination, isTemporary: temporary) == .lost)
    #expect(DestinationProblem.of(Problem(isTemporary: true), at: destination, isTemporary: temporary) == .temporary)
    #expect(DestinationProblem.of(Problem(isTemporary: false), at: destination, isTemporary: temporary) == .permanent)
    let group = DestinationGroup([.init(destination: destination, isTemporary: temporary), .init(destination: Destination(), isTemporary: temporary)])
    #expect(group.problem(with: DestinationGroup.MemberFailure(member: 1, error: Problem(isTemporary: true))) == .temporary)
    #expect(group.isTemporary(DestinationGroup.MemberFailure(member: 0, error: Problem(isTemporary: true))))
    #expect(!group.isTemporary(DestinationGroup.MemberFailure(member: 7, error: Problem(isTemporary: true))))
  }

  // MARK: Continuing

  /// The service is gone for 24 simulated hours in the middle of a file. Everything that arrived is kept, and the file
  /// goes on from its checkpoint afterwards, as after a restart, so nothing is lost or sent twice.
  @Test func aDayWithoutTheServiceLosesNothing() async throws {
    let content = try Content(size: 400_000), destination = Destination()
    destination.state.withLock { $0.failure = (150_000, Problem(isTemporary: true)) }
    let first = Run(content, to: destination)
    await first.begin()
    await first.run()
    let failure = try #require(first.failure)
    #expect(failure.isTemporary)
    #expect(await first.storage.problem == .temporary)
    let saved = await first.storage.progress
    #expect(saved.checkpoint != nil && saved.current == 0)
    // A day of tries, none of which reaches the service.
    var retry = DestinationRetry(), now = Date(timeIntervalSince1970: 0)
    while now.timeIntervalSince1970 < 24 * 3600 {
      let next = retry.failed(.temporary, now: now, jitter: 0.3)
      now = now.addingTimeInterval(try #require(next))
    }
    let second = Run(content, to: destination, progress: saved)
    await second.begin()
    await second.run()
    #expect(second.isFinished)
    #expect(Self.file(destination) == content.bytes)
    // Four pieces had arrived when it stopped, and the service keeps them in parts of 50 000 bytes.
    #expect(destination.state.withLock { $0.continuedAt } == [100_000])
  }

  /// Without a buffer, what was only in memory is downloaded again after a restart, and what arrived isn't sent again.
  @Test func continuesAfterARestartWithoutTheBuffer() async throws {
    let content = try Content(size: 300_000), destination = Destination()
    destination.state.withLock { $0.limit = 4 * 32 * 1024 }
    let first = Run(content, to: destination)
    await first.begin()
    await first.run { destination.state.withLock { $0.written } >= 4 * 32 * 1024 }
    await first.storage.closeAll()
    let saved = await first.storage.progress
    #expect(saved.buffer == nil)
    destination.state.withLock { $0.limit = .max }
    let second = Run(content, to: destination, progress: saved)
    await second.begin()
    await second.run()
    #expect(Self.file(destination) == content.bytes)
    #expect(destination.state.withLock { $0.continuedAt } == [100_000])
  }

  /// With a buffer, checked pieces that wait for a slow upload move there, and after a restart they're read and checked
  /// again before they count. One that was changed on the disk meanwhile is downloaded again instead.
  @Test func continuesAfterARestartWithTheBuffer() async throws {
    let root = URL.temporaryDirectory.appending(path: "CloudTransferTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: root) }
    let content = try Content(size: 12 << 20), destination = Destination(), budget = MemoryBudget(limit: 64 << 20)
    let sealing = KeySealing(seal: { $0 }, open: { $0 })
    // The service takes nothing for now, so pieces have to wait.
    destination.state.withLock { $0.limit = 0 }
    let first = Run(content, to: destination, budget: budget, buffer: 8 << 20, root: root, sealing: sealing)
    await first.begin()
    await first.run { await first.storage.buffered >= 100 }
    await first.storage.closeAll()
    budget.close("film")
    let saved = await first.storage.progress
    let kept = try #require(saved.buffer)
    #expect(kept.pieces.count >= 100)
    // One piece's file changes on the disk.
    let (changed, entry) = try #require(kept.pieces.min { $0.key < $1.key })
    let url = root.appending(path: kept.folder).appending(path: String(entry.generation))
    var bytes = try Data(contentsOf: url)
    bytes[bytes.count / 2] ^= 0xFF
    try bytes.write(to: url)
    // The next start takes up the rest, without downloading them again.
    PieceSpill.removeLeftovers(in: root, keeping: [kept.folder])
    let second = Run(content, to: destination, progress: saved, budget: budget, buffer: 8 << 20, root: root, sealing: sealing)
    await second.begin()
    let have = await second.storage.have()
    #expect(!have[changed])
    #expect(have.setCount == kept.pieces.count - 1)
    destination.state.withLock { $0.limit = .max }
    await second.run()
    #expect(second.isFinished)
    #expect(Self.file(destination) == content.bytes)
    // Nothing waits on the device anymore.
    #expect((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [] == [])
  }

  @Test func aKeptBufferThatNoTransferKnowsIsRemoved() throws {
    let root = URL.temporaryDirectory.appending(path: "CloudTransferTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: root) }
    let content = try Content(size: 64 * 1024)
    let spill = try PieceSpill(info: content.info, root: root, capacity: 4)
    let piece = content.piece(0)
    for offset in stride(from: 0, to: piece.count, by: PiecePicker.blockSize) {
      try spill.write(piece: 0, offset: offset, data: Data(piece[offset..<min(offset + PiecePicker.blockSize, piece.count)]))
    }
    let saved = try #require(spill.saved(sealing: KeySealing(seal: { $0 }, open: { $0 })))
    spill.suspend()
    // Before the library is read, a kept one stays; afterwards only those that a transfer still knows.
    PieceSpill.removeLeftovers(in: root)
    #expect(FileManager.default.fileExists(atPath: root.appending(path: saved.folder).path))
    PieceSpill.removeLeftovers(in: root, keeping: [])
    #expect(!FileManager.default.fileExists(atPath: root.appending(path: saved.folder).path))
  }

  // MARK: More than one place

  /// Two clouds get the same files from one download, and each goes on from its own checkpoint after one of them failed.
  @Test func twoCloudsGetTheSameFiles() async throws {
    let content = try Content(size: 300_000), first = Destination(), second = Destination()
    second.state.withLock { $0.failure = (120_000, Problem(isTemporary: true)) }
    let temporary: @Sendable (any Error) -> Bool = { ($0 as? Problem)?.isTemporary == true }
    let group = DestinationGroup([.init(destination: first, isTemporary: temporary), .init(destination: second, isTemporary: temporary)])
    let run = Run(content, to: group)
    await run.begin()
    await run.run()
    #expect(run.failure?.isTemporary == true)
    let saved = await run.storage.progress
    let again = Run(content, to: group, progress: saved)
    await again.begin()
    await again.run()
    #expect(again.isFinished)
    #expect(Self.file(first) == content.bytes)
    #expect(Self.file(second) == content.bytes)
    // The one that failed had three pieces, so it goes on from its checkpoint at 50 000 bytes, and the other from its own.
    #expect(second.state.withLock { $0.continuedAt } == [50_000])
    #expect(first.state.withLock { $0.continuedAt }.count == 1)
    // Each one says where its file is.
    let places = DestinationGroup.places(in: await again.storage.progress.places?[0], count: 2)
    #expect(places == ["film.bin*", "film.bin*"])
  }

  @Test func whatAGroupSavedIsReadBackSafely() {
    #expect(DestinationGroup.members(of: Data("not a checkpoint".utf8), count: 2) == [.init(), .init()])
    #expect(DestinationGroup.places(in: "film.bin", count: 2) == [nil, nil])
    #expect(DestinationGroup.places(in: "group:[\"a\"]", count: 2) == ["a", nil])
    let saved = [DestinationGroup.Saved(checkpoint: Data([1])), DestinationGroup.Saved(place: "b", check: .checked)]
    #expect(DestinationGroup.members(of: DestinationGroup.checkpoint(saved), count: 2) == saved)
    #expect(DestinationGroup.checkpoint([.init(), .init()]) == nil)
  }

  /// A copy of what's saved on this device goes to the cloud at its own pace, and goes on after it failed.
  @Test func aCopyOfWhatsSavedHereReachesTheCloud() async throws {
    let folder = URL.temporaryDirectory.appending(path: "CloudTransferTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: folder) }
    let content = try Content(size: 200_000), destination = Destination()
    let disk = DiskStorage(info: content.info, saveDirectory: folder)
    for piece in 0..<content.info.pieceCount {
      let data = content.piece(piece)
      for offset in stride(from: 0, to: data.count, by: PiecePicker.blockSize) {
        try await disk.write(piece: piece, offset: offset, data: Data(data[offset..<min(offset + PiecePicker.blockSize, data.count)]))
      }
    }
    _ = await disk.flush()
    var have = Bitfield(count: content.info.pieceCount)
    for piece in 0..<content.info.pieceCount { have[piece] = true }
    destination.state.withLock { $0.failure = (100_000, Problem(isTemporary: true)) }
    let events = Locked<[String]>([])
    let make = { (progress: StreamProgress) in
      DestinationMirror(
        name: "my cloud", info: content.info, destination: destination, isTemporary: { ($0 as? Problem)?.isTemporary == true }, progress: progress,
        renames: [:], source: disk, memory: nil, limiter: LimiterChain(limiters: [])
      ) { event in
        switch event {
        case .advanced: break
        case .finished: events.withLock { $0.append("finished") }
        case .failed(_, let problem): events.withLock { $0.append(problem.rawValue) }
        }
      }
    }
    let mirror = make(StreamProgress())
    await mirror.start(wanted: [0], have: have)
    for _ in 0..<5_000 where events.withLock({ $0.isEmpty }) { try await Task.sleep(for: .milliseconds(2)) }
    #expect(events.withLock { $0 } == ["temporary"])
    let again = make(await mirror.progress)
    await again.start(wanted: [0], have: have)
    for _ in 0..<5_000 where !events.withLock({ $0.contains("finished") }) { try await Task.sleep(for: .milliseconds(2)) }
    #expect(Self.file(destination) == content.bytes)
    #expect(await again.isDone)
    #expect(destination.state.withLock { $0.continuedAt } == [50_000])
  }

  // MARK: Settings

  @Test func theBufferTakesWhatItMayAndNoMore() {
    let gigabyte: Int64 = 1 << 30
    #expect(CloudTransferSettings().bufferSize(available: 40 * gigabyte, keepFree: gigabyte) == CloudTransferSettings.automaticLimit)
    #expect(CloudTransferSettings().bufferSize(available: 5 * gigabyte, keepFree: gigabyte) == gigabyte)
    #expect(CloudTransferSettings().bufferSize(available: gigabyte, keepFree: gigabyte) == nil)
    #expect(CloudTransferSettings().bufferSize(available: nil, keepFree: 0) == nil)
    #expect(CloudTransferSettings(buffer: .off).bufferSize(available: 40 * gigabyte, keepFree: 0) == nil)
    #expect(CloudTransferSettings(buffer: .size, size: 10 * gigabyte).bufferSize(available: 4 * gigabyte, keepFree: gigabyte) == 3 * gigabyte)
    let read = try? JSONDecoder().decode(CloudTransferSettings.self, from: Data(#"{"buffer":"later","size":-5,"uploadLimit":0}"#.utf8))
    #expect(read?.buffer == .automatic)
    #expect(read?.tidied.size == CloudTransferSettings.smallest)
    #expect(read?.tidied.uploadLimit == nil)
  }

  @Test func copiesHaveNoRepeatsAndFitAGroup() {
    var options = AddTorrentOptions()
    options.destination = "a"
    options.alsoSendTo = ["a", "b", "b", "", "c", "d", "e", "f", "g", "h", "i"]
    #expect(TorrentSession.copies(of: options) == ["b", "c", "d", "e", "f", "g", "h"])
    options.destination = nil
    options.alsoSendTo = []
    #expect(TorrentSession.copies(of: options) == nil)
  }
}
