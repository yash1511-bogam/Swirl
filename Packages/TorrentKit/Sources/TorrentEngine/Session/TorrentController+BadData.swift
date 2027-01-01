import Foundation

/// Who wrote a block of a piece on its way: nobody yet, one computer, or several, and then it isn't known whose bytes are
/// on the disk.
enum BlockWriter: Sendable, Hashable {
  case nobody
  case one(BadDataLedger.Sender)
  case several
}

/// Who sent which block of pieces that failed their check. Once such a piece passes, its blocks are compared with those of
/// each failed copy: whoever sent a block that differs sent wrong data, and only they are banned.
struct BadDataLedger: Sendable {
  struct Sender: Sendable, Hashable {
    var key: PeerKey
    var host: String
  }

  struct FailedCopy: Sendable {
    /// The SHA-1 of each block as the failed check found it, and who sent it, if one computer did.
    var hashes: [Data]
    var senders: [Sender?]
    var bytes: Int { hashes.count * 20 }
  }

  /// What's kept: copies of so many pieces, a few of each, and no more than so many bytes of hashes all together.
  static let maximumPieces = 64
  static let maximumCopies = 3
  static let maximumBytes = 4 << 20
  /// How often a computer may be the only one that sent a piece that failed before it's banned.
  static let strikesForBan = 2

  private(set) var copies: [Int: [FailedCopy]] = [:]
  private var order: [Int] = []
  private var bytes = 0
  /// Pieces that failed while one computer had sent all of them, by computer.
  var strikes: [String: Int] = [:]

  func hasCopies(of piece: Int) -> Bool { copies[piece] != nil }

  mutating func keep(_ copy: FailedCopy, of piece: Int) {
    guard copy.hashes.count == copy.senders.count, copy.bytes <= Self.maximumBytes / 4 else { return }
    var list = copies[piece] ?? []
    if list.count >= Self.maximumCopies { bytes -= list.removeFirst().bytes }
    list.append(copy)
    copies[piece] = list
    bytes += copy.bytes
    order.removeAll { $0 == piece }
    order.append(piece)
    while order.count > Self.maximumPieces || bytes > Self.maximumBytes, !order.isEmpty {
      let oldest = order.removeFirst()
      bytes -= copies.removeValue(forKey: oldest)?.reduce(0) { $0 + $1.bytes } ?? 0
    }
  }

  /// Compares the failed copies of a piece with the hashes of its good blocks, and forgets them.
  /// - Returns: Who sent blocks that differ, and who sent only blocks that were right.
  mutating func passed(_ piece: Int, good: [Data]) -> (wrong: Set<Sender>, right: Set<Sender>) {
    guard let list = copies.removeValue(forKey: piece) else { return ([], []) }
    order.removeAll { $0 == piece }
    bytes -= list.reduce(0) { $0 + $1.bytes }
    var wrong = Set<Sender>(), right = Set<Sender>()
    for copy in list where copy.hashes.count == good.count {
      for (index, hash) in copy.hashes.enumerated() {
        guard let sender = copy.senders[index] else { continue }
        if hash != good[index] { wrong.insert(sender) } else { right.insert(sender) }
      }
    }
    let wrongHosts = Set(wrong.map(\.host))
    return (wrong, right.filter { !wrongHosts.contains($0.host) })
  }

  /// The one computer that sent every block of a copy, if one did.
  static func onlySender(of senders: [Sender?]) -> String? {
    guard let first = senders.first??.host else { return nil }
    return senders.allSatisfy { $0?.host == first } ? first : nil
  }
}

/// Finding the source of bad data. Each block's sender is noted as it's written. When a piece fails, its blocks are hashed
/// as they are on the disk before it's asked for again, and from then on it's asked of one peer at a time. When it passes
/// later, the failed copies are compared with it block by block, and only who sent blocks that differ is banned. A peer
/// that sent all of a piece that failed is banned after the second such piece, as the only one who could have been wrong.
extension TorrentController {
  /// Pieces whose writers are noted at most. Beyond, those of pieces no longer on their way are forgotten.
  static let maximumWrittenPieces = 4096

  /// Notes who wrote a block, right after it was written.
  func noteWriter(_ request: BlockRequest, _ peer: PeerSession) {
    noteWriter(request, BadDataLedger.Sender(key: peer.key, host: peer.address.host))
  }

