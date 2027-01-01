import Foundation

/// Identifies a peer connection within a torrent.
public typealias PeerKey = UInt64

public struct BlockRequest: Sendable, Hashable, CustomStringConvertible {
  public var piece: Int
  public var offset: Int
  public var length: Int
  public init(piece: Int, offset: Int, length: Int) {
    self.piece = piece
    self.offset = offset
    self.length = length
  }
  public var description: String { "piece \(piece) @\(offset)+\(length)" }
}

public enum FilePriority: Int, Sendable, Codable, CaseIterable, Comparable {
  case skip = 0
  case low = 1
  case normal = 4
  case high = 6
  case highest = 7

  public static func < (lhs: FilePriority, rhs: FilePriority) -> Bool { lhs.rawValue < rhs.rawValue }
}

public enum PieceSelectionMode: String, Sendable, Codable {
  /// Rarest pieces first, which keeps swarms healthy.
  case rarestFirst
  /// Lowest piece index first, so files complete in order.
  case sequential
}

/// Chooses which blocks to request from which peers.
///
/// Order of preference:
/// 1. Pieces inside the streaming deadline window, in playback order.
/// 2. Pieces already in progress, so partially downloaded pieces complete quickly.
/// 3. Pieces the peer suggested (BEP 6).
/// 4. New pieces by priority, then rarest-first or sequential order.
/// 5. In end-game, blocks already requested from slower peers.
public struct PiecePicker: Sendable {
  public static let blockSize = 16 * 1024

  public let pieceCount: Int
  public let pieceLength: Int
  public let lastPieceLength: Int
  public private(set) var have: Bitfield
  public private(set) var availability: [UInt16]
  var priorities: [UInt8]
  var partials: [Int: Partial] = [:]
  var verifying: Set<Int> = []
  public var mode: PieceSelectionMode = .rarestFirst
  /// Pieces needed soon by a streaming reader, fetched first and in order.
  public var deadlineWindow: Range<Int>?
  /// The only pieces that may be asked for now, in order: for a transfer whose pieces are kept in memory, those that have
  /// room for all of their blocks. Nothing else is started, so no piece ever arrives without its room.
  public var allowedPieces: [Int]?
  /// Pieces that can't be checked yet, so they aren't asked for: anybody could send anything.
  public var uncheckable: Bitfield?
  /// Which blocks of pieces that pass on block by block may be asked for: those that have room in memory.
  public var blockWindows: [Int: BlockWindow] = [:]
  /// Pieces that failed their check, asked for from one peer at a time, so that the next check tells who sent what.
  public private(set) var oneSource: Set<Int> = []
  /// Pieces that nobody is asked for now, such as while a file is copied from another torrent (BEP 38).
  public var held: Set<Int> = []

  enum BlockState: Equatable, Sendable {
    case missing
    case requested([PeerKey])
    case received
  }

  struct Partial: Sendable {
    var blocks: [BlockState]
    var received = 0
    var contributors: Set<PeerKey> = []
  }

  public struct ReceiveResult: Sendable {
    /// True when the block had already been received (wasted bytes).
    public var isDuplicate: Bool
    /// Other peers the block was also requested from; send them CANCEL.
    public var cancelFrom: [PeerKey]
    /// True when every block of the piece has arrived and it is ready to verify.
    public var pieceComplete: Bool
  }

  public init(pieceCount: Int, pieceLength: Int, lastPieceLength: Int, have: Bitfield? = nil) {
    self.pieceCount = pieceCount
    self.pieceLength = pieceLength
    self.lastPieceLength = lastPieceLength
    self.have = have ?? Bitfield(count: pieceCount)
    availability = Array(repeating: 0, count: pieceCount)
    priorities = Array(repeating: UInt8(FilePriority.normal.rawValue), count: pieceCount)
  }

  public func size(ofPiece index: Int) -> Int { index == pieceCount - 1 ? lastPieceLength : pieceLength }

