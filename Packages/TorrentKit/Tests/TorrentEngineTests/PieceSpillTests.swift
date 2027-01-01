import Foundation
import Testing
@testable import TorrentEngine

/// Pieces too large for memory wait on the device in encrypted files. Nothing of them can be read there, nothing unchecked
/// leaves, and nothing stays behind.
@Suite("Encrypted spill of large pieces")
struct PieceSpillTests {
  static let pieceLength = 64 * 1024
  /// Two and a half pieces.
  static let content: Data = {
    var data = Data(count: 2 * pieceLength + pieceLength / 2 + 77)
    for index in data.indices { data[index] = UInt8(truncatingIfNeeded: index &* 31 &+ index / 7) }
    // Something easy to look for in the files.
    for start in stride(from: 0, to: data.count - marker.count, by: 4_096) { data.replaceSubrange(start..<start + marker.count, with: marker) }
    return data
  }()
  static let marker = Data("SWIRL-PLAINTEXT-THAT-MUST-NOT-BE-ON-DISK".utf8)

  static func info() throws -> TorrentInfo {
    let hashes = stride(from: 0, to: content.count, by: pieceLength).reduce(into: Data()) { $0 += Hashing.sha1(content[$1..<min($1 + pieceLength, content.count)]) }
    return try TorrentInfo.parse(rawInfo: Bencode.encode(["name": "data.bin", "piece length": .int(pieceLength), "length": .int(content.count), "pieces": .bytes(hashes)]))
  }

  static func blocks(ofPiece piece: Int) -> [(offset: Int, data: Data)] {
    let start = piece * pieceLength, end = min(start + pieceLength, content.count)
    return stride(from: start, to: end, by: Merkle.blockSize).map { ($0 - start, Data(content[$0..<min($0 + Merkle.blockSize, end)])) }
  }

  private func folder() -> URL { FileManager.default.temporaryDirectory.appending(path: "SwirlSpill-\(UUID().uuidString)", directoryHint: .isDirectory) }

  /// Everything in the spill's files.
  private func stored(_ spill: PieceSpill) throws -> [Data] {
    try FileManager.default.contentsOfDirectory(atPath: spill.directory.path).map { try Data(contentsOf: spill.directory.appending(path: $0)) }
  }

  @Test func keepsPiecesEncryptedUntilTheyAreSent() throws {
    let root = folder()
    defer { try? FileManager.default.removeItem(at: root) }
    let info = try Self.info()
    let spill = try PieceSpill(info: info, root: root)
    // The blocks arrive in any order, and each is hashed once the gap before it closes.
    for (offset, data) in Self.blocks(ofPiece: 0).reversed() {
      #expect(spill.verdict(of: 0) == nil)
      #expect(try spill.write(piece: 0, offset: offset, data: data))
    }
    #expect(spill.verdict(of: 0) == true)
    let files = try stored(spill)
    #expect(files.count == 2)
    #expect(files.reduce(0) { $0 + $1.count } >= Self.pieceLength)
    for file in files { #expect(file.range(of: Self.marker) == nil, "Plaintext on disk") }
    #expect(try spill.read(piece: 0, offset: 100, length: 40_000) == Self.content[100..<40_100])
    #expect(try spill.read(piece: 0, offset: 0, length: Self.pieceLength) == Self.content[0..<Self.pieceLength])
    #expect(try spill.read(piece: 0, offset: Self.pieceLength - 1, length: 2) == nil)
    // Sent: its room goes back.
    spill.drop(piece: 0)
    #expect(!spill.contains(piece: 0))
    #expect(try stored(spill).count == 1)
    spill.close()
    #expect(!FileManager.default.fileExists(atPath: spill.directory.path))
  }

  @Test func neverLetsUncheckedDataOut() throws {
    let root = folder()
    defer { try? FileManager.default.removeItem(at: root) }
    let spill = try PieceSpill(info: try Self.info(), root: root)
    defer { spill.close() }
    for (offset, data) in Self.blocks(ofPiece: 1) {
      var sent = data
      if offset == Merkle.blockSize { sent[sent.startIndex + 9] ^= 0xFF }
      try spill.write(piece: 1, offset: offset, data: sent)
    }
    #expect(spill.verdict(of: 1) == false)
    #expect(try spill.read(piece: 1, offset: 0, length: 10) == nil)
    // Asked for again after it's dropped, it passes.
    spill.drop(piece: 1)
    for (offset, data) in Self.blocks(ofPiece: 1) { try spill.write(piece: 1, offset: offset, data: data) }
    #expect(spill.verdict(of: 1) == true)
    for (offset, data) in Self.blocks(ofPiece: 0) { try spill.write(piece: 0, offset: offset, data: data) }
    // Two pieces are held, so there's no room for a third until one of them was sent.
    #expect(try !spill.write(piece: 2, offset: 0, data: Self.blocks(ofPiece: 2)[0].data))
    #expect(!spill.hasRoom(for: 2))
    spill.drop(piece: 1)
    #expect(spill.hasRoom(for: 2))
    // The short last piece.
    for (offset, data) in Self.blocks(ofPiece: 2).shuffled() { try spill.write(piece: 2, offset: offset, data: data) }
    #expect(spill.verdict(of: 2) == true)
    #expect(try spill.read(piece: 2, offset: 0, length: Self.content.count - 2 * Self.pieceLength) == Self.content[(2 * Self.pieceLength)...])
  }

  /// What was hashed is what's kept: a block that comes again, maybe from someone else, is left out.
  @Test func keepsTheFirstOfEachBlock() throws {
    let root = folder()
    defer { try? FileManager.default.removeItem(at: root) }
    let spill = try PieceSpill(info: try Self.info(), root: root)
    defer { spill.close() }
    let blocks = Self.blocks(ofPiece: 0)
    try spill.write(piece: 0, offset: 0, data: blocks[0].data)
    try spill.write(piece: 0, offset: 0, data: Data(count: Merkle.blockSize))
    for (offset, data) in blocks.dropFirst() { try spill.write(piece: 0, offset: offset, data: data) }
    #expect(spill.verdict(of: 0) == true)
    #expect(try spill.read(piece: 0, offset: 0, length: 16) == Self.content[0..<16])
    // Blocks that can't be the piece's are ignored.
    try spill.write(piece: 0, offset: 7, data: Data(count: Merkle.blockSize))
    try spill.write(piece: 0, offset: 0, data: Data(count: 5))
    #expect(try !spill.write(piece: 99, offset: 0, data: Data(count: Merkle.blockSize)))
    #expect(try !spill.write(piece: -1, offset: 0, data: Data(count: Merkle.blockSize)))
  }

  @Test func noticesWhenTheFilesChange() throws {
    let root = folder()
    defer { try? FileManager.default.removeItem(at: root) }
    let spill = try PieceSpill(info: try Self.info(), root: root)
    defer { spill.close() }
    for (offset, data) in Self.blocks(ofPiece: 0) { try spill.write(piece: 0, offset: offset, data: data) }
    #expect(spill.verdict(of: 0) == true)
    let name = try #require(try FileManager.default.contentsOfDirectory(atPath: spill.directory.path).first { $0 != "lock" })
    let handle = try FileHandle(forUpdating: spill.directory.appending(path: name))
    try handle.seek(toOffset: 20)
    let byte = try #require(try handle.read(upToCount: 1))
    try handle.seek(toOffset: 20)
    try handle.write(contentsOf: Data([byte[byte.startIndex] ^ 1]))
    try handle.close()
    #expect(throws: PieceSpill.Damaged.self) { try spill.read(piece: 0, offset: 0, length: 100) }
    // Other blocks are still fine.
    #expect(try spill.read(piece: 0, offset: Merkle.blockSize, length: 100) == Self.content[Merkle.blockSize..<Merkle.blockSize + 100])
  }

  /// A forced quit leaves files behind. They're removed the next time, but not those of a spill that's in use.
  @Test func removesLeftovers() throws {
    let root = folder()
    defer { try? FileManager.default.removeItem(at: root) }
    let spill = try PieceSpill(info: try Self.info(), root: root)
    try spill.write(piece: 0, offset: 0, data: Self.blocks(ofPiece: 0)[0].data)
    let left = root.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: left, withIntermediateDirectories: true)
    try Data("x".utf8).write(to: left.appending(path: "lock"))
    try Data(count: 1_000).write(to: left.appending(path: "1"))
    try Data("stray".utf8).write(to: root.appending(path: "stray"))

    PieceSpill.removeLeftovers(in: root)
    #expect(!FileManager.default.fileExists(atPath: left.path))
    #expect(!FileManager.default.fileExists(atPath: root.appending(path: "stray").path))
    #expect(FileManager.default.fileExists(atPath: spill.directory.path))
    #expect(spill.contains(piece: 0))
    spill.close()
    PieceSpill.removeLeftovers(in: root)
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
  }

