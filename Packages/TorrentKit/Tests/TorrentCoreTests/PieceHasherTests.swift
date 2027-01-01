import Foundation
import Testing
@testable import TorrentCore

/// Pieces are checked while their bytes pass by, in parts of any size, so that no piece has to be in memory as a whole.
@Suite("Piece hasher")
struct PieceHasherTests {
  static let sizes = [
    "Album/01 Intro.flac": 40_000,
    "Album/02 Theme.flac": 70_001,
    "Album/Art/cover.jpg": 9_000,
    "notes.txt": 16_384,
    "long.bin": 100_000,
  ]

  private func torrent(_ format: TorrentCreator.Format, pieceLength: Int = 32 * 1024, sizes: [String: Int] = sizes) throws -> (Fixture, Metainfo) {
    let fixture = try Fixture(sizes: sizes)
    var options = TorrentCreator.Options()
    options.format = format
    options.pieceLength = pieceLength
    return (fixture, try Metainfo(data: TorrentCreator().create(from: fixture.root, options: options)))
  }

  /// Hashes a piece in parts, and asks what it says. Mutating calls stay outside of expectations, which may work on copies.
  private func hash(_ bytes: Data, piece: Int, info: TorrentInfo, inPartsOf part: Int = 1 << 20, keepsLeaves: Bool = false) throws
    -> (verdict: Bool?, hasher: PieceHasher)
  {
    var hasher = try #require(PieceHasher(info: info, piece: piece, keepsLeaves: keepsLeaves))
    var offset = 0
    while offset < bytes.count {
      hasher.update(bytes[(bytes.startIndex + offset)..<(bytes.startIndex + min(offset + part, bytes.count))])
      offset += part
    }
    let verdict = hasher.finish()
    return (verdict, hasher)
  }

  @Test(arguments: TorrentCreator.Format.allCases, [1, 7, 16_383, 16_385, 1 << 20])
  func checksEveryPieceInParts(format: TorrentCreator.Format, part: Int) throws {
    let (fixture, metainfo) = try torrent(format)
    defer { fixture.cleanup() }
    let info = metainfo.info
    for piece in 0..<info.pieceCount {
      let bytes = try fixture.readPiece(piece, info: info)
      let right = try hash(bytes, piece: piece, info: info, inPartsOf: part)
      #expect(right.hasher.isComplete)
      #expect(right.verdict == true, "piece \(piece)")
      // A single changed bit, wherever it is, padding included.
      for position in [0, bytes.count / 2, bytes.count - 1] {
        var wrong = bytes
        wrong[wrong.startIndex + position] ^= 0x01
        let other = try hash(wrong, piece: piece, info: info, inPartsOf: part)
        #expect(other.verdict == false, "piece \(piece) at \(position)")
      }
    }
  }

  @Test func v2RootIsThePieceHash() throws {
    let (fixture, metainfo) = try torrent(.v2)
    defer { fixture.cleanup() }
    let info = metainfo.info
    for piece in 0..<info.pieceCount {
      let (verdict, hasher) = try hash(try fixture.readPiece(piece, info: info), piece: piece, info: info, inPartsOf: 5_000)
      #expect(verdict == true)
      #expect(hasher.root == info.pieceChecksV2[piece]?.expected)
      #expect(hasher.leaves.isEmpty, "only kept when asked for")
    }
  }

  /// A magnet link has no piece layers. Its pieces can be hashed all the same, and checked once the hashes arrive.
  @Test func hashesV2PiecesWhoseHashIsNotKnownYet() throws {
    let (fixture, metainfo) = try torrent(.v2, pieceLength: 16 * 1024, sizes: ["big.bin": 100_000, "small.txt": 5])
    defer { fixture.cleanup() }
    let bare = try TorrentInfo.parse(rawInfo: metainfo.info.rawInfo)
    var unknown = 0
    for piece in 0..<bare.pieceCount {
      let (verdict, hasher) = try hash(try fixture.readPiece(piece, info: bare), piece: piece, info: bare)
      if bare.pieceChecksV2[piece] == nil {
        unknown += 1
        #expect(verdict == nil)
        #expect(hasher.root == metainfo.info.pieceChecksV2[piece]?.expected)
      } else {
        #expect(verdict == true)
      }
    }
    #expect(unknown == 7)
  }

