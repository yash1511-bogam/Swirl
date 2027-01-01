import Foundation
import Synchronization

/// Seeding from the cloud: whether transfers whose files went to the cloud go on sharing them from there once they
/// arrived, and how much may be read from each account in a calendar month. Off unless the person turns it on, because
/// services may charge for reading, and everything that others get then goes through this device's connection twice. The
/// apps keep it as JSON with a version (`AppSettings.cloudSeeding`) and hand it to the engine as
/// `SessionConfiguration.cloudSeeding`. Sharing the checked pieces that wait on this device on their way needs no setting:
/// transfers on this device share what they have too.
public struct CloudSeedingSettings: Sendable, Codable, Hashable {
  /// The version this one writes. Older ones are read as well; what a newer one adds is left out.
  public static let currentVersion = 1

  public var version = CloudSeedingSettings.currentVersion
  /// Transfers to the cloud don't end once everything arrived, but seed from there until their seeding goals are reached.
  public var isOn = false
  /// The most that's read from one account in a calendar month, in bytes, for seeding and for playing from there. 0 for no
  /// limit.
  public var monthlyLimit: Int64 = CloudSeedingSettings.standardLimit

  public static let standardLimit: Int64 = 20_000_000_000
  /// The limits people can choose from, next to none.
  public static let monthlyLimits: [Int64] = [1, 5, 10, 20, 50, 100, 200, 500, 1000].map { Int64($0) * 1_000_000_000 }

  public init(isOn: Bool = false, monthlyLimit: Int64 = CloudSeedingSettings.standardLimit) {
    self.isOn = isOn
    self.monthlyLimit = monthlyLimit
  }

  /// What a later version wrote and this one doesn't know is left at its standard, so the rest can still be read.
  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    version = (try? c.decodeIfPresent(Int.self, forKey: .version)) ?? 1
    isOn = (try? c.decodeIfPresent(Bool.self, forKey: .isOn)) ?? false
    monthlyLimit = (try? c.decodeIfPresent(Int64.self, forKey: .monthlyLimit)) ?? Self.standardLimit
  }

  private enum CodingKeys: String, CodingKey { case version, isOn, monthlyLimit }

  /// The limit, or nil for none.
  public var limit: Int64? { monthlyLimit > 0 ? monthlyLimit : nil }

  /// Within the limits that make sense, whatever another device or an older version saved.
  public var tidied: CloudSeedingSettings {
    var copy = self
    copy.monthlyLimit = min(max(monthlyLimit, 0), 1 << 50)
    return copy
  }
}

/// A transfer to the cloud's sharing, for its card and its details. `TorrentSnapshot.cloudSeeding` is nil for
/// transfers on this device.
public struct CloudSeedingStatus: Sendable, Hashable, Codable {
  /// It seeds from the cloud once its files arrived: the setting is on, and its place can be read.
  public var isOn: Bool
  /// Whether its place can be read at all. Several places are read from the first one that can.
  public var canRead: Bool
  /// Pieces that peers are offered now, of how many the torrent has.
  public var offered: Int
  public var pieces: Int
  /// Of those, the checked ones that wait on this device on their way to the cloud.
  public var fromDevice: Int
  /// What was read from its account this month, and the limit for that, if there is one.
  public var readThisMonth: Int64
  public var monthlyLimit: Int64?
  /// Files that changed or were removed there since they arrived. Their pieces aren't offered.
  public var changedFiles: Int
  /// Why it offers less than it could, in the words people see, if it does.
  public var notice: String?

  public init(
    isOn: Bool, canRead: Bool, offered: Int = 0, pieces: Int = 0, fromDevice: Int = 0, readThisMonth: Int64 = 0, monthlyLimit: Int64? = nil,
    changedFiles: Int = 0, notice: String? = nil
  ) {
    self.isOn = isOn
    self.canRead = canRead
    self.offered = offered
    self.pieces = pieces
    self.fromDevice = fromDevice
    self.readThisMonth = readThisMonth
    self.monthlyLimit = monthlyLimit
    self.changedFiles = changedFiles
    self.notice = notice
  }

  /// How much of the month's limit is used, from 0, if there is one.
  public var monthUsed: Double? { monthlyLimit.map { $0 > 0 ? min(Double(readThisMonth) / Double($0), 1) : 1 } }
}

/// What seeding from the cloud would read, for the settings page, before it's turned on.
public struct CloudSeedingEstimate: Sendable, Hashable, Codable {
  /// Transfers whose files are in the cloud or on their way there, and how large their files are together.
  public var transfers: Int
  public var size: Int64
  /// About what reaching their seeding goals reads from the services, what they gave back already not counted. One
  /// without a goal counts as one that gives back as much as it has.
  public var reading: Int64
  /// The most that the upload limit lets through in thirty days, if there is one.
  public var monthAtUploadLimit: Int64?

