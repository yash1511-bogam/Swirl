import Foundation

/// What stopped a transfer to the cloud, sorted by what the person can do about it, and whether trying again later can help
/// by itself.
public enum CloudProblem: String, Codable, Sendable {
  /// The network or the service is away for a while. It goes on by itself.
  case waiting
  /// The credentials weren't accepted: they expired, or were deleted or changed. Editing the connection lets it go on.
  case signIn
  /// There's no room left in the storage.
  case storageFull
  /// The credentials may look, but not save there.
  case permission
  /// Anything else, which trying again won't change by itself.
  case other

  public init(_ error: any Error) {
    guard let error = error as? CloudError else {
      self = .other
      return
    }
    switch error {
    case .invalidCredentials, .masterKey: self = .signIn
    case .storageFull: self = .storageFull
    case .accessDenied, .readOnly: self = .permission
    default: self = error.isTemporary ? .waiting : .other
    }
  }

  /// Whether trying again a little later may work without anyone doing anything.
  public var passesByItself: Bool { self == .waiting }
  /// Whether it's the connection's credentials that have to change.
  public var needsConnectionChange: Bool { self == .signIn || self == .permission }
}

/// When to try again after a service or the network was away: a little later each time, for up to two days.
public enum CloudRetry {
  /// How long a service may be away before Swirl stops trying by itself.
  public static let patience: TimeInterval = 48 * 3600
  /// The longest break between two tries.
  public static let longest: TimeInterval = 1_800

  /// The break before trying for the `attempt`th time again, counted from one: 15 seconds, then twice as long each time, up
  /// to half an hour.
  public static func delay(after attempt: Int) -> TimeInterval {
    min(Double(15 << min(max(attempt, 1) - 1, 8)), longest)
  }

  /// Whether it's still worth trying again by itself, for a problem that began at `since`.
  public static func isWorthWaiting(since: Date, now: Date = .now, attempt: Int) -> Bool {
    now.timeIntervalSince(since) + delay(after: attempt) <= patience
  }
}
