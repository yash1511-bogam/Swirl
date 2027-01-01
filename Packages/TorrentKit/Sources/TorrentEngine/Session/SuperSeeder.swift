import Foundation

/// Super seeding (BEP 16) for one torrent: the first one who shares something shows each peer only one piece at a time,
/// and shows it the next one only once that piece has spread, which it sees as a `have` from another peer.
///
/// A piece that nobody was shown yet goes first, then one that few peers have. A piece that's shown to someone is shown to
/// nobody else meanwhile, and one that two peers have already isn't shown again: the swarm passes it on by itself. So
/// nearly every piece leaves the seed only once. A peer that doesn't want what it's shown (it says it isn't interested, or
/// never asks for it) is shown another piece. One that can't or won't pass its piece on gets the next one after
/// `stalledAfter` all the same, so that nobody waits for long, and a peer that gets nothing from anyone (its pieces stopped
/// growing) may be shown a piece that others have too, in case those others don't pass anything on.
///
/// It keeps no clock of its own: the controller says the time in seconds (TorrentController+Seeding.swift), and the tests
/// run it in rounds (SeedingTests.swift).
struct SuperSeeder: Sendable {
  /// What one peer was shown.
  struct Viewer: Sendable {
    /// The piece it's shown now, since when, and whether another peer announced that piece since then.
    var piece: Int?
    var shownAt = 0
    var hasSpread = false
    /// When it was first seen to have the piece it's shown, while it waits for that piece to spread.
    var completedAt: Int?
    /// Every piece it was ever shown, which it may ask for.
    var told: Bitfield
  }

  /// A peer whose piece didn't spread for this many seconds after it had it gets its next piece anyway.
  static let stalledAfter = 60

  let pieceCount: Int
  private(set) var viewers: [PeerKey: Viewer] = [:]
  /// Pieces that were shown to anyone, and how many peers are shown each one now.
  private var everShown: Bitfield
  private var showing: [Int: Int] = [:]
  /// Where the search for the next piece starts, so that pieces that are equally good go out in turn.
  private var cursor = 0

  init(pieceCount: Int) {
    self.pieceCount = max(pieceCount, 0)
    everShown = Bitfield(count: max(pieceCount, 0))
  }

  func contains(_ peer: PeerKey) -> Bool { viewers[peer] != nil }
  func shown(to peer: PeerKey) -> Int? { viewers[peer]?.piece }

  /// Whether `peer` may ask for `piece`: only for what it was shown. Peers that came before super seeding may ask for anything.
  func allows(_ piece: Int, for peer: PeerKey) -> Bool {
    guard let viewer = viewers[peer] else { return true }
    return piece >= 0 && piece < pieceCount && viewer.told[piece]
  }

  /// A peer that connected while super seeding: it's told about pieces one at a time from now on.
  mutating func add(_ peer: PeerKey) {
    guard viewers[peer] == nil else { return }
    viewers[peer] = Viewer(told: Bitfield(count: pieceCount))
  }

  mutating func remove(_ peer: PeerKey) {
    guard let viewer = viewers.removeValue(forKey: peer) else { return }
    if let piece = viewer.piece { release(piece) }
  }

  /// Another peer announced `piece`: whoever is shown it has seen it spread.
  mutating func noteHave(_ piece: Int, from peer: PeerKey) {
    for (key, viewer) in viewers where key != peer && viewer.piece == piece { viewers[key]?.hasSpread = true }
  }

  /// The peer doesn't want what it's shown, or had it already: it's shown another piece next.
  mutating func declined(by peer: PeerKey) {
    guard var viewer = viewers[peer], let piece = viewer.piece else { return }
    release(piece)
    viewer.piece = nil
    viewer.completedAt = nil
    viewer.hasSpread = false
    viewers[peer] = viewer
  }

  /// The next piece to show `peer`, or nil to wait.
  /// - Parameters:
  ///   - has: What the peer has, as far as it said; nil before it said anything.
  ///   - availability: How many connected peers have each piece (`PiecePicker.availability`).
  ///   - isLackedElsewhere: Whether a peer other than this one still lacks a piece, so that this one could pass it on.
  ///   - isStarved: The peer got nothing from anyone for a while, so it may be shown a piece that others have too.
  ///   - now: The time in seconds.
  mutating func next(
    for peer: PeerKey, has: Bitfield?, availability: [UInt16], isLackedElsewhere: (Int) -> Bool, isStarved: Bool = false, now: Int
  ) -> Int? {
    guard var viewer = viewers[peer] else { return nil }
    if let piece = viewer.piece {
      // Still on its way to the peer.
      guard has.map({ $0.count == pieceCount && $0[piece] }) == true else { return nil }
      if viewer.completedAt == nil { viewer.completedAt = now }
      // It waits until another peer has it too, unless nobody else needs it, or it waited long enough.
      if !viewer.hasSpread, now - (viewer.completedAt ?? now) < Self.stalledAfter, isLackedElsewhere(piece) {
        viewers[peer] = viewer
        return nil
      }
      release(piece)
      viewer.piece = nil
      viewer.completedAt = nil
      viewer.hasSpread = false
    }
    guard
      let piece = pick(viewer, has: has, availability: availability, isRelaxed: false)
        ?? (isStarved ? pick(viewer, has: has, availability: availability, isRelaxed: true) : nil)
    else {
      viewers[peer] = viewer
      return nil
    }
    viewer.piece = piece
    viewer.shownAt = now
    viewer.told[piece] = true
    viewers[peer] = viewer
    everShown[piece] = true
    showing[piece, default: 0] += 1
    cursor = (piece + 1) % max(pieceCount, 1)
    return piece
  }

  /// Pieces that `peer` lacks and wasn't told about, to tell it once super seeding ends.
  func untold(to peer: PeerKey, has: Bitfield?) -> [Int] {
    guard let viewer = viewers[peer] else { return [] }
    let known = has?.count == pieceCount ? has : nil
    return (0..<pieceCount).filter { !viewer.told[$0] && known?[$0] != true }
  }

  /// A piece the peer lacks and wasn't shown before: none that someone is shown now, none that two peers have already
  /// once it was shown unless `isRelaxed`, and of the rest one that was never shown, then the rarest.
  private func pick(_ viewer: Viewer, has: Bitfield?, availability: [UInt16], isRelaxed: Bool) -> Int? {
    guard pieceCount > 0 else { return nil }
    let known = has?.count == pieceCount ? has : nil
    var best: Int?
    var bestKey = (2, UInt16.max)
    for offset in 0..<pieceCount {
      let piece = (cursor + offset) % pieceCount
      if viewer.told[piece] || known?[piece] == true || showing[piece] != nil { continue }
      let count = piece < availability.count ? availability[piece] : 0
      let wasShown = everShown[piece]
      if wasShown, count > 1, !isRelaxed { continue }
      let key = (wasShown ? 1 : 0, count)
      if key < bestKey {
        best = piece
        bestKey = key
        if key == (0, 0) { break }
      }
    }
    return best
  }

  private mutating func release(_ piece: Int) {
    guard let count = showing[piece] else { return }
    showing[piece] = count > 1 ? count - 1 : nil
  }
}
