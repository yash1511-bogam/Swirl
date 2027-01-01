import Foundation

/// When a feed is looked at, politely: not more often than it asks (up to a point), with longer and longer breaks after
/// errors, never before a server said it may be asked again, and only asking whether anything changed.
public enum FeedSchedule {
  /// Nobody may ask more often than this.
  public static let shortest: TimeInterval = 5 * 60
  public static let usual: TimeInterval = 30 * 60
  public static let longest: TimeInterval = 24 * 3_600
  /// What's respected of a feed's own wish at most: some say a day and change every few minutes.
  public static let longestAsked: TimeInterval = 6 * 3_600

  /// The break between two looks: the person's own for the feed or the usual one, but not shorter than the feed asks.
  public static func interval(own: TimeInterval?, asked: TimeInterval?) -> TimeInterval {
    let chosen = min(max(own ?? usual, shortest), longest)
    let polite = min(max(asked ?? 0, 0), longestAsked)
    return min(max(chosen, polite), longest)
  }

  /// The break after `failures` errors in a row: twice as long after each, up to a day.
  public static func pause(after failures: Int, interval: TimeInterval) -> TimeInterval {
    guard failures > 0 else { return interval }
    let factor = pow(2, Double(min(failures - 1, 12)))
    return min(max(interval * factor, shortest), longest)
  }

  /// When to look next after a look at `attempt`.
  public static func next(
    after attempt: Date, interval: TimeInterval, failures: Int, retryAfter: Date? = nil, skipHours: Set<Int> = [], skipDays: Set<Int> = []
  ) -> Date {
    var date = attempt.addingTimeInterval(pause(after: failures, interval: interval))
    if let retryAfter, retryAfter > date { date = min(retryAfter, attempt.addingTimeInterval(longest)) }
    return skipping(date, hours: skipHours, days: skipDays)
  }

  /// The first full hour that the feed doesn't say to skip (`<skipHours>` and `<skipDays>`, in UTC).
  static func skipping(_ date: Date, hours: Set<Int>, days: Set<Int>) -> Date {
    guard !hours.isEmpty || !days.isEmpty, hours.count < 24, days.count < 7 else { return date }
    var candidate = date
    for _ in 0..<(24 * 8) {
      let (hour, weekday) = utc(candidate)
      if !hours.contains(hour), !days.contains(weekday) { return candidate }
      candidate = Date(timeIntervalSince1970: (floor(candidate.timeIntervalSince1970 / 3_600) + 1) * 3_600)
    }
    return date
  }

  /// The hour, and the weekday with 1 for Sunday.
  static func utc(_ date: Date) -> (hour: Int, weekday: Int) {
    let seconds = Int(floor(date.timeIntervalSince1970))
    let days = Int(floor(Double(seconds) / 86_400))
    let hour = ((seconds % 86_400) + 86_400) % 86_400 / 3_600
    // 1 January 1970 was a Thursday.
    let weekday = ((days + 4) % 7 + 7) % 7 + 1
    return (hour, weekday)
  }
}

/// What a feed's server answered, as far as being polite is concerned.
public struct FeedAnswer: Sendable, Hashable {
  public enum Kind: Sendable, Hashable {
    /// Something to read.
    case content
    /// Nothing changed since the last look (304).
    case notModified
    case failed(FeedFailure)
  }

  public var kind: Kind
  /// What to send next time, so that the server can say "nothing changed".
  public var validators: FeedValidators
  /// How long the answer is fresh for, from `Cache-Control: max-age`.
  public var maxAge: TimeInterval?
  /// Not before then, from `Retry-After`.
  public var retryAfter: Date?

  /// - Parameter headers: The response's header fields, in any case.
  public init(status: Int, headers: [String: String], now: Date = Date()) {
    var fields: [String: String] = [:]
    for (name, value) in headers.prefix(200) { fields[name.lowercased()] = value }
    validators = FeedValidators(etag: fields["etag"], lastModified: fields["last-modified"])
    maxAge = fields["cache-control"].flatMap(Self.maxAge)
    retryAfter = fields["retry-after"].flatMap { Self.retryAfter($0, now: now) }
    switch status {
    case 200..<300: kind = .content
    case 304: kind = .notModified
    case 401, 403: kind = .failed(.needsLogin(status))
    case 404, 410: kind = .failed(.notFound(status))
    case 429, 503: kind = .failed(.busy)
    default: kind = .failed(.server(status))
    }
  }

