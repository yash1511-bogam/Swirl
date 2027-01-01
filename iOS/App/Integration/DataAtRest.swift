import Foundation

/// Swirl's own files on the iPhone and iPad: the library with the history of transfers, feeds, cloud connections and web
/// downloads, media on its way, and the buffers in the caches. They get the system's file protection, and stay out of the
/// device's backups, which go to iCloud or a computer, unless the person puts the library there on the Privacy page
/// (`AppSettings.includesInDeviceBackups`). Whoever wants a copy otherwise makes one in Backup, where they choose its place
/// and its password. Docs/SECURITY-MODEL.md says what this protects and what it doesn't.
enum DataAtRest {
  private static let version = 1
  private static let key = "dataAtRestVersion"

  /// Called when the app starts, before anything opens these files.
  static func protect() {
    let folders = [AppFolder.library, URL.applicationSupportDirectory.appending(path: "Media", directoryHint: .isDirectory), URL.cachesDirectory]
    // The files that are there already take their protection from when they were made, so they're done once. New ones take
    // it from their folder.
    let isDone = UserDefaults.standard.integer(forKey: key) >= version
    let includesLibrary = UserDefaults.standard.bool(forKey: backupKey)
    for folder in folders { protect(folder, withFiles: !isDone, isBackedUp: includesLibrary && folder == AppFolder.library) }
    if !isDone { UserDefaults.standard.set(version, forKey: key) }
  }

  /// The setting of the Privacy page, which `AppSettings` keeps under this name.
  private static let backupKey = "includesInDeviceBackups"

  /// Puts the library into the device's backups, or takes it out again, as soon as that's chosen. Media on its way and the
  /// caches always stay out: they're large, and only there for a while.
  static func backUpLibrary(_ isBackedUp: Bool) {
    var values = URLResourceValues()
    values.isExcludedFromBackup = !isBackedUp
    var library = AppFolder.library
    try? library.setResourceValues(values)
  }

  private static func protect(_ folder: URL, withFiles: Bool, isBackedUp: Bool) {
    let files = FileManager.default
    guard files.fileExists(atPath: folder.path) || (try? files.createDirectory(at: folder, withIntermediateDirectories: true)) != nil else { return }
    // Readable once the device was unlocked after it started, which transfers in the background need while it's locked again.
    // Before that, such as on a stolen phone that was switched off, they stay encrypted with the code.
    let protection: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
    try? files.setAttributes(protection, ofItemAtPath: folder.path)
    if withFiles, let items = files.enumerator(at: folder, includingPropertiesForKeys: nil) {
      for case let item as URL in items { try? files.setAttributes(protection, ofItemAtPath: item.path) }
    }
    var values = URLResourceValues()
    values.isExcludedFromBackup = !isBackedUp
    var excluded = folder
    try? excluded.setResourceValues(values)
  }
}
