import Foundation
import Testing
@testable import TorrentEngine

/// One budget for everything that's on its way, transfers to a destination that keep within it, and what happens when the
/// system runs low. Nothing here depends on how fast the computer is: what's checked is what was counted.
@Suite("Memory", .serialized, .timeLimit(.minutes(5)))
struct MemoryTests {
  static let mb = 1 << 20

  // MARK: The budget

  @Test func neverPromisesMoreThanThereIs() {
    let budget = MemoryBudget(limit: 64 * Self.mb)
    #expect(budget.open("a", guaranteed: 8 * Self.mb))
    // Eight of it promised, the rest from what's shared.
    let a = budget.takeNow(40 * Self.mb, for: "a", as: .pieces)
    #expect(a != nil)
    // What's taken from the shared part can't be promised to anyone else.
    #expect(!budget.canOpen("b", guaranteed: 32 * Self.mb) && !budget.open("b", guaranteed: 32 * Self.mb))
    #expect(budget.open("b", guaranteed: 24 * Self.mb))
    let b = budget.takeNow(24 * Self.mb, for: "b", as: .pieces)
    #expect(b != nil && budget.reserved == 64 * Self.mb)
    #expect(budget.takeNow(1, for: "a", as: .pieces) == nil && budget.takeNow(1, for: "b", as: .pieces) == nil)
    // Nobody is ever promised all of it.
    #expect(!budget.open("c", guaranteed: .max))
    a?.release()
    b?.release()
    #expect(budget.reserved == 0 && budget.usage.peak == 64 * Self.mb)
  }

  @Test func closingGivesEverythingBackAtOnce() {
    let budget = MemoryBudget(limit: 32 * Self.mb)
    budget.open("a", guaranteed: 4 * Self.mb)
    let hold = budget.takeNow(10 * Self.mb, for: "a", as: .pieces)
    let part = hold?.split(3 * Self.mb, as: .uploads)
    #expect(budget.usage.byUse == [.pieces: 7 * Self.mb, .uploads: 3 * Self.mb])
    budget.close("a")
    #expect(budget.reserved == 0 && budget.usage.promised == 0 && !budget.isOpen("a"))
    // An account of the same name later isn't charged for what the old one gives back late.
    budget.open("a", guaranteed: 0)
    let fresh = budget.takeNow(Self.mb, for: "a", as: .peers)
    part?.release()
    hold?.release()
    #expect(budget.reserved == Self.mb)
    fresh?.release()
    #expect(budget.reserved == 0)
    // Only an account that's open is changed when that's asked for.
    budget.close("a")
    #expect(!budget.open("a", guaranteed: Self.mb, creating: false) && !budget.isOpen("a"))
  }

  @Test func whoWaitedLongestGetsRoomFirst() async {
    let budget = MemoryBudget(limit: 4 * Self.mb)
    for name in ["a", "b", "c"] { budget.open(name, guaranteed: 0) }
    let all = budget.takeNow(4 * Self.mb, for: "a", as: .pieces)
    let first = Task { await budget.take(2 * Self.mb, for: "b", as: .pieces) }
    while budget.usage.waiting < 1 { await Task.yield() }
    let second = Task { await budget.take(Self.mb, for: "c", as: .peers) }
    while budget.usage.waiting < 2 { await Task.yield() }
    // A small one doesn't pass a larger one that waited longer.
    all?.release(Self.mb)
    #expect(budget.usage.waiting == 2)
    all?.release(Self.mb)
    let b = await first.value
    #expect(b?.bytes == 2 * Self.mb)
    all?.release()
    let c = await second.value
    #expect(c?.bytes == Self.mb)
    // Whoever waits for an account that closes gets nothing.
    let blocked = Task { await budget.take(4 * Self.mb, for: "c", as: .peers) }
    while budget.usage.waiting < 1 { await Task.yield() }
    budget.close("c")
    #expect(await blocked.value == nil)
    // And so does whoever asks for more than there could ever be.
    #expect(await budget.take(8 * Self.mb, for: "b", as: .pieces) == nil)
  }

