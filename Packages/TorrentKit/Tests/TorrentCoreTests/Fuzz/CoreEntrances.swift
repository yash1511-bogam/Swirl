import Foundation
@testable import TorrentCore

/// TorrentCore's entrances for the attack tests. Packages/TorrentKit/Fuzz links this file, and FuzzRegressionTests replays
/// what once broke one of them, so both run the same code.
///
/// Each takes any bytes. What it can't read is refused, which is fine. What it reads has to hold together, and a thrown
/// `Violation` says where it doesn't: that's a finding, like a crash. It must not depend on anything outside this file
/// besides the engine.
enum CoreFuzz {
  typealias Parser = (name: String, maxLength: Int, seeds: @Sendable () -> [Data], run: @Sendable (Data) throws -> Void)

  struct Violation: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
  }

  static let parsers: [Parser] = [
    ("bencode", 1 << 16, { bencodeSeeds }, { try bencode($0) }),
    ("torrent-file", 1 << 20, { torrentSeeds }, { try torrentFile($0) }),
    ("metadata", 1 << 18, { torrentSeeds.compactMap { try? Metainfo(data: $0).info.rawInfo } }, { try metadata($0) }),
    ("magnet-link", 1 << 13, { magnetSeeds.map { Data($0.utf8) } }, { try magnetLink($0) }),
  ]

  // MARK: Bencode

  /// The data format under torrent files, peer extensions, the DHT and trackers.
  static func bencode(_ input: Data) throws {
    for limits in [Bencode.Limits.standard, .message] {
      guard let value = try? Bencode.decode(input, limits: limits) else { continue }
      // What's read and written again is read the same, and then written the same: one way to write each value.
      let written = Bencode.encode(value)
      guard let again = try? Bencode.decode(written) else { throw Violation("a value that was read doesn't read back once written") }
      guard again == value else { throw Violation("a value changed on its way through writing and reading") }
      guard Bencode.encode(again) == written else { throw Violation("the same value was written in two ways") }
    }
    if let (value, length) = try? Bencode.decodePrefix(input) {
      guard length > 0, length <= input.count else { throw Violation("a value took \(length) of \(input.count) bytes") }
      guard (try? Bencode.decode(input.prefix(length), limits: .message)) == value else {
        throw Violation("the bytes a value took don't read as that value")
      }
    }
    if let (value, raw) = try? Bencode.decode(input, capturingRawValueOf: "info"), let raw {
      // The info dictionary is hashed as it was written, so these must be exactly its bytes.
      guard (try? Bencode.decode(raw)) == value["info"] else { throw Violation("the bytes kept for “info” aren't its value") }
    }
  }

  // MARK: Torrent files

  static func torrentFile(_ input: Data) throws {
    guard let metainfo = try? Metainfo(data: input) else { return }
    try check(metainfo.info)
    // Swirl keeps torrents by writing them again: that has to be the same torrent, with the same trackers.
    let written = metainfo.encoded()
    guard let again = try? Metainfo(data: written) else { throw Violation("an accepted torrent doesn't read back once written again") }
    guard again.info.infoHashes == metainfo.info.infoHashes, again.info.rawInfo == metainfo.info.rawInfo else {
      throw Violation("writing a torrent again made it another one")
    }
    guard again.trackerTiers == metainfo.trackerTiers else { throw Violation("writing a torrent again changed its trackers") }
    let uri = MagnetLink.magnetURI(for: metainfo.info, trackers: metainfo.trackerTiers.flatMap { $0 })
    guard let link = try? MagnetLink(uri), link.infoHashes == metainfo.info.infoHashes else {
      throw Violation("the magnet link made for a torrent doesn't lead back to it")
    }
    // Peers send the info dictionary on its own, and that must be the same torrent.
    guard let alone = try? TorrentInfo.parse(rawInfo: metainfo.info.rawInfo), alone.infoHashes == metainfo.info.infoHashes,
      alone.pieceCount == metainfo.info.pieceCount, alone.files.count == metainfo.info.files.count
    else { throw Violation("a torrent's info dictionary doesn't read on its own") }
  }

  /// An info dictionary from metadata exchange (BEP 9), and the hashes of its pieces that peers can add (BEP 52).
  static func metadata(_ input: Data) throws {
    guard var info = try? TorrentInfo.parse(rawInfo: input) else { return }
    guard info.rawInfo == input else { throw Violation("the info dictionary that's kept isn't the one that arrived") }
    try check(info)
    // What Swirl saves for a torrent that came from a link.
    guard let saved = try? Metainfo(data: Metainfo(info: info, trackerTiers: []).encoded()), saved.info.infoHashes == info.infoHashes else {
      throw Violation("the torrent saved for received metadata isn't the same torrent")
    }
    for file in info.filesWithoutLayers.prefix(4) where file.pieceCount <= 4096 {
      // Made with a secret of this process, so that no input can know them.
      let layer = (0..<file.pieceCount).reduce(into: Data()) { layer, index in
        layer += Hashing.sha256(withUnsafeBytes(of: index) { Data($0) } + salt)
      }
      var copy = info
      if (try? copy.attachPieceLayers([file.root: layer])) != nil { throw Violation("hashes that don't lead to the file's root were taken") }
    }
    info.setPieceHashes([Data(count: 32)], from: info.pieceCount)
    _ = info.canVerifyAllPieces
  }

  private static let salt = Data((0..<32).map { _ in UInt8.random(in: 0...255) })

  /// What every torrent that's accepted has to be like, before it gets near the disk.
  static func check(_ info: TorrentInfo) throws {
    guard info.pieceLength > 0, info.pieceCount >= 0, info.pieceCount <= TorrentInfo.maximumPieces else {
      throw Violation("\(info.pieceCount) pieces of \(info.pieceLength) bytes")
    }
    let expected = info.spanLength == 0 ? 0 : Int((info.spanLength + Int64(info.pieceLength) - 1) / Int64(info.pieceLength))
    guard info.pieceCount == expected else { throw Violation("\(info.pieceCount) pieces for \(info.spanLength) bytes") }
    var offset: Int64 = 0
    for (index, file) in info.files.enumerated() {
      guard file.index == index, file.offset == offset, file.length >= 0 else { throw Violation("the files don't follow each other at \(index)") }
      guard file.isPadding || isSafe(file.path) else { throw Violation("a file's path could leave its folder: \(file.path)") }
      offset += file.length
    }
    guard offset == info.spanLength else { throw Violation("the files take \(offset) bytes, the torrent says \(info.spanLength)") }
    guard isSafe([info.name]) else { throw Violation("the torrent's name could leave the download folder: \(info.name)") }
    if info.pieceCount > 0 {
      let first = info.pieceSize(0), last = info.pieceSize(info.pieceCount - 1)
      guard first > 0, first <= info.pieceLength, last > 0, last <= info.pieceLength else { throw Violation("pieces of \(first) and \(last) bytes") }
    }
    switch info.version {
    case .v1, .hybrid:
      guard info.pieceHashesV1.count == info.pieceCount, info.pieceHashesV1.allSatisfy({ $0.count == 20 }) else {
        throw Violation("\(info.pieceHashesV1.count) hashes for \(info.pieceCount) pieces")
      }
    case .v2:
      guard info.pieceChecksV2.count == info.pieceCount else { throw Violation("\(info.pieceChecksV2.count) checks for \(info.pieceCount) pieces") }
    }
    if info.pieceCount > 0, info.pieceSize(0) <= 1 << 20 { _ = info.verify(piece: 0, data: Data(count: info.pieceSize(0))) }
    for file in info.filesWithoutLayers {
      guard file.firstPiece >= 0, file.pieceCount > 0, file.firstPiece + file.pieceCount <= info.pieceCount else {
        throw Violation("a file's pieces lie outside the torrent")
      }
    }
    _ = info.totalSize
  }

  /// Names that can't lead out of the folder they're put in.
  static func isSafe(_ path: [String]) -> Bool {
    !path.isEmpty && path.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") && !$0.contains("\0") }
  }

  // MARK: Magnet links

  static func magnetLink(_ input: Data) throws {
    guard let link = try? MagnetLink(String(decoding: input, as: UTF8.self)) else { return }
    guard link.trackers.count <= TrackerURL.limit, link.peers.count <= 200, link.webSeeds.count <= 100 else {
      throw Violation("a link brought \(link.trackers.count) trackers, \(link.peers.count) peers and \(link.webSeeds.count) web seeds")
    }
    // Links are made by strangers, who have no business making this device call itself or its neighbours.
    guard link.trackers.allSatisfy(TrackerURL.isPublic) else { throw Violation("a link named a tracker that isn't public") }
    if let selected = link.selectedFiles {
      guard selected.count <= 100_000, selected.allSatisfy({ $0 >= 0 }) else { throw Violation("a link chose \(selected.count) files") }
    }
    // Swirl writes links for others to use, and they have to lead back.
    guard let again = try? MagnetLink(link.uri), again.infoHashes == link.infoHashes else {
      throw Violation("the link Swirl writes for a link doesn't lead to the same torrent")
    }
  }

  // MARK: Seeds

  private static let bencodeSeeds: [Data] =
    [
      "i0e", "i-42e", "i9223372036854775807e", "0:", "4:spam", "le", "de", "l4:spam4:eggse", "d3:cow3:moo4:spam4:eggse", "d4:spaml1:a1:bee",
      "lli1ei2eeli3eee", "d1:md11:ut_metadatai1e6:ut_pexi2ee13:metadata_sizei31235e1:pi6881e1:v9:Swirl 1.0e",
      "d8:msg_typei1e5:piecei0e10:total_sizei34256eexxxx", "d1:ad2:id20:abcdefghij0123456789e1:q4:ping1:t2:aa1:y1:qe",
    ].map { Data($0.utf8) } + torrentSeeds.prefix(2)

  private static let magnetSeeds = [
    "magnet:?xt=urn:btih:c12fe1c06bba254a9dc9f519b335aa7c1367a88a",
    "magnet:?xt=urn:btih:YESSU3AHVESXGSOAGFVVAYTQPSAQB36A&dn=Album&tr=udp%3A%2F%2Ftracker.example.net%3A6969",
    "magnet:?xt=urn:btmh:1220caf1e1c30e81cb361b9ee167c4aa64228a7fa4fa9f6105232b28ad099f3a302e&dn=v2%20only",
    "magnet:?xt=urn:btih:c12fe1c06bba254a9dc9f519b335aa7c1367a88a&xt=urn:btmh:1220caf1e1c30e81cb361b9ee167c4aa64228a7fa4fa9f6105232b28ad099f3a302e",
    "magnet:?xt.1=urn:btih:c12fe1c06bba254a9dc9f519b335aa7c1367a88a&tr.1=https://tracker.example.org/announce&tr.2=http://127.0.0.1/announce",
    "magnet:?xt=urn:btih:c12fe1c06bba254a9dc9f519b335aa7c1367a88a&x.pe=203.0.113.5:6881&x.pe=[2001:db8::1]:51413&ws=https://example.org/files/",
    "magnet:?xt=urn:btih:c12fe1c06bba254a9dc9f519b335aa7c1367a88a&so=0,2,4-7,100-99999",
    "MAGNET:?XT=URN:BTIH:C12FE1C06BBA254A9DC9F519B335AA7C1367A88A&DN=Upper Case Name&TR=udp://[2001:db8::2]:6969",
    "  magnet:?xt=urn:btih:c12fe1c06bba254a9dc9f519b335aa7c1367a88a&dn=%E2%9C%93%20%26%20more&tr=http://0x7f.1/announce  ",
  ]

  /// Torrents of every kind: made by TorrentCreator from a few files, and some written by hand with what it never writes.
  static let torrentSeeds: [Data] = {
    var seeds = handMadeTorrents
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appending(path: "SwirlFuzzSeeds-\(UUID().uuidString)")
    defer { try? manager.removeItem(at: root) }
    var state: UInt32 = 12_345
    func bytes(_ count: Int) -> Data {
      Data((0..<count).map { _ in
        state = state &* 1_664_525 &+ 1_013_904_223
        return UInt8(truncatingIfNeeded: state >> 24)
      })
    }
    let album = root.appending(path: "Album"), single = root.appending(path: "Single.bin")
    do {
      try manager.createDirectory(at: album.appending(path: "sub"), withIntermediateDirectories: true)
      try bytes(40_000).write(to: album.appending(path: "a.bin"))
      try bytes(1_000).write(to: album.appending(path: "sub/b.txt"))
      try Data().write(to: album.appending(path: "empty"))
      try bytes(20_000).write(to: single)
    } catch {
      return seeds
    }
    for format in TorrentCreator.Format.allCases {
      var options = TorrentCreator.Options()
      options.format = format
      options.pieceLength = 16_384
      options.trackerTiers = [["https://tracker.example.org/announce"], ["udp://tracker.example.net:6969/announce", "http://192.168.1.1/announce"]]
      options.comment = "A seed for the attack tests"
      options.creationDate = Date(timeIntervalSince1970: 1_767_225_600)
      if let data = try? TorrentCreator().create(from: album, options: options) { seeds.append(data) }
      options.isPrivate = true
      options.source = "fuzz"
      options.trackerTiers = []
      if let data = try? TorrentCreator().create(from: single, options: options) { seeds.append(data) }
    }
    return seeds
  }()

  private static var handMadeTorrents: [Data] {
    // BEP 47 padding, UTF-8 names, web seeds, DHT nodes, and trackers that strangers may not name.
    let files: BencodeValue = [
      ["length": 10_000, "path": ["a"], "path.utf-8": ["a ✓"]], ["length": 6_384, "attr": "p", "path": [".pad", "6384"]],
      ["length": 5_000, "path": ["dir", "..", "b"], "attr": "xh"],
    ]
    let info: BencodeValue = [
      "name": "Hand", "name.utf-8": "Hand ✓", "piece length": 16_384, "pieces": .bytes(Data(repeating: 0x41, count: 40)), "private": 0, "files": files,
    ]
    let tiers: BencodeValue = [["udp://tracker.example.net:6969/announce", "http://localhost/announce"], ["https://tracker.example.org/announce"]]
    let nodes: BencodeValue = [["router.example.org", 6881], ["203.0.113.9", 70_000]]
    let v1: BencodeValue = [
      "announce": "http://10.0.0.1/announce", "announce-list": tiers, "comment.utf-8": "Hand made", "creation date": 1_767_225_600,
      "url-list": ["https://example.org/files/"], "nodes": nodes, "info": info,
    ]
    // A v2 file of two pieces, with its piece layer.
    let layer = [Hashing.sha256(Data("one".utf8)), Hashing.sha256(Data("two".utf8))]
    let root = Merkle.root(of: layer, width: 2, padding: Merkle.zeroSubtreeHash(leafCount: 1))
    let film: BencodeValue = ["": ["length": 20_000, "pieces root": .bytes(root)]]
    let notes: BencodeValue = ["": ["length": 10, "pieces root": .bytes(Data(count: 32))]]
    let tree: BencodeValue = ["film.bin": film, "notes.txt": notes]
    let v2Info: BencodeValue = ["name": "v2", "piece length": 16_384, "meta version": 2, "file tree": tree]
    let v2: BencodeValue = ["piece layers": .dictionary([root: .bytes(layer[0] + layer[1])]), "info": v2Info]
    let singleInfo: BencodeValue = ["name": "one", "piece length": 32_768, "length": 0, "pieces": ""]
    let single: BencodeValue = ["announce": "udp://tracker.example.net:6969", "info": singleInfo]
    let futureInfo: BencodeValue = ["name": "next", "piece length": 16_384, "meta version": 3, "file tree": [:]]
    let future: BencodeValue = ["info": futureInfo]
    return [v1, v2, single, future].map { Bencode.encode($0) }
  }
}