  public func blockCount(ofPiece index: Int) -> Int {
    (size(ofPiece: index) + Self.blockSize - 1) / Self.blockSize
  }

  // MARK: Priorities

  public mutating func setPriorities(_ values: [UInt8]) {
    precondition(values.count == pieceCount)
    priorities = values
  }

  public func priority(ofPiece index: Int) -> UInt8 { priorities[index] }
  public func isWanted(_ index: Int) -> Bool { priorities[index] > 0 && !have[index] }

  /// Bytes of wanted pieces that are not yet verified.
  public var wantedBytesRemaining: Int64 {
    var total: Int64 = 0
    for i in 0..<pieceCount where isWanted(i) { total += Int64(size(ofPiece: i)) }
    return total
  }

  /// Whether every wanted piece has been downloaded and verified.
  public var isFinished: Bool {
    for i in 0..<pieceCount where isWanted(i) { return false }
    return true
  }

  public var piecesInProgress: Set<Int> { Set(partials.keys) }

  /// Pieces whose blocks have all arrived and that are being checked now.
  public var piecesBeingChecked: Set<Int> { verifying }

  /// Fraction of each in-progress piece received, for the pieces view.
  public func progress(ofPiece index: Int) -> Double {
    if have[index] { return 1 }
    guard let partial = partials[index] else { return 0 }
    return Double(partial.received) / Double(max(partial.blocks.count, 1))
  }

  // MARK: Availability

  public mutating func peerHas(_ bitfield: Bitfield) {
    guard bitfield.count == pieceCount else { return }
    if bitfield.isComplete {
      for i in 0..<pieceCount where availability[i] < .max { availability[i] += 1 }
    } else {
      for i in bitfield.setIndices where availability[i] < .max { availability[i] += 1 }
    }
  }

  public mutating func peerHas(piece index: Int) {
    guard index >= 0, index < pieceCount, availability[index] < .max else { return }
    availability[index] += 1
  }

  public mutating func peerLost(_ bitfield: Bitfield) {
    guard bitfield.count == pieceCount else { return }
    for i in bitfield.setIndices where availability[i] > 0 { availability[i] -= 1 }
  }

  /// A peer no longer has a piece (BEP 54).
  public mutating func peerLost(piece index: Int) {
    guard index >= 0, index < pieceCount, availability[index] > 0 else { return }
    availability[index] -= 1
  }

  /// Distributed copies: how many full copies of the wanted data the connected swarm holds.
  public var distributedCopies: Double {
    guard pieceCount > 0 else { return 0 }
    var minimum = UInt16.max
    for i in 0..<pieceCount {
      let available = availability[i] + (have[i] ? 1 : 0)
      minimum = min(minimum, available)
    }
    let base = Double(minimum)
    let above = (0..<pieceCount).filter { availability[$0] + (have[$0] ? 1 : 0) > minimum }.count
    return base + Double(above) / Double(pieceCount)
  }

  // MARK: Picking

  func isCheckable(_ piece: Int) -> Bool { uncheckable?[piece] != true && (held.isEmpty || !held.contains(piece)) }

  /// The blocks of a piece that may be asked for: all of them, or for a piece that passes on block by block, those with room.
  func askable(_ piece: Int) -> Range<Int> {
    let all = 0..<blockCount(ofPiece: piece)
    return blockWindows[piece].map { $0.allowed.clamped(to: all) } ?? all
  }