  @Test func pressureLowersTheLimitAndItGrowsBackSlowly() async throws {
    let budget = MemoryBudget(limit: 100 * Self.mb, recoveryPause: .milliseconds(20))
    let heard = Locked<[MemoryBudget.Pressure]>([])
    budget.onPressure { level in heard.withLock { $0.append(level) } }
    budget.open("a", guaranteed: 60 * Self.mb)
    let kept = budget.takeNow(40 * Self.mb, for: "a", as: .pieces)
    budget.setPressure(.warning)
    #expect(budget.limit == 50 * Self.mb && budget.pressure == .warning)
    // Nothing is taken away, but there's no room for more until enough was given back, not even within a promise.
    #expect(budget.takeNow(20 * Self.mb, for: "a", as: .pieces) == nil)
    #expect(budget.takeNow(10 * Self.mb, for: "a", as: .pieces) != nil)
    budget.setPressure(.critical)
    #expect(budget.limit == 25 * Self.mb)
    kept?.release()
    budget.setPressure(.normal)
    for _ in 0..<500 where budget.limit < 100 * Self.mb { try await Task.sleep(for: .milliseconds(10)) }
    #expect(budget.limit == 100 * Self.mb)
    #expect(heard.withLock { $0 } == [.warning, .critical, .normal])
    // It doesn't jump back at once when the system is calm again.
    let patient = MemoryBudget(limit: 100 * Self.mb, recoveryPause: .seconds(3600))
    patient.setPressure(.critical)
    patient.setPressure(.normal)
    #expect(patient.pressure == .normal && patient.limit == 25 * Self.mb)
  }

  @Test func aWarningGivenOnceIsOverAfterAWhile() async throws {
    let budget = MemoryBudget(limit: 64 * Self.mb, recoveryPause: .milliseconds(10), warningsLast: .milliseconds(50))
    budget.notePressure(.warning)
    #expect(budget.pressure == .warning && budget.limit == 32 * Self.mb)
    for _ in 0..<500 where budget.pressure != .normal || budget.limit < 64 * Self.mb { try await Task.sleep(for: .milliseconds(10)) }
    #expect(budget.pressure == .normal && budget.limit == 64 * Self.mb)
    // While the system itself says it's short, a calm word from elsewhere doesn't change that.
    budget.setPressure(.critical)
    budget.notePressure(.normal)
    #expect(budget.pressure == .critical && budget.limit == 16 * Self.mb)
  }

  @Test func eachKindOfDeviceHasItsLimit() {
    #expect(MemoryBudget.limit(for: .phone, available: 8 << 30) == 96 * Self.mb)
    #expect(MemoryBudget.limit(for: .tablet, available: 8 << 30) == 192 * Self.mb)
    #expect(MemoryBudget.limit(for: .desktop, available: 8 << 30) == 384 * Self.mb)
    // Less if the system has little left, but never so little that nothing could move.
    #expect(MemoryBudget.limit(for: .desktop, available: 400 * Self.mb) == 100 * Self.mb)
    #expect(MemoryBudget.limit(for: .phone, available: 20 * Self.mb) == 32 * Self.mb)
    #expect(MemoryBudget(limit: 96 * Self.mb).largestPieceInMemory == 16 * Self.mb)
  }

  // MARK: Peers

  @Test func aPeerGetsAQueueAsLongAsItsSpeed() {
    // Until it's known how fast a peer takes things, it gets as much as it always did.
    #expect(PeerOutbox.depth(rate: 0, measuredFor: 1) == PeerOutbox.comfortable)
    #expect(PeerOutbox.depth(rate: 0, measuredFor: 5) == PeerOutbox.shortest)
    #expect(PeerOutbox.depth(rate: 10_000, measuredFor: 5) == PeerOutbox.shortest)
    #expect(PeerOutbox.depth(rate: 1_000_000, measuredFor: 5) == 2_000_000)
    #expect(PeerOutbox.depth(rate: 100_000_000, measuredFor: 5) == PeerOutbox.longest)
  }