  /// The same for any source, such as a web seed (TorrentController+WebSeeds.swift). The list is changed in place: copying it
  /// for every block would cost as much as the piece has blocks.
  func noteWriter(_ request: BlockRequest, _ sender: BadDataLedger.Sender) {
    guard let picker, request.piece >= 0, request.piece < picker.pieceCount else { return }
    let block = request.offset / PiecePicker.blockSize, count = picker.blockCount(ofPiece: request.piece)
    guard block >= 0, block < count else { return }
    if parts.writers[request.piece]?.count != count { parts.writers[request.piece] = Array(repeating: .nobody, count: count) }
    switch parts.writers[request.piece]![block] {
    case .one(let earlier) where earlier.host != sender.host: parts.writers[request.piece]![block] = .several
    case .nobody, .one: parts.writers[request.piece]![block] = .one(sender)
    case .several: break
    }
    if parts.writers.count > Self.maximumWrittenPieces {
      let inProgress = picker.piecesInProgress
      parts.writers = parts.writers.filter { inProgress.contains($0.key) }
    }
  }

  /// A piece failed its check (`verify`). It stays out of the picker's hands until its blocks were hashed.
  func pieceFailed(_ piece: Int) async {
    guard let info else { return }
    let writers = parts.writers.removeValue(forKey: piece) ?? []
    var hashes: [Data]?
    if let disk = storage as? DiskStorage { hashes = await disk.blockDigests(ofPiece: piece) }
    // It may have been forgotten or checked again meanwhile.
    guard picker?.piecesBeingChecked.contains(piece) == true else { return }
    let contributors = picker!.markFailed(piece)
    picker!.askFromOne(piece)
    hashFailures += 1
    wastedBytes += Int64(info.pieceSize(piece))
    log(.warning, String(localized: "Piece \(piece) failed verification"))
    let senders: [BadDataLedger.Sender?] = writers.map { writer in
      if case .one(let sender) = writer { return sender }
      return nil
    }
    guard let hashes, hashes.count == senders.count, !senders.isEmpty else { return blameContributors(contributors) }
    parts.badData.keep(BadDataLedger.FailedCopy(hashes: hashes, senders: senders), of: piece)
    guard let only = BadDataLedger.onlySender(of: senders) else { return }
    parts.badData.strikes[only, default: 0] += 1
    if parts.badData.strikes[only, default: 0] >= BadDataLedger.strikesForBan { banForBadData(only) }
  }

  /// Without the blocks of the failed copy, as for pieces that went to the cloud: everybody who sent some of the piece is
  /// blamed, and banned after a few such pieces.
  func blameContributors(_ contributors: Set<PeerKey>) {
    for key in contributors {
      guard let peer = peers[key] else { continue }
      peer.hashFailures += 1
      if peer.hashFailures >= 3 || contributors.count == 1 && peer.hashFailures >= 2 { banForBadData(peer.address.host) }
    }
  }

  /// A piece passed that had failed before: its blocks are compared with those of the failed copies.
  func comparePassedPiece(_ piece: Int) async {
    parts.writers[piece] = nil
    guard parts.badData.hasCopies(of: piece), let disk = storage as? DiskStorage else { return }
    guard let good = await disk.blockDigests(ofPiece: piece) else { return }
    let (wrong, _) = parts.badData.passed(piece, good: good)
    for host in Set(wrong.map(\.host)).sorted() { banForBadData(host) }
  }

  /// Bans a computer for sending wrong data: from this transfer at once, and lastingly as the address filter's rules say
  /// (TorrentController+Bans.swift). Its connections end and it isn't let in again.
  func banForBadData(_ host: String) {
    guard !banned.contains(host) else { return }
    banned.insert(host)
    environment.network.addressFilter.banAutomatically(host, for: .corruptData, context: resume.name)
    log(.warning, String(localized: "Banned \(host) for sending corrupt data"))
    for key in Array(peers.filter({ $0.value.address.host == host }).keys) { disconnect(key, reason: "banned") }
  }
}

extension DiskStorage {
  /// The SHA-1 of each 16 KiB block of a piece as it is on the disk, with zeros for padding, read a megabyte at a time.
  /// Nil if part of it isn't there.
  func blockDigests(ofPiece piece: Int) -> [Data]? {
    guard piece >= 0, piece < layout.pieceCount else { return nil }
    let size = layout.pieceSize(piece), block = PiecePicker.blockSize, chunk = 64 * block
    var digests: [Data] = []
    digests.reserveCapacity((size + block - 1) / block)
    var offset = 0
    while offset < size {
      let length = min(chunk, size - offset)
      guard let data = try? read(piece: piece, offset: offset, length: length), data.count == length else { return nil }
      var start = 0
      while start < length {
        let end = min(start + block, length)
        digests.append(Hashing.sha1(Data(data[(data.startIndex + start)..<(data.startIndex + end)])))
        start = end
      }
      offset += length
    }
    return digests
  }
}