  /// - Parameters:
  ///   - suggested: Pieces the peer suggested (BEP 6), started before others once those in progress have their blocks.
  ///   - endGame: Whether to ask for blocks that others were asked for already when nothing else is left. The controller
  ///     says no when it chooses those itself, only the ones that are late (`lateBlocks`).
  public mutating func nextRequests(for peer: PeerKey, peerHas: Bitfield, limit: Int, suggested: [Int] = [], endGame: Bool = true)
    -> [BlockRequest]
  {
    guard limit > 0, peerHas.count == pieceCount else { return [] }
    var result: [BlockRequest] = []

    if let allowedPieces {
      for piece in allowedPieces where result.count < limit {
        guard isWanted(piece), peerHas[piece], !verifying.contains(piece), isCheckable(piece) else { continue }
        take(from: piece, for: peer, limit: limit, into: &result)
      }
      if result.isEmpty, endGame { self.endGame(for: peer, peerHas: peerHas, limit: limit, into: &result) }
      return result
    }

    // 1. Streaming deadline window.
    if let window = deadlineWindow {
      for piece in window.clamped(to: 0..<pieceCount) where result.count < limit {
        guard isWanted(piece), peerHas[piece], !verifying.contains(piece), isCheckable(piece) else { continue }
        take(from: piece, for: peer, limit: limit, into: &result)
      }
      if result.count >= limit { return result }
    }

    // 2. Pieces already in progress: highest priority first, then nearest completion.
    let ordered = partials.keys
      .filter { peerHas[$0] && !verifying.contains($0) }
      .sorted { a, b in
        let pa = priorities[a], pb = priorities[b]
        if pa != pb { return pa > pb }
        let ra = partials[a]!.received, rb = partials[b]!.received
        if ra != rb { return ra > rb }
        return a < b
      }
    for piece in ordered where result.count < limit {
      take(from: piece, for: peer, limit: limit, into: &result)
    }

    // 3. Pieces the peer suggested, which it can send quickly, such as from its cache.
    for piece in suggested where result.count < limit {
      guard piece >= 0, piece < pieceCount, isWanted(piece), peerHas[piece], partials[piece] == nil, isCheckable(piece) else { continue }
      take(from: piece, for: peer, limit: limit, into: &result)
    }

    // 4. New pieces.
    // `take` makes the piece's blocks, as a piece that passes on block by block needs them.
    while result.count < limit, let piece = chooseNewPiece(peerHas: peerHas) {
      take(from: piece, for: peer, limit: limit, into: &result)
    }

    // 5. End-game: everything is requested, so race slow peers for the remaining blocks.
    if result.isEmpty, endGame {
      self.endGame(for: peer, peerHas: peerHas, limit: limit, into: &result)
    }
    return result
  }

  /// Whether another peer has blocks of a piece that comes from one peer at a time (`askFromOne`) in flight.
  func isHeldByOther(_ piece: Int, _ peer: PeerKey) -> Bool {
    guard oneSource.contains(piece), let partial = partials[piece] else { return false }
    return partial.blocks.contains { state in
      if case .requested(let owners) = state { return !owners.contains(peer) }
      return false
    }
  }

  private mutating func take(from piece: Int, for peer: PeerKey, limit: Int, into result: inout [BlockRequest]) {
    // Once one peer has it, the others leave it, so that the next check says who sent it.
    if isHeldByOther(piece, peer) { return }
    if partials[piece] == nil {
      var partial = Partial(blocks: Array(repeating: .missing, count: blockCount(ofPiece: piece)))
      // Blocks that aren't needed count as arrived, so that the piece is complete without them.
      if let needed = blockWindows[piece]?.needed {
        for block in partial.blocks.indices where !needed.contains(block) {
          partial.blocks[block] = .received
          partial.received += 1
        }
      }
      partials[piece] = partial
    }
    let pieceSize = size(ofPiece: piece)
    for block in askable(piece) where result.count < limit {
      guard partials[piece]!.blocks[block] == .missing else { continue }
      partials[piece]!.blocks[block] = .requested([peer])
      let offset = block * Self.blockSize
      result.append(BlockRequest(piece: piece, offset: offset, length: min(Self.blockSize, pieceSize - offset)))
    }
  }

