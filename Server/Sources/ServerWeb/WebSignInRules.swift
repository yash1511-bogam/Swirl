#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation

/// Invitations for browsers (Docs/REMOTE.md, "Signing in"): a link with a secret and an eight-digit code, which work once and
/// for five minutes, with the rights the person chose. One is open on the server at a time, as for pairing, so that a typed code
/// can only be one person's, and three wrong typed codes end it. One that's taken becomes a setup: a token for the next ten
/// minutes, with which the browser makes its passkey or its password, once.
public struct WebInvitations: Sendable {
  public static let lifetime: TimeInterval = 300
  public static let setupTime: TimeInterval = 600
  public static let codeTries = 3
  /// Setups that wait at the same time; more push out the oldest.
  static let maximumSetups = 16

  public struct Invitation: Sendable, Equatable {
    /// Whose it is, by their place in the settings file.
    public let person: Int
    /// What the browser may do: look, add, control or manage.
    public let rights: String
    /// 16 random bytes in base64url, for the link's fragment.
    public let secret: String
    /// Eight digits.
    public let code: String
    public let expires: Date
    /// The sign-in's name that whoever invited suggested, if any.
    public let name: String?
    var wrongCodes = 0
  }

  /// What a taken invitation is for the next ten minutes.
  public struct Setup: Sendable, Equatable {
    public let person: Int
    public let rights: String
    /// The web device it makes, whose id is also its passkey's user handle.
    public let device: UUID
    /// What the browser said it is, such as "Firefox on Linux".
    public let deviceName: String
    /// The authenticator's secret, for a password with a code.
    public let totp: Data
    public let expires: Date
    /// The sign-in's name the invitation suggested.
    public let name: String?
    /// The challenge for its passkey while one is out, with the Host it was asked at and when it ends.
    public var challenge: Data?
    public var challengeHost: String?
    public var challengeExpires: Date?
  }

  public enum Taking: Sendable, Equatable {
    case taken(token: String, Setup)
    /// No invitation is open, or it ended.
    case expired
    /// Not its secret or code.
    case wrong
  }

  public private(set) var open: Invitation?
  private var setups: [Data: Setup] = [:]

  public init() {}

  /// Opens a new invitation, which ends the one before.
  public mutating func make(person: Int, rights: String, name: String? = nil, now: Date) -> Invitation {
    let invitation = Invitation(
      person: person, rights: rights, secret: Base64URL.encode(WebRandom.bytes(16)), code: WebRandom.digits(8),
      expires: now.addingTimeInterval(Self.lifetime), name: name)
    open = invitation
    return invitation
  }

  /// Takes the open invitation with the link's secret or a typed code, once. A wrong code counts against it, and the third
  /// ends it; a wrong secret is a guess at 128 bits, which only the waits of its address slow down.
  public mutating func take(secret: String?, code: String?, deviceName: String, now: Date) -> Taking {
    sweep(now: now)
    guard var invitation = open else { return .expired }
    let matches: Bool
    if let secret {
      matches = WebRandom.isEqual(Array(secret.utf8), Array(invitation.secret.utf8))
    } else if let code, let digits = Self.digits(code) {
      matches = WebRandom.isEqual(Array(digits.utf8), Array(invitation.code.utf8))
    } else {
      matches = false
    }
    guard matches else {
      if secret == nil {
        invitation.wrongCodes += 1
        open = invitation.wrongCodes >= Self.codeTries ? nil : invitation
      }
      return .wrong
    }
    open = nil
    let token = Base64URL.encode(WebRandom.bytes(32))
    let setup = Setup(
      person: invitation.person, rights: invitation.rights, device: UUID(), deviceName: deviceName, totp: TOTP.secret(),
      expires: now.addingTimeInterval(Self.setupTime), name: invitation.name)
    if setups.count >= Self.maximumSetups, let oldest = setups.min(by: { $0.value.expires < $1.value.expires }) { setups[oldest.key] = nil }
    setups[Self.key(token)] = setup
    return .taken(token: token, setup)
  }

  /// The setup of a token while it lasts.
  public func setup(_ token: String, now: Date) -> Setup? {
    guard token.utf8.count <= 64, let setup = setups[Self.key(token)], setup.expires > now else { return nil }
    return setup
  }

  public mutating func update(_ token: String, _ setup: Setup) {
    let key = Self.key(token)
    guard setups[key] != nil else { return }
    setups[key] = setup
  }

  /// Ends a setup, once its passkey or password is made, and gives it back if it was still there.
  public mutating func finish(_ token: String) -> Setup? { setups.removeValue(forKey: Self.key(token)) }

  /// Ends what's old.
  public mutating func sweep(now: Date) {
    if let open, open.expires <= now { self.open = nil }
    setups = setups.filter { $0.value.expires > now }
  }

  static func key(_ token: String) -> Data { Data(SHA256.hash(data: Data(token.utf8))) }

  /// The code as it was typed: spaces and dashes are left out, and digits of any script count.
  public static func digits(_ typed: String) -> String? {
    guard typed.utf8.count <= 64 else { return nil }
    var digits = ""
    for character in typed {
      if character.isWhitespace || character == "-" || character == "–" || character == "." { continue }
      guard character.isNumber, let value = character.wholeNumberValue, (0...9).contains(value) else { return nil }
      digits += String(value)
      if digits.count > 8 { return nil }
    }
    return digits.count == 8 ? digits : nil
  }
}

