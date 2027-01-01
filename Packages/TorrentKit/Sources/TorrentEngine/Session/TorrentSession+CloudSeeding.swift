import Foundation

/// Seeding from the cloud for the whole session: what was read from each account this month, kept in the library so
/// that a restart doesn't start the month again; the estimate the settings pages show before it's turned on; and turning
/// it off while transfers seed from there. What each transfer offers: TorrentController+CloudSeeding.swift.
extension TorrentSession {
  /// Takes up what was read this month, before any transfer starts.
  func startCloudSeeding() async {
    let database = self.database
    let saved = try? await database.value(for: CloudReadLedger.key)
    cloudReads.load(saved) { data in _ = try? await database.setValue(data, for: CloudReadLedger.key) }
  }

  /// What seeding the transfers that go to the cloud would read from the services, said before it's turned on: about as
  /// much as others get from them until their seeding goals are reached, and never more in a month than the upload limit
  /// lets through.
  public func cloudSeedingEstimate() async -> CloudSeedingEstimate {
    var estimate = CloudSeedingEstimate()
    for id in order {
      guard let need = await controllers[id]?.cloudSeedingNeed() else { continue }
      estimate.transfers += 1
      estimate.size += need.size
      estimate.reading += need.reading
    }
    if let limit = configuration.uploadLimit, limit > 0 { estimate.monthAtUploadLimit = Int64(limit) * 30 * 86400 }
    return estimate
  }

  /// What was read from an account this month, for seeding and playing from there.
  public nonisolated func cloudReadThisMonth(by account: String) -> Int64 { cloudReads.used(by: account) }

  /// Turned off, the transfers that only went on for it end as they did before. Turned on, or with another limit, what's
  /// offered follows within a second.
  func cloudSeedingChanged(from old: CloudSeedingSettings, to new: CloudSeedingSettings) async {
    guard old.isOn, !new.isOn else { return }
    for id in order { await controllers[id]?.cloudSeedingTurnedOff() }
  }
}
