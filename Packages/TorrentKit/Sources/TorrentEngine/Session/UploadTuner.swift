import Foundation

/// Finds the upload speed at which uploads start to hurt downloads, and keeps uploads a little below it, when the person
/// turns that on.
///
/// A line that's full in the upload direction makes everything wait in the router, also the acknowledgements that keep
/// downloads going, so downloads slow down. Whether that happens here is tried out: while something downloads and uploads
/// go at a fair speed, uploads are held to `testShare` of their speed for `testLength` seconds. If downloads get clearly
/// faster meanwhile, uploads hurt them at that speed, and from then on they're held to `settleShare` of it, but never below a
/// speed at which a test found no harm. Otherwise everything stays as it was. The tests come every `testEvery` seconds, more
/// often when uTP sees packets wait in the router and while it looks higher again: after `forgetAfter` without harm the
/// limit grows step by step, because the line or what else uses it may have changed.
///
/// It only ever lowers uploads: the session takes the strictest of this, the person's limit and the time plans
/// (TorrentSession+Seeding.swift). It keeps no clock: the session says the time in seconds, and the tests use their own.
struct UploadTuner: Sendable {
  /// One second of the session.
  struct Second: Sendable, Equatable {
    /// Bytes a second that went up and came down.
    var upload: Double
    var download: Double
    /// Some transfer downloads, so slower downloads would be the uploads' fault.
    var isDownloading: Bool
    /// uTP connections wait at their target delay: packets queue in the router. False when nothing measures it.
    var isLineFull = false
    /// The person's own limit, which it never goes above.
    var ceiling: Double?
  }

  static let testLength = 15
  static let testEvery = 180
  static let testEveryWhileLooking = 30
  static let testShare = 0.6
  static let settleShare = 0.8
  /// Downloads at least this much faster during a test, and by at least `minimumGain`, mean that uploads hurt them.
  static let gain = 1.2
  static let minimumGain = 16.0 * 1024
  /// Tests only make sense while this much goes up and down.
  static let minimumUpload = 32.0 * 1024
  static let minimumDownload = 16.0 * 1024
  static let floor = 8.0 * 1024
  static let forgetAfter = 600
  /// While it looks higher again, the limit grows by this every `raiseEvery` seconds, and goes once it's well above what
  /// uploads carry.
  static let raise = 1.1
  static let raiseEvery = 10

  private struct Test: Sendable {
    var started: Int
    var before: Double
    var uploadBefore: Double
    var previous: Double?
    var downloads: [Double] = []
  }

  /// Bytes a second that uploads are held to, or nil while they're free.
  private(set) var limit: Double?
  /// The upload speed that hurt downloads last, and when that was found.
  private(set) var hurtsAt: Double?
  /// The highest upload speed at which a test found no harm, which stays the least it settles at.
  private(set) var safeAt: Double?
  private var foundAt = 0
  private var test: Test?
  private var lastTest = Int.min / 2
  private var lastRaise = 0
  /// The last downloads, one a second, for what a test compares with.
  private var recent: [Double] = []

  init() {}

  var isTesting: Bool { test != nil }
  var status: UploadSpeedStatus {
    UploadSpeedStatus(limit: limit.map { Int($0) }, hurtsAt: hurtsAt.map { Int($0) }, isTesting: isTesting)
  }

  /// Works out the limit for the next second, from what the last one carried. Never above `second.ceiling`.
  mutating func next(_ second: Second, now: Int) -> Double? {
    recent.append(max(second.download, 0))
    if recent.count > Self.testLength { recent.removeFirst(recent.count - Self.testLength) }
    if var test {
      test.downloads.append(max(second.download, 0))
      self.test = test
      if now - test.started >= Self.testLength { finish(test, now: now) }
    } else {
      watch(second, now: now)
    }
    if let ceiling = second.ceiling, let current = limit, current > ceiling { limit = max(ceiling, Self.floor) }
    return limit
  }

  /// Starts again from nothing, such as when the person turns it off and on.
  mutating func reset() { self = UploadTuner() }

  private mutating func watch(_ second: Second, now: Int) {
    if hurtsAt != nil, now - foundAt >= Self.forgetAfter { hurtsAt = nil }
    // Looking higher again: the limit grows until it's no longer needed.
    if hurtsAt == nil, let current = limit, now - lastRaise >= Self.raiseEvery {
      lastRaise = now
      let raised = current * Self.raise + 1024
      limit = raised > max(second.upload, Self.floor) * 2 ? nil : raised
    }
    let isLooking = hurtsAt == nil && limit != nil
    let interval = second.isLineFull || isLooking ? Self.testEveryWhileLooking : Self.testEvery
    guard second.isDownloading, second.upload >= Self.minimumUpload, second.download >= Self.minimumDownload,
      recent.count >= Self.testLength, now - lastTest >= interval
    else { return }
    let before = recent.reduce(0, +) / Double(recent.count)
    test = Test(started: now, before: before, uploadBefore: second.upload, previous: limit)
    limit = max(second.upload * Self.testShare, Self.floor)
  }

  private mutating func finish(_ test: Test, now: Int) {
    self.test = nil
    lastTest = now
    let during = test.downloads.isEmpty ? 0 : test.downloads.reduce(0, +) / Double(test.downloads.count)
    if during >= test.before * Self.gain, during - test.before >= Self.minimumGain {
      // Uploads at that speed slowed downloads down. A lower speed that was safe before stays the least.
      if let safe = safeAt, safe >= test.uploadBefore { safeAt = nil }
      hurtsAt = test.uploadBefore
      foundAt = now
      limit = max(test.uploadBefore * Self.settleShare, safeAt ?? 0, Self.floor)
    } else {
      limit = test.previous
      safeAt = max(safeAt ?? 0, test.uploadBefore)
      // No harm at a speed at least as high as the one remembered: the line has more room now.
      if let known = hurtsAt, test.uploadBefore >= known { hurtsAt = nil }
    }
    lastRaise = now
  }
}