  @Test func blocksForPeersAreCountedUntilTheyAreWritten() async throws {
    let budget = MemoryBudget(limit: 32 * Self.mb)
    budget.open("t", guaranteed: TransferNeeds.peers)
    let memory = TransferMemory(budget: budget, owner: "t")
    let block = PeerMessage.piece(index: 0, begin: 0, block: Data(count: PiecePicker.blockSize))
    let size = PiecePicker.blockSize + PeerOutbox.blockOverhead

    // A peer that reads everything: nothing stays counted once it's written.
    let (near, far) = try await HostilePeerTests.pair()
    defer {
      near.close()
      far.close()
    }
    let reading = Task {
      var count = 0
      while count < 50 * size, let data = try? await far.receive(upTo: 1 << 16) { count += data.count }
      return count
    }
    let outbox = PeerOutbox(transport: PeerTransport(channel: near))
    defer { outbox.close() }
    for _ in 0..<50 {
      let room = try #require(await outbox.room(for: size, in: memory))
      outbox.send(block, counted: room)
    }
    #expect(await reading.value == 50 * size)
    for _ in 0..<500 where budget.reserved > 0 { try await Task.sleep(for: .milliseconds(10)) }
    #expect(budget.reserved == 0 && budget.usage.peak > 0)
    outbox.close()
    far.close()

    // One that reads nothing: what waits for it is counted, and it gets no more than its queue.
    let (quiet, silent) = try await HostilePeerTests.pair()
    defer {
      quiet.close()
      silent.close()
    }
    let stuck = PeerOutbox(transport: PeerTransport(channel: quiet))
    defer { stuck.close() }
    let feeding = Task {
      var count = 0
      while !Task.isCancelled, let room = await stuck.room(for: size, in: memory) {
        stuck.send(block, counted: room)
        count += 1
      }
      return count
    }
    defer { feeding.cancel() }
    try await Task.sleep(for: .seconds(1))
    #expect(stuck.queued < PeerOutbox.comfortable + 2 * size)
    #expect(abs((budget.usage.byUse[.peers] ?? 0) - stuck.queued) <= size)
    // Closing ends whoever waits, and the transfer's stopping gives everything back.
    stuck.close()
    _ = await feeding.value
    silent.close()
    budget.close("t")
    #expect(budget.reserved == 0)
  }

  // MARK: The picker

  @Test func aForgottenPieceIsAskedForAgainAndNeverChecked() {
    var picker = PiecePicker(pieceCount: 4, pieceLength: 32 * 1024, lastPieceLength: 32 * 1024)
    picker.allowedPieces = [0, 1]
    let everything = Bitfield(count: 4, allSet: true)
    let first = picker.nextRequests(for: 1, peerHas: everything, limit: 2)
    #expect(first.map(\.piece) == [0, 0])
    let isForgotten = picker.forget(0)
    #expect(isForgotten)
    // What still arrives for it is wasted.
    #expect(picker.received(first[0], from: 1).isDuplicate)
    picker.allowedPieces = [0]
    let again = picker.nextRequests(for: 2, peerHas: everything, limit: 2)
    #expect(again == first)
    // Once all of it has arrived, it's being checked, and stays.
    _ = picker.received(again[0], from: 2)
    #expect(picker.received(again[1], from: 2).pieceComplete)
    #expect(picker.piecesBeingChecked == [0] && !picker.forget(0))
  }

  // MARK: Transfers to a destination

