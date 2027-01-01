import Foundation
import Testing
@testable import TorrentCore
@testable import TorrentEngine

/// A file at a destination never has two sinks at once, also not when sending starts afresh while the file was being
/// opened, or when a new stream takes the place of one, as the controller makes it when a transfer starts again
/// (`TorrentController.openStream`). The service takes a while to give a file up and then removes what it has under the
/// file's name, as FTP does, so a sink that's given up late would remove what the next one sent. Whether a file waits for
/// memory or for its data is decided by the budget and by holding it at the service, not by how fast the computer is.
@Suite("One writer for each file", .serialized, .timeLimit(.minutes(2)))
struct OneWriterTests {
  typealias Service = ParallelFilesTests.Service
  static let mb = 1 << 20

  /// The first file waits for memory when sending starts afresh with the same stream, as after a retry. The opening that
  /// waited ends at once and gives up what it opened, and the file is only opened again once that's gone.
  @Test func aFileThatWaitedForMemoryIsGoneBeforeTheNextAttemptOpensIt() async throws {
    let (budget, info, service) = try Self.cramped()
    let storage = Self.storage(info, to: service, budget)
    let first = Task { await storage.begin(wanted: [0, 1]) }
    #expect(try await Self.waitsForMemory(storage, service))
    // As the controller does when it tries again with the same stream.
    await storage.reconnect(service) { _ in false }
    let second = Task { await storage.begin(wanted: [0, 1]) }
    budget.close("other")
    await first.value
    await second.value
    #expect(try await Self.run(storage, info) { service.hasArrived(["Zeros/0.bin", "Zeros/1.bin"]) })
    Self.expectOneSinkAtATime(service)
    await storage.closeAll()
    budget.close("t")
  }

  /// A new stream takes the place of one whose first file waits for memory. It only opens the file once what the earlier
  /// one opened of it is gone.
  @Test func aFileTheStreamBeforeWasOpeningIsGoneBeforeTheNextOneOpensIt() async throws {
    let (budget, info, service) = try Self.cramped()
    let earlier = Self.storage(info, to: service, budget)
    let began = Task { await earlier.begin(wanted: [0, 1]) }
    #expect(try await Self.waitsForMemory(earlier, service))
    // As the controller does when a new stream takes the place of one.
    await earlier.closeAll()
    let progress = await earlier.progress
    let ending = await earlier.stillEnding()
    #expect(ending != nil)
    let storage = Self.storage(info, to: service, budget, progress: progress, after: ending)
    let next = Task { await storage.begin(wanted: [0, 1]) }
    budget.close("other")
    await began.value
    await next.value
    #expect(try await Self.run(storage, info) { service.hasArrived(["Zeros/0.bin", "Zeros/1.bin"]) })
    Self.expectOneSinkAtATime(service)
    await storage.closeAll()
    budget.close("t")
  }

  /// A new stream takes the place of one that was sending a file that can't be continued, because nothing of it had
  /// arrived. The earlier one gives it up as it stops, and the new one only opens it once that's over.
  @Test func aFileTheStreamBeforeGaveUpIsGoneBeforeTheNextOneOpensIt() async throws {
    let budget = MemoryBudget(limit: 128 * Self.mb)
    let info = try MemoryTests.zeros(files: [100_000, 200_000], pieceLength: 32 * 1024)
    let service = Service(filesAtOnce: 1)
    service.state.withLock { $0.cancelPause = .milliseconds(200) }
    service.hold("Zeros/0.bin")
    let earlier = Self.storage(info, to: service, budget)
    await earlier.begin(wanted: [0, 1])
    // Pieces arrive, and the first file's sink waits at the service with them.
    _ = try await Self.run(earlier, info, steps: 50) { false }
    #expect(service.isOpen("Zeros/0.bin") && service.unfinished("Zeros/0.bin") == 0)
    // As the controller does when a new stream takes the place of one that runs.
    await earlier.closeAll()
    service.release("Zeros/0.bin")
    let progress = await earlier.progress
    #expect(progress.checkpoint(of: 0) == nil)
    let storage = Self.storage(info, to: service, budget, progress: progress, after: await earlier.stillEnding())
    await storage.begin(wanted: [0, 1])
    #expect(try await Self.run(storage, info) { service.hasArrived(["Zeros/0.bin", "Zeros/1.bin"]) })
    Self.expectOneSinkAtATime(service)
    await storage.closeAll()
    budget.close("t")
  }

  /// A stream whose files have all arrived leaves nothing for one in its place to wait for.
  @Test func nothingIsLeftToEndOnceItsFilesHaveArrived() async throws {
    let budget = MemoryBudget(limit: 128 * Self.mb)
    let info = try MemoryTests.zeros(files: [100_000, 200_000], pieceLength: 32 * 1024)
    let service = Service(filesAtOnce: 2)
    let storage = Self.storage(info, to: service, budget)
    await storage.begin(wanted: [0, 1])
    #expect(try await Self.run(storage, info) { service.hasArrived(["Zeros/0.bin", "Zeros/1.bin"]) })
    await storage.closeAll()
    // A stream in its place has nothing to wait for then.
    #expect(await storage.stillEnding() == nil)
    budget.close("t")
  }

