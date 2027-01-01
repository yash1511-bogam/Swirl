import Foundation
import Synchronization

/// What a session's transfers share for reading their files: the cache for uploads, how fast checks may go on this device
/// now, and the session's look for finished downloads whose regular check is due.
final class DiskReading: Sendable {
  let cache: ReadCache
  let pace = CheckPace()
  /// The session's look for due regular checks (TorrentSession+Checking.swift).
  let schedule = Mutex<Task<Void, Never>?>(nil)

  init(memory: MemoryBudget) { cache = ReadCache(memory: memory) }
}

/// Parts of pieces read from disk for uploads, kept in memory for the peers who ask for them next.
///
/// A peer asks for a piece block by block, 16 KiB at a time, and usually for the next blocks before it has the first. When
/// it has asked for more of a piece already, a whole extent of 256 KiB is read at once instead of each block alone. Extents
/// that several peers want stay, so that a piece that's in demand is read from disk only a few times however many peers
/// get it. Which ones leave is decided by how often others came back for them, not only by when they were last used: new
/// extents wait in a small queue, those that another peer asked for while there go on to the main one, and those nobody
/// came back for leave first (like S3-FIFO). An extent that's read while another peer waits for it is read once for both.
///
/// Everything it keeps is counted in the memory budget, at most a quarter of what may be used, and only what's free right
/// now: others never wait for the cache, and it gives back what it has while they do. At the system's first warning about
/// memory, it lets go of everything, and keeps nothing until the warning is over.
final class ReadCache: Sendable {
  static let extent = 256 << 10
  /// The account in the memory budget, by the name the memory report shows.
  static let account = "Read cache"
  /// How long an extent that nobody asks for stays, such as one of a transfer that stopped.
  static let idle: Duration = .seconds(120)
  static let ghostLimit = 4096

  struct Key: Hashable, Sendable {
    var torrent: TorrentID
    var piece: Int
    var extent: Int
  }

  struct Statistics: Sendable, Hashable {
    var hits = 0
    /// Reads from disk, of extents and of single blocks.
    var reads = 0
    var bytesRead: Int64 = 0
    var evictions = 0
  }

  private struct Entry {
    var data: Data
    var hold: MemoryHold
    /// How often other peers came back for it, up to 3.
    var frequency = 0
    var lastPeer: PeerKey
    var isMain = false
    var generation: UInt64
    var used: ContinuousClock.Instant
  }

  /// A first-in, first-out list that doesn't move its items when the first one leaves.
  private struct Line {
    private var items: [(key: Key, generation: UInt64)] = []
    private var head = 0
    var isEmpty: Bool { head >= items.count }
    var count: Int { items.count - head }

    mutating func append(_ key: Key, _ generation: UInt64) { items.append((key, generation)) }

    mutating func popFirst() -> (key: Key, generation: UInt64)? {
      guard head < items.count else { return nil }
      defer {
        head += 1
        if head > 1024, head * 2 > items.count {
          items.removeFirst(head)
          head = 0
        }
      }
      return items[head]
    }

    mutating func removeAll() {
      items.removeAll()
      head = 0
    }
  }

  private struct State {
    var entries: [Key: Entry] = [:]
    var small = Line()
    var main = Line()
    var smallBytes = 0
    var mainBytes = 0
    /// Extents that left, or that were only read a block of, recently. One that's asked for again goes to the main queue.
    var ghosts: [Key: UInt64] = [:]
    var ghostLine = Line()
    /// Extents being read, and who waits for them.
    var flights: [Key: [CheckedContinuation<Data?, Never>]] = [:]
    var generation: UInt64 = 0
    var statistics = Statistics()
    var lastTidy = ContinuousClock.now
    /// What extents that are being read take already, which counts towards the cache's share too.
    var flying = 0
    var bytes: Int { smallBytes + mainBytes }
  }

  private let state = Mutex(State())
  private let memory: MemoryBudget
  /// The most it keeps, for tests. Otherwise a quarter of what the budget allows now.
  private let fixedCapacity: Int?
  private let handler = Mutex<UInt64?>(nil)

  init(memory: MemoryBudget, capacity: Int? = nil) {
    self.memory = memory
    fixedCapacity = capacity
    memory.open(Self.account, guaranteed: 0)
    let id = memory.onPressure { [weak self] level in
      if level > .normal { self?.clear() }
    }
    handler.withLock { $0 = id }
  }

  deinit {
    if let id = handler.withLock({ $0 }) { memory.removeHandler(id) }
  }

  var capacity: Int { fixedCapacity ?? memory.limit / 4 }
  var bytes: Int { state.withLock { $0.bytes } }
  var statistics: Statistics { state.withLock { $0.statistics } }

  /// Whether an extent is kept now.
  func contains(_ key: Key) -> Bool { state.withLock { $0.entries[key] != nil } }