  @Test(arguments: 14...28) func tenTransfersOfAnyPieceSizeStayWithinTheBudget(_ shift: Int) async throws {
    let pieceLength = 1 << shift
    let budget = MemoryBudget(limit: MemoryClass.phone.ceiling)
    let fits = pieceLength <= budget.largestPieceInMemory
    let pieces = fits ? min(8, max(2, 4 * Self.mb / pieceLength)) : 3
    let length = pieceLength * pieces - pieceLength / 3
    let info = try Self.zeros(files: [length], pieceLength: pieceLength, hashed: fits)
    let destination = Destination(need: 2 * Self.mb)
    let transfers = (0..<10).map { Transfer("\($0)", info, to: destination, in: budget) }
    defer { Task { for transfer in transfers { await transfer.stop() } } }
    try await withThrowingTaskGroup(of: Void.self) { group in
      for transfer in transfers { group.addTask { try await transfer.run() } }
      try await group.waitForAll()
    }
    // What was counted was never more than this device can spare, and nothing is left counted.
    #expect(budget.usage.peak <= budget.ceiling)
    #expect(budget.reserved == 0 && budget.usage.promised == 0)
    #expect(destination.arrived == (fits ? 10 * length : 0))
    // Pieces that don't fit never take room for all of them: they pass through the spill instead (LargePieceStreamTests).
    if !fits {
      #expect(budget.usage.peak == 0)
      #expect(StreamingStorage.route(pieceLength: pieceLength, in: budget) == .spill(need: StreamingStorage.need(.spill, pieceLength: pieceLength, sink: TransferNeeds.sink)))
    }
  }

  @Test(arguments: 0..<6) func cancellingAtAnyMomentGivesEverythingBack(_ steps: Int) async throws {
    let budget = MemoryBudget(limit: 64 * Self.mb)
    let info = try Self.zeros(files: [300_000, 1_200_000, 70_000], pieceLength: 64 * 1024)
    // It keeps what it's given, so that something is on its way when the transfers stop.
    let destination = Destination(need: 512 * 1024, isSlow: true)
    let transfers = (0..<4).map { Transfer("\($0)", info, to: destination, in: budget) }
    defer { Task { for transfer in transfers { await transfer.stop() } } }
    for transfer in transfers {
      #expect(try await transfer.start())
      for _ in 0..<steps { await transfer.step() }
      // And half of a piece has arrived.
      if let piece = await transfer.storage.window().first { try await transfer.storage.write(piece: piece, offset: 0, data: Data(count: 32 * 1024)) }
    }
    #expect(budget.reserved > 0)
    for transfer in transfers { await transfer.stop() }
    #expect(budget.reserved == 0 && budget.usage.promised == 0)
    // What the destination still keeps was counted for transfers that stopped, so giving it back changes nothing.
    destination.letGo()
    #expect(budget.reserved == 0)
  }

  @Test func aSlowDestinationNeitherGrowsNorHoldsUpTheOthers() async throws {
    let budget = MemoryBudget(limit: 96 * Self.mb)
    let info = try Self.zeros(files: [40 * Self.mb], pieceLength: Self.mb)
    let slow = Destination(need: 4 * Self.mb, isSlow: true), fast = Destination(need: 4 * Self.mb)
    let stuck = Transfer("slow", info, to: slow, in: budget), going = Transfer("fast", info, to: fast, in: budget)
    defer { Task { await stuck.stop() } }
    defer { Task { await going.stop() } }
    #expect(try await stuck.start())
    // It fills its window and what its sink keeps, and then nothing more moves.
    for _ in 0..<100 { await stuck.step() }
    let kept = budget.reserved(by: "slow") ?? 0
    #expect(kept > 0 && kept <= 24 * Self.mb + 4 * Self.mb + Self.mb)
    try await going.run()
    #expect(fast.arrived == 40 * Self.mb)
    #expect(budget.reserved(by: "slow") == kept)
    slow.letGo()
    while await stuck.step() {}
    #expect(slow.arrived == 40 * Self.mb)
    await stuck.stop()
    #expect(budget.reserved == 0 && budget.usage.peak <= budget.ceiling)
  }

