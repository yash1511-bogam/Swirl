import Foundation
import Testing

@testable import TorrentCore

/// Web seeds' addresses (BEP 19 and BEP 17), which come from whoever made a torrent or a link, and the stretches the
/// picker gives such servers.
@Suite("Web seed addresses and stretches")
struct WebSeedAddressTests {
  @Test func addressesOfFiles() throws {
    let folder = try #require(WebSeedAddress("https://mirror.example/pub/", kind: .files))
    // Several files: the address is the parent of the torrent's folder, and every name is percent-encoded on its own.
    let url = folder.fileURL(name: "My Album", path: ["CD 1", "01 #1 – Ünïcode?&=+%.flac"], isMultiFile: true)
    #expect(url?.absoluteString == "https://mirror.example/pub/My%20Album/CD%201/01%20%231%20%E2%80%93%20%C3%9Cn%C3%AFcode%3F%26%3D%2B%25.flac")
    // Without a slash at its end, one is added for several files.
    let bare = try #require(WebSeedAddress("http://mirror.example/pub", kind: .files))
    #expect(bare.fileURL(name: "Album", path: ["a.txt"], isMultiFile: true)?.absoluteString == "http://mirror.example/pub/Album/a.txt")
    // One file: the address itself, or with the name when it ends with a slash.
    let file = try #require(WebSeedAddress("http://mirror.example/files/disk.iso", kind: .files))
    #expect(file.fileURL(name: "disk.iso", path: ["disk.iso"], isMultiFile: false)?.absoluteString == "http://mirror.example/files/disk.iso")
    #expect(folder.fileURL(name: "disk image.iso", path: ["disk image.iso"], isMultiFile: false)?.absoluteString == "https://mirror.example/pub/disk%20image.iso")
    let host = try #require(WebSeedAddress("http://mirror.example", kind: .files))
    #expect(host.fileURL(name: "x.bin", path: ["x.bin"], isMultiFile: false)?.absoluteString == "http://mirror.example/x.bin")
    // A query stays at the end.
    let signed = try #require(WebSeedAddress("https://cdn.example/t/?token=abc", kind: .files))
    #expect(signed.fileURL(name: "A", path: ["b"], isMultiFile: true)?.absoluteString == "https://cdn.example/t/A/b?token=abc")
    // Names that would lead to another folder can't be part of an address.
    #expect(folder.fileURL(name: "A", path: ["..", "etc"], isMultiFile: true) == nil)
    #expect(folder.fileURL(name: "..", path: ["x"], isMultiFile: true) == nil)
    #expect(folder.fileURL(name: "A", path: ["", "x"], isMultiFile: true) == nil)
    #expect(folder.fileURL(name: "A", path: ["a/b"], isMultiFile: true)?.absoluteString == "https://mirror.example/pub/A/a%2Fb")
  }