  private func chooseNewPiece(peerHas: Bitfield) -> Int? {
    var best: Int?
    var bestPriority: UInt8 = 0
    var bestAvailability = UInt16.max
    var ties = 0
    var generator = SystemRandomNumberGenerator()
    for i in 0..<pieceCount {
      let priority = priorities[i]
      guard priority > 0, !have[i], peerHas[i], partials[i] == nil, isCheckable(i) else { continue }
      switch mode {
      case .sequential:
        if best == nil || priority > bestPriority {
          best = i
          bestPriority = priority
        }
      case .rarestFirst:
        let available = availability[i]
        if best == nil || priority > bestPriority || (priority == bestPriority && available < bestAvailability) {
          best = i
          bestPriority = priority
          bestAvailability = available
          ties = 1
        } else if priority == bestPriority, available == bestAvailability {
          // Reservoir sampling breaks ties uniformly so peers don't all chase the same piece.
          ties += 1
          if Int.random(in: 0..<ties, using: &generator) == 0 { best = i }
        }
      }
    }
    return best
  }

  private mutating func endGame(for peer: PeerKey, peerHas: Bitfield, limit: Int, into result: inout [BlockRequest]) {
    // Only enter end-game when no block anywhere is still unrequested.
    for (piece, partial) in partials where askable(piece).contains(where: { partial.blocks[$0] == .missing }) { return }
    for piece in partials.keys.sorted() where peerHas[piece] && !verifying.contains(piece) {
      let pieceSize = size(ofPiece: piece)
      for block in askable(piece) where result.count < limit {
        guard case .requested(var owners) = partials[piece]!.blocks[block], !owners.contains(peer), owners.count < 3
        else { continue }
        owners.append(peer)
        partials[piece]!.blocks[block] = .requested(owners)
        let offset = block * Self.blockSize
        result.append(BlockRequest(piece: piece, offset: offset, length: min(Self.blockSize, pieceSize - offset)))
      }
    }
  }

  // MARK: Events

  public mutating func received(_ request: BlockRequest, from peer: PeerKey) -> ReceiveResult {
    let block = request.offset / Self.blockSize
    guard var partial = partials[request.piece], partial.blocks.indices.contains(block) else {
      return ReceiveResult(isDuplicate: true, cancelFrom: [], pieceComplete: false)
    }
    var others: [PeerKey] = []
    switch partial.blocks[block] {
    case .received:
      return ReceiveResult(isDuplicate: true, cancelFrom: [], pieceComplete: false)
    case .requested(let owners):
      others = owners.filter { $0 != peer }
    case .missing:
      break
    }
    partial.blocks[block] = .received
    partial.received += 1
    partial.contributors.insert(peer)
    let complete = partial.received == partial.blocks.count
    partials[request.piece] = partial
    if complete { verifying.insert(request.piece) }
    return ReceiveResult(isDuplicate: false, cancelFrom: others, pieceComplete: complete)
  }

  /// Returns a block to the pool (peer choked us, rejected the request, or timed out).
  public mutating func cancel(_ request: BlockRequest, peer: PeerKey) {
    let block = request.offset / Self.blockSize
    guard var partial = partials[request.piece], partial.blocks.indices.contains(block),
      case .requested(var owners) = partial.blocks[block]
    else { return }
    owners.removeAll { $0 == peer }
    partial.blocks[block] = owners.isEmpty ? .missing : .requested(owners)
    partials[request.piece] = partial
  }

  /// Releases every outstanding request owned by a disconnected peer.
  public mutating func release(peer: PeerKey) {
    for piece in Array(partials.keys) {
      guard var partial = partials[piece] else { continue }
      var changed = false
      for i in partial.blocks.indices {
        if case .requested(var owners) = partial.blocks[i], owners.contains(peer) {
          owners.removeAll { $0 == peer }
          partial.blocks[i] = owners.isEmpty ? .missing : .requested(owners)
          changed = true
        }
      }
      if changed { partials[piece] = partial }
    }
  }

  public mutating func markVerified(_ piece: Int) {
    partials[piece] = nil
    verifying.remove(piece)
    oneSource.remove(piece)
    have[piece] = true
  }