  @Test func transfersThatCompeteNeverWaitForEachOther() async throws {
    let budget = MemoryBudget(limit: 40 * Self.mb)
    let lengths = [256 * 1024, 512 * 1024, Self.mb, 2 * Self.mb, 4 * Self.mb]
    let destination = Destination(need: Self.mb)
    var transfers: [Transfer] = []
    for number in 0..<12 {
      let info = try Self.zeros(files: [3 * Self.mb + number * 77_777, 500_000], pieceLength: lengths[number % lengths.count])
      transfers.append(Transfer("\(number)", info, to: destination, in: budget))
    }
    defer { Task { [transfers] in for transfer in transfers { await transfer.stop() } } }
    try await withThrowingTaskGroup(of: Void.self) { group in
      for transfer in transfers { group.addTask { try await transfer.run() } }
      try await group.waitForAll()
    }
    #expect(transfers.allSatisfy { $0.isFinished })
    #expect(budget.usage.peak <= budget.ceiling && budget.reserved == 0)
  }

  @Test func whenMemoryIsShortRoomIsGivenBackFromTheEnd() async throws {
    let budget = MemoryBudget(limit: 96 * Self.mb)
    let info = try Self.zeros(files: [20 * Self.mb], pieceLength: Self.mb)
    // It takes nothing for now, so the first piece stays on its way.
    let destination = Destination(need: 0, isSlow: true)
    let transfer = Transfer("t", info, to: destination, in: budget)
    defer { Task { await transfer.stop() } }
    let storage = transfer.storage
    #expect(try await transfer.start())
    #expect(await storage.window() == Array(0..<20))
    for piece in 0..<2 {
      for offset in stride(from: 0, to: Self.mb, by: PiecePicker.blockSize) { try await storage.write(piece: piece, offset: offset, data: Data(count: PiecePicker.blockSize)) }
      #expect(await storage.verify(piece: piece, info: info))
      await storage.accept(piece: piece)
    }
    try await storage.write(piece: 2, offset: 0, data: Data(count: PiecePicker.blockSize))
    // At a warning only what nothing was asked for goes, from the end.
    let unasked = await storage.droppable(.warning, started: [2], checking: [])
    #expect(unasked == Set(3..<20))
    #expect(await storage.drop(unasked).count == 17)
    #expect(budget.reserved(by: "t") == 3 * Self.mb)
    // At a serious one everything goes that isn't sent next, unless it's being checked.
    #expect(await storage.droppable(.critical, started: [2], checking: [2]).isEmpty)
    let unchecked = await storage.droppable(.critical, started: [2], checking: [])
    #expect(unchecked == [2])
    await storage.drop(unchecked)
    let stillHolds = await storage.holds(2)
    #expect(budget.reserved(by: "t") == 2 * Self.mb && !stillHolds)
    // What arrives for a piece without room isn't kept.
    try await storage.write(piece: 2, offset: 0, data: Data(count: PiecePicker.blockSize))
    #expect(!(await storage.holds(2)))
    // While memory is short, the window stays small.
    budget.setPressure(.critical)
    _ = await storage.window()
    #expect((budget.reserved(by: "t") ?? 0) <= 6 * Self.mb)
    budget.setPressure(.normal)
    destination.letGo()
    while await transfer.step() {}
    #expect(destination.arrived == 20 * Self.mb)
    await transfer.stop()
  }

  // MARK: A whole session

