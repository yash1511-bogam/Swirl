import Foundation

/// The transfers a device keeps seeding for the servers it sent them to ("Send To", Docs/REMOTE.md), past the queue and their seeding goals,
/// until each server has the data. A hold ends when the server says the transfer finished there, when the server isn't paired any more, or
/// after a week, which nothing that's still on its way should take. The apps keep it (TorrentStore+Remote.swift, Android's Sending.kt).
public struct SendHolds: Sendable, Hashable, Codable {
  public struct Hold: Sendable, Hashable, Codable {
    /// The paired server's ID.
    public let server: String
    /// The transfer's ID there and here, which are the same info hash unless the server names it otherwise.
    public let there: String
    public let here: String
    public let since: Date
  }

  public private(set) var holds: [Hold] = []

  public init() {}

  /// At most this many: older ones end first.
  public static let limit = 500
  public static let longest: TimeInterval = 7 * 24 * 3_600

  public mutating func add(server: String, there: String, here: String, at date: Date) {
    holds.removeAll { $0.server == server && $0.here == here }
    holds.append(Hold(server: server, there: there, here: here, since: date))
    if holds.count > Self.limit { holds.removeFirst(holds.count - Self.limit) }
  }

  /// The transfers here that nothing holds any more, once a server said that one of them finished there.
  public mutating func finished(server: String, there: String) -> [String] { end { $0.server == server && $0.there == there } }

  /// The same for servers that aren't paired any more, for holds of more than a week, and for those from a time the clock hasn't reached,
  /// which it was set back from.
  public mutating func tidy(paired: Set<String>, now: Date) -> [String] {
    end { !paired.contains($0.server) || abs(now.timeIntervalSince($0.since)) > Self.longest }
  }

  private mutating func end(where ending: (Hold) -> Bool) -> [String] {
    let ended = holds.filter(ending)
    guard !ended.isEmpty else { return [] }
    holds.removeAll(where: ending)
    // One that went to two servers stays forced until both have it.
    var seen = Set<String>()
    return ended.map(\.here).filter { here in seen.insert(here).inserted && !holds.contains { $0.here == here } }
  }
}