  /// In v2 torrents the padding after the end of a file counts for nothing in its hash, so it's checked by itself.
  @Test func v2PaddingHasToBeZeros() throws {
    let (fixture, metainfo) = try torrent(.v2, pieceLength: 16 * 1024, sizes: ["a.bin": 20_000, "b.bin": 5_000])
    defer { fixture.cleanup() }
    let info = metainfo.info
    // The second piece of a.bin has 3,616 of its bytes, and padding after them.
    let place = try #require(info.v2Place(ofPiece: 1))
    #expect(place.usable == 20_000 - 16_384)
    #expect(info.pieceSize(1) == 16_384)
    let bytes = try fixture.readPiece(1, info: info)
    #expect(try hash(bytes, piece: 1, info: info).verdict == true)
    var padded = bytes
    padded[padded.startIndex + 10_000] = 1
    #expect(try hash(padded, piece: 1, info: info).verdict == false)
  }

  @Test func wantsExactlyThePiece() throws {
    let (fixture, metainfo) = try torrent(.hybrid)
    defer { fixture.cleanup() }
    let info = metainfo.info
    let bytes = try fixture.readPiece(0, info: info)
    let short = try hash(bytes.dropLast(), piece: 0, info: info)
    #expect(!short.hasher.isComplete)
    #expect(short.verdict == false)
    #expect(try hash(bytes + Data([0]), piece: 0, info: info).verdict == false)
    #expect(PieceHasher(info: info, piece: -1) == nil)
    #expect(PieceHasher(info: info, piece: info.pieceCount) == nil)
  }

  /// The hashes of a hybrid piece's blocks are what peers ask for. They have to lead to the piece layer's hash.
  @Test func keepsTheHashesOfBlocksOfHybridPieces() throws {
    let (fixture, metainfo) = try torrent(.hybrid)
    defer { fixture.cleanup() }
    let info = metainfo.info
    for piece in 0..<info.pieceCount {
      let bytes = try fixture.readPiece(piece, info: info)
      guard let place = info.v2Place(ofPiece: piece) else { continue }
      let (verdict, hasher) = try hash(bytes, piece: piece, info: info, inPartsOf: 10_000, keepsLeaves: true)
      #expect(verdict == true)
      #expect(hasher.leaves == Merkle.leafHashes(of: bytes.prefix(place.usable)))
      let expected = place.piecesInFile == 1 ? place.root : metainfo.pieceLayers[place.root].map { Data($0.dropFirst(place.pieceInFile * 32).prefix(32)) }
      #expect(hasher.root == expected, "piece \(piece)")
    }
  }

  @Test func findsWhereEachPieceIs() throws {
    let (fixture, metainfo) = try torrent(.hybrid, pieceLength: 16 * 1024)
    defer { fixture.cleanup() }
    let info = metainfo.info
    for piece in 0..<info.pieceCount {
      let start = Int64(piece) * Int64(info.pieceLength)
      let file = info.files.first { !$0.isPadding && $0.offset <= start && start < $0.endOffset }
      #expect(info.v2Place(ofPiece: piece)?.file == file?.index, "piece \(piece)")
      #expect(info.v2Place(ofPiece: piece)?.root == file?.piecesRoot)
    }
    #expect(info.v2Place(ofPiece: info.pieceCount) == nil)
    let v1 = try torrent(.v1)
    defer { v1.0.cleanup() }
    #expect(v1.1.info.v2Place(ofPiece: 0) == nil)
  }
}

/// The blocks of pieces that are too large for memory are proven one by one (BEP 52). Everything that leads to a proof comes
/// from strangers.
@Suite("Block proofs")
struct BlockProofTests {
  static let pieceLength = 16 << 20
  static let blocksPerPiece = pieceLength / Merkle.blockSize
  /// Two pieces, the second one 5 bytes short.
  static let length = 2 * pieceLength - 5

  /// Block `index` of a file that's never written anywhere: every block is different.
  static func block(_ index: Int) -> Data {
    let size = min(Merkle.blockSize, length - index * Merkle.blockSize)
    var data = Data(repeating: UInt8(truncatingIfNeeded: index &* 13 &+ 1), count: size)
    data[0] = UInt8(truncatingIfNeeded: index >> 8)
    data[1] = UInt8(truncatingIfNeeded: index)
    return data
  }

