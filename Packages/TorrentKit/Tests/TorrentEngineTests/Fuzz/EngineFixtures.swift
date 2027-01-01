import Foundation
@testable import TorrentCore
@testable import TorrentEngine

extension EngineFuzz {
  /// A v2 torrent whose every hash is known: a file of five pieces with content, the last one short; a file of a single
  /// piece; and a file of 600 pieces that's only hashes, so that answers about it need hashes beside the way up.
  final class HashFixture: Sendable {
    static let shared = HashFixture()
    static let pieceLength = 32_768

    /// With its piece layers, as from a torrent file.
    let info: TorrentInfo
    /// Without them, as from a magnet link.
    let bare: TorrentInfo
    let layers: [Data: Data]
    let roots: [Data]
    /// Every piece's bytes, padding included, for the files that have content.
    private let pieceBytes: [Data?]
    /// The hashes of each piece's blocks that have data.
    private let leaves: [[Data]]
    /// Each piece's node in its file's tree.
    private let nodes: [Data]

    private init() {
      let length = Self.pieceLength, blocksPerPiece = length / Merkle.blockSize
      var state: UInt32 = 99
      func content(_ count: Int) -> Data {
        Data((0..<count).map { _ in
          state = state &* 1_664_525 &+ 1_013_904_223
          return UInt8(truncatingIfNeeded: state >> 24)
        })
      }
      func hashesOf(_ data: Data) -> [Data] {
        stride(from: 0, to: data.count, by: Merkle.blockSize).map { Hashing.sha256(data.dropFirst($0).prefix(Merkle.blockSize)) }
      }
      var pieceBytes: [Data?] = [], leaves: [[Data]] = [], nodes: [Data] = []
      let a = content(5 * length - 1_000)
      for piece in 0..<5 {
        let slice = Data(a.dropFirst(piece * length).prefix(length))
        let hashes = hashesOf(slice)
        pieceBytes.append(slice + Data(count: length - slice.count))
        leaves.append(hashes)
        nodes.append(Merkle.root(of: hashes, width: blocksPerPiece))
      }
      let padding = Merkle.zeroSubtreeHash(leafCount: blocksPerPiece)
      let layerA = nodes.reduce(into: Data()) { $0 += $1 }
      let rootA = Merkle.root(of: nodes, width: Merkle.nextPowerOfTwo(5), padding: padding)
      let b = content(20_000), hashesB = hashesOf(b)
      let rootB = Merkle.root(of: hashesB, width: Merkle.nextPowerOfTwo(hashesB.count))
      pieceBytes.append(b + Data(count: length - b.count))
      leaves.append(hashesB)
      nodes.append(rootB)
      var nodesC: [Data] = []
      for piece in 0..<600 {
        let hashes = (0..<blocksPerPiece).map { Hashing.sha256(Data("c \(piece) \($0)".utf8)) }
        pieceBytes.append(nil)
        leaves.append(hashes)
        nodesC.append(Merkle.root(of: hashes, width: blocksPerPiece))
      }
      nodes += nodesC
      let layerC = nodesC.reduce(into: Data()) { $0 += $1 }
      let rootC = Merkle.root(of: nodesC, width: Merkle.nextPowerOfTwo(600), padding: padding)

      let tree: BencodeValue = [
        "a.bin": ["": ["length": .int(a.count), "pieces root": .bytes(rootA)]],
        "b.bin": ["": ["length": .int(b.count), "pieces root": .bytes(rootB)]],
        "c.bin": ["": ["length": .int(600 * length), "pieces root": .bytes(rootC)]],
      ]
      let raw = Bencode.encode(["file tree": tree, "meta version": 2, "name": "hashes", "piece length": .int(length)])
      layers = [rootA: layerA, rootC: layerC]
      roots = [rootA, rootB, rootC]
      // Made from known values, so it reads; if it ever doesn't, the fixture itself is wrong.
      bare = try! TorrentInfo.parse(rawInfo: raw)
      info = try! TorrentInfo.parse(rawInfo: raw, pieceLayers: layers)
      self.pieceBytes = pieceBytes
      self.leaves = leaves
      self.nodes = nodes
    }