  /// Room for one at a time: each needs a piece and what its destination keeps, which the test destination doesn't say,
  /// so it's the usual 16 MB.
  @Test func transfersWaitInTheQueueForMemoryAndGiveItBackWhenTheyStop() async throws {
    let setup = try await DestinationTests.Setup()
    defer { setup.workspace.cleanup() }
    defer { Task { [seeder = setup.seeder] in await seeder.shutdown() } }
    let (other, otherID) = try await Self.secondTorrent(setup)

    let session = Self.session(setup.workspace, limit: 32 * Self.mb)
    defer { Task { await session.shutdown() } }
    let destination = DestinationTests.Destination(delay: .milliseconds(1))
    session.setDestinations { _ in .ready(destination) { _ in false } }
    await session.start()
    _ = try await session.add(torrentFile: setup.torrent, options: DestinationTests.added())
    await session.setLimits(setup.id, download: 100_000, upload: nil)
    await setup.connect(session)
    _ = try await DestinationTests.wait(session, setup.id) { $0.activity == .downloading }
    _ = try await session.add(torrentFile: other, options: DestinationTests.added())
    await session.setLimits(otherID, download: 100_000, upload: nil)
    await session.addPeer(otherID, address: PeerAddress(host: "127.0.0.1", port: await setup.seeder.listeningPort))
    // The second one waits in the queue, and says why.
    let waiting = try await DestinationTests.wait(session, otherID) { $0.activity == .queuedForDownload && $0.notice != nil }
    #expect(waiting.notice == StreamingStorage.waitingNotice)
    #expect(!session.memoryBudget.isOpen(otherID.rawValue))

    // Pausing gives everything back at once, and the other one starts.
    await session.pause([setup.id])
    _ = try await DestinationTests.wait(session, setup.id) { $0.activity == .paused }
    #expect(!session.memoryBudget.isOpen(setup.id.rawValue))
    _ = try await DestinationTests.wait(session, otherID) { $0.activity == .downloading }
    await session.resume([setup.id])
    _ = try await DestinationTests.wait(session, setup.id) { $0.activity == .queuedForDownload && $0.notice == StreamingStorage.waitingNotice }

    // Both arrive in the end, one after the other.
    await session.setLimits(otherID, download: nil, upload: nil)
    _ = try await DestinationTests.wait(session, otherID) { $0.isComplete }
    await session.setLimits(setup.id, download: nil, upload: nil)
    await setup.connect(session)
    _ = try await DestinationTests.wait(session, setup.id) { $0.isComplete }
    #expect(session.memoryBudget.usage.peak <= 32 * Self.mb)
    await session.remove([setup.id, otherID], deleteData: false)
    // Peers that were just let go of give back theirs a moment later.
    for _ in 0..<3_000 where session.memoryBudget.reserved != 0 { try await Task.sleep(for: .milliseconds(10)) }
    // Only uTP keeps its promise, for as long as the session runs.
    #expect(session.memoryBudget.reserved == 0 && session.memoryBudget.usage.promised == UTPMemory.guaranteed)
    await session.shutdown()
    await setup.seeder.shutdown()
  }

  @Test func aSeriousWarningLetsOneTransferGoOnAndTheOthersFollow() async throws {
    let setup = try await DestinationTests.Setup()
    defer { setup.workspace.cleanup() }
    defer { Task { [seeder = setup.seeder] in await seeder.shutdown() } }
    let (other, otherID) = try await Self.secondTorrent(setup)

    let session = Self.session(setup.workspace, limit: 256 * Self.mb)
    defer { Task { await session.shutdown() } }
    let destination = DestinationTests.Destination(delay: .milliseconds(1))
    session.setDestinations { _ in .ready(destination) { _ in false } }
    await session.start()
    for (torrent, id) in [(setup.torrent, setup.id), (other, otherID)] {
      _ = try await session.add(torrentFile: torrent, options: DestinationTests.added())
      await session.setLimits(id, download: 50_000, upload: nil)
      await session.addPeer(id, address: PeerAddress(host: "127.0.0.1", port: await setup.seeder.listeningPort))
      _ = try await DestinationTests.wait(session, id) { $0.activity == .downloading }
    }
    await session.memoryPressure(.critical)
    #expect(session.memoryBudget.limit == 64 * Self.mb)
    // The one that comes first in the queue goes on, and the other waits, saying why.
    _ = try await DestinationTests.wait(session, otherID) { $0.activity == .queuedForDownload && $0.notice == TorrentController.shortOfMemoryNotice }
    #expect(!session.memoryBudget.isOpen(otherID.rawValue))
    #expect(try await DestinationTests.wait(session, setup.id) { _ in true }.activity == .downloading)
    await session.memoryPressure(.normal)
    for id in [setup.id, otherID] { await session.setLimits(id, download: nil, upload: nil) }
    _ = try await DestinationTests.wait(session, otherID) { $0.activity == .downloading || $0.isComplete }
    await session.addPeer(otherID, address: PeerAddress(host: "127.0.0.1", port: await setup.seeder.listeningPort))
    for id in [setup.id, otherID] { _ = try await DestinationTests.wait(session, id) { $0.isComplete } }
    let report = await session.memoryUsage()
    #expect(report.pressure == .normal && report.peak <= 256 * Self.mb && !report.lines.isEmpty)
    await session.shutdown()
    await setup.seeder.shutdown()
  }

