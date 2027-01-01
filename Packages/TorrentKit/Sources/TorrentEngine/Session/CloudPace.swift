import Foundation

/// How fast a transfer to the cloud downloads while its upload is slower. Below `target` of what may wait it
/// downloads as fast as the swarm sends. Above it, the download slows down smoothly towards the upload's measured speed,
/// and reaches it as what waits gets close to full, so that peers keep getting requests all along, instead of none at all
/// and then many at once. It's worked out once a second from what was measured, and knows nothing else, so that tests
/// can drive it with simulated time and rates.
struct UploadPace: Sendable, Hashable {
  /// The share of what may wait up to which the download isn't held back.
  static let target = 0.9
  /// The least it asks for while anything may still wait, so that the swarm never stops hearing from it.
  static let least = 16 * 1024
  /// How much of each new measurement goes into the smoothed upload speed.
  static let smoothing = 0.3

  /// The upload's speed, smoothed over a few seconds, in bytes per second.
  private(set) var upload: Double = 0
  /// What the download was held to last, or nil.
  private(set) var rate: Int?

  /// The pace for the next second.
  /// - Parameters:
  ///   - waiting: Bytes that arrived or are on their way and haven't gone to the destination yet.
  ///   - capacity: What may wait at most: the window in memory and the buffer on this device together.
  ///   - uploaded: Bytes per second that reached the destination in the last second.
  ///   - downloaded: Bytes per second the download got in the last second.
  /// - Returns: Bytes per second the download may go at, or nil for as fast as it can.
  mutating func next(waiting: Int64, capacity: Int64, uploaded: Double, downloaded: Double) -> Int? {
    upload = upload == 0 ? max(uploaded, 0) : upload * (1 - Self.smoothing) + max(uploaded, 0) * Self.smoothing
    guard capacity > 0 else { return hold(nil) }
    let level = Double(max(waiting, 0)) / Double(capacity)
    guard level > Self.target else { return hold(nil) }
    // How much of the band above the target is still free: 1 at the target, 0 when full.
    let room = min(max((1 - level) / (1 - Self.target), 0), 1)
    // From what the download gets now down to what the upload takes, as the band fills up. Once it's full, a little less
    // than the upload, so that it empties again.
    let from = max(downloaded, upload)
    let pace = room > 0 ? upload + (from - upload) * room : upload * 0.5
    return hold(max(Int(pace), Self.least))
  }

  private mutating func hold(_ value: Int?) -> Int? {
    rate = value
    return value
  }
}

/// When a transfer whose destination failed is tried again: soon at first, then with growing breaks of up to an
/// hour, for as long as it takes, so that a service that's down for a day or more loses nothing and isn't asked
/// needlessly often. Problems that wait for someone are tried again every half hour, in case they were solved elsewhere,
/// and at once when the connection changes. A file the service forgot starts again at once, a few times in a row, and
/// then like any other problem that passes.
struct DestinationRetry: Sendable, Hashable {
  static let first: Double = 5
  static let longest: Double = 3600
  static let forPerson: Double = 1800
  /// How often in a row a file may start again at once.
  static let quickRestarts = 3

  /// How many times in a row it failed.
  private(set) var failures = 0
  private(set) var problem: DestinationProblem?
  /// When the trouble began, which is kept until it gets on again.
  private(set) var since: Date?
  /// When it's tried next.
  private(set) var next: Date?

  /// Notes a failure.
  /// - Parameter jitter: 0..<1, so that many transfers to the same service don't all knock at once.
  /// - Returns: How long to wait before the next try, or nil if trying again is no use.
  mutating func failed(_ problem: DestinationProblem, now: Date, jitter: Double) -> Double? {
    failures += 1
    if since == nil { since = now }
    self.problem = problem
    let delay: Double?
    switch problem {
    case .permanent: delay = nil
    case .lost where failures <= Self.quickRestarts: delay = 1
    case .lost, .temporary:
      let base = min(Self.first * pow(2, Double(min(failures - 1, 30))), Self.longest)
      delay = base * (0.9 + 0.2 * min(max(jitter, 0), 1))
    case .signIn, .full, .rights: delay = Self.forPerson
    }
    next = delay.map { now.addingTimeInterval($0) }
    return delay
  }

  /// It got on again.
  mutating func succeeded() { self = DestinationRetry() }

  /// It's tried again now, without waiting for its time.
  mutating func tryingNow() { next = nil }
}