  /// Pieces of a torrent that have extents kept now, those that peers came back for most first, for suggesting them to
  /// peers (BEP 6, TorrentController+Fast.swift).
  func cachedPieces(of torrent: TorrentID, limit: Int) -> [Int] {
    let ranked = state.withLock { s in
      s.entries.reduce(into: [Int: Int]()) { pieces, item in
        guard item.key.torrent == torrent else { return }
        pieces[item.key.piece] = max(pieces[item.key.piece] ?? 0, item.value.frequency + (item.value.isMain ? 4 : 0))
      }
    }
    return ranked.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(max(limit, 0)).map(\.key)
  }

  // MARK: Reading

  /// A block that a peer asked for, from the storage of a torrent on disk.
  /// - Parameter ahead: How many bytes after this block the peer has asked for already, in the same piece, one block after
  ///   the other.
  func block(_ request: BlockRequest, of torrent: TorrentID, peer: PeerKey, ahead: Int, from storage: any TorrentStorage) async -> Data? {
    // A transfer to the cloud reads from this device first, and else from there through this cache (CloudReadStorage.swift).
    if let cloud = storage as? CloudReadStorage { return await cloud.block(request, peer: peer, ahead: ahead, cache: self) }
    // A transfer to a destination keeps its pieces in memory already.
    guard let disk = storage as? DiskStorage else { return try? await storage.read(piece: request.piece, offset: request.offset, length: request.length) }
    let piece = request.piece
    return await block(request, of: torrent, peer: peer, ahead: ahead, pieceSize: disk.layout.pieceSize(piece)) { offset, length in
      try await disk.read(piece: piece, offset: offset, length: length)
    }
  }

