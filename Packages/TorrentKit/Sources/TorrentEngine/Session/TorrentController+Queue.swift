import Foundation

/// What the queue told a transfer about waiting, with its words worked out once.
struct ControllerQueue: Sendable {
  var reason: WaitReason?
  var notice: String?
}

/// What dividing the limits between transfers asks about one of them.
struct BandwidthFacts: Sendable {
  var isRunning: Bool
  var priority: TransferPriority
  var use: (download: Double, upload: Double, wantsDownload: Bool, wantsUpload: Bool)
  var downloadShare: Int?
  var uploadShare: Int?
  var category: String?
}

/// The queue asks a transfer everything at once, tells it why it waits, and has it remember what seeding by need goes by.
extension TorrentController {
  /// Everything the queue decides by.
  func queueFacts(position: Int) -> QueueFacts {
    QueueFacts(
      id: id, position: position, priority: priority, isActive: resume.userState == .active, isForced: resume.forceStart, isFinished: isFinished,
      // A seeding goal waits until the copies of what's saved here arrived at their places.
      hasError: hasError, isRunning: isRunning, ratio: ratio, ratioLimit: copiesArrived ? ratioLimit : nil, seedingMinutes: seedingMinutes,
      seedTimeLimit: copiesArrived ? seedTimeLimitMinutes : nil, swarmSeeds: swarm.seeders ?? resume.swarmSeeds, lastUploaded: resume.lastUploaded,
      category: categoryID)
  }

  /// Everything dividing the limits asks about, in one go.
  func bandwidthFacts() -> BandwidthFacts {
    BandwidthFacts(
      isRunning: isRunning, priority: priority, use: bandwidthUse, downloadShare: downloadShare, uploadShare: uploadShare, category: categoryID)
  }

  /// Why it waits in the queue, or nil once it doesn't.
  func setWait(_ reason: WaitReason?) {
    guard reason != queueState.reason else { return }
    queueState = ControllerQueue(reason: reason, notice: reason?.message)
  }

  /// What its snapshot says about waiting, while it waits in the queue.
  var queueWait: (reason: WaitReason, notice: String)? {
    guard activity.isQueued, let reason = queueState.reason, let notice = queueState.notice else { return nil }
    return (reason, notice)
  }

  /// It uploaded something. Noted with the transfer, so that seeding by need knows after a restart too.
  func rememberUpload(at date: Date) {
    resume.lastUploaded = date
    resumeDirty = true
  }

  /// A tracker said how many seeds its swarm has.
  func rememberSwarm(seeds: Int) {
    guard resume.swarmSeeds != seeds, seeds >= 0 else { return }
    resume.swarmSeeds = seeds
    resumeDirty = true
  }
}