    func blockHashes(_ piece: Int) -> [Data] { leaves.indices.contains(piece) ? leaves[piece] : [] }
    func pieceHash(_ piece: Int) -> Data? { nodes.indices.contains(piece) ? nodes[piece] : nil }

    /// A block as a peer would send it, padding included, or nothing for pieces without content.
    func block(_ piece: Int, offset: Int) -> Data {
      guard pieceBytes.indices.contains(piece), let bytes = pieceBytes[piece], offset >= 0, offset < info.pieceSize(piece) else { return Data() }
      return Data(bytes.dropFirst(offset).prefix(min(Merkle.blockSize, info.pieceSize(piece) - offset)))
    }

    /// The true answer for a run of a piece's blocks: their hashes, zeros after the end of the file, and the hashes beside the
    /// way up, the lowest first.
    func blockAnswer(_ piece: Int, first: Int, run: Int, uncles: Int) -> Data {
      guard leaves.indices.contains(piece), let place = info.v2Place(ofPiece: piece), run > 0, run <= 4096, run & (run - 1) == 0, first >= 0,
        first % run == 0
      else { return Data() }
      var level = (0..<place.width).map { $0 < leaves[piece].count ? leaves[piece][$0] : Merkle.zeroLeaf }
      var tree = [level]
      while level.count > 1 {
        let below = level
        level = stride(from: 0, to: below.count, by: 2).map { Hashing.sha256(below[$0] + below[$0 + 1]) }
        tree.append(level)
      }
      var data = Data()
      for index in first..<first + run where index < place.width { data += tree[0][index] }
      var position = first / run
      let start = run.trailingZeroBitCount
      for height in stride(from: start, to: min(start + max(uncles, 0), tree.count - 1), by: 1) where position ^ 1 < tree[height].count {
        data += tree[height][position ^ 1]
        position /= 2
      }
      return data
    }

    /// A request as a peer could send it: a root of the torrent or none, and numbers small or as large as they come.
    func request(_ bytes: inout Bytes) -> HashRequest {
      let root = bytes.byte() % 5 == 0 ? bytes.bytes(32) : roots[Int(bytes.byte()) % roots.count]
      func value(_ small: Int) -> Int { bytes.byte() % 8 == 0 ? Int(bytes.uint32()) : Int(bytes.byte()) % small }
      return HashRequest(piecesRoot: root, baseLayer: value(12), index: value(1100), length: 1 << (Int(bytes.byte()) % 12), proofLayers: value(14))
    }

    func change(_ request: HashRequest, _ bytes: inout Bytes) -> HashRequest {
      var changed = request
      switch bytes.byte() % 6 {
      case 0: changed.piecesRoot = bytes.bytes(32)
      case 1: changed.baseLayer = Int(bytes.uint32())
      case 2: changed.index = Int(bytes.uint32())
      case 3: changed.length = Int(bytes.uint32())
      case 4: changed.proofLayers = Int(bytes.uint32())
      default: changed.index += 1
      }
      return changed
    }

    /// Leaves an answer as it is, or damages it the way a careless or hostile peer would.
    func damage(_ data: inout Data, _ bytes: inout Bytes) {
      switch bytes.byte() % 7 {
      case 0, 1: break
      case 2: if !data.isEmpty { data[data.startIndex + bytes.number(below: data.count)] ^= 1 << (bytes.byte() % 8) }
      case 3: data = Data(data.dropLast(32))
      case 4: data += bytes.bytes(32)
      case 5: data = bytes.chunk()
      default:
        if data.count >= 64 {
          let hashes = stride(from: 0, to: data.count, by: 32).map { Data(data.dropFirst($0).prefix(32)) }
          data = (Array(hashes.dropFirst(2)) + [hashes[1], hashes[0]]).reduce(into: Data()) { $0 += $1 }
        }
      }
    }