  /// The same, with `read` for the bytes of the piece at an offset.
  func block(
    _ request: BlockRequest, of torrent: TorrentID, peer: PeerKey, ahead: Int, pieceSize: Int,
    read: @escaping @Sendable (_ offset: Int, _ length: Int) async throws -> Data?
  ) async -> Data? {
    let index = request.offset / Self.extent, start = index * Self.extent
    let end = min(start + Self.extent, pieceSize)
    // A block across two extents comes from disk by itself. Peers that ask for 16 KiB blocks never do that.
    guard request.offset >= 0, request.length > 0, request.offset + request.length <= end else { return await direct(request, read) }
    let key = Key(torrent: torrent, piece: request.piece, extent: index)
    let within = request.offset - start

    enum Step: Sendable { case hit(Data), wait, lead(MemoryHold), direct }
    let step = state.withLock { s -> Step in
      let now = ContinuousClock.now
      if now - s.lastTidy >= .seconds(2) { tidy(&s, now: now) }
      if var entry = s.entries[key] {
        // Another peer coming back is what counts, not the same one asking for its next block.
        if entry.lastPeer != peer {
          entry.frequency = min(entry.frequency + 1, 3)
          entry.lastPeer = peer
        }
        entry.used = now
        s.entries[key] = entry
        s.statistics.hits += 1
        return .hit(entry.data)
      }
      if s.flights[key] != nil { return .wait }
      // Worth keeping when the peer asked for more of it, or someone asked for it shortly before.
      guard ahead > 0 || s.ghosts[key] != nil, memory.pressure == .normal, let hold = room(end - start, &s) else {
        remember(key, &s)
        return .direct
      }
      s.flights[key] = []
      s.flying += end - start
      return .lead(hold)
    }

    switch step {
    case .hit(let data):
      return Self.slice(data, within, request.length)
    case .direct:
      return await direct(request, read)
    case .wait:
      let data = await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
        let ready: Data?? = state.withLock { s in
          if s.flights[key] != nil {
            s.flights[key]?.append(continuation)
            return .none
          }
          // It arrived meanwhile, or couldn't be read.
          return .some(s.entries[key]?.data)
        }
        if let ready { continuation.resume(returning: ready) }
      }
      guard let data else { return await direct(request, read) }
      // It came from disk once, for whoever read it first.
      state.withLock { $0.statistics.hits += 1 }
      return Self.slice(data, within, request.length)
    case .lead(let hold):
      let data = try? await read(start, end - start)
      let isWhole = data?.count == end - start
      let (waiting, isKept) = state.withLock { s -> ([CheckedContinuation<Data?, Never>], Bool) in
        s.statistics.reads += 1
        s.statistics.bytesRead += Int64(end - start)
        s.flying -= end - start
        let waiting = s.flights.removeValue(forKey: key) ?? []
        // A warning that came while it was read means that nothing is kept.
        guard let data, isWhole, memory.pressure == .normal else { return (waiting, false) }
        insert(key, data, hold, peer, &s)
        return (waiting, true)
      }
      if !isKept { hold.release() }
      for one in waiting { one.resume(returning: isWhole ? data : nil) }
      guard let data, isWhole else { return await direct(request, read) }
      return Self.slice(data, within, request.length)
    }
  }

  private func direct(_ request: BlockRequest, _ read: @Sendable (Int, Int) async throws -> Data?) async -> Data? {
    state.withLock { s in
      s.statistics.reads += 1
      s.statistics.bytesRead += Int64(request.length)
    }
    return try? await read(request.offset, request.length)
  }

  private static func slice(_ data: Data, _ offset: Int, _ length: Int) -> Data? {
    guard offset >= 0, length > 0, offset + length <= data.count else { return nil }
    let start = data.startIndex + offset
    return Data(data[start..<(start + length)])
  }

  // MARK: Keeping and letting go

  /// Room for an extent: within the cache's share, made by letting go of its own least wanted extents first, and only
  /// what the budget has free right now.
  private func room(_ bytes: Int, _ s: inout State) -> MemoryHold? {
    let capacity = capacity
    // Extents being read may take all of it already, and then letting go of the others wouldn't help.
    guard s.flying + bytes <= capacity else { return nil }
    while s.bytes + s.flying + bytes > capacity, evictOne(&s, capacity) {}
    guard s.bytes + s.flying + bytes <= capacity else { return nil }
    if let hold = memory.takeNow(bytes, for: Self.account, as: .cache) { return hold }
    // The budget is full or others wait: what the cache gives back goes to them first, and it keeps less.
    var freed = 0
    while freed < bytes, s.bytes > 0 {
      let before = s.bytes
      guard evictOne(&s, capacity) else { break }
      freed += before - s.bytes
    }
    return memory.takeNow(bytes, for: Self.account, as: .cache)
  }

  private func insert(_ key: Key, _ data: Data, _ hold: MemoryHold, _ peer: PeerKey, _ s: inout State) {
    s.generation += 1
    // One that was here shortly before is wanted more than a new one.
    let isMain = s.ghosts.removeValue(forKey: key) != nil
    s.entries[key] = Entry(data: data, hold: hold, lastPeer: peer, isMain: isMain, generation: s.generation, used: .now)
    if isMain {
      s.main.append(key, s.generation)
      s.mainBytes += data.count
    } else {
      s.small.append(key, s.generation)
      s.smallBytes += data.count
    }
  }

  /// Lets go of one extent. The small queue goes first while it holds more than a tenth: what nobody came back for leaves,
  /// and what others did want moves on to the main queue. There, what was wanted again gets another round.
  private func evictOne(_ s: inout State, _ capacity: Int) -> Bool {
    if s.smallBytes > capacity / 10 || s.mainBytes == 0, evictSmall(&s) { return true }
    return evictMain(&s) || evictSmall(&s)
  }

  private func evictSmall(_ s: inout State) -> Bool {
    while let (key, generation) = s.small.popFirst() {
      guard var entry = s.entries[key], entry.generation == generation, !entry.isMain else { continue }
      s.smallBytes -= entry.data.count
      if entry.frequency > 0 {
        entry.isMain = true
        entry.frequency = 0
        s.entries[key] = entry
        s.main.append(key, generation)
        s.mainBytes += entry.data.count
        continue
      }
      drop(key, entry, &s)
      return true
    }
    return false
  }

  private func evictMain(_ s: inout State) -> Bool {
    while let (key, generation) = s.main.popFirst() {
      guard var entry = s.entries[key], entry.generation == generation, entry.isMain else { continue }
      if entry.frequency > 0 {
        entry.frequency -= 1
        s.entries[key] = entry
        s.main.append(key, generation)
        continue
      }
      s.mainBytes -= entry.data.count
      drop(key, entry, &s)
      return true
    }
    return false
  }

  private func drop(_ key: Key, _ entry: Entry, _ s: inout State) {
    s.entries[key] = nil
    entry.hold.release()
    s.statistics.evictions += 1
    remember(key, &s)
  }

  /// Notes an extent that isn't kept, so that it's kept when it's asked for again soon.
  private func remember(_ key: Key, _ s: inout State) {
    guard s.ghosts[key] == nil else { return }
    s.generation += 1
    s.ghosts[key] = s.generation
    s.ghostLine.append(key, s.generation)
    while s.ghosts.count > Self.ghostLimit || s.ghostLine.count > 2 * Self.ghostLimit, let (old, generation) = s.ghostLine.popFirst() {
      if s.ghosts[old] == generation { s.ghosts[old] = nil }
    }
  }

  /// Every few seconds: extents nobody asked for in a while leave, and while others wait for memory, half of the rest does.
  private func tidy(_ s: inout State, now: ContinuousClock.Instant) {
    s.lastTidy = now
    for (key, entry) in s.entries where now - entry.used > Self.idle { forget(key, entry, &s) }
    guard s.bytes > 0, memory.usage.waiting > 0 else { return }
    let target = s.bytes / 2
    while s.bytes > target, evictOne(&s, capacity) {}
  }

  private func forget(_ key: Key, _ entry: Entry, _ s: inout State) {
    s.entries[key] = nil
    if entry.isMain { s.mainBytes -= entry.data.count } else { s.smallBytes -= entry.data.count }
    entry.hold.release()
  }

  /// Lets go of everything, such as when the system is short of memory.
  func clear() {
    state.withLock { s in
      for (key, entry) in s.entries { forget(key, entry, &s) }
      s.small.removeAll()
      s.main.removeAll()
    }
  }

  /// Lets go of a torrent's extents, such as before its files are checked again.
  func forget(_ torrent: TorrentID) {
    state.withLock { s in
      for (key, entry) in s.entries where key.torrent == torrent { forget(key, entry, &s) }
    }
  }
}