  @Test func goesAwayWithItsTransfer() throws {
    let root = folder()
    defer { try? FileManager.default.removeItem(at: root) }
    var spill: PieceSpill? = try PieceSpill(info: try Self.info(), root: root)
    let directory = try #require(spill?.directory)
    try spill?.write(piece: 0, offset: 0, data: Self.blocks(ofPiece: 0)[0].data)
    #expect(FileManager.default.fileExists(atPath: directory.path))
    spill = nil
    #expect(!FileManager.default.fileExists(atPath: directory.path))
  }

  @Test func saysHowMuchRoomItNeeds() throws {
    let info = try Self.info()
    #expect(PieceSpill.space(for: info, largestInMemory: Self.pieceLength) == nil)
    let space = try #require(PieceSpill.space(for: info, largestInMemory: Self.pieceLength - 1, root: folder()))
    #expect(space.needed == 2 * (Int64(Self.pieceLength) + 4 * 16 + Int64(Merkle.blockSize)))
    // Only the pieces of the files that are wanted count.
    #expect(PieceSpill.space(for: info, files: [], largestInMemory: 1) == nil)
    #expect(PieceSpill.largestPiece(of: info, files: nil) == Self.pieceLength)

    let short = TemporarySpace(needed: 100 << 20, available: 40 << 20)
    #expect(short.missing == 60 << 20)
    #expect(!short.isEnough)
    #expect(short.problem != nil)
    #expect(!short.note.isEmpty)
    let enough = TemporarySpace(needed: 100 << 20, available: 400 << 20)
    #expect(enough.isEnough)
    #expect(enough.problem == nil)
    #expect(TemporarySpace(needed: 1, available: nil).isEnough)
    #expect(PieceSpill.availableSpace(at: folder().appending(path: "not/there/yet")) != nil)
  }

  /// v2 torrents never need the room: their blocks are proven one by one.
  @Test func v2TorrentsNeedNone() throws {
    let fixture = FileManager.default.temporaryDirectory.appending(path: "SwirlSpill-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: fixture) }
    try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
    try Self.content.write(to: fixture.appending(path: "data.bin"))
    for format in TorrentCreator.Format.allCases {
      var options = TorrentCreator.Options()
      options.format = format
      options.pieceLength = Self.pieceLength
      let info = try Metainfo(data: TorrentCreator().create(from: fixture.appending(path: "data.bin"), options: options)).info
      #expect((PieceSpill.space(for: info, largestInMemory: 1) == nil) == (format == .v2), "\(format)")
    }
  }
}
