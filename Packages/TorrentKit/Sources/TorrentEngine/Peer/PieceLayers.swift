import Foundation

/// Asks peers for the hashes that a magnet link's metadata leaves out (BEP 52). Without them, pieces of a v2 file couldn't be
/// told from anything else. Each answer comes with proof that it belongs to the file, so it doesn't matter who sends it.
struct PieceLayerRequests {
  struct Part: Hashable, Sendable {
    var root: Data
    /// Where its first hash is in the piece layer.
    var index: Int
  }
  private struct Layer {
    var pieces: Int
    var width: Int
    /// How many hashes are asked for at once.
    var step: Int
    var parts: [Data?]
  }

  private static let largest = 512
  private let baseLayer: Int
  private var layers: [Data: Layer] = [:]
  private(set) var missing: Set<Part> = []
  private var asked: [Part: (peer: PeerKey, time: ContinuousClock.Instant)] = [:]

  init?(_ info: TorrentInfo) {
    let files = info.filesWithoutLayers
    guard !files.isEmpty else { return nil }
    self.init(files.map { ($0.root, $0.pieceCount) }, pieceLength: info.pieceLength)
  }

  init(_ files: [(root: Data, pieces: Int)], pieceLength: Int) {
    baseLayer = Self.baseLayer(pieceLength)
    for (root, pieces) in files where layers[root] == nil {
      let width = Merkle.nextPowerOfTwo(pieces), step = min(width, Self.largest), count = (pieces + step - 1) / step
      layers[root] = Layer(pieces: pieces, width: width, step: step, parts: Array(repeating: nil, count: count))
      for part in 0..<count { missing.insert(Part(root: root, index: part * step)) }
    }
  }

  /// How far the piece layer is above the hashes of single blocks.
  static func baseLayer(_ pieceLength: Int) -> Int { (pieceLength / Merkle.blockSize).trailingZeroBitCount }

  /// The next parts to ask a peer for. Ones that weren't answered for a while are asked of someone else.
  mutating func next(for peer: PeerKey, except refused: Set<Part>, now: ContinuousClock.Instant = .now) -> [HashRequest] {
    var room = 4 - asked.values.filter { $0.peer == peer && now - $0.time < .seconds(15) }.count
    var result: [HashRequest] = []
    for part in missing where room > 0 {
      guard !refused.contains(part), let layer = layers[part.root] else { continue }
      if let earlier = asked[part], now - earlier.time < .seconds(15) { continue }
      asked[part] = (peer, now)
      room -= 1
      result.append(HashRequest(
        piecesRoot: part.root, baseLayer: baseLayer, index: part.index, length: layer.step, proofLayers: max(layer.width.trailingZeroBitCount - 1, 0)))
    }
    return result
  }

  mutating func refused(_ request: HashRequest, by peer: PeerKey) -> Part? {
    let part = Part(root: request.piecesRoot, index: request.index)
    guard asked[part]?.peer == peer else { return nil }
    asked[part] = nil
    return part
  }

  mutating func lost(_ peer: PeerKey) { asked = asked.filter { $0.value.peer != peer } }

  enum Answer {
    /// Nobody asked for it, or it has arrived already.
    case ignored
    case wrong
    case hashes([Data], Part)
  }

  mutating func receive(_ request: HashRequest, _ data: Data) -> Answer {
    let part = Part(root: request.piecesRoot, index: request.index)
    guard missing.contains(part), let layer = layers[part.root], request.baseLayer == baseLayer, request.length == layer.step else { return .ignored }
    let uncles = layer.width.trailingZeroBitCount - layer.step.trailingZeroBitCount
    guard data.count == (layer.step + uncles) * 32 else { return .wrong }
    let all = stride(from: 0, to: data.count, by: 32).map { Data(data.dropFirst($0).prefix(32)) }
    let hashes = Array(all.prefix(layer.step))
    guard Merkle.root(from: hashes, at: part.index, uncles: Array(all.dropFirst(layer.step))) == part.root else { return .wrong }
    let real = Array(hashes.prefix(layer.pieces - part.index))
    layers[part.root]!.parts[part.index / layer.step] = real.reduce(into: Data(capacity: real.count * 32)) { $0 += $1 }
    missing.remove(part)
    asked[part] = nil
    return .hashes(real, part)
  }

  /// The layers that are complete, as torrent files have them.
  var complete: [Data: Data] {
    layers.compactMapValues { layer in
      let parts = layer.parts.compactMap { $0 }
      return parts.count == layer.parts.count ? parts.reduce(into: Data()) { $0 += $1 } : nil
    }
  }
}

/// Answers peers who ask for hashes that this torrent has.
struct PieceLayerAnswers {
  /// All layers from the pieces' up to the root, for a few files that were asked about lately.
  private var trees: [(root: Data, layers: [[Data]])] = []
  private static let kept = 4

  /// Nil if they aren't known, or what's asked for makes no sense.
  mutating func hashes(for request: HashRequest, in known: [Data: Data], pieceLength: Int) -> Data? {
    guard request.baseLayer == PieceLayerRequests.baseLayer(pieceLength), (2...8192).contains(request.length), request.length & (request.length - 1) == 0,
      request.index % request.length == 0, let tree = tree(request.piecesRoot, known, pieceLength)
    else { return nil }
    let width = tree[0].count
    guard request.index + request.length <= width, request.proofLayers < max(width.trailingZeroBitCount, 1) else { return nil }
    var result = tree[0][request.index..<request.index + request.length].reduce(into: Data()) { $0 += $1 }
    // The hashes beside the way up. The lowest ones follow from what's asked for, so they're left out.
    let first = request.length.trailingZeroBitCount
    for layer in stride(from: first, through: request.proofLayers, by: 1) where layer < tree.count - 1 { result += tree[layer][(request.index >> layer) ^ 1] }
    return result
  }

  private mutating func tree(_ root: Data, _ known: [Data: Data], _ pieceLength: Int) -> [[Data]]? {
    if let index = trees.firstIndex(where: { $0.root == root }) { return trees[index].layers }
    guard let layer = known[root], !layer.isEmpty, layer.count % 32 == 0 else { return nil }
    let count = layer.count / 32, width = Merkle.nextPowerOfTwo(count)
    let padding = Merkle.zeroSubtreeHash(leafCount: pieceLength / Merkle.blockSize)
    var layers = [(0..<width).map { $0 < count ? Data(layer.dropFirst($0 * 32).prefix(32)) : padding }]
    while let last = layers.last, last.count > 1 {
      layers.append(stride(from: 0, to: last.count, by: 2).map { Hashing.sha256(last[$0] + last[$0 + 1]) })
    }
    // In hybrid torrents nothing else checks them.
    guard layers.last?.first == root else { return nil }
    trees.append((root, layers))
    if trees.count > Self.kept { trees.removeFirst() }
    return layers
  }
}