/// The challenges of passkey sign-ins (Docs/REMOTE.md, "Passkeys"): 32 random bytes each, which work once and for two minutes.
/// Only the newest ones are kept, so that asking for many costs the server nothing.
public struct WebChallenges: Sendable {
  public static let lifetime: TimeInterval = 120
  static let limit = 1_024

  private var open: [Data: Date] = [:]

  public init() {}

  public var count: Int { open.count }

  public mutating func make(now: Date) -> Data {
    sweep(now: now)
    if open.count >= Self.limit, let oldest = open.min(by: { $0.value < $1.value }) { open[oldest.key] = nil }
    let challenge = WebRandom.bytes(32)
    open[challenge] = now.addingTimeInterval(Self.lifetime)
    return challenge
  }

  /// Whether a challenge was given out and still works. Either way, it's gone afterwards.
  public mutating func take(_ challenge: Data, now: Date) -> Bool {
    guard challenge.count == 32, let expires = open.removeValue(forKey: challenge) else { return false }
    return expires > now
  }

  public mutating func sweep(now: Date) { open = open.filter { $0.value > now } }
}

/// Waits that grow after every failed try (Docs/REMOTE.md, "Signing in"): 1, 2, 4 … seconds, at most 15 minutes, for an
/// address and for a name alike, as `RemoteLimits` has them for remote control. An hour without failures forgets them.
public struct WebWaits: Sendable {
  public static let longest: TimeInterval = 900
  public static let forgetAfter: TimeInterval = 3_600
  static let capacity = 4_096

  private struct Entry: Sendable {
    var failures: Int
    var until: Date
    var last: Date
  }

  private var entries: [String: Entry] = [:]

  public init() {}

  /// The seconds that are left to wait, or nil when a try is allowed now.
  public func waiting(_ key: String, now: Date) -> TimeInterval? {
    guard let entry = entries[key], entry.until > now else { return nil }
    return entry.until.timeIntervalSince(now)
  }

  /// What `Retry-After` says for the longest wait of these keys: whole seconds, at least one, or nil when none waits.
  public func retryAfter(_ keys: [String], now: Date) -> Int? {
    let longest = keys.compactMap { waiting($0, now: now) }.max()
    return longest.map { max(Int($0.rounded(.up)), 1) }
  }

  public mutating func failed(_ key: String, now: Date) {
    var entry = entries[key] ?? Entry(failures: 0, until: now, last: now)
    if now.timeIntervalSince(entry.last) > Self.forgetAfter { entry.failures = 0 }
    entry.failures += 1
    entry.last = now
    entry.until = now.addingTimeInterval(min(Double(1 << min(entry.failures - 1, 12)), Self.longest))
    entries[key] = entry
    if entries.count > Self.capacity { prune(now) }
  }

  public mutating func succeeded(_ key: String) { entries[key] = nil }

  private mutating func prune(_ now: Date) {
    entries = entries.filter { now.timeIntervalSince($0.value.last) < Self.forgetAfter }
    // Someone with very many addresses still can't make the list grow without end.
    if entries.count > Self.capacity {
      let newest = entries.sorted { $0.value.last > $1.value.last }.prefix(Self.capacity / 2)
      entries = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
    }
  }
}

/// The names that people type to sign in with a password, which are unique on the server, whatever their case.
public enum WebNames {
  public static let limit = 64

  /// The form names are compared in. Swift compares text by its meaning, so the ways of writing "é" are the same name too.
  public static func key(_ name: String) -> String { name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

  /// 1 to 64 characters, without control characters, and not only spaces.
  public static func isValid(_ name: String) -> Bool {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.count <= limit, trimmed.utf8.count <= 4 * limit else { return false }
    return !trimmed.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) }
  }

  /// The person's name if no sign-in has it yet, or else with the first number after it that's free: "anna", "anna-2", ….
  public static func suggestion(for person: String, taken: Set<String>) -> String {
    let base = String(person.trimmingCharacters(in: .whitespacesAndNewlines).prefix(limit - 4))
    let start = isValid(base) ? base : "web"
    if !taken.contains(key(start)) { return start }
    for number in 2..<10_000 where !taken.contains(key("\(start)-\(number)")) { return "\(start)-\(number)" }
    return start + "-" + Base64URL.encode(WebRandom.bytes(4))
  }
}

/// What a password for the web page has to be: at least 10 characters, as the page says, and not more than a sign-in can take.
public enum WebPasswords {
  public static let minimum = 10
  public static let maximumBytes = 1_024

  public static func isAcceptable(_ password: String) -> Bool { password.count >= minimum && password.utf8.count <= maximumBytes }
}

/// Random bytes and digits for secrets, and comparing them without saying where they differ.
public enum WebRandom {
  public static func bytes(_ count: Int) -> Data {
    var generator = SystemRandomNumberGenerator()
    return Data((0..<max(count, 0)).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
  }

  /// `count` decimal digits, every one as likely.
  public static func digits(_ count: Int) -> String {
    var generator = SystemRandomNumberGenerator()
    return String((0..<max(count, 0)).map { _ in Character(String(Int.random(in: 0...9, using: &generator))) })
  }

  public static func isEqual(_ first: [UInt8], _ second: [UInt8]) -> Bool {
    guard first.count == second.count else { return false }
    var difference: UInt8 = 0
    for index in first.indices { difference |= first[index] ^ second[index] }
    return difference == 0
  }
}
