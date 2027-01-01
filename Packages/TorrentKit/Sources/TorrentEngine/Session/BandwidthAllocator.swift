import Foundation

/// Divides speed limits between transfers by priority weight.
///
/// Water-filling keeps it work-conserving: a transfer that can't use its full share (few
/// peers, nearly finished) keeps only what it uses, and the remainder is redistributed to the
/// others by weight, so a limit is never left partly unused.
enum BandwidthAllocator {
  struct Claim {
    var weight: Double
    /// Bytes per second the transfer could use (`.infinity` when it's limited by its share).
    var demand: Double
  }

  /// A limit that some transfers share, by their indexes among the claims: the global one, or a time plan's for categories.
  struct Cap {
    var limit: Double
    var members: [Int]
  }

  static func allocate(limit: Double, claims: [Claim]) -> [Double] {
    allocate(claims: claims, caps: [Cap(limit: limit, members: Array(claims.indices))])
  }

  /// Every transfer's share when several limits apply, some to only a few of them, and also to transfers in more than one.
  ///
  /// All shares grow together by weight until a transfer has what it can use, or a limit is used up; those can't grow any
  /// more, and the rest go on. A transfer that no limit applies to gets `.infinity`, which is none.
  static func allocate(claims: [Claim], caps: [Cap]) -> [Double] {
    let caps = caps.map { Cap(limit: max($0.limit, 0), members: $0.members.filter { claims.indices.contains($0) }) }
    var allocation = Array(repeating: 0.0, count: claims.count)
    var limited = Array(repeating: false, count: claims.count)
    for cap in caps { for index in cap.members { limited[index] = true } }
    for index in claims.indices where !limited[index] { allocation[index] = .infinity }
    var active = Set(claims.indices.filter { limited[$0] && claims[$0].weight > 0 && claims[$0].demand > 0 })
    var remaining = caps.map(\.limit)
    // Each round, at least one transfer has what it can use or one limit is used up.
    var rounds = 0
    while !active.isEmpty, rounds <= claims.count + caps.count {
      rounds += 1
      let weights = caps.map { cap in cap.members.reduce(0.0) { active.contains($1) ? $0 + claims[$1].weight : $0 } }
      var step = Double.infinity
      for index in active { step = min(step, (claims[index].demand - allocation[index]) / claims[index].weight) }
      for (cap, weight) in weights.enumerated() where weight > 0 { step = min(step, remaining[cap] / weight) }
      guard step.isFinite else { break }
      step = max(step, 0)
      for index in active { allocation[index] += step * claims[index].weight }
      for (cap, weight) in weights.enumerated() { remaining[cap] -= step * weight }
      let full = Set(caps.indices.filter { remaining[$0] <= caps[$0].limit * 1e-9 })
      active = active.filter { index in
        allocation[index] < claims[index].demand * (1 - 1e-9) && !full.contains { caps[$0].members.contains(index) }
      }
    }
    return allocation
  }
}
