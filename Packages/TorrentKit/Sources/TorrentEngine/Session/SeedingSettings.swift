import Foundation

/// How Swirl seeds: super seeding for the first one who shares something, and the upload speed that it finds by
/// itself. The apps keep it as JSON with a version (`AppSettings.seeding`), so that later versions and backups can read it,
/// and hand it to the engine as `SessionConfiguration.seeding`. Who gets uploads needs no setting: see Choker.swift. How
/// many at once is `SessionConfiguration.uploadSlotsPerTorrent`, Automatic or not (UploadSlots.swift).
public struct SeedingSettings: Sendable, Codable, Hashable {
  /// The version this one writes. Older ones are read as well; what a newer one adds is left out.
  public static let currentVersion = 1

  public var version = SeedingSettings.currentVersion
  /// Super seeding (BEP 16) starts by itself while Swirl is the only seed of a public torrent, and ends once there are
  /// others. The person can switch it on or off for each transfer, also for a private one.
  public var superSeedsAutomatically = true
  /// Swirl tries out now and then whether uploads slow its downloads down, and keeps uploads below the speed where they
  /// do (`UploadTuner`). Never above the person's own limit. Off unless the person turns it on.
  public var findsUploadSpeed = false

  public init(superSeedsAutomatically: Bool = true, findsUploadSpeed: Bool = false) {
    self.superSeedsAutomatically = superSeedsAutomatically
    self.findsUploadSpeed = findsUploadSpeed
  }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    version = (try? c.decodeIfPresent(Int.self, forKey: .version)) ?? 1
    superSeedsAutomatically = (try? c.decodeIfPresent(Bool.self, forKey: .superSeedsAutomatically)) ?? true
    findsUploadSpeed = (try? c.decodeIfPresent(Bool.self, forKey: .findsUploadSpeed)) ?? false
  }

  private enum CodingKeys: String, CodingKey { case version, superSeedsAutomatically, findsUploadSpeed }
}

/// What the automatic upload speed does now, for the Bandwidth pages. `SessionStatistics.uploadSpeed` is nil while it's off.
public struct UploadSpeedStatus: Sendable, Hashable, Codable {
  /// Bytes a second that Swirl holds uploads to now, or nil while they may go as fast as the line and the limits allow.
  public var limit: Int?
  /// The upload speed at which downloads were slowed down the last time, while that's remembered.
  public var hurtsAt: Int?
  /// Uploads are held back for a few seconds to see whether downloads get faster.
  public var isTesting = false

  public init(limit: Int? = nil, hurtsAt: Int? = nil, isTesting: Bool = false) {
    self.limit = limit
    self.hurtsAt = hurtsAt
    self.isTesting = isTesting
  }
}