  @Test func addressesOfScripts() throws {
    let script = try #require(WebSeedAddress("http://www.whatever.com/seed.php", kind: .script))
    let hash = Data([0x9C, 0xD9, 0x69, 0x8A, 0xF5, 0x55, 0x75, 0x1A, 0x91, 0x86, 0xAE, 0x06, 0x6C, 0x57, 0xEA, 0x21, 0x57, 0x23, 0x35, 0xE0])
    // The examples of BEP 17, but with letters, digits and "-._~" left as they are.
    #expect(script.pieceURL(infoHash: hash, piece: 3)?.absoluteString == "http://www.whatever.com/seed.php?info_hash=%9C%D9i%8A%F5Uu%1A%91%86%AE%06lW%EA%21W%235%E0&piece=3")
    #expect(
      script.pieceURL(infoHash: hash, piece: 8, ranges: [49_152...131_071, 180_224...262_143])?.absoluteString
        == "http://www.whatever.com/seed.php?info_hash=%9C%D9i%8A%F5Uu%1A%91%86%AE%06lW%EA%21W%235%E0&piece=8&ranges=49152-131071,180224-262143")
    let withQuery = try #require(WebSeedAddress("http://seed.example/s?t=1", kind: .script))
    #expect(withQuery.pieceURL(infoHash: Data(count: 20), piece: 0)?.absoluteString.hasPrefix("http://seed.example/s?t=1&info_hash=") == true)
    #expect(script.pieceURL(infoHash: Data(count: 32), piece: 0) == nil)
    #expect(script.fileURL(name: "a", path: ["a"], isMultiFile: false) == nil)
    #expect(folderOnly().pieceURL(infoHash: hash, piece: 0) == nil)
  }

  private func folderOnly() -> WebSeedAddress { WebSeedAddress("http://mirror.example/", kind: .files)! }

  /// What strangers write instead of addresses.
  @Test func damagedAndHostileAddresses() {
    for text in [
      "", "   ", "ftp://mirror.example/pub/", "file:///etc/passwd", "javascript:alert(1)", "magnet:?xt=urn:btih:00", "http://", "http:///path",
      "mirror.example/pub", "http://exa mple.com/", "http://mirror.example:99999/", "\u{0}http://x.example/",
      "http://" + String(repeating: "a", count: 3_000) + ".example/",
    ] {
      #expect(WebSeedAddress(text, kind: .files) == nil, "\(text.prefix(40)) was taken")
    }
    // A name and password from a stranger never go anywhere.
    let signed = WebSeedAddress("https://user:secret@mirror.example/pub/#part", kind: .files)
    #expect(signed?.url == "https://mirror.example/pub/")
    #expect(WebSeedAddress("HTTP://Mirror.Example/a", kind: .files)?.url.hasPrefix("http://") == true)
    // Each once, and no more than a torrent may bring.
    let many = (0..<1_000).map { "http://m\($0 % 300).example/" }
    #expect(WebSeedAddress.list(many, kind: .files).count == WebSeedAddress.limit)
    #expect(WebSeedAddress.list(["http://a.example/", "http://a.example/", "nonsense"], kind: .files).count == 1)
  }

  /// `url-list` and `httpseeds` are read with limits, and written again, so that web seeds are there after a restart.
  @Test func metainfoKeepsItsWebSeeds() throws {
    let info: BencodeValue = .dictionary([
      Data("name".utf8): .string("file.bin"), Data("piece length".utf8): .int(16_384), Data("length".utf8): .int(10),
      Data("pieces".utf8): .bytes(Data(count: 20)),
    ])
    func torrent(_ extra: [String: BencodeValue]) -> Data {
      var root: [Data: BencodeValue] = [Data("info".utf8): info]
      for (key, value) in extra { root[Data(key.utf8)] = value }
      return Bencode.encode(.dictionary(root))
    }
    let parsed = try Metainfo(
      data: torrent([
        "url-list": .list([.string("http://a.example/"), .string("ftp://b.example/"), .integer(5), .string("http://a.example/")]),
        "httpseeds": .list([.string("http://s.example/seed.php"), .string("not an address")]),
      ]))
    #expect(parsed.webSeeds == ["http://a.example/"])
    #expect(parsed.httpSeeds == ["http://s.example/seed.php"])
    let again = try Metainfo(data: parsed.encoded())
    #expect(again.webSeeds == parsed.webSeeds && again.httpSeeds == parsed.httpSeeds)
    #expect(again.info.infoHashes == parsed.info.infoHashes)
    // A single address instead of a list, and lists of the wrong kind.
    #expect(try Metainfo(data: torrent(["url-list": .string("https://one.example/f.bin")])).webSeeds == ["https://one.example/f.bin"])
    #expect(try Metainfo(data: torrent(["url-list": .integer(1), "httpseeds": .string("http://x.example/")])).webSeeds.isEmpty)
    let flood = try Metainfo(data: torrent(["url-list": .list((0..<100_000).map { .string("http://m\($0).example/") })]))
    #expect(flood.webSeeds.count == WebSeedAddress.limit)
  }

  @Test func createdTorrentsCarryTheirWebSeeds() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "WebSeedCreate-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data(repeating: 7, count: 40_000).write(to: folder.appending(path: "a.bin"))
    var options = TorrentCreator.Options()
    options.webSeeds = ["https://mirror.example/pub/", "gopher://old.example/", "https://mirror.example/pub/"]
    let metainfo = try Metainfo(data: TorrentCreator().create(from: folder, options: options))
    #expect(metainfo.webSeeds == ["https://mirror.example/pub/"])
  }

  /// Names as the torrent writes them, before they're made safe for the disk.
  @Test func namesAsTheTorrentWritesThem() throws {
    let files: BencodeValue = .list([
      .dictionary([Data("length".utf8): .int(5), Data("path".utf8): .list([.string("back\\slash"), .string("a.txt")])]),
      .dictionary([Data("length".utf8): .int(5), Data("path".utf8): .list([.string("plain.txt")])]),
    ])
    let info: BencodeValue = .dictionary([
      Data("name".utf8): .string("Folder"), Data("piece length".utf8): .int(16_384), Data("files".utf8): files,
      Data("pieces".utf8): .bytes(Data(count: 20)),
    ])
    let metainfo = try Metainfo(data: Bencode.encode(.dictionary([Data("info".utf8): info])))
    let names = WebSeedNames(metainfo.info)
    #expect(names.name == "Folder")
    #expect(metainfo.info.files[0].path == ["back_slash", "a.txt"])
    #expect(names.paths[0] == ["back\\slash", "a.txt"])
    #expect(names.paths[1] == ["plain.txt"])
  }

  // MARK: Stretches

  private func picker(pieces: Int = 64, length: Int = 4 * PiecePicker.blockSize) -> PiecePicker {
    var picker = PiecePicker(pieceCount: pieces, pieceLength: length, lastPieceLength: length)
    picker.setPriorities(Array(repeating: UInt8(FilePriority.normal.rawValue), count: pieces))
    return picker
  }

  private func isContiguous(_ blocks: [BlockRequest], pieceLength: Int) -> Bool {
    zip(blocks, blocks.dropFirst()).allSatisfy { a, b in
      Int64(a.piece) * Int64(pieceLength) + Int64(a.offset + a.length) == Int64(b.piece) * Int64(pieceLength) + Int64(b.offset)
    }
  }

  @Test func stretchesFollowEachOtherAcrossPieces() {
    var picker = picker()
    let seed = PiecePicker.firstStretchKey
    let blocks = picker.nextStretch(for: seed, has: nil, limit: 10 * PiecePicker.blockSize, peers: 0)
    #expect(blocks.count == 10)
    #expect(blocks.first == BlockRequest(piece: 0, offset: 0, length: PiecePicker.blockSize))
    #expect(isContiguous(blocks, pieceLength: picker.pieceLength))
    #expect(blocks.allSatisfy { picker.isAwaited($0, from: seed) })
    // A second connection starts where the first one is going: in the middle of what's left, so that both can go on.
    let second = picker.nextStretch(for: seed, has: nil, limit: 4 * PiecePicker.blockSize, peers: 0)
    #expect(second.first.map { $0.piece > 3 } == true)
    #expect(Set(second).isDisjoint(with: Set(blocks)))
  }

  @Test func peersKeepWhatTheyStarted() {
    var picker = picker(pieces: 8)
    let all = Bitfield(count: 8, allSet: true)
    picker.peerHas(all)
    // A peer started pieces; the web seed takes the others, and the peer's pieces only once nothing else is left.
    let peer: PeerKey = 1
    let started = picker.nextRequests(for: peer, peerHas: all, limit: 2)
    #expect(started.allSatisfy { $0.piece == started.first?.piece })
    let seed = PiecePicker.firstStretchKey
    var stretches: [[BlockRequest]] = []
    while true {
      let next = picker.nextStretch(for: seed, has: nil, limit: 64 * PiecePicker.blockSize, peers: 1)
      if next.isEmpty { break }
      #expect(isContiguous(next, pieceLength: picker.pieceLength))
      stretches.append(next)
    }
    // The blocks the peer was asked for only come last, as a few that whichever is quicker sends.
    #expect(stretches.last == started)
    #expect(!stretches.dropLast().joined().contains { started.contains($0) })
    // The peer's piece got its other blocks from the web seed once no piece was free anymore.
    let peerPiece = started[0].piece
    #expect(stretches.dropLast().last?.allSatisfy { $0.piece == peerPiece } == true)
    #expect(Set(stretches.joined().map(\.piece)) == Set(0..<8))
  }

  @Test func whatTheSourceLacksAndWhatsAllowed() {
    var picker = picker(pieces: 16)
    let seed = PiecePicker.firstStretchKey
    var has = Bitfield(count: 16)
    for piece in 8..<16 { has[piece] = true }
    let blocks = picker.nextStretch(for: seed, has: has, limit: 1 << 20, peers: 0)
    #expect(!blocks.isEmpty && blocks.allSatisfy { $0.piece >= 8 })
    // A destination that only has room for some pieces, in its order.
    var limited = self.picker(pieces: 16)
    limited.allowedPieces = [5, 6, 7, 12]
    let window = limited.nextStretch(for: seed, has: nil, limit: 1 << 20, peers: 0)
    #expect(Set(window.map(\.piece)) == [5, 6, 7])
    #expect(isContiguous(window, pieceLength: limited.pieceLength))
    // A player's next bytes first.
    var playing = self.picker(pieces: 16)
    playing.deadlineWindow = 10..<12
    #expect(playing.nextStretch(for: seed, has: nil, limit: PiecePicker.blockSize, peers: 0).first?.piece == 10)
    // Skipped pieces aren't asked for.
    var skipping = self.picker(pieces: 4)
    skipping.setPriorities([0, 0, UInt8(FilePriority.normal.rawValue), 0])
    #expect(Set(skipping.nextStretch(for: seed, has: nil, limit: 1 << 20, peers: 0).map(\.piece)) == [2])
  }

  @Test func rarePiecesAndLargeFilesFirst() {
    var picker = picker(pieces: 12)
    // Pieces 0–5 are common, 6–11 rare.
    var common = Bitfield(count: 12)
    for piece in 0..<6 { common[piece] = true }
    for _ in 0..<9 { picker.peerHas(common) }
    let rare = picker.nextStretch(for: PiecePicker.firstStretchKey, has: nil, limit: 2 * picker.pieceLength, peers: 9)
    #expect(rare.first?.piece == 6)
    // Pieces that take many requests count as shorter.
    var files = self.picker(pieces: 12)
    files.markVerified(4)
    let start = files.nextStretch(for: PiecePicker.firstStretchKey, has: nil, limit: picker.pieceLength, peers: 0) { $0 < 4 ? 8 : 1 }
    #expect(start.first?.piece == 5)
  }

  @Test func endGameTakesAFewBlocksOfOthers() {
    var picker = picker(pieces: 1)
    let all = Bitfield(count: 1, allSet: true)
    picker.peerHas(all)
    let asked = picker.nextRequests(for: 1, peerHas: all, limit: 4)
    #expect(asked.count == 4)
    let seed = PiecePicker.firstStretchKey
    let late = picker.nextStretch(for: seed, has: nil, limit: 1 << 20, peers: 1)
    #expect(late == asked)
    #expect(picker.nextStretch(for: seed, has: nil, limit: 1 << 20, peers: 1).isEmpty)
    let result = picker.received(asked[0], from: seed)
    #expect(result.cancelFrom == [1])
    #expect(picker.contributors(of: 0) == [seed])
  }
}
