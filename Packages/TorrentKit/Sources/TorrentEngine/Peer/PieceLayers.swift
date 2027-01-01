import Foundation
import Synchronization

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

/// Answers peers who ask for hashes of this torrent's files (BEP 52), from any layer of their trees.
///
/// What's at or above the layer of the pieces comes from the piece layers that the torrent file had or that arrived from
/// peers, checked against each file's root first, because in hybrid torrents nothing else checks them. What's below it is
/// made from the pieces on disk: the hashes of a piece's blocks are read once, proven against the piece's hash, and kept
/// for a while, so that asking again about the same piece costs nothing. Reading a piece costs as much as sending it, so
/// only so much is read for peers, and only so many of their requests wait for it.
struct PieceLayerAnswers {
  enum Answer: Equatable {
    case hashes(Data)
    /// The hashes of these pieces' blocks have to be read from disk first.
    case read([Int])
    case refused
  }

  /// All layers from the pieces' up to the root, for a few files that were asked about lately.
  private var trees: [(root: Data, layers: [[Data]])] = []
  private static let kept = 4
  /// The first piece of each file, by the file's root.
  private var roots: [Data: Int]?
  /// The hashes of the blocks of pieces that were read lately, and the order they were read in.
  private var blocks: [Int: [Data]] = [:]
  private var readOrder: [Int] = []
  private var keptBlocks = 0
  /// At most so many hashes of blocks are kept, which is 2 MB of them.
  static let keptBlocksLimit = 1 << 16
  /// Requests that wait for pieces to be read, and the pieces to read, in order.
  private(set) var waiting: [(request: HashRequest, peer: PeerKey)] = []
  private(set) var queued: [Int] = []
  var isReading = false
  /// What was read for peers lately and isn't paid off yet. It goes down by `readRate` a second.
  private var readDebt = 0.0
  private var lastRead = ContinuousClock.now
  /// How much is read for peers a second, on average.
  static let readRate = 32 << 20
  static let waitingLimit = 16, waitingPerPeer = 2
  /// A request below the pieces' layer covers at most so many blocks, or one piece if that's more.
  static let largestRead = 512

  /// The hashes asked for, at or above the layer of the pieces. Nil if they aren't known, or what's asked for makes no sense.
  mutating func hashes(for request: HashRequest, in known: [Data: Data], pieceLength: Int) -> Data? {
    let pieceLayer = PieceLayerRequests.baseLayer(pieceLength)
    guard request.baseLayer >= pieceLayer, (2...8192).contains(request.length), request.length & (request.length - 1) == 0, request.index >= 0,
      request.index % request.length == 0, let tree = tree(request.piecesRoot, known, pieceLength), request.baseLayer - pieceLayer < tree.count - 1
    else { return nil }
    let layers = tree[(request.baseLayer - pieceLayer)...], base = layers[layers.startIndex], height = layers.count - 1
    guard request.index <= base.count - request.length, request.proofLayers < height else { return nil }
    var result = base[request.index..<request.index + request.length].reduce(into: Data()) { $0 += $1 }
    // The hashes beside the way up. The lowest ones follow from what's asked for, so they're left out.
    let first = request.length.trailingZeroBitCount
    for layer in stride(from: first, through: request.proofLayers, by: 1) where layer < height {
      result += layers[layers.startIndex + layer][(request.index >> layer) ^ 1]
    }
    return result
  }

