import Foundation
import Testing
@testable import TorrentEngine

/// Checking what's on disk takes the same memory for every piece size, from 16 KB to 256 MB.
@Suite("Very large pieces on disk", .serialized, .timeLimit(.minutes(10)))
struct LargePieceTests {
  /// A file of zeros but for a few bytes, which takes almost no room on disk however large it is.
  struct SparseFile {
    let length: Int
    let marks: [Int: UInt8]

    init(length: Int, pieceLength: Int) {
      self.length = length
      var marks: [Int: UInt8] = [:]
      // In every piece, at its start, in its middle and at its end, so that a piece that's read wrong can't pass.
      for start in stride(from: 0, to: length, by: pieceLength) {
        let end = min(start + pieceLength, length)
        for (n, offset) in [start, (start + end) / 2, end - 1].enumerated() { marks[offset] = UInt8(truncatingIfNeeded: 17 &* (start / 1024) &+ n &+ 1) }
      }
      self.marks = marks
    }

    func write(to url: URL) throws {
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      _ = FileManager.default.createFile(atPath: url.path, contents: nil)
      let handle = try FileHandle(forWritingTo: url)
      defer { try? handle.close() }
      try handle.truncate(atOffset: UInt64(length))
      for (offset, byte) in marks {
        try handle.seek(toOffset: UInt64(offset))
        try handle.write(contentsOf: Data([byte]))
      }
    }

    /// The bytes of one 16 KiB block, the last one shorter.
    func block(at offset: Int) -> Data {
      let size = min(Merkle.blockSize, length - offset)
      guard marks.keys.contains(where: { $0 >= offset && $0 < offset + size }) else { return Self.zeros.prefix(size) }
      var data = Data(count: size)
      for (mark, byte) in marks where mark >= offset && mark < offset + size { data[mark - offset] = byte }
      return data
    }

    private static let zeros = Data(count: Merkle.blockSize)

    /// The piece's blocks, most of them the very same zeros, so that hundreds of megabytes take a few in memory.
    func blocks(ofPiece piece: Int, pieceLength: Int) -> [Data] {
      stride(from: piece * pieceLength, to: min((piece + 1) * pieceLength, length), by: Merkle.blockSize).map(block(at:))
    }
  }

  /// Bytes made of parts that stay apart, so that a hash over all of them needs no copy.
  struct Joined: DataProtocol {
    let parts: [Data]
    private let ends: [Int]

    init(_ parts: [Data]) {
      self.parts = parts
      var total = 0
      ends = parts.map { part in
        total += part.count
        return total
      }
    }

    var regions: [Data] { parts }
    var startIndex: Int { 0 }
    var endIndex: Int { ends.last ?? 0 }

    subscript(position: Int) -> UInt8 {
      var low = 0, high = ends.count - 1
      while low < high {
        let middle = (low + high) / 2
        if ends[middle] <= position { low = middle + 1 } else { high = middle }
      }
      let part = parts[low]
      return part[part.startIndex + position - (low == 0 ? 0 : ends[low - 1])]
    }
  }

  /// A torrent of one such file, with its hashes worked out here, block by block, without the engine's hasher.
  static func torrent(_ file: SparseFile, pieceLength: Int, v2: Bool) throws -> TorrentInfo {
    let count = (file.length + pieceLength - 1) / pieceLength
    if !v2 {
      let hashes = (0..<count).reduce(into: Data()) { $0 += Hashing.sha1(Joined(file.blocks(ofPiece: $1, pieceLength: pieceLength))) }
      return try TorrentInfo.parse(rawInfo: Bencode.encode(["name": "big.bin", "piece length": .int(pieceLength), "length": .int(file.length), "pieces": .bytes(hashes)]))
    }
    let width = pieceLength / Merkle.blockSize
    var known: [Data: Data] = [:]
    let layer = (0..<count).map { piece in Merkle.root(of: file.blocks(ofPiece: piece, pieceLength: pieceLength).map { Hashing.sha256($0) }, width: width) }
    let root = count == 1
      ? Merkle.root(of: file.blocks(ofPiece: 0, pieceLength: pieceLength).map { Hashing.sha256($0) }, width: Merkle.nextPowerOfTwo((file.length + Merkle.blockSize - 1) / Merkle.blockSize))
      : Merkle.root(of: layer, width: Merkle.nextPowerOfTwo(count), padding: Merkle.zeroSubtreeHash(leafCount: width))
    if count > 1 { known[root] = layer.reduce(into: Data()) { $0 += $1 } }
    let raw = Bencode.encode([
      "name": "big.bin", "piece length": .int(pieceLength), "meta version": 2,
      "file tree": ["big.bin": ["": ["length": .int(file.length), "pieces root": .bytes(root)]]],
    ])
    return try TorrentInfo.parse(rawInfo: raw, pieceLayers: known)
  }