  // MARK: Helpers

  /// The same files under another name, shared by the seeder too, with pieces of another size.
  private static func secondTorrent(_ setup: DestinationTests.Setup) async throws -> (Data, TorrentID) {
    let copy = setup.workspace.seedDirectory.appending(path: "Second Album")
    try FileManager.default.copyItem(at: setup.content, to: copy)
    var options = TorrentCreator.Options()
    options.pieceLength = 64 * 1024
    let torrent = try TorrentCreator().create(from: copy, options: options)
    let id = try await setup.seeder.add(torrentFile: torrent)
    try await LoopbackTransferTests.waitForCompletion(setup.seeder, id: id)
    return (torrent, id)
  }

  /// A session whose memory is limited, and that doesn't listen to the computer it runs on.
  private static func session(_ workspace: LoopbackTransferTests.Workspace, limit: Int) -> TorrentSession {
    var configuration = SessionConfiguration(downloadDirectory: workspace.leechDirectory)
    configuration.listenPort = UInt16.random(in: 40000...60000)
    configuration.dhtEnabled = false
    configuration.lpdEnabled = false
    configuration.memory = MemorySettings(limit: limit, followsSystem: false)
    return TorrentSession(configuration: configuration, databaseURL: workspace.root.appending(path: "memory.sqlite"))
  }

  /// A torrent of files full of zeros, which is quick to make in any size. Pieces that are never downloaded needn't have
  /// their real hashes.
  static func zeros(files lengths: [Int], pieceLength: Int, hashed: Bool = true) throws -> TorrentInfo {
    let total = lengths.reduce(0, +), count = (total + pieceLength - 1) / pieceLength
    let full = hashed ? Hashing.sha1(Data(count: pieceLength)) : Data(count: 20)
    var hashes = Data()
    for index in 0..<count {
      let size = min(pieceLength, total - index * pieceLength)
      hashes += size == pieceLength || !hashed ? full : Hashing.sha1(Data(count: size))
    }
    var info: [Data: BencodeValue] = [
      Data("name".utf8): .bytes(Data("Zeros".utf8)), Data("piece length".utf8): .integer(Int64(pieceLength)), Data("pieces".utf8): .bytes(hashes),
    ]
    if lengths.count == 1 {
      info[Data("length".utf8)] = .integer(Int64(total))
    } else {
      info[Data("files".utf8)] = .list(
        lengths.enumerated().map { index, length in
          .dictionary([Data("length".utf8): .integer(Int64(length)), Data("path".utf8): .list([.bytes(Data("\(index).bin".utf8))])])
        })
    }
    return try TorrentInfo.parse(rawInfo: Bencode.encode(.dictionary(info)))
  }

  /// Counts what arrives and keeps nothing. A slow one keeps what it's given, like a service that takes long to say it
  /// has it, and takes no more while it keeps `need` bytes, until it's let go.
  final class Destination: TorrentDestination {
    struct State {
      var arrived = 0
      var isSlow: Bool
      var held: [MemoryHold] = []
      var heldBytes = 0
    }
    let need: Int
    let state: Locked<State>

    init(need: Int, isSlow: Bool = false) {
      self.need = need
      state = Locked(State(isSlow: isSlow))
    }

    var arrived: Int { state.withLock { $0.arrived } }

    func letGo() {
      let held = state.withLock { state -> [MemoryHold] in
        defer {
          state.isSlow = false
          state.held = []
          state.heldBytes = 0
        }
        return state.held
      }
      for hold in held { hold.release() }
    }

