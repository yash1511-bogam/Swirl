import Foundation
import RemoteKit
import TorrentEngine

/// Backups and imports that a paired device asks for. Remote control hands a restore and an import the folders that device
/// may name (`RemoteMethods.allowedFolders`), and everything they bring back stays inside them (Backup+FromAfar.swift), whatever
/// the backup or the other app's list names. Nobody else sends that argument. An automatic copy is opened by its name, since its
/// folder is the server's own, which a device can't name.
extension Engine {
  /// The folders a call from afar keeps to, or nil for a call of this device's own app.
  static func allowedFolders(_ a: Arguments) -> FolderRule? {
    guard let list = a.values[RemoteMethods.allowedFolders] as? [Any] else { return nil }
    return FolderRule(list.compactMap { $0 as? String })
  }

  /// The file that `backup.open` reads: its `path`, or the automatic copy named `copy`.
  func backupFile(_ a: Arguments) throws -> URL {
    guard let name = a.optionalText("copy") else { return URL(filePath: try a.text("path")) }
    backups.refreshCopies()
    guard BackupStore.isAutomaticName(name), let copy = backups.copies.first(where: { $0.url.lastPathComponent == name }) else {
      throw BridgeError.missing("copy")
    }
    return copy.url
  }

  /// Where a restore or an import from afar puts what has no place inside the allowed folders: the folder the device chose, which
  /// remote control checked, or else the usual download folder, or else the first allowed folder.
  private func fallback(_ a: Arguments, within rule: FolderRule) throws -> String {
    let candidates: [String?] = [a.optionalText("fallbackFolder"), settings.downloadFolder.path] + rule.roots
    for candidate in candidates.compactMap({ $0 }) where !candidate.isEmpty {
      if let inside = rule.allows(candidate) { return inside }
    }
    // No folder at all may be named from afar, so nothing can come back.
    throw BridgeError.missing("fallbackFolder")
  }

  /// A restore from afar: its transfers, web downloads, settings and feeds' rules only inside the allowed folders.
  func confine(_ choices: inout RestoreChoices, _ a: Arguments) throws {
    guard let rule = Self.allowedFolders(a) else { return }
    choices.fallbackFolder = URL(filePath: try fallback(a, within: rule), directoryHint: .isDirectory)
    choices.inside = { rule.allows($0) }
  }

  /// An import from afar: every folder of the other app's list goes to one inside the allowed folders.
  func confine(_ options: inout ImportOptions, _ a: Arguments, scan: ImportScan) throws {
    guard let rule = Self.allowedFolders(a) else { return }
    let place = try fallback(a, within: rule)
    options.fallbackFolder = place
    options.folders = try BackupStore.confined(options.folders, for: scan.folders, fallback: place, inside: { rule.allows($0) })
  }
}
