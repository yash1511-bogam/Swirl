import Foundation

/// Long stretches for sources that have everything and are best at reading long runs, such as web seeds (BEP 19). A web
/// server's logs and disk prefer a few long reads to thousands of single blocks, so such a source is given blocks that
/// follow each other, across pieces, preferably where there's a long run of pieces that nobody has started, of large files
/// and of pieces that few peers have. Pieces that peers work on stay theirs until nothing else is left.
extension PiecePicker {
  /// Keys from here on belong to such sources. Peers are counted from 1, so they never reach them.
  public static let firstStretchKey: PeerKey = 1 << 63

  public static func isStretchSource(_ key: PeerKey) -> Bool { key >= firstStretchKey }

  /// How many blocks that others were asked for already one stretch takes at most, at the very end.
  static let duplicateStretch = 16

  /// The next stretch for `source`: blocks that follow each other without a gap, at most `limit` bytes, which it's asked
  /// for from now on. Nothing that peers were asked for, unless nothing else is left.
  ///
  /// - Parameters:
  ///   - has: The pieces the source can send, or nil for all of them.
  ///   - peers: How many peers are connected, which decides how much rarer a piece has to be to count as rarer (BEP 19).
  ///   - requests: How many requests a piece takes from this source, such as one for each file that's part of it. Pieces of
  ///     small files take many, and are left to peers where that's possible.
  public mutating func nextStretch(
    for source: PeerKey, has: Bitfield?, limit: Int, peers: Int, requests: (Int) -> Int = { _ in 1 }
  ) -> [BlockRequest] {
    guard limit > 0, pieceCount > 0, has.map({ $0.count == pieceCount }) ?? true else { return [] }
    let blocks = max(limit / Self.blockSize, 1)
    // Where a destination wants them, in its order: nothing else has room.
    if let allowedPieces {
      let allowed = Set(allowedPieces)
      for piece in allowedPieces where isFree(piece, for: source, has: has) {
        let run = claim(from: piece, for: source, blocks: blocks, within: allowed, has: has)
        if !run.isEmpty { return run }
      }
      return shared(for: source, has: has, blocks: blocks, within: allowed)
    }
    // What a player needs next, from where it is on.
    if let window = deadlineWindow?.clamped(to: 0..<pieceCount) {
      for piece in window where isFree(piece, for: source, has: has) {
        let run = claim(from: piece, for: source, blocks: blocks, within: nil, has: has)
        if !run.isEmpty { return run }
      }
    }
    let span = max(blocks * Self.blockSize / max(pieceLength, 1), 1)
    if let start = bestStart(for: source, has: has, span: span, peers: peers, requests: requests) {
      let run = claim(from: start, for: source, blocks: blocks, within: nil, has: has)
      if !run.isEmpty { return run }
    }
    return shared(for: source, has: has, blocks: blocks, within: nil)
  }

  /// Whether `source` still waits for this block, so that what it sends is used.
  public func isAwaited(_ request: BlockRequest, from source: PeerKey) -> Bool {
    let block = request.offset / Self.blockSize
    guard let partial = partials[request.piece], partial.blocks.indices.contains(block), case .requested(let owners) = partial.blocks[block]
    else { return false }
    return owners.contains(source)
  }

  /// Who sent blocks of a piece on its way, before it's checked.
  public func contributors(of piece: Int) -> Set<PeerKey> { partials[piece]?.contributors ?? [] }

  // MARK: Choosing

  /// A piece that's wanted, that the source has, that's neither checked nor held for one source at a time, and of which
  /// nothing was asked of peers yet, with blocks still missing.
  private func isFree(_ piece: Int, for source: PeerKey, has: Bitfield?) -> Bool {
    guard isWanted(piece), has?[piece] ?? true, !verifying.contains(piece), isCheckable(piece), !isHeldByOther(piece, source) else { return false }
    let blocks = askable(piece)
    guard !blocks.isEmpty else { return false }
    guard let partial = partials[piece] else { return true }
    var missing = false
    for block in partial.blocks.indices {
      switch partial.blocks[block] {
      case .requested(let owners): if owners.contains(where: { !Self.isStretchSource($0) }) { return false }
      case .missing: if blocks.contains(block) { missing = true }
      case .received: break
      }
    }
    return missing
  }

  /// Where to start by BEP 19's "pretty rare with biggest gap": the highest priority first, then the longest run of free
  /// pieces from there, unless the pieces of another place are rarer by more than the square root of the number of peers,
  /// less one. Places are looked at a stretch apart. Pieces that take many requests count as shorter.
  private func bestStart(for source: PeerKey, has: Bitfield?, span: Int, peers: Int, requests: (Int) -> Int) -> Int? {
    let tolerance = max(Double(peers).squareRoot() - 1, 0)
    // The very first stretch of a swarm starts anywhere among equals, so that what it brings is of use to peers too.
    let isFirst = have.isEmpty && partials.isEmpty && peers > 0
    var best: (start: Int, priority: UInt8, rarity: Double, length: Double)?
    var ties = 0
    var generator = SystemRandomNumberGenerator()
    func consider(_ gap: Range<Int>, priority: UInt8, _ requests: (Int) -> Int) {
      var first = gap.lowerBound
      // Another stretch is on its way into this run: this one leaves it the first half, so that both can go on.
      if gap.count > 2 * span, first > 0, isClaimedByStretch(first - 1) { first += gap.count / 2 }
      for start in stride(from: first, to: gap.upperBound, by: span) {
        let end = min(start + span, gap.upperBound)
        var available = 0, asks = 0
        for piece in start..<end {
          available += Int(availability[piece])
          asks += max(requests(piece), 1)
        }
        let count = Double(end - start)
        let rarity = Double(available) / count
        // Long runs count for more, up to a few stretches, and pieces of small files for less.
        let length = Double(min(gap.upperBound - start, 4 * span)) * count / Double(max(asks, 1))
        if let current = best {
          if priority < current.priority { continue }
          if priority == current.priority {
            let isRarer = rarity < current.rarity - tolerance
            let isLonger = rarity <= current.rarity + tolerance && length > current.length
            if !isRarer && !isLonger {
              // Reservoir sampling among equals, for the first stretch only.
              if isFirst, rarity == current.rarity, length == current.length {
                ties += 1
                if Int.random(in: 0..<ties, using: &generator) == 0 { best = (start, priority, rarity, length) }
              }
              continue
            }
          }
        }
        best = (start, priority, rarity, length)
        ties = 1
      }
    }
    var gapStart: Int?
    var gapPriority: UInt8 = 0
    for piece in 0..<pieceCount {
      let free = isFree(piece, for: source, has: has)
      if let start = gapStart, !free || priorities[piece] != gapPriority {
        consider(start..<piece, priority: gapPriority, requests)
        gapStart = nil
      }
      if free, gapStart == nil {
        gapStart = piece
        gapPriority = priorities[piece]
      }
    }
    if let start = gapStart { consider(start..<pieceCount, priority: gapPriority, requests) }
    return best?.start
  }

