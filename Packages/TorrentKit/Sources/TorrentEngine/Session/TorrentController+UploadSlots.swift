import Foundation

/// How many peers a transfer uploads to at once: Automatic, the standard, opens more slots than the set number while
/// the line has room for them (`UploadSlotTuner`); otherwise the set number is the most, as before. Either way a slow line
/// gets fewer (`Choker.slots`), mobile data never more than the set number, and `chooseUploads` (TorrentController+Seeding.swift)
/// asks here with every round.
extension TorrentController {
  /// The most regular upload slots now: the set number scaled by priority, and while it's Automatic also the slots above it
  /// that proved their worth.
  var uploadSlotLimit: Int {
    let base = uploadSlotCeiling
    guard environment.configuration().uploadSlotsAutomatic else { return base }
    return min(base + seeding.slotTuner.extra, UploadSlotTuner.most(base))
  }

  /// The regular slots for the next round, from what the last one carried. `rates` are those of the peers that were unchoked
  /// all of it, and `elapsed` its length in seconds.
  func plannedUploadSlots(rates: [(rate: Double, wantedMore: Bool)], elapsed: Double, now: Int) -> Int {
    let base = uploadSlotCeiling
    let uploaded = resume.uploadedTotal
    let sent = Double(max(uploaded - (seeding.sentAtRound ?? uploaded), 0)) / max(elapsed, 1)
    seeding.sentAtRound = uploaded
    // After a pause between rounds, such as while it was stopped, what was learned is out of date.
    if elapsed > Self.slotMemory { seeding.slotTuner.reset() }
    // On mobile data, or while the system is asked to save data, none above the set number: they would use more data than
    // the person ever chose to.
    let network = environment.network.factory.monitor.current
    guard environment.configuration().uploadSlotsAutomatic, !network.isExpensive, !network.isConstrained else {
      seeding.slotTuner.reset()
      return Choker.slots(rates: rates, ceiling: base)
    }
    // Before anything was measured, the line gets the benefit of the doubt up to the slots there are, and no more are tried.
    let wanted = Choker.slots(rates: rates, ceiling: rates.isEmpty ? uploadSlotLimit : UploadSlotTuner.most(base))
    let round = UploadSlotTuner.Round(
      upload: sent, slots: seeding.slots ?? base, wanted: wanted, waiting: peers.values.count { $0.peerInterested && $0.amChoking },
      hasRoom: uploadHadRoom(sent))
    return min(wanted, seeding.slotTuner.next(round, base: base, now: now))
  }

  /// Whether the transfer could have sent more than `rate` in the last round: no limit on it was nearly used up, and the line
  /// didn't look full.
  func uploadHadRoom(_ rate: Double) -> Bool {
    // Its own limit, its share of the global ones, and the global one with the time plans and the speed Swirl found
    // (TorrentSession.applyLimits). Near its share, the session's sharing counts a transfer as one that could use more.
    let limits = [torrentUpload.rate, shareUpload.rate, environment.globalUpload.rate].compactMap { $0 }
    if let limit = limits.min(), rate >= Double(limit) * Self.heldShare { return false }
    // uTP's connections wait at their target delay: packets queue in the router (UTPManager.load).
    if let load = environment.network.transports.manager?.load(), load.sending > 0, load.atTarget > 0 { return false }
    return true
  }

  /// A transfer that sends this share of its limit is held back by it, as `allocateBandwidth` counts it.
  static let heldShare = 0.85
  /// Seconds between two rounds after which upload slots start again from the set number.
  static let slotMemory = 60.0
}
