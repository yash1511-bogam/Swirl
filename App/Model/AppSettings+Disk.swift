import Foundation
import TorrentEngine

/// How downloads are written to disk, saved as JSON under "diskSettings": reserving space, what's kept free, the folder
/// for unfinished downloads and their ending. The engine's `DiskSettings` says what each one does.
extension AppSettings {
  /// What was saved, or the usual settings. What can't be read is left as it is, so that a later version that wrote it can
  /// still read it.
  static func storedDisk(in defaults: UserDefaults) -> DiskSettings {
    guard let data = defaults.data(forKey: "diskSettings"), var settings = try? JSONDecoder().decode(DiskSettings.self, from: data) else {
      return DiskSettings()
    }
    #if !os(macOS)
    // The app's own folder gets another path with updates, and a folder in it goes along.
    settings.unfinishedFolder = settings.unfinishedFolder.map(AppContainer.current)
    #endif
    return settings.tidied
  }

  /// Where unfinished downloads wait, if not in their own folder.
  var unfinishedFolder: URL? {
    get { disk.unfinishedFolder.map { URL(filePath: $0, directoryHint: .isDirectory) } }
    set { disk.unfinishedFolder = newValue?.path }
  }

  /// Whether files that aren't complete end in ".part".
  var addsPartEnding: Bool {
    get { disk.partEnding != nil }
    set { disk.partEnding = newValue ? DiskSettings.standardEnding : nil }
  }

  /// The choices for what's kept free on every drive.
  static let reserveChoices: [Int64] = [0, 256 << 20, 512 << 20, 1 << 30, 2 << 30, 5 << 30, 10 << 30, 20 << 30]
}
