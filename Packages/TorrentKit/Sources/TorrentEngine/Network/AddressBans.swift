import Foundation

/// A lasting ban of one address: by hand from a list of peers, or by itself for what a peer did. It holds for every transfer,
/// for peers and DHT nodes, and also after Swirl starts again, until it ends or the person lifts it.
public struct AddressBan: Sendable, Codable, Hashable, Identifiable {
  public enum Reason: String, Sendable, Codable, CaseIterable {
    case byHand
    /// Data that failed its checks, from this address alone or more than once.
    case corruptData
    /// Took a lot from a transfer and gave nothing back of what it needs.
    case tookWithoutGiving
    /// Asked for what it said it had, or took more than the whole transfer and still said it wasn't done.
    case fakeProgress
  }

  /// The address, written the usual way.
  public var address: String
  public var reason: Reason
  public var started: Date
  /// Nil until the person lifts it.
  public var ends: Date?
  /// How often it was banned by itself lately. Each time is longer: see `BanRules`.
  public var strikes: Int
  /// Where it happened, such as the transfer's name.
  public var context: String?
  /// Many people share this address, such as a carrier's customers, so it's only ever banned for a short time.
  public var isShared: Bool

  public init(address: String, reason: Reason, started: Date = Date(), ends: Date?, strikes: Int = 0, context: String? = nil, isShared: Bool = false) {
    self.address = address
    self.reason = reason
    self.started = started
    self.ends = ends
    self.strikes = strikes
    self.context = context
    self.isShared = isShared
  }

  public var id: String { address }
  public var isAutomatic: Bool { reason != .byHand }
  /// A clock that went back further than the ban is long doesn't make it last for years: it has run its course then, and
  /// whoever was banned is banned again if they do it again.
  public func isActive(at date: Date = Date()) -> Bool {
    guard let ends else { return true }
    return ends > date && date.timeIntervalSince(started) > -max(ends.timeIntervalSince(started), 3600)
  }

  /// Why, in words people can read.
  public var reasonText: String {
    switch reason {
    case .byHand: String(localized: "Banned by you")
    case .corruptData: String(localized: "Sent data that was wrong")
    case .tookWithoutGiving: String(localized: "Took without giving anything back")
    case .fakeProgress: String(localized: "Lied about what it has")
    }
  }

  private enum CodingKeys: String, CodingKey { case address, reason, started, ends, strikes, context, isShared }

  /// What can't be read keeps its usual value, so that bans saved by other versions still hold.
  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    address = try c.decode(String.self, forKey: .address)
    reason = (try? c.decodeIfPresent(Reason.self, forKey: .reason)) ?? .byHand
    started = (try? c.decodeIfPresent(Date.self, forKey: .started)) ?? Date()
    ends = try? c.decodeIfPresent(Date.self, forKey: .ends)
    strikes = (try? c.decodeIfPresent(Int.self, forKey: .strikes)) ?? 0
    context = try? c.decodeIfPresent(String.self, forKey: .context)
    isShared = (try? c.decodeIfPresent(Bool.self, forKey: .isShared)) ?? false
  }
}

/// How long a ban that comes by itself lasts.
enum BanRules {
  /// The first one; every one after that within `memory` lasts twice as long as the one before, up to the longest.
  static func duration(for reason: AddressBan.Reason, strikes: Int, isShared: Bool) -> TimeInterval {
    let (first, longest): (TimeInterval, TimeInterval) =
      switch reason {
      case .corruptData: (24 * 3600, 30 * 24 * 3600)
      case .tookWithoutGiving, .fakeProgress, .byHand: (6 * 3600, 7 * 24 * 3600)
      }
    let length = min(first * Double(1 << min(max(strikes - 1, 0), 10)), longest)
    // One person on a shared address mustn't keep all the others out for long.
    return isShared ? min(length, sharedLongest) : length
  }

  static let sharedLongest: TimeInterval = 3600
  /// Bans that ended are remembered this long, so that the next one of the same address is longer.
  static let memory: TimeInterval = 30 * 24 * 3600
  /// More than any session needs. When there are more, ended ones go first, then the oldest that came by themselves.
  static let largestCount = 10_000
}

/// Which addresses many people share: the carriers' range, and addresses that connected with several peer IDs within a day,
/// as a carrier's or a university's do. Only kept in memory, for a few thousand addresses.
struct SharedAddresses: Sendable {
  private struct Seen: Sendable {
    var ids: [Int]
    var last: Date
  }

  private var seen: [AddressKey: Seen] = [:]

  static let limit = 4096
  /// Distinct peer IDs from one address that make it shared.
  static let sharedAt = 3
  static let window: TimeInterval = 24 * 3600

  mutating func saw(_ peerID: Data, at key: AddressKey, now: Date = Date()) {
    let id = peerID.hashValue
    if var entry = seen[key], now.timeIntervalSince(entry.last) < Self.window {
      if !entry.ids.contains(id), entry.ids.count < 8 { entry.ids.append(id) }
      entry.last = now
      seen[key] = entry
      return
    }
    if seen.count >= Self.limit { prune(now) }
    seen[key] = Seen(ids: [id], last: now)
  }

  func isShared(_ key: AddressKey, now: Date = Date()) -> Bool {
    if key.isCarrierShared { return true }
    guard let entry = seen[key], now.timeIntervalSince(entry.last) < Self.window else { return false }
    return entry.ids.count >= Self.sharedAt
  }

  /// What's older than a day goes, and if that isn't enough, the half that was seen longest ago.
  private mutating func prune(_ now: Date) {
    seen = seen.filter { now.timeIntervalSince($0.value.last) < Self.window }
    guard seen.count >= Self.limit else { return }
    let kept = seen.sorted { $0.value.last > $1.value.last }.prefix(Self.limit / 2)
    seen = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
  }
}

/// The bans as the library keeps them, under `AddressFilter.bansKey`.
struct SavedBans: Codable, Sendable {
  var version = 1
  var bans: [AddressBan]
}
