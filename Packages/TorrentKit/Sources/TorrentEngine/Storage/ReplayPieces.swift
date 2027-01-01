import Foundation
import Synchronization

/// Pieces downloaded again for a player while their transfer is on its way to the cloud: those that were sent already
/// and can't be read at the service until their file is complete there, and those the upload hasn't got to yet. They're
/// kept in memory, counted in the transfer's account, checked like any other piece before anything of them is played, and
/// let go once the player has moved on. The stream asks for them next to its own pieces, and hands them what arrives for
/// them (StreamingStorage.swift).
final class ReplayPieces: Sendable {
  private struct Piece {
    let size: Int
    /// Made once its first block arrives.
    var data = Data()
    var hold: MemoryHold?
    var isVerified = false
  }

  private struct State {
    var pieces: [Int: Piece] = [:]
    /// In the order the player needs them.
    var order: [Int] = []
    /// How many passed their check so far.
    var passed = 0
  }

  /// The most that's kept for a player at once.
  static let limit = 24 << 20
  private let state = Mutex(State())

  /// The player needs these pieces next, in this order. Those it doesn't need anymore go; room is taken for the new ones
  /// in order, as long as there's some right now, up to `limit`.
  func want(_ pieces: [(piece: Int, size: Int)], memory: TransferMemory?) {
    let released = state.withLock { s -> [MemoryHold] in
      let wanted = Set(pieces.map { $0.piece })
      var gone: [MemoryHold] = []
      for (index, kept) in s.pieces where !wanted.contains(index) {
        if let hold = kept.hold { gone.append(hold) }
        s.pieces[index] = nil
      }
      var total = s.pieces.values.reduce(0) { $0 + $1.size }
      var order: [Int] = []
      for (piece, size) in pieces where size > 0 {
        if s.pieces[piece] == nil {
          guard total + size <= Self.limit else { break }
          var hold: MemoryHold?
          if let memory {
            guard let room = memory.takeNow(size, as: .pieces) else { break }
            hold = room
          }
          s.pieces[piece] = Piece(size: size, hold: hold)
          total += size
        }
        order.append(piece)
      }
      s.order = order
      return gone
    }
    for hold in released { hold.release() }
  }

  /// The pieces to ask peers for, the first needed first.
  var wanted: [Int] { state.withLock { s in s.order.filter { s.pieces[$0]?.isVerified == false } } }

  /// How many passed their check so far, which changes whenever one did.
  var passed: Int { state.withLock { $0.passed } }

  var isEmpty: Bool { state.withLock { $0.pieces.isEmpty } }

  func holds(_ piece: Int) -> Bool { state.withLock { $0.pieces[piece] != nil } }

  /// Keeps a block of a piece it waits for. False if it doesn't wait for that piece.
  @discardableResult
  func write(piece: Int, offset: Int, data: Data) -> Bool {
    state.withLock { s in
      guard var kept = s.pieces[piece], !kept.isVerified, offset >= 0, offset + data.count <= kept.size else { return false }
      s.pieces[piece] = nil  // Leaves one copy to change.
      if kept.data.isEmpty { kept.data = Data(count: kept.size) }
      kept.data.replaceSubrange(offset..<offset + data.count, with: data)
      s.pieces[piece] = kept
      return true
    }
  }

  /// Whether a piece it waits for is right. Nil if it doesn't wait for it. One that isn't right is asked for again.
  func verify(piece: Int, info: TorrentInfo) -> Bool? {
    guard let data = state.withLock({ s in s.pieces[piece].map(\.data) }) else { return nil }
    // Checked outside the lock, so that blocks of other pieces aren't held up meanwhile.
    var passed = false
    if !data.isEmpty, var hasher = PieceHasher(info: info, piece: piece) {
      hasher.update(data)
      passed = hasher.finish() == true
    }
    if !passed { state.withLock { $0.pieces[piece]?.data = Data() } }
    return passed
  }

  /// A piece passed its check, so it can be played.
  func accept(_ piece: Int) {
    state.withLock { s in
      guard s.pieces[piece]?.isVerified == false, s.pieces[piece]?.data.isEmpty == false else { return }
      s.pieces[piece]?.isVerified = true
      s.passed += 1
    }
  }

  /// Bytes of a piece that passed its check.
  func read(piece: Int, offset: Int, length: Int?) -> Data? {
    state.withLock { s in
      guard let kept = s.pieces[piece], kept.isVerified, offset >= 0, offset <= kept.size else { return nil }
      let end = min(offset + max(length ?? kept.size - offset, 0), kept.size)
      guard end > offset else { return nil }
      let start = kept.data.startIndex
      return Data(kept.data[start + offset..<start + end])
    }
  }

  /// Lets go of everything, such as when the transfer stops or the player is closed.
  func clear() {
    let released = state.withLock { s -> [MemoryHold] in
      let holds = s.pieces.values.compactMap(\.hold)
      s.pieces = [:]
      s.order = []
      return holds
    }
    for hold in released { hold.release() }
  }
}
