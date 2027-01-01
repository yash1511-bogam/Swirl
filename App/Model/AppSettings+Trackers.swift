import Foundation
import TorrentEngine

/// Trackers on the Advanced page: extra trackers for new public transfers, the address their list is fetched from,
/// and whether trackers are asked about transfers that don't run. Saved as JSON under "trackerSettings"; the engine's
/// `TrackerSettings` says what each one does.
extension AppSettings {
  /// What was saved, or the usual settings. What can't be read is left as it is, so that a later version that wrote it can
  /// still read it.
  static func storedTrackers(in defaults: UserDefaults) -> TrackerSettings {
    guard let data = defaults.data(forKey: "trackerSettings"), let settings = try? JSONDecoder().decode(TrackerSettings.self, from: data) else {
      return TrackerSettings()
    }
    return settings.tidied
  }

  /// The extra trackers as one text, one address on each line, for the field people edit.
  var extraTrackersText: String {
    get { trackers.extraTrackers.joined(separator: "\n") }
    set { trackers.extraTrackers = TrackerSettings.addresses(in: newValue) }
  }
}
