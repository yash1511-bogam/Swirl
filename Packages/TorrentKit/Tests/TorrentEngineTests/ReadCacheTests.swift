import Foundation
import Synchronization
import Testing
@testable import TorrentEngine

/// Uploads read through one cache: a piece that many peers want is read from disk only a few times, what's kept stays
/// within the memory budget and goes at the first warning, and what others came back for stays longer than what nobody did.
@Suite("Reading for uploads")
struct ReadCacheTests {
  /// A disk that counts what was read from it, by piece. Every byte of a piece is the piece's number.
  final class CountingDisk: Sendable {
    private let reads = Mutex<[Int: Int]>([:])

    func read(_ piece: Int, _ offset: Int, _ length: Int) -> Data {
      reads.withLock { $0[piece, default: 0] += 1 }
      return Data(repeating: UInt8(truncatingIfNeeded: piece), count: length)
    }

    func count(_ piece: Int) -> Int { reads.withLock { $0[piece] ?? 0 } }
    var most: Int { reads.withLock { $0.values.max() ?? 0 } }
    var total: Int { reads.withLock { $0.values.reduce(0, +) } }
  }

  static let torrent = TorrentID(rawValue: String(repeating: "ab", count: 20))
  static let pieceSize = 256 << 10
  static let blockSize = 16 << 10

  /// One peer's requests: every block of every piece, the pieces in an order of its own, the blocks of each in order.
  static func requests(pieces: Int, seed: UInt64) -> [BlockRequest] {
    var order = Array(0..<pieces), state = seed &* 0x9E37_79B9_7F4A_7C15 | 1
    for index in order.indices.reversed() where index > 0 {
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      order.swapAt(index, Int((state >> 33) % UInt64(index + 1)))
    }
    return order.flatMap { piece in stride(from: 0, to: pieceSize, by: blockSize).map { BlockRequest(piece: piece, offset: $0, length: blockSize) } }
  }

  /// Plays a peer that keeps eight requests queued, as clients do, and checks every block it gets.
  static func play(_ cache: ReadCache, _ disk: CountingDisk, peer: PeerKey, pieces: Int) async -> Bool {
    let all = requests(pieces: pieces, seed: peer)
    for (n, request) in all.enumerated() {
      let ahead = TorrentController.queuedAhead(after: request, in: Array(all[(n + 1)...].prefix(8)))
      let data = await cache.block(request, of: torrent, peer: peer, ahead: ahead, pieceSize: pieceSize) { offset, length in
        disk.read(request.piece, offset, length)
      }
      guard let data, data.count == request.length, data.allSatisfy({ $0 == UInt8(truncatingIfNeeded: request.piece) }) else { return false }
    }
    return true
  }

  static func swarm(_ cache: ReadCache, _ disk: CountingDisk, peers: Int, pieces: Int) async -> Bool {
    await withTaskGroup(of: Bool.self) { group in
      for peer in 1...peers { group.addTask { await play(cache, disk, peer: PeerKey(peer), pieces: pieces) } }
      var isRight = true
      for await result in group { isRight = isRight && result }
      return isRight
    }
  }

  @Test func fiftyPeersReadEachPieceOnlyAFewTimes() async {
    let budget = MemoryBudget(limit: 256 << 20)
    let cache = ReadCache(memory: budget)
    let disk = CountingDisk()
    let pieces = 32
    #expect(await Self.swarm(cache, disk, peers: 50, pieces: pieces))
    // 50 peers took all of it, 800 times 16 blocks each, and each piece came from disk only a few times.
    #expect(disk.most <= 3)
    #expect(disk.total <= pieces * 3)
    #expect(cache.statistics.hits >= 50 * pieces * 16 - pieces * 3)
    #expect((budget.reserved(by: ReadCache.account) ?? 0) == cache.bytes)
    #expect(cache.bytes <= cache.capacity)
  }