  /// Asks for a piece from one peer at a time from now on, until it passes its check.
  public mutating func askFromOne(_ piece: Int) {
    guard piece >= 0, piece < pieceCount else { return }
    oneSource.insert(piece)
  }

  // MARK: End-game

  /// Whether every block that may be asked for now was asked for already, so that the last ones can only come sooner
  /// from a second peer.
  public var isInEndGame: Bool {
    !partials.contains { piece, partial in askable(piece).contains { partial.blocks[$0] == .missing } }
  }

  /// Blocks that were asked for and haven't arrived, of pieces this peer has, which it wasn't asked for itself and which
  /// at most one other peer was asked for. These are the ones another request could make arrive sooner.
  public func outstandingBlocks(peerHas: Bitfield, excluding peer: PeerKey, limit: Int) -> [(request: BlockRequest, owners: [PeerKey])] {
    guard peerHas.count == pieceCount, limit > 0 else { return [] }
    var result: [(request: BlockRequest, owners: [PeerKey])] = []
    for piece in partials.keys.sorted() where peerHas[piece] && !verifying.contains(piece) {
      let pieceSize = size(ofPiece: piece), blocks = partials[piece]!.blocks
      for block in askable(piece) {
        guard case .requested(let owners) = blocks[block], !owners.contains(peer), owners.count < 2 else { continue }
        let offset = block * Self.blockSize
        result.append((BlockRequest(piece: piece, offset: offset, length: min(Self.blockSize, pieceSize - offset)), owners))
        if result.count >= limit { return result }
      }
    }
    return result
  }

  /// Asks a second peer for a block that's late. False if it arrived or nobody waits for it anymore.
  public mutating func duplicate(_ request: BlockRequest, for peer: PeerKey) -> Bool {
    let block = request.offset / Self.blockSize
    guard var partial = partials[request.piece], partial.blocks.indices.contains(block), !verifying.contains(request.piece),
      case .requested(var owners) = partial.blocks[block], !owners.contains(peer), owners.count < 3
    else { return false }
    owners.append(peer)
    partial.blocks[block] = .requested(owners)
    partials[request.piece] = partial
    return true
  }

  /// Resets a piece that failed its hash check and returns the peers that sent it data.
  @discardableResult
  public mutating func markFailed(_ piece: Int) -> Set<PeerKey> {
    let contributors = partials[piece]?.contributors ?? []
    partials[piece] = nil
    verifying.remove(piece)
    have[piece] = false
    return contributors
  }

  /// Forgets what arrived of a piece that isn't kept any more, such as when memory runs short. It's asked for again from
  /// scratch, and blocks of it that still arrive count as wasted, so nothing incomplete is ever checked.
  /// - Returns: False for a piece that's being checked, which stays.
  @discardableResult
  public mutating func forget(_ piece: Int) -> Bool {
    guard !verifying.contains(piece) else { return false }
    partials[piece] = nil
    return true
  }

  /// Marks a piece as present without downloading it (resume data or a recheck).
  public mutating func setHave(_ piece: Int, _ value: Bool) {
    if value { partials[piece] = nil; verifying.remove(piece); oneSource.remove(piece) }
    have[piece] = value
  }

  public mutating func resetHave(_ bitfield: Bitfield) {
    precondition(bitfield.count == pieceCount)
    have = bitfield
    partials.removeAll()
    verifying.removeAll()
    oneSource.removeAll()
  }
}

/// The blocks of a piece that passes on block by block (BEP 52), by their number within the piece.
public struct BlockWindow: Sendable, Hashable {
  /// The ones that are still needed. Those before them were passed on already, and those after them are only padding.
  public var needed: Range<Int>
  /// The ones that may be asked for now, because they have room in memory. Within `needed`.
  public var allowed: Range<Int>

  public init(needed: Range<Int>, allowed: Range<Int>) {
    self.needed = needed
    self.allowed = allowed
  }
}