  static let leaves: [[Data]] = (0..<2).map { piece in
    (0..<blocksPerPiece).map { Hashing.sha256(block(piece * blocksPerPiece + $0)) }
  }
  static let pieceHashes = leaves.map { Merkle.root(of: $0, width: blocksPerPiece) }
  static let root = Merkle.root(of: pieceHashes, width: 2, padding: Merkle.zeroSubtreeHash(leafCount: blocksPerPiece))

  static func info() throws -> TorrentInfo {
    let raw = Bencode.encode([
      "name": "big.bin", "piece length": .int(pieceLength), "meta version": 2,
      "file tree": ["big.bin": ["": ["length": .int(length), "pieces root": .bytes(root)]]],
    ])
    return try TorrentInfo.parse(rawInfo: raw, pieceLayers: [root: pieceHashes[0] + pieceHashes[1]])
  }

  /// The hashes of a run of blocks, and the ones beside the way up to the piece's hash.
  static func run(_ piece: Int, first: Int, length: Int = 512) -> (leaves: [Data], uncles: [Data]) {
    let all = leaves[piece]
    var uncles: [Data] = []
    var size = length
    while size < blocksPerPiece {
      let sibling = (first / size) ^ 1
      uncles.append(Merkle.root(of: Array(all[sibling * size..<(sibling + 1) * size]), width: size))
      size *= 2
    }
    return (Array(all[first..<first + length]), uncles)
  }

