import Foundation
import Testing
@testable import TorrentCore
@testable import TorrentEngine

/// Several files of a torrent go to the cloud side by side where the service takes that: a file that's slow doesn't
/// hold up the others, each file's bytes still go in order, no more go at once than the service and the memory budget
/// allow, and files that were on their way go on from where they got to. Whether a file may go on is decided by holding it
/// at the service, not by how fast the computer is.
@Suite("Files side by side", .serialized, .timeLimit(.minutes(2)))
struct ParallelFilesTests {
  static let mb = 1 << 20
  static let lengths = [300_000, 200_000, 150_000]

  @Test func aSlowFileDoesntHoldUpTheOthers() async throws {
    let budget = MemoryBudget(limit: 128 * Self.mb)
    let info = try MemoryTests.zeros(files: Self.lengths, pieceLength: 32 * 1024)
    let service = Service(filesAtOnce: 3)
    service.hold("Zeros/0.bin")
    let storage = Self.storage(info, to: service, budget)
    await storage.begin(wanted: [0, 1, 2])
    #expect(try await Self.run(storage, info) { service.hasArrived(["Zeros/1.bin", "Zeros/2.bin"]) })
    // The first one still waits, and wasn't given up meanwhile.
    #expect(!service.hasArrived(["Zeros/0.bin"]) && service.isOpen("Zeros/0.bin"))
    service.release("Zeros/0.bin")
    #expect(try await Self.run(storage, info) { service.hasArrived(["Zeros/0.bin"]) })
    for (index, length) in Self.lengths.enumerated() { #expect(service.file("Zeros/\(index).bin") == Data(count: length)) }
    // The service has a file a moment before it's noted here.
    for _ in 0..<3_000 where await storage.progress.finished.count < 3 { try await Task.sleep(for: .milliseconds(10)) }
    let progress = await storage.progress
    #expect(progress.finished == [0, 1, 2] && progress.onTheirWay.isEmpty)
    #expect(budget.usage.peak <= budget.ceiling)
    await storage.closeAll()
    budget.close("t")
    #expect(budget.reserved == 0)
  }

  @Test func oneAfterTheOtherWhereTheServiceTakesOne() async throws {
    let budget = MemoryBudget(limit: 128 * Self.mb)
    let info = try MemoryTests.zeros(files: Self.lengths, pieceLength: 32 * 1024)
    let service = Service(filesAtOnce: 1)
    service.hold("Zeros/0.bin")
    let storage = Self.storage(info, to: service, budget)
    await storage.begin(wanted: [0, 1, 2])
    // However long it's given, nothing else goes while the first file waits.
    _ = try await Self.run(storage, info, steps: 200) { false }
    #expect(service.mostOpen == 1 && !service.hasArrived(["Zeros/1.bin"]))
    service.release("Zeros/0.bin")
    #expect(try await Self.run(storage, info) { service.hasArrived(["Zeros/0.bin", "Zeros/1.bin", "Zeros/2.bin"]) })
    #expect(service.mostOpen == 1)
    for (index, length) in Self.lengths.enumerated() { #expect(service.file("Zeros/\(index).bin") == Data(count: length)) }
    await storage.closeAll()
    budget.close("t")
  }

  /// A file beside others is only opened while what its sink needs can be promised next to room for another transfer like
  /// this one: each needs a megabyte for peers, 16 MB for its sink and a piece, and the next transfer as much again.
  @Test(arguments: [(40, 1), (64, 2), (128, 3)]) func asManyGoAtOnceAsTheBudgetLeavesRoomFor(megabytes: Int, most: Int) async throws {
    let budget = MemoryBudget(limit: megabytes * Self.mb)
    let info = try MemoryTests.zeros(files: Self.lengths, pieceLength: 32 * 1024)
    let service = Service(filesAtOnce: 3)
    for name in ["Zeros/0.bin", "Zeros/1.bin"] { service.hold(name) }
    let storage = Self.storage(info, to: service, budget)
    await storage.begin(wanted: [0, 1, 2])
    // Those that fit go beside the first at once.
    #expect(try await Self.run(storage, info) { service.mostOpen >= most })
    // With room for three, the last one gets there while the first two wait. With less, it can't start before them.
    let arrived = try await Self.run(storage, info, steps: most == 3 ? 20_000 : 100) { service.hasArrived(["Zeros/2.bin"]) }
    #expect(arrived == (most == 3))
    #expect(service.mostOpen == most)
    for name in ["Zeros/0.bin", "Zeros/1.bin"] { service.release(name) }
    #expect(try await Self.run(storage, info) { service.hasArrived(["Zeros/0.bin", "Zeros/1.bin", "Zeros/2.bin"]) })
    #expect(service.mostOpen == most)
    #expect(budget.usage.peak <= budget.ceiling)
    await storage.closeAll()
    budget.close("t")
    #expect(budget.reserved == 0)
  }

  /// Two files on their way when it stops both go on from their own checkpoints next time, and nothing is sent twice.
  @Test func filesOnTheirWayGoOnFromWhereTheyGot() async throws {
    let info = try MemoryTests.zeros(files: Self.lengths, pieceLength: 32 * 1024)
    let service = Service(filesAtOnce: 2)
    // Each file takes two parts for now.
    service.state.withLock { $0.limit = 2 * Service.part }
    let first = Self.storage(info, to: service, MemoryBudget(limit: 128 * Self.mb))
    await first.begin(wanted: [0, 1, 2])
    // The second file begins within a piece the first one ends in, so it has a part and a bit when it waits.
    #expect(try await Self.run(first, info) { service.unfinished("Zeros/0.bin") == 2 * Service.part && service.unfinished("Zeros/1.bin") >= Service.part })
    await first.closeAll()
    let saved = await first.progress
    #expect(saved.current == 0 && saved.checkpoint == Data("\(2 * Service.part)".utf8) && saved.alongside == [1: Data("\(Service.part)".utf8)])
    // Files that can be continued aren't given up when it stops.
    #expect(service.isOpen("Zeros/0.bin") && service.isOpen("Zeros/1.bin"))
    service.state.withLock { $0.limit = .max }
    let budget = MemoryBudget(limit: 128 * Self.mb)
    let second = Self.storage(info, to: service, budget, progress: saved)
    await second.begin(wanted: [0, 1, 2])
    #expect(try await Self.run(second, info) { service.hasArrived(["Zeros/0.bin", "Zeros/1.bin", "Zeros/2.bin"]) })
    #expect(service.state.withLock { $0.continuedAt } == ["Zeros/0.bin": 2 * Service.part, "Zeros/1.bin": Service.part])
    for (index, length) in Self.lengths.enumerated() { #expect(service.file("Zeros/\(index).bin") == Data(count: length)) }
    await second.closeAll()
    budget.close("t")
  }

  /// A file opened beside the first that then needs more than there's room for beside it is given up, and goes on as the
  /// first once the first has arrived. The service takes a while to give it up and then removes what it has under the
  /// file's name, so the file is only opened again once that's over: never two sinks for one file at once, and nothing of
  /// what the new one sent is removed.
  @Test func aFileThatGotNoRoomBesideIsGoneBeforeItOpensAgain() async throws {
    let budget = MemoryBudget(limit: 128 * Self.mb)
    let info = try MemoryTests.zeros(files: [100_000, 200_000], pieceLength: 32 * 1024)
    let service = Service(filesAtOnce: 2)
    service.hold("Zeros/0.bin")
    service.state.withLock {
      // 80 MB fit for it alone, but not next to room for another transfer like it.
      $0.needs["Zeros/1.bin"] = 80 * Self.mb
      $0.opensAfter["Zeros/1.bin"] = "Zeros/0.bin"
      $0.cancelPause = .milliseconds(200)
    }
    let storage = Self.storage(info, to: service, budget)
    await storage.begin(wanted: [0, 1])
    // It's asked for beside the first while the first can't arrive yet, and is only there once the first has arrived.
    #expect(try await Self.run(storage, info) { service.state.withLock { $0.asked["Zeros/1.bin"] } == 1 })
    service.release("Zeros/0.bin")
    #expect(try await Self.run(storage, info) { service.hasArrived(["Zeros/0.bin", "Zeros/1.bin"]) })
    // It was opened beside the first, given up, and opened again.
    #expect(service.state.withLock { $0.opened } == ["Zeros/0.bin": 1, "Zeros/1.bin": 2])
    #expect(service.state.withLock { $0.overlaps } == 0)
    #expect(service.file("Zeros/0.bin") == Data(count: 100_000))
    #expect(service.file("Zeros/1.bin") == Data(count: 200_000))
    #expect(budget.usage.peak <= budget.ceiling)
    await storage.closeAll()
    budget.close("t")
    #expect(budget.reserved == 0)
  }

  @Test func whatsOnItsWayIsNotedForEachFile() throws {
    var progress = StreamProgress()
    progress.note(3, checkpoint: nil)
    progress.note(5, checkpoint: Data([5]))
    progress.note(7, checkpoint: nil)
    #expect(progress.current == 3 && progress.checkpoint == nil && progress.alongside == [5: Data([5])])
    #expect(progress.onTheirWay == [3, 5] && progress.checkpoint(of: 5) == Data([5]) && progress.checkpoint(of: 7) == nil)
    progress.note(3, checkpoint: Data([3]))
    progress.forget(3)
    // The one beside it takes its place, as earlier versions know only one.
    #expect(progress.current == 5 && progress.checkpoint == Data([5]) && progress.alongside == nil)
    progress.forget(5)
    #expect(progress.current == nil && progress.onTheirWay.isEmpty)
    // What earlier versions saved still reads, and what this one saves reads back the same.
    let old = try JSONDecoder().decode(StreamProgress.self, from: Data(#"{"finished":[1],"current":2}"#.utf8))
    #expect(old.current == 2 && old.alongside == nil && old.finished == [1])
    progress.note(8, checkpoint: Data([8]))
    progress.note(9, checkpoint: Data([9]))
    #expect(try JSONDecoder().decode(StreamProgress.self, from: JSONEncoder().encode(progress)) == progress)
  }

  @Test func aGroupTakesAsManyAsItsSlowestMember() {
    let one = Service(filesAtOnce: 3), other = Service(filesAtOnce: 2)
    let group = DestinationGroup([.init(destination: one, isTemporary: { _ in false }), .init(destination: other, isTemporary: { _ in false })])
    #expect(group.filesAtOnce == 2)
    #expect(DestinationTests.Destination().filesAtOnce == 1)
  }

  // MARK: Helpers

  private static func storage(_ info: TorrentInfo, to service: Service, _ budget: MemoryBudget, progress: StreamProgress = StreamProgress())
    -> StreamingStorage
  {
    // As the controller does before the stream begins.
    budget.open("t", guaranteed: StreamingStorage.need(.whole, pieceLength: info.pieceLength, sink: TransferNeeds.sink))
    return StreamingStorage(
      info: info, destination: service, progress: progress, memory: TransferMemory(budget: budget, owner: "t"), isTemporary: { _ in false }
    ) { _ in }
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

  /// Keeps files in memory and takes as many side by side as it says. A file that's held takes nothing until it's let go,
  /// as a slow service would, and no file takes more than `limit` bytes. Like a cloud service, it only counts whole parts
  /// of an unfinished file as arrived, and giving a file up removes what it has under the file's name.
  final class Service: TorrentDestination {
    struct State {
      var files: [String: Data] = [:]
      var unfinished: [String: Data] = [:]
      var open: Set<String> = []
      var mostOpen = 0
      var held: Set<String> = []
      var continuedAt: [String: Int] = [:]
      var limit = Int.max
      /// What a file's sinks need, if it isn't what most services do.
      var needs: [String: Int] = [:]
      /// The first time a file is opened, it waits until the other one named here has arrived.
      var opensAfter: [String: String] = [:]
      /// How long giving up a file takes before what it has is removed.
      var cancelPause = Duration.zero
      /// How often each file was asked for and opened, its sinks that are open now, and how often one was opened while
      /// another one of it was.
      var asked: [String: Int] = [:]
      var opened: [String: Int] = [:]
      var live: [String: Int] = [:]
      var overlaps = 0
    }
    static let part = 32 * 1024
    let filesAtOnce: Int
    let state = Locked(State())

    init(filesAtOnce: Int) { self.filesAtOnce = filesAtOnce }

    var mostOpen: Int { state.withLock { $0.mostOpen } }
    func hold(_ name: String) { state.withLock { _ = $0.held.insert(name) } }
    func release(_ name: String) { state.withLock { _ = $0.held.remove(name) } }
    func isOpen(_ name: String) -> Bool { state.withLock { $0.open.contains(name) } }
    func file(_ name: String) -> Data? { state.withLock { $0.files[name] } }
    func unfinished(_ name: String) -> Int { state.withLock { $0.unfinished[name]?.count ?? 0 } }
    func hasArrived(_ names: [String]) -> Bool { state.withLock { state in names.allSatisfy { state.files[$0] != nil } } }

    func open(_ path: [String], size: Int64, resuming checkpoint: Data?) async throws -> any TorrentFileSink {
      let name = path.joined(separator: "/")
      state.withLock { $0.asked[name, default: 0] += 1 }
      while let other = state.withLock({ $0.opened[name] == nil ? $0.opensAfter[name] : nil }), file(other) == nil {
        try await Task.sleep(for: .milliseconds(2))
      }
      let start = checkpoint.flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 0
      let need = state.withLock { s -> Int in
        s.unfinished[name] = Data((s.unfinished[name] ?? Data()).prefix(start))
        if start > 0 { s.continuedAt[name] = start }
        s.open.insert(name)
        s.mostOpen = max(s.mostOpen, s.open.count)
        if s.live[name, default: 0] > 0 { s.overlaps += 1 }
        s.live[name, default: 0] += 1
        s.opened[name, default: 0] += 1
        return s.needs[name] ?? TransferNeeds.sink
      }
      return Sink(owner: self, name: name, start: Int64(start), memoryNeed: need)
    }

    func delete(_ path: [String], size: Int64, place: String?) async throws {}

    struct Sink: TorrentFileSink {
      let owner: Service
      let name: String
      let start: Int64
      let memoryNeed: Int
      var place: String { name }

      func write(_ data: Data) async throws {
        while owner.state.withLock({ $0.held.contains(name) || ($0.unfinished[name]?.count ?? 0) + data.count > $0.limit }) {
          try await Task.sleep(for: .milliseconds(2))
        }
        let isTaken = owner.state.withLock { state in
          // One that was stopped can get here only once the limit was raised for the next one.
          guard !Task.isCancelled else { return false }
          state.unfinished[name, default: Data()] += data
          return true
        }
        guard isTaken else { throw CancellationError() }
      }

      func finish() async throws {
        owner.state.withLock {
          $0.files[name] = $0.unfinished.removeValue(forKey: name) ?? Data()
          $0.open.remove(name)
          $0.live[name] = max(($0.live[name] ?? 0) - 1, 0)
        }
      }

      func cancel() async {
        let pause = owner.state.withLock { $0.cancelPause }
        if pause > .zero { try? await Task.sleep(for: pause) }
        owner.state.withLock {
          $0.unfinished[name] = nil
          $0.open.remove(name)
          $0.live[name] = max(($0.live[name] ?? 0) - 1, 0)
        }
      }

      func checkpoint() async -> Data? {
        let arrived = owner.state.withLock { $0.unfinished[name]?.count ?? 0 } / Service.part * Service.part
        return arrived == 0 ? nil : Data("\(arrived)".utf8)
      }
    }
  }
}
