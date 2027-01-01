import Foundation

/// The addresses that play a file on another device: each has a secret of its own, 256 random bits, and only works for a
/// while. The secret stands for the engine's own address of the file, which only works on the server itself.
public struct PlayLinks: Sendable {
  public struct Link: Sendable, Equatable {
    /// Whose engine has the file, by their place in the settings file.
    public var user: Int
    /// The engine's address on the server, such as `http://127.0.0.1:41234/…`.
    public var target: String
    public var made: Double
    public var used: Double
  }

  /// Unused for six hours, or older than a day, a link is gone.
  public static let idle: Double = 6 * 3600
  public static let longest: Double = 24 * 3600
  public static let perUser = 256

  private var links: [String: Link] = [:]

  public init() {}

  public var count: Int { links.count }

  /// A new secret for the engine's address. The same address keeps its secret while it's in use.
  public mutating func make(user: Int, target: String, now: Double) -> String {
    sweep(now: now)
    if let existing = links.first(where: { $0.value.user == user && $0.value.target == target }) {
      links[existing.key]?.used = now
      return existing.key
    }
    let own = links.filter { $0.value.user == user }
    if own.count >= Self.perUser, let oldest = own.min(by: { $0.value.used < $1.value.used }) { links[oldest.key] = nil }
    let secret = Self.secret()
    links[secret] = Link(user: user, target: target, made: now, used: now)
    return secret
  }

  /// The link of a secret, if it still works.
  public mutating func open(_ secret: String, now: Double) -> Link? {
    guard secret.utf8.count == 43, var link = links[secret] else { return nil }
    guard now - link.used < Self.idle, now - link.made < Self.longest else {
      links[secret] = nil
      return nil
    }
    link.used = now
    links[secret] = link
    return link
  }

  public mutating func sweep(now: Double) {
    links = links.filter { now - $0.value.used < Self.idle && now - $0.value.made < Self.longest }
  }

  /// When a person's engine starts again, its addresses are new.
  public mutating func forget(user: Int) { links = links.filter { $0.value.user != user } }

  /// 32 random bytes in base64url, without padding: 43 characters.
  static func secret() -> String {
    var generator = SystemRandomNumberGenerator()
    let bytes = (0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
    return Data(bytes).base64EncodedString().replacing("+", with: "-").replacing("/", with: "_").replacing("=", with: "")
  }
}

/// Addresses that keep guessing secrets wait: 20 wrong ones in a minute, and they're refused for five minutes.
public struct GuessLimit: Sendable {
  struct Record: Sendable {
    var wrong: [Double] = []
    var blockedUntil: Double = 0
  }

  static let window: Double = 60
  static let allowed = 20
  static let pause: Double = 300
  static let tracked = 4096

  private var records: [String: Record] = [:]
  public private(set) var total = 0

  public init() {}

  public func isBlocked(_ address: String, now: Double) -> Bool { (records[address]?.blockedUntil ?? 0) > now }

  public mutating func wrong(_ address: String, now: Double) {
    total += 1
    if records[address] == nil, records.count >= Self.tracked {
      // The quietest ones go first.
      let cutoff = now - Self.window
      records = records.filter { $0.value.blockedUntil > now || ($0.value.wrong.last ?? 0) > cutoff }
      if records.count >= Self.tracked { records.removeAll() }
    }
    var record = records[address] ?? Record()
    record.wrong = record.wrong.filter { now - $0 < Self.window } + [now]
    if record.wrong.count >= Self.allowed {
      record.blockedUntil = now + Self.pause
      record.wrong.removeAll()
    }
    records[address] = record
  }
}