    func open(_ path: [String], size: Int64, resuming checkpoint: Data?) async throws -> any TorrentFileSink {
      // It finds the transfer's account the way a cloud destination does.
      #expect(TransferMemoryScope.current != nil)
      return Sink(owner: self)
    }

    func delete(_ path: [String], size: Int64, place: String?) async throws {}

    struct Sink: TorrentFileSink {
      let owner: Destination
      var start: Int64 { 0 }
      var place: String { "" }
      var memoryNeed: Int { owner.need }

      func write(_ data: Data) async throws { owner.state.withLock { $0.arrived += data.count } }

      func write(_ data: Data, counted hold: MemoryHold) async throws {
        // Like a writer that waits for its parts to arrive before it takes more.
        while owner.state.withLock({ $0.isSlow && $0.heldBytes >= owner.need }) { try await Task.sleep(for: .milliseconds(2)) }
        let isKept = owner.state.withLock { state -> Bool in
          state.arrived += data.count
          guard state.isSlow else { return false }
          state.held.append(hold)
          state.heldBytes += hold.bytes
          return true
        }
        if !isKept { hold.release() }
      }

      func finish() async throws {}
      func cancel() async {}
      func checkpoint() async -> Data? { nil }
    }
  }

  /// One transfer to a destination, with the queue, the controller and the peers played by the test.
  final class Transfer: Sendable {
    let owner: String
    let info: TorrentInfo
    let budget: MemoryBudget
    let storage: StreamingStorage
    private let state: Locked<(isFinished: Bool, failure: String?)>
    private let isStopped = Locked(false)

    init(_ owner: String, _ info: TorrentInfo, to destination: Destination, in budget: MemoryBudget) {
      let state = Locked<(isFinished: Bool, failure: String?)>((false, nil))
      self.owner = owner
      self.info = info
      self.budget = budget
      self.state = state
      storage = StreamingStorage(
        info: info, destination: destination, progress: StreamProgress(), memory: TransferMemory(budget: budget, owner: owner), isTemporary: { _ in false }
      ) { event in
        switch event {
        case .finished: state.withLock { $0.isFinished = true }
        case .failed(let message, _), .piecesTooLarge(let message): state.withLock { $0.failure = message }
        default: break
        }
      }
    }

    var isFinished: Bool { state.withLock { $0.isFinished } }
    var failure: String? { state.withLock { $0.failure } }

    /// Waits in the queue until what it needs can be promised, as the session's queue does. False if its pieces don't fit.
    func start() async throws -> Bool {
      guard case .memory(let need) = StreamingStorage.route(pieceLength: info.pieceLength, in: budget) else { return false }
      while !budget.open(owner, guaranteed: need) { try await Task.sleep(for: .milliseconds(2)) }
      await storage.begin(wanted: Set(info.files.indices))
      return true
    }

    /// Delivers what the window asks for, every block of it, and checks each piece. False once everything has arrived.
    @discardableResult
    func step() async -> Bool {
      if isFinished { return false }
      let window = await storage.window()
      for piece in window {
        let size = info.pieceSize(piece)
        for offset in stride(from: 0, to: size, by: PiecePicker.blockSize) {
          try? await storage.write(piece: piece, offset: offset, data: Data(count: min(PiecePicker.blockSize, size - offset)))
        }
        #expect(await storage.verify(piece: piece, info: info))
        await storage.accept(piece: piece)
      }
      if window.isEmpty { try? await Task.sleep(for: .milliseconds(1)) }
      return !isFinished
    }

    func run() async throws {
      guard try await start() else { return }
      while await step() {
        if let failure {
          Issue.record("\(owner) stopped: \(failure)")
          break
        }
      }
      await stop()
    }

    /// Stops as the controller does: the account closes first, so everything goes back at once.
    func stop() async {
      let wasStopped = isStopped.withLock { s -> Bool in
        defer { s = true }
        return s
      }
      guard !wasStopped else { return }
      budget.close(owner)
      await storage.closeAll()
    }
  }
}