  public init(transfers: Int = 0, size: Int64 = 0, reading: Int64 = 0, monthAtUploadLimit: Int64? = nil) {
    self.transfers = transfers
    self.size = size
    self.reading = reading
    self.monthAtUploadLimit = monthAtUploadLimit
  }
}

/// What was read from each account in the cloud this month, for the monthly limit. It's kept in the library, so that
/// a restart doesn't start the month again, and written a few seconds after reading, once for a run of reads.
final class CloudReadLedger: Sendable {
  struct Month: Codable, Sendable, Hashable {
    /// The year and month, such as "2025-06", in the device's calendar.
    var month: String
    var bytes: Int64
  }

  private struct State {
    var accounts: [String: Month] = [:]
    var save: (@Sendable (Data) async -> Void)?
    var isSaving = false
  }

  /// Its key in the library.
  static let key = "cloudReads"
  /// No more accounts than this are kept, whatever is read back.
  static let mostAccounts = 512
  private let state = Mutex(State())

  static func month(of date: Date, calendar: Calendar = .current) -> String {
    let parts = calendar.dateComponents([.year, .month], from: date)
    return String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0)
  }

  /// When the month after this one starts.
  static func nextMonth(after date: Date, calendar: Calendar = .current) -> Date {
    calendar.dateInterval(of: .month, for: date)?.end ?? date.addingTimeInterval(31 * 86400)
  }

  /// What was read from an account this month.
  func used(by account: String, now: Date = Date()) -> Int64 {
    let month = Self.month(of: now)
    return state.withLock { $0.accounts[account].flatMap { $0.month == month ? $0.bytes : nil } ?? 0 }
  }

  /// Whether `bytes` more may be read from an account now.
  func allows(_ bytes: Int64, by account: String, limit: Int64?, now: Date = Date()) -> Bool {
    guard let limit else { return true }
    return used(by: account, now: now) + max(bytes, 0) <= limit
  }

  /// Counts what was read, and writes it down soon.
  func count(_ bytes: Int64, for account: String, now: Date = Date()) {
    guard bytes > 0 else { return }
    let month = Self.month(of: now)
    let save = state.withLock { s -> (@Sendable (Data) async -> Void)? in
      var entry = s.accounts[account] ?? Month(month: month, bytes: 0)
      if entry.month != month { entry = Month(month: month, bytes: 0) }
      entry.bytes += bytes
      if s.accounts[account] == nil, s.accounts.count >= Self.mostAccounts { Self.dropOldest(&s.accounts) }
      s.accounts[account] = entry
      guard !s.isSaving, let save = s.save else { return nil }
      s.isSaving = true
      return save
    }
    guard let save else { return }
    Task {
      try? await Task.sleep(for: .seconds(5))
      await self.write(save)
    }
  }

  /// Writes what was counted now, such as when the session ends.
  func flush() async {
    guard let save = state.withLock({ $0.save }) else { return }
    await write(save)
  }

  private func write(_ save: @Sendable (Data) async -> Void) async {
    let data = state.withLock { s -> Data? in
      s.isSaving = false
      return try? JSONEncoder().encode(s.accounts)
    }
    if let data { await save(data) }
  }

  /// Takes up what was written before, and writes with `save` from now on. What's counted already is added to it.
  func load(_ data: Data?, save: @escaping @Sendable (Data) async -> Void) {
    let saved = data.flatMap { try? JSONDecoder().decode([String: Month].self, from: $0) } ?? [:]
    state.withLock { s in
      for (account, entry) in saved.prefix(Self.mostAccounts) where entry.bytes >= 0 && entry.month.utf8.count <= 16 && account.utf8.count <= 512 {
        if let now = s.accounts[account], now.month == entry.month {
          s.accounts[account] = Month(month: entry.month, bytes: now.bytes + entry.bytes)
        } else if s.accounts[account] == nil {
          s.accounts[account] = entry
        }
      }
      s.save = save
    }
  }

  private static func dropOldest(_ accounts: inout [String: Month]) {
    if let oldest = accounts.min(by: { $0.value.month < $1.value.month })?.key { accounts[oldest] = nil }
  }
}

/// What a transfer to the cloud keeps between starts for sharing, in its `ResumeState`.
struct CloudSeedState: Codable, Sendable, Equatable {
  /// What its arrived files looked like the first time they were looked at there, by file, to notice changes.
  var seen: [Int: DestinationFile]?
  /// Files that changed there or are gone, by file: true for gone. Their pieces aren't offered until they're checked again.
  var changed: [Int: Bool]?
  /// It was added to a place that may have its files already: they're looked for and checked before anything is sent.
  var looksFirst: Bool?

  var isEmpty: Bool { (seen ?? [:]).isEmpty && (changed ?? [:]).isEmpty && looksFirst != true }
}