  /// What to answer a request for hashes with, whatever layer it's for.
  /// - Parameters:
  ///   - known: The piece layers there are, by file root.
  ///   - has: Whether a piece is on disk here and was checked, so that it can be read.
  mutating func answer(_ request: HashRequest, info: TorrentInfo, known: [Data: Data], has: (Int) -> Bool) -> Answer {
    guard let (firstPiece, place) = locate(request.piecesRoot, in: info) else { return .refused }
    if place.piecesInFile > 1, request.baseLayer >= place.layer {
      return hashes(for: request, in: known, pieceLength: info.pieceLength).map(Answer.hashes) ?? .refused
    }
    // Below the pieces' layer, or anywhere in the tree of a file of a single piece: made from the hashes of blocks.
    let base = request.baseLayer, length = request.length, index = request.index, height = place.height
    guard base >= 0, base < place.layer, length >= 2, length & (length - 1) == 0, index >= 0, index % length == 0,
      index <= (1 << (height - base)) - length, request.proofLayers >= 0, request.proofLayers < height - base,
      length << base <= max(Self.largestRead, place.width)
    else { return .refused }
    var missing: [Int] = []
    for inFile in ((index << base) / place.width)...((((index + length) << base) - 1) / place.width) where inFile < place.piecesInFile {
      guard has(firstPiece + inFile) else { return .refused }
      if blocks[firstPiece + inFile] == nil { missing.append(firstPiece + inFile) }
    }
    if !missing.isEmpty { return .read(missing) }
    // Uncles above the pieces' layer come from the piece layer.
    let needsTree = place.piecesInFile > 1 && base + request.proofLayers >= place.layer
    let upper = needsTree ? tree(place.root, known, info.pieceLength) : nil
    if needsTree, upper == nil { return .refused }
    let kept = blocks
    func node(_ layer: Int, _ k: Int) -> Data? {
      if layer >= place.layer {
        guard let upper, layer - place.layer < upper.count, k < upper[layer - place.layer].count else { return nil }
        return upper[layer - place.layer][k]
      }
      let first = k << layer, inFile = first / place.width
      // Past the end of the file's pieces the tree has only zeros.
      guard inFile < place.piecesInFile else { return Merkle.zeroSubtreeHash(leafCount: 1 << layer) }
      guard let hashes = kept[firstPiece + inFile] else { return nil }
      return Merkle.node(of: hashes, first: first % place.width, width: 1 << layer)
    }
    var result = Data(capacity: (length + height) * 32)
    for k in index..<index + length {
      guard let hash = node(base, k) else { return .refused }
      result += hash
    }
    let first = length.trailingZeroBitCount
    for layer in stride(from: first, through: request.proofLayers, by: 1) where base + layer < height {
      guard let hash = node(base + layer, (index >> layer) ^ 1) else { return .refused }
      result += hash
    }
    return .hashes(result)
  }

  /// A piece's hash in its file's tree: the torrent's own for v2 pieces, the piece layer's for hybrid ones, or the file's
  /// root for a file of one piece. Nil if it isn't known.
  mutating func pieceHash(_ piece: Int, info: TorrentInfo, known: [Data: Data]) -> Data? {
    guard let place = info.v2Place(ofPiece: piece) else { return nil }
    if place.piecesInFile == 1 { return place.root }
    if info.pieceChecksV2.indices.contains(piece), let check = info.pieceChecksV2[piece] { return check.expected }
    guard let layers = tree(place.root, known, info.pieceLength), place.pieceInFile < layers[0].count else { return nil }
    return layers[0][place.pieceInFile]
  }

  /// Keeps the hashes of a piece's blocks that were read from disk, if they lead to the piece's hash. False if they don't.
  mutating func keep(_ hashes: [Data], ofPiece piece: Int, info: TorrentInfo, known: [Data: Data]) -> Bool {
    guard let place = info.v2Place(ofPiece: piece), hashes.count == place.blocks, let expected = pieceHash(piece, info: info, known: known),
      Merkle.root(of: hashes, width: place.width) == expected
    else { return false }
    if let earlier = blocks[piece] { keptBlocks -= earlier.count } else { readOrder.append(piece) }
    blocks[piece] = hashes
    keptBlocks += hashes.count
    while keptBlocks > Self.keptBlocksLimit, readOrder.count > 1 {
      keptBlocks -= blocks.removeValue(forKey: readOrder.removeFirst())?.count ?? 0
    }
    return true
  }

  /// Lets a request wait until pieces are read. False if too many wait already, or too much was read for peers lately.
  /// - Parameter sizes: How large each of the pieces is.
  mutating func wait(_ request: HashRequest, from peer: PeerKey, for pieces: [Int], sizes: (Int) -> Int, now: ContinuousClock.Instant = .now) -> Bool {
    let elapsed = now - lastRead
    lastRead = max(lastRead, now)
    let seconds = max(Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18, 0)
    readDebt = max(readDebt - seconds * Double(Self.readRate), 0)
    guard waiting.count < Self.waitingLimit, waiting.count(where: { $0.peer == peer }) < Self.waitingPerPeer, readDebt < Double(Self.readRate) else { return false }
    for piece in pieces where !queued.contains(piece) {
      queued.append(piece)
      readDebt += Double(sizes(piece))
    }
    waiting.append((request, peer))
    return true
  }

