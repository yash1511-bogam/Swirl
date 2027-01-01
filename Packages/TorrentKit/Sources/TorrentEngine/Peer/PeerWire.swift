import Foundation

/// What the smaller parts of the protocol keep for one peer: the pieces it may have while choked and those it lets us have
/// (BEP 6), suggestions both ways, whether it heard what we have (BEP 54), and how soon it answers requests. Owned by its
/// `PeerSession`, and so by the transfer's actor.
struct PeerWire {
  // MARK: Fast extension (BEP 6)

  /// Its canonical allowed-fast set, once it was worked out.
  var fastSet: [Int]?
  /// The pieces of it that it was told about. It may ask for these while it's choked.
  var offeredFast: Set<Int> = []
  /// What it was given of them while choked.
  var fastBytes = 0
  /// Pieces it lets us ask for while it chokes us, at most `PeerWire.maximumAllowed`.
  var allowedForUs: Set<Int> = []
  /// Pieces it suggested, the newest first, at most `PeerWire.maximumSuggested`.
  var suggested: [Int] = []
  /// Pieces suggested to it, so that none is suggested twice.
  var suggestedToThem: Set<Int> = []

  // MARK: What it was told (BEP 54)

  /// Whether it was told what this transfer has, by a bitfield, have all or have. Only then is it told what it no longer has.
  var heardPieces = false

  // MARK: Requests

  /// Pieces it was asked for lately, so that a late answer to a request that was cancelled or timed out isn't taken for
  /// something nobody asked for.
  var recent = RecentPieces()
  /// How soon it answers.
  var delay = AnswerDelay()
  /// Blocks it sent that nobody asked for.
  var unasked = 0

  /// More than any client offers. What comes beyond it is ignored.
  static let maximumAllowed = 64
  static let maximumSuggested = 16
  static let maximumSuggestedToThem = 512
  /// Blocks that nobody asked for that a peer without the Fast extension may send before it's disconnected.
  static let maximumUnasked = 32
}

/// The pieces that were asked of a peer lately, the newest ones, without growing.
struct RecentPieces {
  /// About twice the most requests a peer has at once (`RequestPacing.most`): with pieces of one block each, a late answer is
  /// still known after a whole queue of newer requests.
  static let limit = 1024
  private var ring: [Int] = []
  private var next = 0
  private var counts: [Int: Int] = [:]

  /// Notes a piece that a request was sent for.
  mutating func insert(_ piece: Int) {
    // Requests usually come in runs for one piece.
    if !ring.isEmpty, ring[(next + ring.count - 1) % ring.count] == piece { return }
    if ring.count < Self.limit {
      ring.append(piece)
    } else {
      let old = ring[next]
      counts[old] = counts[old].flatMap { $0 > 1 ? $0 - 1 : nil }
      ring[next] = piece
      next = (next + 1) % Self.limit
    }
    counts[piece, default: 0] += 1
  }

  func contains(_ piece: Int) -> Bool { counts[piece] != nil }
}

/// How long a peer takes to answer a request: on average, and at least, lately. The least is about the time to the peer
/// and back and to send one block, without the time requests wait behind others there.
struct AnswerDelay {
  /// Smoothed, in seconds.
  private(set) var average: Double?
  private var least = Double.infinity
  private var leastBefore = Double.infinity
  private var windowStart: Double?
  /// How long one measure of the least lasts. The least of this one and the last one counts.
  static let window = 30.0

  /// The least it took in the last half minute or so.
  var shortest: Double? {
    let value = min(least, leastBefore)
    return value.isFinite ? value : nil
  }

  mutating func record(_ seconds: Double, now: Double = SpeedMeter.now) {
    guard seconds.isFinite, seconds >= 0 else { return }
    let sample = min(seconds, 120)
    average = average.map { $0 + (sample - $0) / 8 } ?? sample
    if let start = windowStart, now - start < Self.window {
      least = min(least, sample)
    } else {
      leastBefore = windowStart == nil ? sample : least
      least = sample
      windowStart = now
    }
  }
}

/// How many requests are kept on their way to one peer.
///
/// Enough blocks to cover a stretch of time at the speed the peer sends now: twice the time a request takes at least, and
/// half a second more, between one and three seconds. That's always more than the time to the peer and back, so the
/// speed can still grow; and a peer that's near and quick doesn't get three seconds of blocks queued that other peers
/// could have sent at the end. A peer that says how many it takes (BEP 10's `reqq`) never gets more.
enum RequestPacing {
  static let shortestStretch = 1.0
  static let longestStretch = 3.0
  /// Before its speed is known.
  static let starting = 16
  static let fewest = 4
  /// What BEP 10 says to assume when a peer doesn't say.
  static let assumedLimit = 250
  static let most = 500

  static func stretch(shortestDelay: Double?) -> Double {
    guard let shortestDelay else { return longestStretch }
    return min(max(2 * shortestDelay + 0.5, shortestStretch), longestStretch)
  }

  /// - Parameters:
  ///   - rate: What the peer sends now, in bytes a second.
  ///   - shortestDelay: The least time it took to answer lately, nil before it answered anything.
  ///   - stated: What it said it takes, if it did.
  static func depth(rate: Double, shortestDelay: Double?, stated: Int?, snubbed: Bool) -> Int {
    let limit = min(stated ?? assumedLimit, most)
    if snubbed { return min(1, limit) }
    let floor = shortestDelay == nil ? starting : fewest
    guard rate.isFinite, rate > 0 else { return max(min(floor, limit), 1) }
    let blocks = (rate * stretch(shortestDelay: shortestDelay) / Double(PiecePicker.blockSize)).rounded(.up)
    let wanted = blocks >= Double(most) ? most : Int(blocks) + 2
    return max(min(max(wanted, floor), limit), 1)
  }

  /// About how many seconds a new request to a peer takes to be answered, behind `queued` others.
  static func expectedAnswer(rate: Double, delay: AnswerDelay, queued: Int) -> Double {
    let base = delay.shortest ?? delay.average ?? 2
    guard rate.isFinite, rate > 1 else { return max(delay.average ?? 5, base) }
    return base + Double(queued) * Double(PiecePicker.blockSize) / rate
  }
}

/// BEP 54: a piece the sender no longer has.
enum DontHaveMessage {
  static let name = "lt_donthave"

  static func encode(piece: Int) -> Data {
    var payload = Data()
    payload.appendBE(UInt32(truncatingIfNeeded: piece))
    return payload
  }

  /// The piece, or nil if it isn't the four bytes it has to be.
  static func decode(_ payload: Data) -> Int? {
    guard payload.count == 4 else { return nil }
    return Int(payload.uint32BE(at: 0))
  }
}
