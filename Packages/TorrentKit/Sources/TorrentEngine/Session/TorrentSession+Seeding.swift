import Foundation

/// What the session keeps for the upload speed that Swirl finds by itself.
struct SessionUploadTuning: Sendable {
  var tuner = UploadTuner()
  let started = ContinuousClock.now
  /// The second it last learned from, so that a refresh in between doesn't count twice.
  var lastSecond: Int?
  var wasOn = false
}

/// Seeding for the whole session: super seeding switched on or off for transfers, and the upload speed that Swirl
/// finds by itself.
///
/// The automatic upload speed learns once a second from what the session carried (`UploadTuner`), with uTP's delays as a
/// hint that packets wait in the router. What it found counts as one more upload limit in `plannedLimits`, so that the
/// strictest of it, the person's limit and the time plans applies, and it's shared between transfers like the others.
extension TorrentSession {
  /// Super seeding on or off for these transfers, as the person chose (TorrentController+Seeding.swift).
  public func setSuperSeeding(_ ids: [TorrentID], _ isOn: Bool) async {
    for id in ids { await controllers[id]?.setSuperSeeding(isOn) }
  }

  /// What the automatic upload speed holds uploads to now, or nil while it's off or doesn't hold them.
  func tunedUploadLimit(_ config: SessionConfiguration) -> Int? {
    guard config.seeding.findsUploadSpeed, let limit = uploadTuning.tuner.limit else { return nil }
    return max(Int(limit), Int(UploadTuner.floor))
  }

  /// Once a second, from `refresh`, with the rates of this second in `stats`.
  func tendUploadSpeed(_ stats: inout SessionStatistics, _ snapshots: [TorrentSnapshot]) {
    let config = configuration
    guard config.seeding.findsUploadSpeed else {
      if uploadTuning.wasOn {
        uploadTuning.wasOn = false
        uploadTuning.tuner.reset()
        applyLimits()
      }
      stats.uploadSpeed = nil
      return
    }
    uploadTuning.wasOn = true
    let now = Int((ContinuousClock.now - uploadTuning.started).components.seconds)
    if uploadTuning.lastSecond != now {
      uploadTuning.lastSecond = now
      let load = network.transports.manager?.load()
      let second = UploadTuner.Second(
        upload: stats.uploadRate, download: stats.downloadRate,
        isDownloading: snapshots.contains { $0.activity == .downloading && $0.downloadRate > 0 },
        isLineFull: (load?.sending ?? 0) > 0 && (load?.atTarget ?? 0) > 0,
        ceiling: TimePlans.strictest(config.effectiveUploadLimit, queue.effect.uploadLimit).map { Double($0) })
      let before = uploadTuning.tuner.limit
      if uploadTuning.tuner.next(second, now: now) != before { applyLimits() }
    }
    stats.uploadSpeed = uploadTuning.tuner.status
  }
}