    /// Blocks whose hashes are known are right when they're true and wrong when they aren't.
    func checkBlocks(_ check: BlockCheck, _ bytes: inout Bytes) throws {
      let offset = bytes.number(below: 2) * Merkle.blockSize
      var block = self.block(check.piece, offset: offset)
      guard !block.isEmpty else { return }
      let isKnown = check.isKnown(run: offset / Merkle.blockSize / check.run * check.run)
      let verdict = check.check(offset: offset, block: block)
      if isKnown, verdict != .right { throw Violation("a true block of piece \(check.piece) wasn't taken") }
      block[block.startIndex + bytes.number(below: block.count)] ^= 1 << (bytes.byte() % 8)
      if check.check(offset: offset, block: block) == .right { throw Violation("a damaged block of piece \(check.piece) was taken") }
    }
  }

  static var hashSeeds: [Data] {
    (0..<6).map { Data([UInt8($0)] + [UInt8](repeating: 0, count: 16)) } + [
      Data([0, 0, 0, 0, 0, 1, 1, 0, 0, 0, 0, 0, 0, 1, 2, 0, 0, 1, 3, 0, 0, 0, 0, 0, 4, 0, 0, 0, 0, 5]),
      Data([3, 0, 5, 0, 2, 0, 0, 0, 1, 3, 0, 4, 4, 0, 0, 0, 0, 1, 0, 6, 1, 4, 0, 1, 0, 0]),
    ]
  }

  // MARK: The Android bridge

  /// What `swirl_start` decodes (`Engine.Options`).
  private struct BridgeOptions: Decodable {
    var dataDir: String
    var cacheDir: String
    var downloadDir: String
    var caBundle: String?
    var language: String?
    var timeZone: String?
    var libraryDir: String?
    var strings: [String: String]?
    var deviceClass: String?
    var connectionCheck: String?
  }

