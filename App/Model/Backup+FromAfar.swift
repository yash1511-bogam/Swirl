import Foundation
import RemoteKit
import TorrentEngine

/// A restore or an import that another device asked for (RemoteKit's `allowedFolders`): everything it brings back stays inside
/// the folders that device may name, whatever the backup or the other app's list says. A folder that's inside them already stays
/// where it is, one the device mapped goes where it said, which remote control checked, and every other goes to the fallback
/// folder, which is inside them too. A setting that names a folder outside them is left out, as one that isn't on this device.
extension BackupStore {
  /// Where a path is inside the allowed folders, as they resolve it, or nil when it's outside them.
  typealias Inside = @Sendable (String) -> String?

  /// The same as `confinedMappings`, or the error a device afar hears when a folder can't be kept inside: that it isn't one the
  /// server allows.
  nonisolated static func confined(_ given: [FolderMapping], for folders: [String], fallback: String, inside: Inside) throws -> [FolderMapping] {
    guard let mappings = confinedMappings(given, for: folders, fallback: fallback, inside: inside) else { throw RemoteError.forbiddenFolder }
    return mappings
  }

  /// Mappings for every folder in `folders`, so that none of them stays outside the allowed folders: the device's own that lead
  /// inside, and one more for each folder that they don't take there. Nil when a folder outside them can't be mapped at all, such
  /// as "/", which would stay where it is.
  nonisolated static func confinedMappings(_ given: [FolderMapping], for folders: [String], fallback: String, inside: Inside) -> [FolderMapping]? {
    var mappings = given.compactMap { mapping in inside(mapping.to).map { FolderMapping(from: mapping.from, to: $0) } }
    let map = FolderMap(mappings)
    var seen = Set<String>()
    for folder in folders where seen.insert(folder).inserted {
      // A mapped place is checked again, since a link inside an allowed folder can lead out of it.
      if let mapped = map.map(folder), inside(mapped) != nil { continue }
      let here = FolderMap.isWindowsPath(folder) ? nil : inside(folder)
      // A mapping needs a folder's name, and one that's there without one is kept as it is.
      if here == nil, FolderMap.components(folder).isEmpty, FileManager.default.fileExists(atPath: folder) { return nil }
      mappings.append(FolderMapping(from: folder, to: here ?? fallback))
    }
    return mappings
  }

  /// The feeds' rules of a backup with every place outside the allowed folders left out, so that such a rule downloads to the
  /// usual place. What can't be read stays out altogether.
  nonisolated static func confinedRules(_ data: Data, inside: Inside) -> Data? {
    guard data.count <= 64 << 20, var archive = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
    guard let rules = archive["rules"] as? [Any] else { return data }
    archive["rules"] = rules.map { item -> Any in
      guard var rule = item as? [String: Any], var action = rule["action"] as? [String: Any], let place = action["place"] as? [String: Any],
        let folder = place["folder"] as? String
      else { return item }
      if inside(folder) == nil {
        action["place"] = nil
        rule["action"] = action
      }
      return rule
    }
    return try? JSONSerialization.data(withJSONObject: archive)
  }

  /// A watched folder of a backup stays only when it and the folder it moves files to are inside the allowed folders.
  nonisolated static func isInside(_ folder: WatchedFolder, _ inside: Inside) -> Bool {
    guard let path = folder.path, inside(path) != nil else { return false }
    guard let target = folder.moveTo?.path, !target.isEmpty else { return true }
    return inside(target) != nil
  }
}