  static let pieceSizes = [16 << 10, 64 << 10, 1 << 20, 4 << 20, 16 << 20, 64 << 20, 256 << 20]

  @Test(arguments: pieceSizes, [false, true])
  func checksInChunks(pieceLength: Int, v2: Bool) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "SwirlLargePieces-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: folder) }
    // Two pieces, the second one shorter.
    let file = SparseFile(length: pieceLength + pieceLength / 2 + 1_234, pieceLength: pieceLength)
    try file.write(to: folder.appending(path: "big.bin"))
    let info = try Self.torrent(file, pieceLength: pieceLength, v2: v2)
    #expect(info.pieceCount == 2)
    #expect(info.canVerifyAllPieces)
    let storage = DiskStorage(info: info, saveDirectory: folder)

    let checked = await storage.recheck(info: info) { _ in }
    #expect(checked.isComplete)
    let recovered = await storage.recoverMissing(info: info, have: Bitfield(count: 2)) { _ in }
    #expect(recovered == [0, 1])
    // However large the piece, no more than a megabyte of it was read at once.
    let largest = await storage.largestCheckRead
    #expect(largest == min(pieceLength, DiskStorage.checkChunk))

    // One changed byte in the middle of the first piece.
    let handle = try FileHandle(forWritingTo: folder.appending(path: "big.bin"))
    try handle.seek(toOffset: UInt64(pieceLength / 2 + 1))
    try handle.write(contentsOf: Data([0xA5]))
    try handle.close()
    let have = await storage.recheck(info: info) { _ in }
    #expect(have[0] == false)
    #expect(have[1] == true)
    let first = await storage.verify(piece: 0, info: info)
    #expect(!first)
    let after = await storage.largestCheckRead
    #expect(after <= DiskStorage.checkChunk)
    await storage.closeAll()
  }

  /// A piece that's only partly on disk is missing, not wrong, and reading it doesn't go past the end of the file.
  @Test func missesWhatIsNotThere() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "SwirlLargePieces-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: folder) }
    let pieceLength = 4 << 20
    let file = SparseFile(length: 2 * pieceLength, pieceLength: pieceLength)
    let info = try Self.torrent(file, pieceLength: pieceLength, v2: false)
    try SparseFile(length: pieceLength + 1_000, pieceLength: pieceLength).write(to: folder.appending(path: "big.bin"))
    let storage = DiskStorage(info: info, saveDirectory: folder)
    let have = await storage.recheck(info: info) { _ in }
    #expect(have[0])
    #expect(!have[1])
    await storage.closeAll()
  }

  /// The hashes of blocks that peers ask for come from disk, and only if the piece is right.
  @Test func readsTheHashesOfBlocks() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "SwirlLargePieces-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: folder) }
    let pieceLength = 1 << 20
    let file = SparseFile(length: 3 * pieceLength - 7, pieceLength: pieceLength)
    try file.write(to: folder.appending(path: "big.bin"))
    let info = try Self.torrent(file, pieceLength: pieceLength, v2: true)
    let storage = DiskStorage(info: info, saveDirectory: folder)
    for piece in 0..<3 {
      #expect(await storage.blockHashes(ofPiece: piece, info: info) == file.blocks(ofPiece: piece, pieceLength: pieceLength).map { Hashing.sha256($0) })
    }
    let handle = try FileHandle(forWritingTo: folder.appending(path: "big.bin"))
    try handle.seek(toOffset: UInt64(pieceLength + 5))
    try handle.write(contentsOf: Data([0x5A]))
    try handle.close()
    #expect(await storage.blockHashes(ofPiece: 1, info: info) == nil)
    await storage.closeAll()
  }
}
