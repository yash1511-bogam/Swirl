#if os(Android) || os(Linux)
import Crypto
import CryptoExtras
#else
import CryptoKit
#endif
import Foundation

/// Checks a piece while its bytes pass by, so that a piece never has to be in memory as a whole.
///
/// Feed it the whole piece, padding included, from its first byte to its last, in parts of any size, then ask whether it
/// was right. v1 and hybrid pieces get a running SHA-1 over all of it. v2 pieces get the hashes of their 16 KiB blocks up
/// to the end of their file, and what follows in the piece is padding, which has to be zeros. The hashes of the blocks go
/// into the piece's node as they come, so the memory it takes doesn't grow with the piece. They're only kept if that's
/// asked for, such as to tell peers, and hybrid pieces only have their blocks hashed then.
///
/// A v2 piece whose hash isn't known yet, because it came from a magnet link, is hashed all the same: `finish` can't tell
/// then, but `root` is what its hash has to be, so the piece needn't be read again once the hash arrives.
public struct PieceHasher {
  public let piece: Int
  /// All of the piece's bytes, padding included.
  public let size: Int
  /// The bytes that belong to its file in v2 and hybrid torrents, or all of them. What follows them is padding.
  public let usable: Int
  /// How many were fed so far.
  public private(set) var count = 0
  /// The hashes of the piece's blocks up to the end of its file, if they were asked for, once `finish` was called.
  public private(set) var leaves: [Data] = []
  /// The piece's node in its file's tree, once `finish` was called, if its blocks were hashed.
  public private(set) var root: Data?

  private var sha1: Insecure.SHA1?
  private let expectedSHA1: Data?
  private let expectedRoot: Data?
  /// How many blocks the piece's node covers, if its blocks are hashed.
  private let width: Int?
  private let keepsLeaves: Bool
  /// Nodes of finished subtrees whose right neighbour hasn't been made yet, by layer: at most one for each.
  private var open: [Data?] = []
  private var leafCount = 0
  /// Padding counts for nothing in v2 hashes, so it's checked by itself. The SHA-1 of v1 and hybrid pieces covers it.
  private let checksPadding: Bool
  /// Less than a block, waiting for the rest of it.
  private var pending = Data()
  private var isZero = true
  /// Whether it was given more than the piece has.
  private var isOverfed = false

  /// Nil if there's no such piece.
  /// - Parameter keepsLeaves: Whether to keep the hashes of the blocks, which hashes the blocks of hybrid pieces too.
  public init?(info: TorrentInfo, piece index: Int, keepsLeaves: Bool = false) {
    guard index >= 0, index < info.pieceCount else { return nil }
    piece = index
    size = info.pieceSize(index)
    self.keepsLeaves = keepsLeaves
    let place = info.v2Place(ofPiece: index)
    if !info.pieceHashesV1.isEmpty {
      sha1 = Insecure.SHA1()
      expectedSHA1 = info.pieceHashesV1[index]
      expectedRoot = nil
      checksPadding = false
      if keepsLeaves, let place {
        usable = place.usable
        width = place.width
      } else {
        usable = size
        width = nil
      }
    } else {
      sha1 = nil
      expectedSHA1 = nil
      checksPadding = true
      if let place {
        let check = info.pieceChecksV2.indices.contains(index) ? info.pieceChecksV2[index] : nil
        usable = place.usable
        width = check?.leafCount ?? place.width
        expectedRoot = check?.expected
      } else {
        // Only padding.
        usable = 0
        width = nil
        expectedRoot = nil
      }
    }
    if let width {
      open = Array(repeating: nil, count: width.trailingZeroBitCount + 1)
      if keepsLeaves { leaves.reserveCapacity(min(width, (usable + Merkle.blockSize - 1) / Merkle.blockSize)) }
    }
  }

  /// Whether every byte of the piece was fed.
  public var isComplete: Bool { count == size }

  /// The next bytes of the piece.
  public mutating func update(_ data: some DataProtocol) {
    for region in data.regions { region.withUnsafeBytes { update(bytes: $0) } }
  }

  /// The next bytes of the piece, without copying them.
  public mutating func update(bytes: UnsafeRawBufferPointer) {
    guard !bytes.isEmpty else { return }
    let taken = min(bytes.count, size - count)
    if taken < bytes.count { isOverfed = true }
    guard taken > 0 else { return }
    let part = UnsafeRawBufferPointer(rebasing: bytes[..<taken])
    sha1?.update(bufferPointer: part)
    // The part before the end of the file, and the padding after it.
    let inFile = max(min(part.count, usable - count), 0)
    if width != nil, inFile > 0 { hashBlocks(UnsafeRawBufferPointer(rebasing: part[..<inFile])) }
    if checksPadding, isZero, inFile < part.count, part[inFile...].contains(where: { $0 != 0 }) { isZero = false }
    count += taken
  }

  private mutating func hashBlocks(_ bytes: UnsafeRawBufferPointer) {
    var rest = bytes
    if !pending.isEmpty {
      let missing = min(Merkle.blockSize - pending.count, rest.count)
      pending.append(rest.baseAddress!.assumingMemoryBound(to: UInt8.self), count: missing)
      rest = UnsafeRawBufferPointer(rebasing: rest[missing...])
      guard pending.count == Merkle.blockSize else { return }
      add(leaf: Hashing.sha256(pending))
      pending.removeAll(keepingCapacity: true)
    }
    while rest.count >= Merkle.blockSize {
      add(leaf: Data(SHA256.hash(data: UnsafeRawBufferPointer(rebasing: rest[..<Merkle.blockSize]))))
      rest = UnsafeRawBufferPointer(rebasing: rest[Merkle.blockSize...])
    }
    if !rest.isEmpty { pending.append(rest.baseAddress!.assumingMemoryBound(to: UInt8.self), count: rest.count) }
  }

