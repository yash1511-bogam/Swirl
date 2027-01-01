import Foundation
import Glibc
import OSLog
import ServerCore
import TorrentCore

/// Updates that can be undone (Docs/SERVER.md, "Going back"). When another version opens a person's library for the first
/// time, it first keeps a copy of the library and settings as the version before left them, in "Earlier Versions". After going
/// back to that version, `swirl-server restore <version>` puts the copy in place, for when it can't read what the newer one wrote.
enum Rollback {
  static let folderName = "Earlier Versions"
  static let versionName = "Server Version"
  /// Copies of the three versions before are kept.
  static let kept = 3
  /// Downloads in progress and media are large and stay where they are: only the library, the lists and the settings.
  static let largest: Int64 = 512 << 20
  private static let log = Logger(subsystem: "Swirl", category: "Versions")

  /// In the engine's process, before the engine opens anything.
  static func keep(in data: URL, version: String) {
    let file = data.appending(path: versionName)
    let previous = (try? String(contentsOf: file, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    guard previous != version else { return }
    defer { try? Data((version + "\n").utf8).write(to: file, options: .atomic) }
    guard let previous, let name = folder(previous) else { return }
    let earlier = data.appending(path: folderName, directoryHint: .isDirectory)
    let copy = earlier.appending(path: name, directoryHint: .isDirectory)
    let manager = FileManager.default
    do {
      try? manager.removeItem(at: copy)
      try manager.createDirectory(at: copy, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      for item in try manager.contentsOfDirectory(at: data, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) {
        let values = try item.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        let isPreferences = item.lastPathComponent == ".config"
        guard isPreferences || (values.isRegularFile == true && Int64(values.fileSize ?? 0) <= largest) else { continue }
        try manager.copyItem(at: item, to: copy.appending(path: item.lastPathComponent))
      }
      // The oldest go.
      let copies = try manager.contentsOfDirectory(at: earlier, includingPropertiesForKeys: [.contentModificationDateKey])
      let sorted = copies.sorted {
        let first = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        let second = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        return first > second
      }
      for old in sorted.dropFirst(kept) { try? manager.removeItem(at: old) }
      log.notice("Kept a copy of the library from version \(previous, privacy: .public)")
    } catch {
      log.error("No copy of the library from the version before: \(error.kindForLog, privacy: .public)")
    }
  }

  /// A version as a folder's name: only what versions have.
  static func folder(_ version: String) -> String? {
    let kept = version.filter { $0.isASCII && ($0.isLetter || $0.isNumber || ".-+_".contains($0)) }
    guard !kept.isEmpty, kept == version, kept != ".", kept != "..", kept.count <= 64 else { return nil }
    return kept
  }

  /// Puts the copies from `version` back, for every person who has one. The server mustn't run meanwhile.
  static func restore(_ version: String, _ settings: ServerSettings) throws -> [String] {
    guard let name = folder(version) else { throw Posix.Failure(what: "\(version) isn't a version", code: EINVAL) }
    let manager = FileManager.default
    var said: [String] = []
    for user in settings.users {
      let data = URL(filePath: user.data, directoryHint: .isDirectory)
      let copy = data.appending(path: folderName).appending(path: name, directoryHint: .isDirectory)
      guard manager.fileExists(atPath: copy.path) else {
        said.append("User \(user.number): no copy from version \(name).")
        continue
      }
      let items = try manager.contentsOfDirectory(at: copy, includingPropertiesForKeys: nil)
      let names = Set(items.map(\.lastPathComponent))
      // A journal of the newer library would be applied to the older one. A library too large for a copy keeps its own.
      for leftover in ["Library.sqlite-wal", "Library.sqlite-shm"] where names.contains("Library.sqlite") && !names.contains(leftover) {
        try? manager.removeItem(at: data.appending(path: leftover))
      }
      for item in items {
        let target = data.appending(path: item.lastPathComponent)
        try? manager.removeItem(at: target)
        try manager.copyItem(at: item, to: target)
      }
      try Data((name + "\n").utf8).write(to: data.appending(path: versionName), options: .atomic)
      said.append("User \(user.number): the library from version \(name) is back.")
    }
    return said
  }
}
