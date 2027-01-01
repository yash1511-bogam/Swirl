import Foundation
import TorrentEngine

/// Blocklists, how often they're loaded, whether trackers and web seeds are checked too, and the rules for clients that only
/// take, saved as JSON under "blocklistSettings". The engine's `BlocklistSettings` says what each one does.
extension AppSettings {
  /// What was saved, or the usual settings. What can't be read is left as it is, so that a later version that wrote it can
  /// still read it.
  static func storedBlocklists(in defaults: UserDefaults) -> BlocklistSettings {
    guard let data = defaults.data(forKey: "blocklistSettings"), let settings = try? JSONDecoder().decode(BlocklistSettings.self, from: data) else {
      return BlocklistSettings()
    }
    return settings.tidied
  }

  /// The intervals people can choose for loading lists from the web, in hours; 0 is only by hand.
  static var blocklistIntervals: [Int] { BlocklistSettings.updateChoices }

  /// "Every day", "Only by hand", in the person's language.
  static func blocklistIntervalName(_ hours: Int) -> String {
    switch hours {
    case 0: String(localized: "Only by hand")
    case 24: String(localized: "Every day")
    case 72: String(localized: "Every 3 days")
    case 168: String(localized: "Every week")
    default: String(localized: "Every \(hours) hours")
    }
  }
}