  /// Joins a block's hash with the finished subtrees to its left, as far up as they go.
  private mutating func add(leaf: Data) {
    leafCount += 1
    if keepsLeaves { leaves.append(leaf) }
    guard leafCount <= (width ?? 0) else { return }
    var node = leaf, layer = 0
    while layer < open.count - 1, let left = open[layer] {
      node = Hashing.sha256(left + node)
      open[layer] = nil
      layer += 1
    }
    open[layer] = node
  }

  /// The node of the whole piece: what's still open, with zeros after the last block.
  private func joined() -> Data {
    let height = open.count - 1
    if let full = open[height] { return full }
    var carry: Data?, zero = Merkle.zeroLeaf
    for layer in 0..<height {
      if let left = open[layer] {
        carry = Hashing.sha256(left + (carry ?? zero))
      } else if let alone = carry {
        // Everything to its right is past the end of the file.
        carry = Hashing.sha256(alone + zero)
      }
      zero = Hashing.sha256(zero + zero)
    }
    return carry ?? zero
  }

  /// Whether the piece is what the torrent says it is. Nil if that can't be told yet, because the hash of a v2 piece
  /// isn't known: `root` is then what it has to be. Call it after the last byte.
  public mutating func finish() -> Bool? {
    if !pending.isEmpty {
      add(leaf: Hashing.sha256(pending))
      pending = Data()
    }
    guard count == size, !isOverfed else { return false }
    if let width {
      guard leafCount <= width else { return false }
      root = joined()
    }
    if let sha1, let expectedSHA1 { return Data(sha1.finalize()) == expectedSHA1 }
    guard isZero else { return false }
    // A piece of nothing but padding.
    guard width != nil else { return true }
    guard let expectedRoot else { return nil }
    return root == expectedRoot
  }
}

/// Where a piece of a v2 or hybrid torrent is in its file's hash tree (BEP 52). Every such piece belongs to a single file,
/// which starts where the piece starts.
public struct V2Place: Sendable, Hashable {
  /// The file's index among the torrent's files, padding included.
  public var file: Int
  /// The file's `pieces root`.
  public var root: Data
  /// Which of the file's pieces it is, and how many the file has.
  public var pieceInFile: Int
  public var piecesInFile: Int
  /// How many 16 KiB blocks the piece's node covers: a piece's worth, or for a file of one piece, its blocks up to the next
  /// power of two.
  public var width: Int
  /// The piece's bytes that belong to the file. The rest of the piece is padding.
  public var usable: Int
  /// How many layers the file's tree has above its blocks.
  public var height: Int

  /// Where the piece's first block is among the file's blocks.
  public var firstBlock: Int { pieceInFile * width }
  /// How many of the piece's blocks have data.
  public var blocks: Int { (usable + Merkle.blockSize - 1) / Merkle.blockSize }
  /// The layer of the piece's node, counted from the blocks at 0.
  public var layer: Int { width.trailingZeroBitCount }
}

extension TorrentInfo {
  /// How many bytes of a piece count for its hash. In v2 torrents that's only what belongs to its file.
  public func hashedSize(ofPiece index: Int) -> Int {
    guard pieceHashesV1.isEmpty else { return pieceSize(index) }
    return v2Place(ofPiece: index)?.usable ?? 0
  }

  /// The file a piece of a v2 torrent belongs to, with the piece's place among that file's pieces.
  public func v2File(ofPiece index: Int) -> (root: Data, pieceInFile: Int, pieceCount: Int)? {
    v2Place(ofPiece: index).map { ($0.root, $0.pieceInFile, $0.piecesInFile) }
  }

  /// Where a piece is in its file's tree. Nil for v1 torrents, for padding, and for hybrid torrents whose two halves don't
  /// line up, which only a damaged or hostile file has.
  public func v2Place(ofPiece index: Int) -> V2Place? {
    guard version != .v1, index >= 0, index < pieceCount, pieceLength >= Merkle.blockSize, pieceLength & (pieceLength - 1) == 0 else { return nil }
    let start = Int64(index) * Int64(pieceLength)
    guard let found = fileIndex(containing: start) else { return nil }
    let file = files[found]
    guard !file.isPadding, let root = file.piecesRoot, root.count == 32, file.offset % Int64(pieceLength) == 0 else { return nil }
    let pieces = Int((file.length + Int64(pieceLength) - 1) / Int64(pieceLength))
    let usable = Int(min(Int64(pieceSize(index)), file.endOffset - start))
    if pieces == 1 {
      let width = Merkle.nextPowerOfTwo((usable + Merkle.blockSize - 1) / Merkle.blockSize)
      return V2Place(file: found, root: root, pieceInFile: 0, piecesInFile: 1, width: width, usable: usable, height: width.trailingZeroBitCount)
    }
    let width = pieceLength / Merkle.blockSize
    return V2Place(
      file: found, root: root, pieceInFile: Int((start - file.offset) / Int64(pieceLength)), piecesInFile: pieces, width: width, usable: usable,
      height: width.trailingZeroBitCount + Merkle.nextPowerOfTwo(pieces).trailingZeroBitCount)
  }

  /// The file that a byte of the piece space is in, padding included. Files are in order and touch each other, so this
  /// is the first one that ends after it. Empty files hold no byte.
  func fileIndex(containing offset: Int64) -> Int? {
    var low = 0, high = files.count
    while low < high {
      let middle = (low + high) / 2
      if files[middle].endOffset <= offset { low = middle + 1 } else { high = middle }
    }
    guard low < files.count, files[low].offset <= offset else { return nil }
    return low
  }
}