  @Test func provesRunsOfBlocks() throws {
    let info = try Self.info()
    #expect(info.canVerifyAllPieces)
    var check = try #require(BlockCheck(info: info, piece: 0, pieceHash: Self.pieceHashes[0]))
    #expect(check.run == 512)
    #expect(check.unclesPerRun == 1)
    #expect(check.missingRuns == [0, 512])
    #expect(check.check(offset: 0, block: Self.block(0)) == .unknown)
    let first = Self.run(0, first: 0)
    let tookFirst = check.add(first.leaves, first: 0, uncles: first.uncles)
    #expect(tookFirst)
    #expect(check.missingRuns == [512])
    #expect(check.check(offset: 0, block: Self.block(0)) == .right)
    #expect(check.check(offset: 511 * Merkle.blockSize, block: Self.block(511)) == .right)
    #expect(check.check(offset: 512 * Merkle.blockSize, block: Self.block(512)) == .unknown)
    let second = Self.run(0, first: 512)
    let tookSecond = check.add(second.leaves, first: 512, uncles: second.uncles)
    #expect(tookSecond)
    #expect(check.isComplete)
    #expect(check.memory >= Self.blocksPerPiece * 32)
    for index in [0, 100, 700, 1023] { #expect(check.check(offset: index * Merkle.blockSize, block: Self.block(index)) == .right) }
  }

  @Test func refusesHashesThatDoNotLeadToThePiece() throws {
    let info = try Self.info()
    var check = try #require(BlockCheck(info: info, piece: 0, pieceHash: Self.pieceHashes[0]))
    let run = Self.run(0, first: 0), other = Self.run(0, first: 512)
    var flipped = run.leaves
    flipped[3][5] ^= 1
    var badUncle = run.uncles
    badUncle[0][0] ^= 1
    let attempts: [([Data], Int, [Data])] = [
      (Array(run.leaves.dropLast()), 0, run.uncles), (run.leaves + [run.leaves[0]], 0, run.uncles), (run.leaves, 1, run.uncles),
      (run.leaves, 1024, run.uncles), (run.leaves, -512, run.uncles), (run.leaves, 0, []), (run.leaves, 0, run.uncles + run.uncles),
      (flipped, 0, run.uncles), (run.leaves, 0, badUncle), (other.leaves, 0, other.uncles), (run.leaves, 0, [Data(count: 31)]),
      (run.leaves.map { $0 + Data([0]) }, 0, run.uncles), (Array(run.leaves.reversed()), 0, run.uncles),
    ]
    for (leaves, first, uncles) in attempts {
      let took = check.add(leaves, first: first, uncles: uncles)
      #expect(!took)
    }
    #expect(check.missingRuns == [0, 512])
    // A proof for the other piece isn't one for this piece.
    let elsewhere = Self.run(1, first: 0)
    let tookOther = check.add(elsewhere.leaves, first: 0, uncles: elsewhere.uncles)
    #expect(!tookOther)
    #expect(BlockCheck(info: info, piece: 0, pieceHash: Data(count: 31)) == nil)
    #expect(BlockCheck(info: info, piece: 2, pieceHash: Self.pieceHashes[0]) == nil)
  }

  @Test func tellsWrongBlocks() throws {
    let info = try Self.info()
    var check = try #require(BlockCheck(info: info, piece: 1, pieceHash: Self.pieceHashes[1]))
    for first in [0, 512] {
      let run = Self.run(1, first: first)
      let took = check.add(run.leaves, first: first, uncles: run.uncles)
      #expect(took)
    }
    let last = Self.blocksPerPiece - 1, lastBlock = Self.block(Self.blocksPerPiece + last)
    #expect(lastBlock.count == Merkle.blockSize - 5)
    #expect(check.check(offset: last * Merkle.blockSize, block: lastBlock) == .right)
    #expect(check.check(offset: last * Merkle.blockSize, block: lastBlock + Data([0])) == .wrong)
    var changed = Self.block(Self.blocksPerPiece + 9)
    changed[changed.count - 1] ^= 0x80
    #expect(check.check(offset: 9 * Merkle.blockSize, block: changed) == .wrong)
    // In the wrong place, or of the wrong size.
    #expect(check.check(offset: 10 * Merkle.blockSize, block: Self.block(Self.blocksPerPiece + 9)) == .wrong)
    #expect(check.check(offset: 9 * Merkle.blockSize + 1, block: Self.block(Self.blocksPerPiece + 9)) == .wrong)
    #expect(check.check(offset: -Merkle.blockSize, block: Self.block(Self.blocksPerPiece)) == .wrong)
    #expect(check.check(offset: Self.pieceLength, block: Data(count: 16)) == .wrong)
    #expect(check.check(offset: 0, block: Data()) == .wrong)
  }

  /// After the end of a file, the rest of its last piece is padding, which has to be zeros.
  @Test func paddingHasToBeZeros() throws {
    let fixture = try Fixture(sizes: ["a.bin": 5_000, "b.bin": 40_000])
    defer { fixture.cleanup() }
    var options = TorrentCreator.Options()
    options.format = .v2
    options.pieceLength = 32 * 1024
    let info = try Metainfo(data: TorrentCreator().create(from: fixture.root, options: options)).info
    let place = try #require(info.v2Place(ofPiece: 0))
    #expect(place.usable == 5_000)
    // A file of one block is its own proof.
    let check = try #require(BlockCheck(info: info, piece: 0, pieceHash: place.root))
    #expect(check.isComplete)
    let bytes = try fixture.readPiece(0, info: info)
    #expect(check.check(offset: 0, block: bytes.prefix(Merkle.blockSize)) == .right)
    #expect(check.check(offset: Merkle.blockSize, block: bytes.suffix(Merkle.blockSize)) == .right)
    var dirty = Data(bytes.prefix(Merkle.blockSize))
    dirty[dirty.startIndex + 6_000] = 7
    #expect(check.check(offset: 0, block: dirty) == .wrong)
    #expect(check.check(offset: Merkle.blockSize, block: Data(repeating: 1, count: Merkle.blockSize)) == .wrong)
  }

  @Test func refusesNonsenseProofs() {
    let leaf = Hashing.sha256(Data([1, 2, 3]))
    #expect(Merkle.verify(block: Data([1, 2, 3]), leaf: leaf))
    #expect(!Merkle.verify(block: Data([1, 2, 4]), leaf: leaf))
    #expect(!Merkle.verify(block: Data(), leaf: Hashing.sha256(Data())))
    #expect(!Merkle.verify(block: Data(count: Merkle.blockSize + 1), leaf: Hashing.sha256(Data(count: Merkle.blockSize + 1))))
    #expect(!Merkle.verify(block: Data([1, 2, 3]), leaf: leaf.prefix(31)))
    let pair = [leaf, leaf], piece = Merkle.root(of: pair, width: 2)
    #expect(Merkle.verify(leaves: pair, first: 0, uncles: [], piece: piece, width: 2))
    for (leaves, first, uncles, width) in [
      ([leaf, leaf, leaf], 0, [Data](), 4), (pair, -2, [], 2), (pair, 2, [], 2), (pair, 1, [], 2), (pair, 0, [], 3), (pair, 0, [], 0),
      (pair, 0, [leaf], 2), ([], 0, [], 2), (pair, Int.max - 1, [], 2), (pair, 0, [], Int.min),
    ] as [([Data], Int, [Data], Int)] {
      #expect(!Merkle.verify(leaves: leaves, first: first, uncles: uncles, piece: piece, width: width))
    }
  }
}