  /// A stream that a new one took the place of stays closed. Calls that reach it late, as when hashes arrive or other files
  /// are chosen just as it's replaced, open nothing beside the new one: a second sink of a file would remove what that one
  /// sent of it.
  @Test func aLateBeginOnAStreamThatWasReplacedOpensNothing() async throws {
    let budget = MemoryBudget(limit: 128 * Self.mb)
    let info = try MemoryTests.zeros(files: [100_000, 200_000], pieceLength: 32 * 1024)
    let service = Service(filesAtOnce: 1)
    let earlier = Self.storage(info, to: service, budget)
    await earlier.begin(wanted: [0, 1])
    #expect(service.isOpen("Zeros/0.bin"))
    // As the controller does when a new stream takes the place of one that runs.
    await earlier.closeAll()
    let progress = await earlier.progress
    let storage = Self.storage(info, to: service, budget, progress: progress, after: await earlier.stillEnding())
    await storage.begin(wanted: [0, 1])
    #expect(service.state.withLock { $0.opened } == ["Zeros/0.bin": 2])
    // The late calls, after the new one has the first file open.
    await earlier.change(wanted: [1])
    await earlier.begin(wanted: [0, 1])
    #expect(await earlier.isClosed)
    #expect(service.state.withLock { $0.opened } == ["Zeros/0.bin": 2])
    #expect(try await Self.run(storage, info) { service.hasArrived(["Zeros/0.bin", "Zeros/1.bin"]) })
    Self.expectOneSinkAtATime(service)
    await storage.closeAll()
    budget.close("t")
  }

  // MARK: Helpers

  /// Two files, at a service that takes one at a time and gives a file up slowly. The first file's sink needs 48 MB, which
  /// can't be promised next to what another transfer ("other") is promised, until that one closes.
  private static func cramped() throws -> (MemoryBudget, TorrentInfo, Service) {
    let budget = MemoryBudget(limit: 128 * mb)
    let info = try MemoryTests.zeros(files: [100_000, 200_000], pieceLength: 32 * 1024)
    let service = Service(filesAtOnce: 1)
    service.state.withLock {
      $0.needs["Zeros/0.bin"] = 48 * mb
      $0.cancelPause = .milliseconds(200)
    }
    budget.open("other", guaranteed: 80 * mb)
    return (budget, info, service)
  }

  private static func storage(
    _ info: TorrentInfo, to service: Service, _ budget: MemoryBudget, progress: StreamProgress = StreamProgress(), after earlier: Task<Void, Never>? = nil
  ) -> StreamingStorage {
    // As the controller does before the stream begins. A stream in the place of another one has the same account.
    budget.open("t", guaranteed: StreamingStorage.need(.whole, pieceLength: info.pieceLength, sink: TransferNeeds.sink))
    return StreamingStorage(
      info: info, destination: service, progress: progress, memory: TransferMemory(budget: budget, owner: "t"), after: earlier,
      isTemporary: { _ in false }
    ) { _ in }
  }

  /// Waits until the first file is open at the service and waits for memory there.
  private static func waitsForMemory(_ storage: StreamingStorage, _ service: Service) async throws -> Bool {
    for _ in 0..<20_000 {
      if service.state.withLock({ $0.opened["Zeros/0.bin"] == 1 }), await storage.isWaitingForMemory { return true }
      try await Task.sleep(for: .milliseconds(1))
    }
    return false
  }

  /// Each file arrived whole, and the first one was opened twice, never while another sink of it was still there.
  private static func expectOneSinkAtATime(_ service: Service) {
    #expect(service.state.withLock { $0.opened } == ["Zeros/0.bin": 2, "Zeros/1.bin": 1])
    #expect(service.state.withLock { $0.overlaps } == 0)
    #expect(service.file("Zeros/0.bin") == Data(count: 100_000))
    #expect(service.file("Zeros/1.bin") == Data(count: 200_000))
  }

  /// Delivers what the window asks for, as peers and the controller would, until `done` says so or the steps are over.
  /// - Returns: Whether `done` said so.
  private static func run(_ storage: StreamingStorage, _ info: TorrentInfo, steps: Int = 20_000, until done: () -> Bool) async throws -> Bool {
    for _ in 0..<steps {
      if done() { return true }
      for piece in await storage.window() { try await deliver(piece, of: info, to: storage) }
      try await Task.sleep(for: .milliseconds(1))
    }
    return done()
  }

  /// Every block of a piece, which is then checked and handed on.
  private static func deliver(_ piece: Int, of info: TorrentInfo, to storage: StreamingStorage) async throws {
    let size = info.pieceSize(piece)
    for offset in stride(from: 0, to: size, by: PiecePicker.blockSize) {
      try await storage.write(piece: piece, offset: offset, data: Data(count: min(PiecePicker.blockSize, size - offset)))
    }
    if await storage.verify(piece: piece, info: info) { await storage.accept(piece: piece) }
  }
}