  static func maxAge(_ text: String) -> TimeInterval? {
    for part in text.lowercased().split(separator: ",") {
      let pair = part.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
      guard pair.count == 2, pair[0] == "max-age", let seconds = Double(pair[1].trimmingCharacters(in: CharacterSet(charactersIn: "\" "))),
        seconds.isFinite, seconds > 0
      else { continue }
      return min(seconds, FeedSchedule.longest)
    }
    return nil
  }

  /// Seconds, or a date. A server can't make Swirl wait longer than a day.
  static func retryAfter(_ text: String, now: Date) -> Date? {
    let trimmed = text.trimmingCharacters(in: .whitespaces)
    if let seconds = Double(trimmed), seconds.isFinite, seconds >= 0 { return now.addingTimeInterval(min(seconds, FeedSchedule.longest)) }
    guard let date = FeedDate.parse(trimmed) else { return nil }
    return min(date, now.addingTimeInterval(FeedSchedule.longest))
  }
}

/// `ETag` and `Last-Modified` from the last answer, which make the next request ask only for changes.
public struct FeedValidators: Sendable, Hashable, Codable {
  public var etag: String?
  public var lastModified: String?

  public init(etag: String? = nil, lastModified: String? = nil) {
    self.etag = etag.flatMap(Self.clean)
    self.lastModified = lastModified.flatMap(Self.clean)
  }

  public var isEmpty: Bool { etag == nil && lastModified == nil }

  public var requestHeaders: [String: String] {
    var headers: [String: String] = [:]
    if let etag { headers["If-None-Match"] = etag }
    if let lastModified { headers["If-Modified-Since"] = lastModified }
    return headers
  }

  /// Whatever a server sent is only sent back if it can't change the request: printable, one line, not too long.
  static func clean(_ value: String) -> String? {
    let trimmed = value.trimmingCharacters(in: .whitespaces)
    guard !trimmed.isEmpty, trimmed.utf8.count <= 512, trimmed.unicodeScalars.allSatisfy({ (0x20...0x7E).contains($0.value) }) else { return nil }
    return trimmed
  }
}

/// Why a feed couldn't be read, or what a rule chose couldn't be added.
public enum FeedFailure: Error, Sendable, Hashable, LocalizedError {
  case needsLogin(Int)
  case notFound(Int)
  case busy
  case server(Int)
  /// A login would go over plain HTTP to a server on the internet.
  case loginNeedsHTTPS
  /// The saved logins couldn't be opened, such as on another device.
  case loginLocked
  /// The server said when it may be asked again, and that's not yet.
  case asksToWait
  case notWebAddress
  case tooManyFeeds
  /// What an item leads to is a web page.
  case notATorrent
  case nothingToDownload

  public var errorDescription: String? {
    switch self {
    case .needsLogin: String(localized: "The site wants a login for this feed, or the one Swirl has for it isn’t right.")
    case .notFound(let status): String(localized: "The site says this feed isn’t there (error \(status)).")
    case .busy: String(localized: "The site is busy and asked Swirl to come back later.")
    case .server(let status): String(localized: "The site answered with error \(status).")
    case .loginNeedsHTTPS: String(localized: "Swirl only sends a feed’s login over HTTPS, or to a server in your own network.")
    case .loginLocked: String(localized: "The login for this feed couldn’t be unlocked. Enter it again.")
    case .asksToWait: String(localized: "The site asked Swirl to wait before the feed is looked at again.")
    case .notWebAddress: String(localized: "Feeds have addresses that begin with https:// or http://.")
    case .tooManyFeeds: String(localized: "Swirl can follow up to 1,000 feeds.")
    case .notATorrent: String(localized: "It leads to a web page, not to a torrent.")
    case .nothingToDownload: String(localized: "The feed gives nothing that can be downloaded.")
    }
  }
}
