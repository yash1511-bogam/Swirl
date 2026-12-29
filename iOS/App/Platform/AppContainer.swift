import Foundation
import SQLite3
import UIKit

/// iOS gives an app a new folder with every update. Whatever was saved with its full path has to be moved along.
enum AppContainer {
  /// The same file in the folder the app has now. Paths from anywhere else stay as they are.
  static func current(_ path: String) -> String {
    guard let match = path.firstMatch(of: /\/Containers\/Data\/Application\/[0-9A-Fa-f-]{36}/) else { return path }
    return NSHomeDirectory() + path[match.range.upperBound...]
  }

  /// Corrects where the transfers in the library are saved. The engine writes full paths and hasn't opened the
  /// library yet when this runs.
  static func repairLibrary(at url: URL) {
    let defaults = UserDefaults.standard, key = "containerPath", home = NSHomeDirectory()
    guard defaults.string(forKey: key) != home else { return }
    guard FileManager.default.fileExists(atPath: url.path) else { return defaults.set(home, forKey: key) }
    var library: OpaquePointer?, rows: OpaquePointer?, update: OpaquePointer?
    defer {
      sqlite3_finalize(rows)
      sqlite3_finalize(update)
      sqlite3_close(library)
    }
    guard sqlite3_open(url.path, &library) == SQLITE_OK,
      sqlite3_prepare_v2(library, "SELECT id, resume FROM torrents", -1, &rows, nil) == SQLITE_OK,
      sqlite3_prepare_v2(library, "UPDATE torrents SET resume = ? WHERE id = ?", -1, &update, nil) == SQLITE_OK
    else { return }
    var changed: [(id: String, resume: Data)] = []
    var step = sqlite3_step(rows)
    while step == SQLITE_ROW {
      defer { step = sqlite3_step(rows) }
      guard let id = sqlite3_column_text(rows, 0), let bytes = sqlite3_column_blob(rows, 1) else { continue }
      let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(rows, 1)))
      guard var resume = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let path = resume["savePath"] as? String,
        current(path) != path
      else { continue }
      resume["savePath"] = current(path)
      if let fixed = try? JSONSerialization.data(withJSONObject: resume) { changed.append((String(cString: id), fixed)) }
    }
    sqlite3_reset(rows)
    // All of them or none. If it doesn't work, such as on a full phone, it's tried again the next time.
    guard step == SQLITE_DONE, sqlite3_exec(library, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { return }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    var isDone = true
    for (id, resume) in changed {
      _ = resume.withUnsafeBytes { sqlite3_bind_blob(update, 1, $0.baseAddress, Int32($0.count), transient) }
      sqlite3_bind_text(update, 2, id, -1, transient)
      isDone = sqlite3_step(update) == SQLITE_DONE && isDone
      sqlite3_reset(update)
    }
    guard isDone, sqlite3_exec(library, "COMMIT", nil, nil, nil) == SQLITE_OK else {
      sqlite3_exec(library, "ROLLBACK", nil, nil, nil)
      return
    }
    defaults.set(home, forKey: key)
  }
}

/// The Files app, where people see what they downloaded.
@MainActor
enum FilesApp {
  /// Opens the folder something is in.
  static func show(_ url: URL) {
    var isFolder: ObjCBool = false
    let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder)
    let folder = exists && isFolder.boolValue ? url : url.deletingLastPathComponent()
    var parts = URLComponents()
    parts.scheme = "shareddocuments"
    parts.path = folder.path
    if let address = parts.url { UIApplication.shared.open(address) }
  }

  /// "Swirl" for the app's own folder, which is called Documents on disk.
  static func name(of folder: URL) -> String {
    folder.standardizedFileURL.path == URL.documentsDirectory.standardizedFileURL.path
      ? String(localized: "Swirl in Files") : FileManager.default.displayName(atPath: folder.path)
  }
}