  @Test func staysWithinTheBudget() async {
    let budget = MemoryBudget(limit: 2 << 20)
    let cache = ReadCache(memory: budget)
    let disk = CountingDisk()
    #expect(await Self.swarm(cache, disk, peers: 8, pieces: 16))
    // A quarter of the budget, which is two extents here.
    #expect(cache.capacity == 512 << 10)
    #expect(cache.bytes <= cache.capacity)
    #expect(budget.usage.peak <= budget.limit)
    #expect((budget.reserved(by: ReadCache.account) ?? 0) == cache.bytes)
  }

  @Test func givesEverythingBackAtTheFirstWarning() async {
    let budget = MemoryBudget(limit: 64 << 20)
    let cache = ReadCache(memory: budget)
    let disk = CountingDisk()
    #expect(await Self.play(cache, disk, peer: 1, pieces: 8))
    #expect(cache.bytes > 0)
    budget.setPressure(.warning)
    #expect(cache.bytes == 0)
    #expect((budget.reserved(by: ReadCache.account) ?? 0) == 0)
    // Nothing is kept while the warning lasts, and every block still arrives.
    #expect(await Self.play(cache, disk, peer: 2, pieces: 8))
    #expect(cache.bytes == 0)
  }

  /// An extent that other peers came back for outlasts many that were read once since, which it wouldn't by age alone.
  @Test func whatOthersWantedStaysLongest() async {
    let budget = MemoryBudget(limit: 64 << 20)
    let cache = ReadCache(memory: budget, capacity: 4 * ReadCache.extent)
    let disk = CountingDisk()
    func ask(_ piece: Int, by peer: PeerKey) async {
      _ = await cache.block(BlockRequest(piece: piece, offset: 0, length: Self.blockSize), of: Self.torrent, peer: peer, ahead: Self.blockSize, pieceSize: Self.pieceSize) {
        offset, length in disk.read(piece, offset, length)
      }
    }
    for peer: PeerKey in 1...3 { await ask(0, by: peer) }
    for piece in 1...20 { await ask(piece, by: 9) }
    await ask(0, by: 4)
    #expect(disk.count(0) == 1)
    #expect(cache.contains(ReadCache.Key(torrent: Self.torrent, piece: 0, extent: 0)))
    #expect(!cache.contains(ReadCache.Key(torrent: Self.torrent, piece: 1, extent: 0)))
    #expect(cache.bytes <= cache.capacity)
  }

  /// A single block that nobody asked to follow isn't worth an extent, unless someone asks for that extent again soon.
  @Test func keepsWhatIsAskedForAgain() async {
    let budget = MemoryBudget(limit: 64 << 20)
    let cache = ReadCache(memory: budget)
    let disk = CountingDisk()
    func ask(_ offset: Int, by peer: PeerKey) async -> Data? {
      await cache.block(BlockRequest(piece: 5, offset: offset, length: Self.blockSize), of: Self.torrent, peer: peer, ahead: 0, pieceSize: Self.pieceSize) {
        offset, length in disk.read(5, offset, length)
      }
    }
    #expect(await ask(0, by: 1)?.count == Self.blockSize)
    #expect(cache.bytes == 0)
    #expect(await ask(Self.blockSize, by: 2)?.count == Self.blockSize)
    #expect(cache.bytes == ReadCache.extent)
    #expect(await ask(2 * Self.blockSize, by: 3)?.count == Self.blockSize)
    #expect(disk.count(5) == 2)
  }

  @Test func knowsWhatAPeerAskedForNext() {
    let block = Self.blockSize
    let queue = [
      BlockRequest(piece: 1, offset: 2 * block, length: block), BlockRequest(piece: 2, offset: 0, length: block),
      BlockRequest(piece: 1, offset: block, length: block), BlockRequest(piece: 1, offset: 4 * block, length: block),
    ]
    // Blocks 1 and 2 follow block 0, and block 4 doesn't, because 3 is missing.
    #expect(TorrentController.queuedAhead(after: BlockRequest(piece: 1, offset: 0, length: block), in: queue) == 2 * block)
    #expect(TorrentController.queuedAhead(after: BlockRequest(piece: 3, offset: 0, length: block), in: queue) == 0)
  }
}