  /// The next piece to read for those who wait, if one isn't being read already.
  mutating func nextRead() -> Int? {
    guard !isReading, let piece = queued.first else { return nil }
    isReading = true
    return piece
  }

  /// A piece was read, or couldn't be. The requests that wait come back, to be answered again.
  mutating func read(_ piece: Int) -> [(request: HashRequest, peer: PeerKey)] {
    isReading = false
    queued.removeAll { $0 == piece }
    defer { waiting = [] }
    return waiting
  }

  /// Puts back a request that still waits for other pieces.
  mutating func keepWaiting(_ request: HashRequest, from peer: PeerKey) { waiting.append((request, peer)) }

  /// Forgets what someone who left was waiting for.
  mutating func lost(_ peer: PeerKey) {
    waiting.removeAll { $0.peer == peer }
    if waiting.isEmpty { queued.removeAll() }
  }

  /// The first piece of the file with this root, and where it is in the file's tree.
  private mutating func locate(_ root: Data, in info: TorrentInfo) -> (Int, V2Place)? {
    if roots == nil {
      var found: [Data: Int] = [:]
      for file in info.files where !file.isPadding && file.length > 0 {
        if let root = file.piecesRoot { found[root] = Int(file.offset / Int64(info.pieceLength)) }
      }
      roots = found
    }
    guard let first = roots?[root], let place = info.v2Place(ofPiece: first), place.root == root else { return nil }
    return (first, place)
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

/// A block that its proof says isn't the piece's (BEP 52). The storage that checks blocks throws it from `write`, so that the
/// block counts against whoever sent it and is asked for again.
struct WrongBlock: Error {}

/// A block that the storage couldn't keep: it has no room for it, or its proof didn't come in time. It's asked for again
/// later, and nobody is blamed for it.
struct BlockNotKept: Error {}

/// The hashes of single blocks of the pieces that go on block by block (BEP 52), and what was asked of whom for them.
///
/// Pieces that are larger than memory can take go to the cloud a block at a time, each as soon as it's proven. Their
/// torrent's controller asks peers for the hashes of a piece's blocks: base layer 0, 512 at a time at most, with the
/// hashes beside the way up to the piece's own hash, which is known. It keeps only those that lead to that hash
/// (`BlockCheck`), so it doesn't matter who sends them, and a peer that sends something wrong is told apart.
///
/// The storage that passes the blocks on asks `check` about each block that arrives, from wherever it is: a block is
/// right only if its hash is known and matches. It throws `WrongBlock` from `write` for one that isn't, keeps those that
/// are `unknown` until `whenProven` says that their hashes arrived, and calls `forget` once a piece was passed on. If
/// `TorrentController.canProveBlocks(of:)` says that nobody can send a piece's hashes, a hybrid piece goes through
/// `PieceSpill` and its SHA-1 instead.
final class BlockProofs: Sendable {
  struct Part: Hashable, Sendable {
    var piece: Int
    /// The first of the blocks whose hashes are asked for, among the piece's.
    var first: Int
  }

  enum Answer: Equatable {
    /// Nobody asked for it, or it's known already.
    case ignored
    case wrong
    /// More of a piece's hashes are known now.
    case proven(piece: Int)
  }

  /// How many pieces have their blocks proven at once. Their hashes take 512 KB for each piece of 256 MB.
  static let tracked = 8
  /// How many requests a peer has at a time, and how long one may take before someone else is asked.
  static let perPeer = 4
  static let patience = Duration.seconds(15)

  private struct State {
    var checks: [Int: BlockCheck] = [:]
    /// In the order they're needed.
    var order: [Int] = []
    var asked: [Part: (peer: PeerKey, time: ContinuousClock.Instant)] = [:]
    var refused: [PeerKey: Set<Part>] = [:]
    var handler: (@Sendable (Int) -> Void)?
    /// The pieces that a connected peer who speaks v2 has. Nil while no peer has said what it has.
    var provers: Bitfield?
  }
  private let state = Mutex(State())

  var isEmpty: Bool { state.withLock { $0.checks.isEmpty } }
  var pieces: [Int] { state.withLock { $0.order } }
  func tracks(_ piece: Int) -> Bool { state.withLock { $0.checks[piece] != nil } }

  /// Starts proving the blocks of some pieces. `order` is the order the pieces are needed in now. When there are too
  /// many, those that aren't among them go first, the least needed first.
  func track(_ new: [BlockCheck], order: [Int]) {
    state.withLock { s in
      for check in new where s.checks[check.piece] == nil { s.checks[check.piece] = check }
      let wanted = Set(order)
      let first = order.filter { s.checks[$0] != nil }
      let then = s.order.filter { !wanted.contains($0) && s.checks[$0] != nil }
      let rest = s.checks.keys.filter { !wanted.contains($0) && !then.contains($0) }.sorted()
      s.order = first + then + rest
      while s.order.count > Self.tracked, let old = s.order.last(where: { !wanted.contains($0) }) ?? s.order.last { Self.forget(old, in: &s) }
    }
  }

  /// Calls `handler` with each piece whose hashes became known, so that blocks that waited for them can be checked.
  func whenProven(_ handler: @escaping @Sendable (Int) -> Void) { state.withLock { $0.handler = handler } }

  /// Whether a block that arrived is right. Blocks of pieces that aren't proven here are `unknown`.
  func check(piece: Int, offset: Int, block: Data) -> BlockCheck.Verdict {
    guard let check = state.withLock({ $0.checks[piece] }) else { return .unknown }
    return check.check(offset: offset, block: block)
  }

  /// Whether the hashes of all of a piece's blocks are known.
  func isProven(_ piece: Int) -> Bool { state.withLock { $0.checks[piece]?.isComplete ?? false } }

  /// Stops proving a piece, which was passed on or isn't needed anymore.
  func forget(_ piece: Int) { state.withLock { Self.forget(piece, in: &$0) } }

  func reset() {
    state.withLock { s in
      s.checks = [:]
      s.order = []
      s.asked = [:]
      s.refused = [:]
      s.provers = nil
    }
  }

  /// Notes which pieces connected peers who speak v2 have, or nil while no peer has said what it has. The controller does
  /// it every second for hybrid torrents, so that their storage can choose how a large piece passes before it's started.
  func setProvers(_ pieces: Bitfield?) { state.withLock { $0.provers = pieces } }

  /// Whether a peer who speaks v2 has the piece, so that its blocks can be proven. Nil while that isn't known yet.
  func mayProve(_ piece: Int) -> Bool? { state.withLock { s in s.provers.map { piece >= 0 && piece < $0.count && $0[piece] } } }

  private static func forget(_ piece: Int, in s: inout State) {
    s.checks[piece] = nil
    s.order.removeAll { $0 == piece }
    s.asked = s.asked.filter { $0.key.piece != piece }
  }

  // MARK: Asking

  /// What to ask a peer that has these pieces for. Requests that weren't answered for a while are asked of someone else.
  func requests(for peer: PeerKey, has: Bitfield, now: ContinuousClock.Instant = .now) -> [HashRequest] {
    state.withLock { s in
      var room = Self.room(for: peer, s, now)
      var result: [HashRequest] = []
      for piece in s.order where room > 0 && piece < has.count && has[piece] {
        guard let check = s.checks[piece] else { continue }
        for first in check.missingRuns where room > 0 && Self.ask(Part(piece: piece, first: first), of: peer, &s, now) {
          room -= 1
          result.append(Self.request(first, check))
        }
      }
      return result
    }
  }

  /// What to ask a peer for right after asking it for blocks: the hashes of the same blocks. Peers have to answer that.
  func requests(after blocks: [BlockRequest], for peer: PeerKey, now: ContinuousClock.Instant = .now) -> [HashRequest] {
    state.withLock { s in
      var room = Self.room(for: peer, s, now)
      var result: [HashRequest] = []
      for block in blocks where room > 0 {
        guard let check = s.checks[block.piece] else { continue }
        let first = block.offset / Merkle.blockSize / check.run * check.run
        guard check.missingRuns.contains(first), Self.ask(Part(piece: block.piece, first: first), of: peer, &s, now) else { continue }
        room -= 1
        result.append(Self.request(first, check))
      }
      return result
    }
  }

  private static func room(for peer: PeerKey, _ s: State, _ now: ContinuousClock.Instant) -> Int {
    perPeer - s.asked.values.count { $0.peer == peer && now - $0.time < patience }
  }

  /// Notes that a part is asked of a peer, unless it was asked of someone lately, or this peer said it doesn't have it.
  private static func ask(_ part: Part, of peer: PeerKey, _ s: inout State, _ now: ContinuousClock.Instant) -> Bool {
    if s.refused[peer]?.contains(part) == true { return false }
    if let earlier = s.asked[part], now - earlier.time < patience { return false }
    s.asked[part] = (peer, now)
    return true
  }

  private static func request(_ first: Int, _ check: BlockCheck) -> HashRequest {
    // Up to just below the piece's own hash, which is known.
    HashRequest(
      piecesRoot: check.place.root, baseLayer: 0, index: check.place.firstBlock + first, length: check.run, proofLayers: max(check.place.layer - 1, 0))
  }

  /// Whether an answer could be for one of these requests, rather than for the piece layers.
  func expects(_ request: HashRequest) -> Bool {
    request.baseLayer == 0 && state.withLock { s in s.checks.values.contains { $0.place.root == request.piecesRoot } }
  }

  /// Takes hashes that a peer sent, if they're proven. A part that its peer answered wrong is asked of someone else at once.
  func receive(_ request: HashRequest, _ data: Data, from peer: PeerKey? = nil) -> Answer {
    let (answer, handler) = state.withLock { s -> (Answer, (@Sendable (Int) -> Void)?) in
      guard request.baseLayer == 0,
        let check = s.checks.values.first(where: {
          $0.place.root == request.piecesRoot && request.index >= $0.place.firstBlock && request.index - $0.place.firstBlock < $0.place.width
        })
      else { return (.ignored, nil) }
      let first = request.index - check.place.firstBlock, part = Part(piece: check.piece, first: first)
      // Only what was asked for, in the shape it was asked for.
      guard check.missingRuns.contains(first), request.length == check.run, request.proofLayers == max(check.place.layer - 1, 0) else { return (.ignored, nil) }
      let fits = data.count == (check.run + check.unclesPerRun) * 32
      let hashes = fits ? stride(from: 0, to: data.count, by: 32).map { Data(data.dropFirst($0).prefix(32)) } : []
      var proven = check
      guard fits, proven.add(Array(hashes.prefix(check.run)), first: first, uncles: Array(hashes.dropFirst(check.run))) else {
        if let peer {
          if s.asked[part]?.peer == peer { s.asked[part] = nil }
          s.refused[peer, default: []].insert(part)
        }
        return (.wrong, nil)
      }
      s.checks[check.piece] = proven
      s.asked[part] = nil
      return (.proven(piece: check.piece), s.handler)
    }
    if case .proven(let piece) = answer { handler?(piece) }
    return answer
  }

  /// A peer said it doesn't have what it was asked for. It isn't asked again for a while.
  func refused(_ request: HashRequest, by peer: PeerKey) {
    state.withLock { s in
      let asked = s.asked.first { entry in entry.value.peer == peer && s.checks[entry.key.piece].map { Self.request(entry.key.first, $0) } == request }
      guard let part = asked?.key else { return }
      s.asked[part] = nil
      s.refused[peer, default: []].insert(part)
    }
  }

  /// Someone who left can't answer anymore.
  func lost(_ peer: PeerKey) {
    state.withLock { s in
      s.asked = s.asked.filter { $0.value.peer != peer }
      s.refused[peer] = nil
    }
  }

  /// Someone who didn't have them may have them later.
  func forgetRefusals() { state.withLock { $0.refused = [:] } }

  /// Whether any connected peer may still send a piece's hashes: it supports v2, has the piece and didn't refuse.
  /// If none does, the piece can't be passed on block by block.
  func canProve(_ piece: Int, peers: [(key: PeerKey, has: Bitfield)]) -> Bool {
    state.withLock { s in
      guard let check = s.checks[piece] else { return false }
      if check.isComplete { return true }
      let missing = check.missingRuns.map { Part(piece: piece, first: $0) }
      return peers.contains { peer in
        piece < peer.has.count && peer.has[piece] && missing.contains { s.refused[peer.key]?.contains($0) != true }
      }
    }
  }
}