  private func isClaimedByStretch(_ piece: Int) -> Bool {
    guard let partial = partials[piece] else { return false }
    return partial.blocks.contains { state in
      if case .requested(let owners) = state { return owners.contains(where: Self.isStretchSource) }
      return false
    }
  }

  // MARK: Taking

  /// Asks `source` for the missing blocks from the first missing one of `first` on, and through the next pieces while
  /// they're free too, until a block that isn't missing, or `count` blocks.
  private mutating func claim(from first: Int, for source: PeerKey, blocks count: Int, within allowed: Set<Int>?, has: Bitfield?) -> [BlockRequest] {
    ensurePartial(first)
    guard let start = firstMissing(first) else { return [] }
    var result: [BlockRequest] = []
    var piece = first, block = start
    while result.count < count {
      if block >= blockCount(ofPiece: piece) {
        // On into the next piece, from its first block.
        piece += 1
        block = 0
        guard piece < pieceCount, allowed?.contains(piece) ?? true, isFree(piece, for: source, has: has) else { break }
        ensurePartial(piece)
        continue
      }
      guard askable(piece).contains(block), partials[piece]?.blocks[block] == .missing else { break }
      partials[piece]!.blocks[block] = .requested([source])
      let offset = block * Self.blockSize
      result.append(BlockRequest(piece: piece, offset: offset, length: min(Self.blockSize, size(ofPiece: piece) - offset)))
      block += 1
    }
    return result
  }

  /// When no free piece is left: missing blocks of pieces that peers work on too, those nearest completion first, within
  /// one piece. At the very end, a few blocks that others were asked for already, whichever arrives first.
  private mutating func shared(for source: PeerKey, has: Bitfield?, blocks count: Int, within allowed: Set<Int>?) -> [BlockRequest] {
    let candidates = partials.keys.filter { piece in
      (allowed?.contains(piece) ?? true) && (has?[piece] ?? true) && isWanted(piece) && !verifying.contains(piece) && isCheckable(piece)
        && !isHeldByOther(piece, source)
    }
    .sorted { a, b in
      let ra = partials[a]!.received, rb = partials[b]!.received
      return ra != rb ? ra > rb : a < b
    }
    for piece in candidates {
      guard var block = firstMissing(piece) else { continue }
      let askable = askable(piece), size = size(ofPiece: piece)
      var result: [BlockRequest] = []
      while result.count < count, askable.contains(block), partials[piece]!.blocks[block] == .missing {
        partials[piece]!.blocks[block] = .requested([source])
        let offset = block * Self.blockSize
        result.append(BlockRequest(piece: piece, offset: offset, length: min(Self.blockSize, size - offset)))
        block += 1
      }
      if !result.isEmpty { return result }
    }
    let most = min(count, Self.duplicateStretch)
    for piece in candidates {
      let size = size(ofPiece: piece)
      var result: [BlockRequest] = []
      for block in askable(piece) where result.count < most {
        guard case .requested(var owners) = partials[piece]!.blocks[block], !owners.contains(source), owners.count < 3 else {
          if result.isEmpty { continue }
          break
        }
        owners.append(source)
        partials[piece]!.blocks[block] = .requested(owners)
        let offset = block * Self.blockSize
        result.append(BlockRequest(piece: piece, offset: offset, length: min(Self.blockSize, size - offset)))
      }
      if !result.isEmpty { return result }
    }
    return []
  }

  /// The first block of a piece that may be asked for and wasn't yet.
  private func firstMissing(_ piece: Int) -> Int? {
    let askable = askable(piece)
    guard let partial = partials[piece] else { return askable.isEmpty ? nil : askable.lowerBound }
    return askable.first { partial.blocks.indices.contains($0) && partial.blocks[$0] == .missing }
  }

  /// The piece's blocks, as `take` makes them: those a piece that passes on block by block doesn't need count as arrived.
  private mutating func ensurePartial(_ piece: Int) {
    guard partials[piece] == nil else { return }
    var partial = Partial(blocks: Array(repeating: .missing, count: blockCount(ofPiece: piece)))
    if let needed = blockWindows[piece]?.needed {
      for block in partial.blocks.indices where !needed.contains(block) {
        partial.blocks[block] = .received
        partial.received += 1
      }
    }
    partials[piece] = partial
  }
}