  /// A method's name, a line break, and its arguments as JSON: what the Kotlin side hands to `swirl_call`, read by the bridge's
  /// own `Arguments` (Android/Bridge/Sources/SwirlBridge/Arguments.swift, linked into this folder with the model's
  /// SaveLocation.swift), and what `Engine.call` takes from them.
  static func bridgeArguments(_ input: Data) throws {
    let end = input.firstIndex(of: 0x0A) ?? input.endIndex
    let method = String(decoding: input[..<end], as: UTF8.self)
    let json = Data(input[end...].dropFirst())
    let a = Arguments(json)
    switch method {
    case "start": _ = (try? JSONDecoder().decode(BridgeOptions.self, from: json))?.deviceClass.flatMap(MemoryClass.init(rawValue:))
    case "torrent.inspect":
      if let text = a.optionalText("base64"), let data = Data(base64Encoded: text) { _ = try? Metainfo(data: data) }
    case "torrent.addMagnet": if let uri = try? a.text("uri") { _ = try? MagnetLink(uri) }
    case "torrent.setPriority": _ = a.integer("priority").flatMap(TransferPriority.init(rawValue:))
    case "torrent.setLimits": _ = (try? a.torrent(), a.integer("download"), a.integer("upload"))
    case "torrent.setSeedingGoals": _ = (a.number("ratio")?.doubleValue, a.integer("minutes"))
    case "torrent.setFilePriorities": _ = a.priorities("priorities")
    case "torrent.renameFile", "torrent.streamURL": _ = (a.integer("index"), try? a.text("name"))
    case "torrent.addPeer":
      if let port = a.integer("port").flatMap(UInt16.init(exactly:)), let host = try? a.text("host") { _ = PeerAddress(host: host, port: port).isValidPeer }
    case "torrent.moveInQueue": _ = a.integer("to")
    case "torrent.create":
      _ = a.optionalText("format").flatMap(TorrentCreator.Format.init(rawValue:))
      _ = a.integer("pieceLength").flatMap { $0 > 0 ? $0 : nil }
      _ = a.list("trackers").compactMap { ($0 as? [Any])?.compactMap { $0 as? String } ?? ($0 as? String).map { [$0] } }.filter { !$0.isEmpty }
    case "feed.add": _ = (try? a.text("url")).flatMap { URL(string: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    case "feed.markRead", "feed.download": _ = (try? a.uuid("feedID"), try? a.text("itemID"), a.flag("read", true))
    case "cloud.connect":
      for (name, value) in a.values["values"] as? [String: Any] ?? [:] { _ = (name, value as? String) }
      _ = (try? a.text("provider"), try? a.text("name"), a.optionalText("trusts"))
    case "cloud.upload": _ = (a.texts("files").map { URL(filePath: $0) }, try? a.uuid(), a.optionalText("path"))
    default: _ = (try? a.torrents(), a.texts("labels"), a.flag("on"), a.flag("deleteData"), a.flag("deleteFiles"))
    }
    // What every adding method reads.
    _ = (a.flag("paused"), a.flag("sequential"), a.texts("labels"), a.priorities("filePriorities"), a.flag("skipHashCheck"))
    switch try? a.place() {
    case .folder(let url)?: guard !url.path.isEmpty else { throw Violation("an empty folder was taken as where to save") }
    case .cloud(let location)?:
      // How the engine keeps it, and reads it again.
      guard CloudLocation(text: location.text) == location else { throw Violation("the cloud place \(location.text) doesn't read back") }
    case nil: break
    }
  }

  static var bridgeSeeds: [Data] {
    [
      "start\n{\"dataDir\":\"/data\",\"cacheDir\":\"/cache\",\"downloadDir\":\"/dl\",\"strings\":{\"a\":\"b\"},\"timeZone\":\"Europe/Berlin\"}",
      "start\n{\"dataDir\":\"/d\",\"cacheDir\":\"/c\",\"downloadDir\":\"/l\",\"deviceClass\":\"tablet\"}",
      "torrent.addMagnet\n{\"uri\":\"magnet:?xt=urn:btih:c12fe1c06bba254a9dc9f519b335aa7c1367a88a\",\"paused\":1,\"labels\":[\"x\",2],\"save\":{\"folder\":\"/tmp\"}}",
      "torrent.add\n{\"token\":\"t\",\"filePriorities\":{\"0\":0,\"1\":4,\"x\":2,\"-1\":9},\"priority\":\"8\",\"save\":{\"cloud\":{\"account\":\"6F9619FF-8B86-D011-B42D-00C04FC964FF\",\"path\":\"a/b\"}}}",
      "torrent.pause\n{\"ids\":[\"a\",\"b\",3]}", "torrent.setLimits\n{\"id\":\"a\",\"download\":1e300,\"upload\":-5}",
      "torrent.addPeer\n{\"id\":\"a\",\"host\":\"203.0.113.9\",\"port\":70000}", "torrent.create\n{\"format\":\"hybrid\",\"pieceLength\":-1,\"trackers\":[[\"a\",1],\"b\",[]]}",
      "torrent.inspect\n{\"base64\":\"ZDQ6aW5mb2Q2Omxlbmd0aGkxZTQ6bmFtZTE6YTEyOnBpZWNlIGxlbmd0aGkxNjM4NGU2OnBpZWNlczIwOmFhYWFhYWFhYWFhYWFhYWFhYWFhZWU=\"}",
      "cloud.connect\n{\"provider\":\"sftp\",\"name\":\"n\",\"values\":{\"host\":\"h\",\"port\":22}}", "feed.add\n{\"url\":\"  https://example.org/feed.xml \"}",
      "unknown.method\n[1,2,3]", "torrent.resume\nnot json",
    ].map { Data($0.utf8) }
  }
}
