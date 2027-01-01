import Foundation
import Testing
import TorrentCore

@testable import BenchKit
@testable import BenchSwarm

@Suite("Content and torrents")
struct FixtureTests {
  @Test func contentIsTheSameAtEveryOffset() {
    let generator = ContentGenerator(kind: .random, seed: 9, path: ["Film.mp4"])
    let whole = generator.bytes(at: 0, count: 100_000)
    for (offset, count) in [(0, 1), (1, 7), (3, 64), (8, 8), (12_345, 4_321), (99_990, 10)] {
      #expect(generator.bytes(at: Int64(offset), count: count) == whole.subdata(in: offset..<(offset + count)), "at \(offset)")
    }
    #expect(ContentGenerator(kind: .random, seed: 9, path: ["Film.mp4"]).bytes(at: 0, count: 64) == whole.prefix(64))
    #expect(ContentGenerator(kind: .random, seed: 9, path: ["Other.mp4"]).bytes(at: 0, count: 64) != whole.prefix(64))
    #expect(ContentGenerator(kind: .zeros, seed: 9, path: ["Film.mp4"]).bytes(at: 77, count: 1_000) == Data(count: 1_000))
  }

  @Test func seededChoicesRepeat() {
    var a = SeededGenerator(seed: 200), b = SeededGenerator(seed: 200)
    let first = (0..<100).map { _ in a.next() }, second = (0..<100).map { _ in b.next() }
    #expect(first == second)
  }

  /// Writes the files of a spec, so that `TorrentCreator` can make the torrent the apps would make from them.
  static func materialize(_ spec: FixtureSpec) throws -> URL {
    let root = FileManager.default.temporaryDirectory.appending(path: "SwirlBenchFixture-\(UUID().uuidString)")
    let base = spec.isSingleFile ? root : root.appending(path: spec.name)
    for file in spec.files {
      let url = file.path.reduce(base) { $0.appending(path: $1) }
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try spec.generator(for: file.path).bytes(at: 0, count: Int(file.length)).write(to: url)
    }
    return spec.isSingleFile ? root.appending(path: spec.files[0].path[0]) : base
  }

  static let multiFile = FixtureSpec(
    name: "Album", files: [
      .init(path: ["b", "two.raw"], length: 333_333), .init(path: ["a.raw"], length: 700_000), .init(path: ["notes.txt"], length: 12_345),
      .init(path: ["empty.txt"], length: 0),
    ], pieceLength: 32 * 1024, seed: 3)

  @Test(arguments: TorrentCreator.Format.allCases, [false, true])
  func torrentsAreExactlyWhatTheAppsMake(format: TorrentCreator.Format, isSingle: Bool) async throws {
    var spec = isSingle ? FixtureSpec.single("Single.bin", length: 1_234_567, pieceLength: 64 * 1024, seed: 5) : Self.multiFile
    spec.format = format
    let content = try Self.materialize(spec)
    defer { try? FileManager.default.removeItem(at: content.deletingLastPathComponent()) }
    var options = TorrentCreator.Options()
    options.format = format
    options.pieceLength = spec.pieceLength
    options.creationDate = nil
    let expected = try Metainfo(data: try TorrentCreator().create(from: content, options: options))
    let made = try Metainfo(data: try await FixtureBuilder.torrent(for: spec))
    #expect(made.info.rawInfo == expected.info.rawInfo)
    #expect(made.info.infoHashes == expected.info.infoHashes)
    #expect(made.pieceLayers == expected.pieceLayers)
  }

  @Test(arguments: TorrentCreator.Format.allCases)
  func everyPieceChecksOut(format: TorrentCreator.Format) async throws {
    var spec = Self.multiFile
    spec.format = format
    let fixture = try Fixture(spec: spec, torrent: try await FixtureBuilder.torrent(for: spec))
    for piece in 0..<fixture.pieceCount {
      var data = Data(count: fixture.info.pieceSize(piece))
      data.withUnsafeMutableBytes { fixture.fill($0, piece: piece, offset: 0) }
      #expect(fixture.verify(piece: piece, data: data), "piece \(piece)")
    }
    // A block from the middle of a piece is that part of the piece.
    var whole = Data(count: fixture.info.pieceSize(1))
    whole.withUnsafeMutableBytes { fixture.fill($0, piece: 1, offset: 0) }
    var part = Data(count: 1_000)
    part.withUnsafeMutableBytes { fixture.fill($0, piece: 1, offset: 5_000) }
    #expect(part == whole.subdata(in: 5_000..<6_000))
  }

  @Test func filesOfZerosNeedNoHashingButCheckOut() async throws {
    let spec = FixtureSpec.single("Zeros.bin", length: 5 << 20 + 123, pieceLength: 1 << 20, content: .zeros, seed: 1)
    let fixture = try Fixture(spec: spec, torrent: try await FixtureBuilder.torrent(for: spec))
    #expect(fixture.pieceCount == 6)
    #expect(fixture.verify(piece: 0, data: Data(count: 1 << 20)))
    #expect(fixture.verify(piece: 5, data: Data(count: 123)))
  }

  @Test func addingATrackerKeepsTheInfoHash() async throws {
    let torrent = try await FixtureBuilder.torrent(for: Self.multiFile)
    let tracked = try FixtureBuilder.adding(tracker: "http://127.0.0.1:6969/announce", to: torrent)
    #expect(try Metainfo(data: tracked).info.infoHashes == Metainfo(data: torrent).info.infoHashes)
    #expect(tracked.range(of: Data("6969".utf8)) != nil)
  }

  @Test(arguments: [
    FixtureSpec(name: "x", files: [], pieceLength: 16_384, seed: 1),
    FixtureSpec(name: "x", files: [.init(path: ["a"], length: 10)], pieceLength: 1_000, seed: 1),
    FixtureSpec(name: "x", files: [.init(path: [".."], length: 10)], pieceLength: 16_384, seed: 1),
    FixtureSpec(name: "x", files: [.init(path: ["a/b"], length: 10)], pieceLength: 16_384, seed: 1),
    FixtureSpec(name: "x", files: [.init(path: ["a"], length: 10), .init(path: ["a"], length: 5)], pieceLength: 16_384, seed: 1),
    FixtureSpec(name: "x", files: [.init(path: ["a"], length: -1)], pieceLength: 16_384, seed: 1),
  ])
  func specsThatNoTorrentCanHaveAreRefused(_ spec: FixtureSpec) async {
    await #expect(throws: FixtureSpec.Problem.self) { try await FixtureBuilder.torrent(for: spec) }
  }
}
