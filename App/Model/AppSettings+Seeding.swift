import Foundation
import TorrentEngine

/// Seeding on the Queue and Bandwidth pages: super seeding by itself while Swirl is the only seed, and the upload speed
/// that Swirl finds by itself. Saved as JSON under "seedingSettings"; the engine's `SeedingSettings` says what each one does.
extension AppSettings {
  /// What was saved, or the usual settings. What can't be read is left as it is, so that a later version that wrote it can
  /// still read it.
  static func storedSeeding(in defaults: UserDefaults) -> SeedingSettings {
    guard let data = defaults.data(forKey: "seedingSettings"), let settings = try? JSONDecoder().decode(SeedingSettings.self, from: data) else {
      return SeedingSettings()
    }
    return settings
  }

  /// Super seeding starts by itself while Swirl is the only seed of a public torrent, and ends once there are others.
  var superSeedsAutomatically: Bool {
    get { seeding.superSeedsAutomatically }
    set { seeding.superSeedsAutomatically = newValue }
  }

  /// Swirl finds the upload speed at which uploads start to slow downloads down, and stays below it.
  var findsUploadSpeed: Bool {
    get { seeding.findsUploadSpeed }
    set { seeding.findsUploadSpeed = newValue }
  }
}
