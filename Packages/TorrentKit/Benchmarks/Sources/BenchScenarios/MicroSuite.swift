import BenchKit
import BenchSwarm
import Foundation
import TorrentEngine

/// Small measurements of what the engine does most often, through what TorrentCore and TorrentEngine make public. Those
/// that need the engine's internals are in `swirl-internals`.
public enum MicroSuite {
  public static func benchmarks() async throws -> [MicroBenchmark] {
    var generator = SeededGenerator(seed: 42)
    func random(_ count: Int) -> Data {
      var data = Data(count: count)
      data.withUnsafeMutableBytes { ContentGenerator(kind: .random, seed: generator.next(), path: ["micro"]).fill($0, at: 0) }
      return data
    }
    let block = random(16 * 1024), piece = random(1 << 20), large = random(16 << 20)

    // A v1 and a v2 torrent with pieces of 1 MiB, for checking pieces as the engine does.
    let v1Spec = FixtureSpec.single("Micro v1.bin", length: 8 << 20, pieceLength: 1 << 20, format: .v1, seed: 43)
    let v2Spec = FixtureSpec.single("Micro v2.bin", length: 8 << 20, pieceLength: 1 << 20, format: .v2, seed: 44)
    let v1 = try Fixture(spec: v1Spec, torrent: try await FixtureBuilder.torrent(for: v1Spec))
    let v2 = try Fixture(spec: v2Spec, torrent: try await FixtureBuilder.torrent(for: v2Spec))
    let v1Piece = v1Spec.generator(for: v1Spec.files[0].path).bytes(at: 0, count: 1 << 20)
    let v2Piece = v2Spec.generator(for: v2Spec.files[0].path).bytes(at: 0, count: 1 << 20)

    // Torrents like the ones people add: 2,000 pieces, and 10,000 small files.
    let typical = LibraryMaker.transfer(0, using: &generator)
    let manyFiles = try await FixtureBuilder.torrent(for: Catalog.smallFiles(10_000))
    let typicalValue = try Bencode.decode(typical)
    let dhtReply = Bencode.encode([
      "t": .bytes(Data([1, 2])), "y": "r",
      "r": ["id": .bytes(random(20)), "token": .bytes(random(8)), "values": .list((0..<50).map { _ in .bytes(random(6)) })],
    ])
    let magnet =
      "magnet:?xt=urn:btih:\(random(20).hexString)&dn=Ubuntu%2026.04%20Desktop&"
      + (0..<10).map { "tr=udp%3A%2F%2Ftracker\($0).example.org%3A1337%2Fannounce" }.joined(separator: "&")
    let compact = random(200 * 6)
    let leaves = (0..<4_096).map { _ in random(32) }

    var benchmarks: [MicroBenchmark] = [
      MicroBenchmark("sha1-16k", bytesPerOperation: block.count) { blackHole(Hashing.sha1(block)) },
      MicroBenchmark("sha1-1m", bytesPerOperation: piece.count) { blackHole(Hashing.sha1(piece)) },
      MicroBenchmark("sha1-16m", bytesPerOperation: large.count) { blackHole(Hashing.sha1(large)) },
      MicroBenchmark("sha256-16k", bytesPerOperation: block.count) { blackHole(Hashing.sha256(block)) },
      MicroBenchmark("piece-check-v1-1m", bytesPerOperation: v1Piece.count) { blackHole(v1.info.verify(piece: 0, data: v1Piece)) },
      MicroBenchmark("piece-check-v2-1m", bytesPerOperation: v2Piece.count) { blackHole(v2.info.verify(piece: 0, data: v2Piece)) },
      MicroBenchmark("piece-hasher-v1-1m", bytesPerOperation: v1Piece.count) {
        // The check for pieces too large for memory: in parts of a block, as they arrive.
        guard var hasher = PieceHasher(info: v1.info, piece: 0) else { return }
        var offset = 0
        while offset < v1Piece.count {
          hasher.update(v1Piece.subdata(in: offset..<min(offset + 16_384, v1Piece.count)))
          offset += 16_384
        }
        blackHole(hasher.finish())
      },
      MicroBenchmark("merkle-root-4096") { blackHole(Merkle.root(of: leaves, width: 4_096)) },
      MicroBenchmark("bencode-decode-torrent", bytesPerOperation: typical.count) { blackHole(try? Bencode.decode(typical)) },
      MicroBenchmark("bencode-encode-torrent", bytesPerOperation: typical.count) { blackHole(Bencode.encode(typicalValue)) },
      MicroBenchmark("bencode-decode-dht-reply", bytesPerOperation: dhtReply.count) { blackHole(try? Bencode.decode(dhtReply, limits: .message)) },
      MicroBenchmark("metainfo-parse", bytesPerOperation: typical.count) { blackHole(try? Metainfo(data: typical)) },
      MicroBenchmark("metainfo-parse-10000-files", bytesPerOperation: manyFiles.count) { blackHole(try? Metainfo(data: manyFiles)) },
      MicroBenchmark("magnet-parse") { blackHole(try? MagnetLink(magnet)) },
      MicroBenchmark("compact-peers-200") { blackHole(PeerAddress.parseCompact(compact)) },
    ]
    benchmarks += pickers()
    return benchmarks
  }

  /// The piece picker on a torrent of 10,000 pieces of 16 blocks, with 50 peers' worth of availability. One operation asks
  /// for 16 blocks and receives them; a piece that's complete is marked as checked.
  static func pickers() -> [MicroBenchmark] {
    let count = 10_000, blocks = 16, size = blocks * PiecePicker.blockSize
    var generator = SeededGenerator(seed: 7)
    var peers: [Bitfield] = []
    for _ in 0..<50 {
      var bits = Bitfield(count: count)
      for index in 0..<count where Double.random(in: 0..<1, using: &generator) < 0.6 { bits[index] = true }
      peers.append(bits)
    }
    let everything = Bitfield(count: count, allSet: true)
    func picker(_ mode: PieceSelectionMode, window: Bool) -> MicroBenchmark {
      var state = PiecePicker(pieceCount: count, pieceLength: size, lastPieceLength: size)
      var position = 0
      return MicroBenchmark("picker-\(mode == .rarestFirst ? "rarest" : "sequential")\(window ? "-streaming" : "")-10000") {
        state = PiecePicker(pieceCount: count, pieceLength: size, lastPieceLength: size)
        state.mode = mode
        for bits in peers { state.peerHas(bits) }
      } operation: {
        if window {
          state.deadlineWindow = position..<min(position + 24, count)
          position = (position + 1) % count
        }
        let requests = state.nextRequests(for: 1, peerHas: everything, limit: blocks)
        if requests.isEmpty { state.resetHave(Bitfield(count: count)) }
        for request in requests {
          if state.received(request, from: 1).pieceComplete { state.markVerified(request.piece) }
        }
      }
    }
    var interest = Bitfield(count: count)
    for index in stride(from: 0, to: count, by: 3) { interest[index] = true }
    let mask = Bitfield(count: count, allSet: true)
    return [
      picker(.rarestFirst, window: false), picker(.sequential, window: false), picker(.rarestFirst, window: true),
      MicroBenchmark("bitfield-interest-10000") { blackHole(interest.lacksAny(of: peers[0], within: mask)) },
    ]
  }
}
