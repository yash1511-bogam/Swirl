import Foundation

/// Tells right blocks of one piece of a v2 or hybrid torrent from wrong ones, one at a time as they arrive (BEP 52), so that
/// each block can be passed on before the rest of its piece is there. Pieces that are larger than memory can take go to
/// the cloud that way.
///
/// It needs the hashes of the piece's blocks, which peers send together with the hashes beside the way up to the piece's
/// own hash. `add` only keeps those that lead to that hash, so it doesn't matter who sends them. A block is right when its
/// hash is the one kept for it, and the padding after the end of the piece's file is zeros.
public struct BlockCheck: Sendable {
  public enum Verdict: Sendable, Equatable {
    /// It can be passed on.
    case right
    /// It isn't the piece's, and has to be asked for again, from someone else.
    case wrong
    /// Its hash isn't known yet.
    case unknown
  }

  public let piece: Int
  public let place: V2Place
  /// The piece's node in its file's tree.
  public let pieceHash: Data
  /// All of the piece's bytes, padding included.
  public let size: Int
  /// How many hashes of blocks are asked for at once: the piece's, or 512, which is the most peers answer.
  public let run: Int
  /// The hashes of the blocks that have data, 32 bytes each, in order.
  private var hashes: [UInt8]
  /// Which runs are known.
  private var known: Bitfield

  /// Nil if the piece isn't part of a v2 file tree, or `pieceHash` can't be its hash.
  public init?(info: TorrentInfo, piece: Int, pieceHash: Data) {
    guard let place = info.v2Place(ofPiece: piece), pieceHash.count == 32 else { return nil }
    self.piece = piece
    self.place = place
    self.pieceHash = pieceHash
    size = info.pieceSize(piece)
    run = min(place.width, Self.largestRun)
    hashes = Array(repeating: 0, count: place.blocks * 32)
    known = Bitfield(count: (place.blocks + run - 1) / run)
    // A piece of one block: its hash is the block's own.
    if place.width == 1 {
      hashes = Array(pieceHash)
      known.setAll(true)
    }
  }

  /// Peers shouldn't be asked for more at once (BEP 52).
  public static let largestRun = 512

  /// Whether the hashes of all blocks are known.
  public var isComplete: Bool { known.isComplete }

  /// The first block of each run whose hashes are still needed.
  public var missingRuns: [Int] { (0..<known.count).filter { !known[$0] }.map { $0 * run } }

  public func isKnown(run first: Int) -> Bool { first >= 0 && first % run == 0 && first / run < known.count && known[first / run] }

  /// What it keeps in memory, in bytes.
  public var memory: Int { hashes.count + known.count / 8 }

  /// How many hashes beside the way up an answer for a run comes with: from the run's own node to just below the piece's.
  public var unclesPerRun: Int { place.width.trailingZeroBitCount - run.trailingZeroBitCount }

  /// Takes the hashes of a run of blocks, if they lead to the piece's hash.
  /// - Parameters:
  ///   - leaves: As many as `run`, the first one for block `first`. Blocks after the end of the file have zero hashes.
  ///   - uncles: The hashes beside the way up, the lowest first.
  /// - Returns: False if they don't, so whoever sent them sent something wrong.
  public mutating func add(_ leaves: [Data], first: Int, uncles: [Data]) -> Bool {
    guard leaves.count == run, first >= 0, first % run == 0, first / run < known.count,
      Merkle.verify(leaves: leaves, first: first, uncles: uncles, piece: pieceHash, width: place.width)
    else { return false }
    for (offset, leaf) in leaves.prefix(place.blocks - first).enumerated() {
      let start = (first + offset) * 32
      hashes.replaceSubrange(start..<start + 32, with: leaf)
    }
    known[first / run] = true
    return true
  }

  /// The hash of one of the piece's blocks, if it's known.
  public func hash(ofBlock index: Int) -> Data? {
    guard index >= 0, index < place.blocks, known[index / run] else { return nil }
    return Data(hashes[index * 32..<(index + 1) * 32])
  }

  /// Whether a block that arrived is the piece's.
  /// - Parameters:
  ///   - offset: Where it starts in the piece. Blocks start every 16 KiB.
  ///   - block: 16 KiB, or what's left of the piece.
  public func check(offset: Int, block: some DataProtocol) -> Verdict {
    guard offset >= 0, offset < size, offset % Merkle.blockSize == 0, block.count == min(Merkle.blockSize, size - offset) else { return .wrong }
    let index = offset / Merkle.blockSize
    let inFile = max(min(block.count, place.usable - offset), 0)
    // After the end of the file there's only padding.
    if !block.dropFirst(inFile).allSatisfy({ $0 == 0 }) { return .wrong }
    guard inFile > 0 else { return .right }
    guard let leaf = hash(ofBlock: index) else { return .unknown }
    return Merkle.verify(block: block.prefix(inFile), leaf: leaf) ? .right : .wrong
  }
}
