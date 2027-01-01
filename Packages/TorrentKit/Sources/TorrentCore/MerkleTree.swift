import Foundation

/// BitTorrent v2 Merkle hashing (BEP 52).
///
/// Each file is split into 16 KiB blocks whose SHA-256 hashes form the leaves of a binary
/// tree. Leaves beyond the end of the file are 32 zero bytes. The `piece layers` field stores
/// the tree layer whose nodes each cover one piece.
public enum Merkle {
  public static let blockSize = 16 * 1024
  public static let zeroLeaf = Data(count: 32)

  public static func nextPowerOfTwo(_ n: Int) -> Int {
    guard n > 1 else { return 1 }
    return 1 << (Int.bitWidth - (n - 1).leadingZeroBitCount)
  }

  /// SHA-256 of each 16 KiB block of `data` (the last block may be shorter).
  public static func leafHashes(of data: Data) -> [Data] {
    guard !data.isEmpty else { return [] }
    var hashes: [Data] = []
    hashes.reserveCapacity((data.count + blockSize - 1) / blockSize)
    var offset = data.startIndex
    while offset < data.endIndex {
      let end = min(offset + blockSize, data.endIndex)
      hashes.append(Hashing.sha256(data[offset..<end]))
      offset = end
    }
    return hashes
  }

  /// Root of a tree built from `leaves`, padded with `padding` up to `width` leaves
  /// (`width` must be a power of two no smaller than `leaves.count`).
  public static func root(of leaves: [Data], width: Int, padding: Data = zeroLeaf) -> Data {
    precondition(width >= leaves.count && width & (width - 1) == 0)
    var layer = leaves
    var pad = padding
    var size = width
    if layer.isEmpty { layer = [pad] }
    while size > 1 {
      var next: [Data] = []
      next.reserveCapacity((layer.count + 1) / 2)
      var i = 0
      while i < layer.count {
        let left = layer[i]
        let right = i + 1 < layer.count ? layer[i + 1] : pad
        next.append(Hashing.sha256(left + right))
        i += 2
      }
      pad = Hashing.sha256(pad + pad)
      layer = next
      size /= 2
    }
    return layer[0]
  }

  /// The hash of a subtree with `leafCount` all-zero leaves.
  public static func zeroSubtreeHash(leafCount: Int) -> Data {
    var hash = zeroLeaf
    var size = leafCount
    while size > 1 {
      hash = Hashing.sha256(hash + hash)
      size /= 2
    }
    return hash
  }

  /// The root that some neighbouring hashes lead to, together with the hashes beside the path up from them.
  /// - Parameters:
  ///   - hashes: As many as a power of two.
  ///   - index: Where the first of them is in its layer, a multiple of their number.
  public static func root(from hashes: [Data], at index: Int, uncles: [Data]) -> Data {
    var hash = root(of: hashes, width: hashes.count), position = index / hashes.count
    for uncle in uncles {
      hash = Hashing.sha256(position & 1 == 0 ? hash + uncle : uncle + hash)
      position /= 2
    }
    return hash
  }

  /// Validates a file's piece layer against its `pieces root`.
  public static func validate(pieceLayer: [Data], piecesRoot: Data, pieceLength: Int) -> Bool {
    let blocksPerPiece = pieceLength / blockSize
    let width = nextPowerOfTwo(pieceLayer.count)
    let padding = zeroSubtreeHash(leafCount: blocksPerPiece)
    return root(of: pieceLayer, width: width, padding: padding) == piecesRoot
  }

  // MARK: Single blocks

  /// Whether a block is the one its leaf hash stands for. The last block of a file can be shorter than 16 KiB.
  public static func verify(block: some DataProtocol, leaf: Data) -> Bool {
    guard !block.isEmpty, block.count <= blockSize, leaf.count == 32 else { return false }
    return Hashing.sha256(block) == leaf
  }

  /// Whether the hashes of some of a piece's blocks are really its own: together with the hashes beside the way up from
  /// them, they have to lead to the piece's hash. Everything here may come from a stranger, so nothing is assumed about it.
  /// - Parameters:
  ///   - leaves: The hashes of neighbouring blocks, as many as a power of two. Blocks after the end of the file have
  ///     zero hashes.
  ///   - first: Where the first of them is among the piece's blocks, a multiple of their number.
  ///   - uncles: The hashes beside the way up from the leaves' own subtree to the piece's hash, the lowest first.
  ///   - piece: The piece's hash: its node in its file's tree, or the file's root for a file of one piece.
  ///   - width: How many blocks the piece's hash covers: as many as a piece has, or for a file of one piece, its blocks up
  ///     to the next power of two.
  public static func verify(leaves: [Data], first: Int, uncles: [Data], piece: Data, width: Int) -> Bool {
    guard width >= 1, width & (width - 1) == 0, !leaves.isEmpty, leaves.count & (leaves.count - 1) == 0, leaves.count <= width,
      first >= 0, first % leaves.count == 0, first <= width - leaves.count,
      uncles.count == width.trailingZeroBitCount - leaves.count.trailingZeroBitCount, piece.count == 32,
      leaves.allSatisfy({ $0.count == 32 }), uncles.allSatisfy({ $0.count == 32 })
    else { return false }
    return root(from: leaves, at: first, uncles: uncles) == piece
  }

  /// The node of a piece's subtree that covers `width` of its blocks, starting at block `first`, from the hashes of the
  /// piece's blocks. Blocks after the last hash given count as zero.
  /// - Parameters:
  ///   - leaves: The hashes of the piece's blocks that have data, from its first block on.
  ///   - first: A multiple of `width`.
  ///   - width: A power of two.
  public static func node(of leaves: [Data], first: Int, width: Int) -> Data {
    precondition(width >= 1 && width & (width - 1) == 0 && first >= 0 && first % width == 0)
    guard first < leaves.count else { return zeroSubtreeHash(leafCount: width) }
    return root(of: Array(leaves[first..<min(first + width, leaves.count)]), width: width)
  }
}

/// How to verify one piece of a v2 torrent: the expected subtree root and the number of
/// leaves the subtree spans.
public struct V2PieceCheck: Sendable, Hashable {
  public var expected: Data
  public var leafCount: Int

  public func verify(_ pieceData: Data) -> Bool {
    let leaves = Merkle.leafHashes(of: pieceData)
    guard leaves.count <= leafCount else { return false }
    return Merkle.root(of: leaves, width: leafCount) == expected
  }
}
