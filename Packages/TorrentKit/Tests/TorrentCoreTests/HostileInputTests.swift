import Foundation
import Testing
@testable import TorrentCore

/// Torrents and links come from strangers. None of them may crash the app or use up its memory.
@Suite("Hostile input")
struct HostileInputTests {
  private func info(_ tree: [String: BencodeValue], pieceLength: Int) -> Data {
    Bencode.encode(.dictionary([
      Data("file tree".utf8): .dictionary(Dictionary(uniqueKeysWithValues: tree.map { (Data($0.key.utf8), $0.value) })),
      Data("meta version".utf8): .integer(2), Data("name".utf8): .bytes(Data("x".utf8)), Data("piece length".utf8): .integer(Int64(pieceLength)),
    ]))
  }

  private func file(_ length: Int) -> BencodeValue {
    .dictionary([Data(): .dictionary([Data("length".utf8): .integer(Int64(length)), Data("pieces root".utf8): .bytes(Data(repeating: 1, count: 32))])])
  }

  @Test(arguments: [Int.max, Int.max / 2, 1 << 60, 1 << 52]) func refusesLengthsThatCannotBeAddedUp(length: Int) {
    #expect(throws: (any Error).self) { try TorrentInfo.parse(rawInfo: info(["a": file(length), "b": file(length), "c": file(length)], pieceLength: 1 << 28)) }
  }

  @Test func refusesMorePiecesThanFitInMemory() {
    #expect(throws: (any Error).self) { try TorrentInfo.parse(rawInfo: info(["a": file(1 << 50)], pieceLength: 16384)) }
    #expect(throws: (any Error).self) { try TorrentInfo.parse(rawInfo: info(["a": file((TorrentInfo.maximumPieces + 1) * 16384)], pieceLength: 16384)) }
  }

  @Test func acceptsLargeTorrents() throws {
    // 4 TB in pieces of 16 MB.
    let parsed = try TorrentInfo.parse(rawInfo: info(["a": file(1 << 42)], pieceLength: 1 << 24))
    #expect(parsed.pieceCount == 1 << 18)
    #expect(parsed.filesWithoutLayers.map(\.pieceCount) == [1 << 18])
  }

  @Test func limitsWhatALinkSelects() throws {
    let start = ContinuousClock.now
    let ranges = (0..<2000).map { "\($0 * 100_000)-\($0 * 100_000 + 99_998)" }.joined(separator: ",")
    let link = try MagnetLink("magnet:?xt=urn:btih:\(String(repeating: "ab", count: 20))&so=\(ranges)")
    #expect((link.selectedFiles?.count ?? 0) <= 100_000)
    #expect(ContinuousClock.now - start < .seconds(5))
    let odd = try MagnetLink("magnet:?xt=urn:btih:\(String(repeating: "ab", count: 20))&so=0,2,4-6,9-7,-3,\(Int.min)-\(Int.max)")
    #expect(odd.selectedFiles?.isSuperset(of: [0, 2, 4, 5, 6]) == true)
  }

  @Test func limitsTrackersAndLeavesOutLocalOnes() throws {
    let many = (0..<500).map { "&tr=udp://t\($0).example.org:80" }.joined()
    #expect(try MagnetLink("magnet:?xt=urn:btih:\(String(repeating: "ab", count: 20))\(many)").trackers.count == 100)
    for host in ["localhost", "127.0.0.1", "127.1", "2130706433", "0x7f.0.0.1", "0177.0.0.1", "10.0.0.1", "192.168.1.1", "172.20.0.1", "169.254.169.254",
      "0.0.0.0", "[::1]", "[fe80::1]", "[fd00::1]", "[::ffff:127.0.0.1]", "printer.local", "a.localhost", "localhost."] {
      #expect(!TrackerURL.isPublic("http://\(host):8080/announce"), "\(host)")
    }
    for host in ["tracker.example.org", "8.8.8.8", "172.32.0.1", "[2001:db8::1]", "1337x.example", "9.rarbg.example"] {
      #expect(TrackerURL.isPublic("http://\(host):8080/announce"), "\(host)")
    }
  }
}
