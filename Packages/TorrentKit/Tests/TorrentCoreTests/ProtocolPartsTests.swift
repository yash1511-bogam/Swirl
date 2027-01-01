import Foundation
import Testing
@testable import TorrentCore

/// The smaller parts of the protocol that are pure logic: allowed-fast sets (BEP 6), links to part of a torrent (BEP 53),
/// hints about shared files (BEP 38), and how the piece picker takes suggestions, failed pieces and the last blocks.
@Suite("Protocol parts", .timeLimit(.minutes(1)))
struct ProtocolPartsTests {
  // MARK: Allowed fast (BEP 6)

  /// The example in BEP 6.
  @Test func makesTheAllowedFastSetOfBEP6() {
    let hash = Data(repeating: 0xAA, count: 20)
    #expect(AllowedFast.pieces(count: 7, pieceCount: 1313, infoHash: hash, address: [80, 4, 4, 200]) == [1059, 431, 808, 1217, 287, 376, 1188])
    #expect(
      AllowedFast.pieces(count: 9, pieceCount: 1313, infoHash: hash, address: [80, 4, 4, 200]) == [1059, 431, 808, 1217, 287, 376, 1188, 353, 508])
    // The same network gets the same set, also as an IPv4 address inside IPv6.
    #expect(AllowedFast.pieces(count: 7, pieceCount: 1313, infoHash: hash, address: [80, 4, 4, 1]).prefix(7) == [1059, 431, 808, 1217, 287, 376, 1188])
    let mapped: [UInt8] = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF, 80, 4, 4, 9]
    #expect(AllowedFast.pieces(count: 7, pieceCount: 1313, infoHash: hash, address: mapped) == [1059, 431, 808, 1217, 287, 376, 1188])
  }

  @Test func keepsAllowedFastSetsWithinTheTorrent() {
    let hash = Data(repeating: 0x42, count: 20)
    let small = AllowedFast.pieces(pieceCount: 3, infoHash: hash, address: [10, 0, 0, 1])
    #expect(Set(small) == [0, 1, 2])
    #expect(AllowedFast.pieces(pieceCount: 1, infoHash: hash, address: [10, 0, 0, 1]) == [0])
    #expect(AllowedFast.pieces(pieceCount: 0, infoHash: hash, address: [10, 0, 0, 1]).isEmpty)
    #expect(AllowedFast.pieces(pieceCount: 100, infoHash: Data(count: 19), address: [10, 0, 0, 1]).isEmpty)
    #expect(AllowedFast.pieces(pieceCount: 100, infoHash: hash, address: [1, 2, 3]).isEmpty)
    let ipv6 = AllowedFast.pieces(pieceCount: 5000, infoHash: hash, address: [0x20, 0x01, 0x0d, 0xb8, 0, 1] + Array(repeating: 7, count: 10))
    #expect(ipv6.count == AllowedFast.count && Set(ipv6).count == AllowedFast.count && ipv6.allSatisfy { (0..<5000).contains($0) })
    // Another site's addresses get another set.
    #expect(ipv6 != AllowedFast.pieces(pieceCount: 5000, infoHash: hash, address: [0x20, 0x01, 0x0d, 0xb8, 0, 2] + Array(repeating: 7, count: 10)))
  }

  // MARK: Links to part of a torrent (BEP 53)

  @Test func writesTheFilesALinkSelects() throws {
    #expect(MagnetLink.ranges([0, 2, 3, 4, 7]) == "0,2-4,7")
    #expect(MagnetLink.ranges([5]) == "5")
    #expect(MagnetLink.ranges([-1, 1, 2]) == "1-2")
    #expect(MagnetLink.ranges([]) == "")
    var link = try MagnetLink("magnet:?xt=urn:btih:\(String(repeating: "ab", count: 20))&dn=Album")
    #expect(!link.uri.contains("so="))
    link.selectedFiles = [0, 2, 3, 4, 9, 10]
    #expect(link.uri.hasSuffix("&so=0,2-4,9-10"))
    #expect(try MagnetLink(link.uri).selectedFiles == [0, 2, 3, 4, 9, 10])
    #expect(try MagnetLink(link.uri).displayName == "Album")
  }

  // MARK: Hints about shared files (BEP 38)

  @Test func readsHintsAboutSharedFilesCarefully() throws {
    let v1 = Data(repeating: 1, count: 20), v2 = Data(repeating: 2, count: 32)
    var similar: [BencodeValue] = [.bytes(v1), .bytes(v2), .bytes(Data(count: 7)), .integer(5), .bytes(v1)]
    similar += (0..<200).map { .bytes(Data(repeating: UInt8($0), count: 20)) }
    let collections: [BencodeValue] = [
      .string("com.example.show.s1"), .string(""), .bytes(Data([0xFF, 0xFE])), .string("tab\there"), .string(String(repeating: "x", count: 300)),
      .string("com.example.show.s1"), .string("com.example.show.s2"),
    ]
    let hints = ReuseHints(.dictionary([Data("similar".utf8): .list(similar), Data("collections".utf8): .list(collections)]))
    #expect(hints.similar.count == ReuseHints.maximumCount)
    #expect(hints.similar.prefix(2) == [v1, v2])
    #expect(hints.collections == ["com.example.show.s1", "com.example.show.s2"])
    #expect(ReuseHints(.integer(3)).isEmpty)
    #expect(ReuseHints(nil).isEmpty)
    #expect(ReuseHints(.dictionary([Data("similar".utf8): .string("nope")])).isEmpty)
  }

  @Test func tellsWhichTorrentsMayShareFiles() {
    let mine = [Data(repeating: 3, count: 32)]
    let other = [Data(repeating: 4, count: 20)]
    // A hint of 20 bytes stands for a version 2 hash that begins with it.
    #expect(ReuseHints().relates(mine, to: ReuseHints(similar: [Data(repeating: 3, count: 20)]), other))
    #expect(ReuseHints(similar: other).relates(mine, to: ReuseHints(), other))
    #expect(ReuseHints(collections: ["a"]).relates(mine, to: ReuseHints(collections: ["b", "a"]), other))
    #expect(!ReuseHints(collections: ["a"]).relates(mine, to: ReuseHints(collections: ["b"]), other))
    let merged = ReuseHints(similar: other, collections: ["a"]).merged(with: ReuseHints(similar: other + mine, collections: ["a", "b"]))
    #expect(merged.similar == other + mine && merged.collections == ["a", "b"])
  }

  /// Hints from outside the info dictionary stay when the torrent is written again, and both kinds count.
  @Test func keepsHintsWithTheTorrent() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "SwirlHints-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data(repeating: 9, count: 40_000).write(to: folder.appending(path: "a.bin"))
    try Data(repeating: 8, count: 20_000).write(to: folder.appending(path: "b.bin"))
    var metainfo = try Metainfo(data: try TorrentCreator().create(from: folder, options: TorrentCreator.Options()))
    metainfo.hints = ReuseHints(similar: [Data(repeating: 5, count: 20)], collections: ["com.example.c"])
    let again = try Metainfo(data: metainfo.encoded())
    #expect(again.hints == metainfo.hints)
    #expect(again.info.infoHashes == metainfo.info.infoHashes)
    #expect(again.allHints.collections == ["com.example.c"])
  }

  // MARK: Piece picker

  func picker(pieces: Int = 8, blocks: Int = 4) -> PiecePicker {
    PiecePicker(pieceCount: pieces, pieceLength: blocks * PiecePicker.blockSize, lastPieceLength: blocks * PiecePicker.blockSize)
  }

  @Test func startsSuggestedPiecesFirst() {
    var p = picker()
    let all = Bitfield(count: 8, allSet: true)
    let first = p.nextRequests(for: 1, peerHas: all, limit: 2, suggested: [6, 99, -1])
    #expect(first.map(\.piece) == [6, 6])
    // What's in progress still comes first, then the suggestion.
    let second = p.nextRequests(for: 2, peerHas: all, limit: 2, suggested: [3])
    #expect(second.map(\.piece) == [6, 6])
    let third = p.nextRequests(for: 2, peerHas: all, limit: 2, suggested: [3])
    #expect(third.map(\.piece) == [3, 3])
    // One that the peer doesn't have is left alone.
    var none = Bitfield(count: 8)
    none[1] = true
    let fourth = p.nextRequests(for: 3, peerHas: none, limit: 2, suggested: [3, 6])
    #expect(fourth.map(\.piece) == [1, 1])
  }

  /// A piece that failed comes from one peer at a time, so that the next check says who sent it.
  @Test func asksForFailedPiecesFromOnePeer() {
    var p = picker(pieces: 2)
    var only = Bitfield(count: 2)
    only[0] = true
    let first = p.nextRequests(for: 1, peerHas: only, limit: 8)
    for request in first { _ = p.received(request, from: 1) }
    let senders = p.markFailed(0)
    #expect(senders == [1])
    p.askFromOne(0)
    let secondPeer = p.nextRequests(for: 2, peerHas: only, limit: 2)
    #expect(secondPeer.count == 2)
    // Another peer leaves it while the first has blocks of it on their way.
    let thirdPeer = p.nextRequests(for: 3, peerHas: only, limit: 8, endGame: false)
    #expect(thirdPeer.isEmpty)
    p.release(peer: 2)
    let again = p.nextRequests(for: 3, peerHas: only, limit: 8, endGame: false)
    #expect(again.count == 4)
    for request in again { _ = p.received(request, from: 3) }
    #expect(p.piecesBeingChecked == [0])
    p.markVerified(0)
    #expect(p.oneSource.isEmpty)
  }

  @Test func leavesHeldPiecesAlone() {
    var p = picker(pieces: 3)
    p.held = [0, 1]
    let all = Bitfield(count: 3, allSet: true)
    let whileHeld = p.nextRequests(for: 1, peerHas: all, limit: 16)
    #expect(whileHeld.map(\.piece) == [2, 2, 2, 2])
    p.held = []
    // Piece 2 has all its blocks asked for, so what comes now is the four blocks of each of pieces 0 and 1.
    let afterwards = p.nextRequests(for: 1, peerHas: all, limit: 16)
    #expect(afterwards.count == 8 && afterwards.allSatisfy { $0.piece < 2 })
  }

  /// At the end, a second peer is asked only for blocks the controller chooses, and never twice by the same one.
  @Test func letsTheLastBlocksBeAskedTwice() {
    var p = picker(pieces: 1, blocks: 2)
    let all = Bitfield(count: 1, allSet: true)
    let first = p.nextRequests(for: 1, peerHas: all, limit: 8, endGame: false)
    #expect(first.count == 2)
    #expect(p.isInEndGame)
    let secondPeer = p.nextRequests(for: 2, peerHas: all, limit: 8, endGame: false)
    #expect(secondPeer.isEmpty)
    let outstanding = p.outstandingBlocks(peerHas: all, excluding: 2, limit: 10)
    #expect(outstanding.map { $0.request } == first && outstanding.allSatisfy { $0.owners == [1] })
    #expect(p.outstandingBlocks(peerHas: all, excluding: 1, limit: 10).isEmpty)
    let asked = p.duplicate(first[1], for: 2)
    #expect(asked)
    let askedAgain = p.duplicate(first[1], for: 2)
    #expect(!askedAgain)
    #expect(p.outstandingBlocks(peerHas: all, excluding: 3, limit: 10).map { $0.request } == [first[0]])
    let arrived = p.received(first[1], from: 2)
    #expect(arrived.cancelFrom == [1] && !arrived.isDuplicate)
    let askedAfterArrival = p.duplicate(first[1], for: 3)
    #expect(!askedAfterArrival)
  }

  @Test func forgetsAPieceAPeerNoLongerHas() {
    var p = picker(pieces: 2)
    p.peerHas(Bitfield(count: 2, allSet: true))
    p.peerLost(piece: 1)
    p.peerLost(piece: 1)
    p.peerLost(piece: 7)
    #expect(p.availability == [1, 0])
  }
}
