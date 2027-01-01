import Foundation

/// A folder on another device or in another app, and where the same files are, or go, on this one.
public struct FolderMapping: Sendable, Codable, Hashable {
  /// As the other device or app wrote it, also in Windows' way ("D:\Torrents").
  public var from: String
  /// A folder on this device.
  public var to: String

  public init(from: String, to: String) {
    self.from = from
    self.to = to
  }
}

/// Finds where a path of another device is on this one. Of the mappings that hold it, the one with the longest folder wins.
/// Capital letters don't count, because Windows, macOS and Android's shared storage don't tell them apart either.
public struct FolderMap: Sendable {
  private let rules: [(from: [String], to: String)]

  public init(_ mappings: [FolderMapping]) {
    rules = mappings.compactMap { mapping -> (from: [String], to: String)? in
      let parts = Self.components(mapping.from).map { $0.lowercased() }
      let to = mapping.to.trimmingCharacters(in: .whitespacesAndNewlines)
      return parts.isEmpty || to.isEmpty ? nil : (parts, to)
    }.sorted { $0.from.count > $1.from.count }
  }

  public var isEmpty: Bool { rules.isEmpty }

  /// Where `path` is on this device, or nil when no mapping holds it.
  public func map(_ path: String) -> String? {
    let parts = Self.components(path)
    let lowered = parts.map { $0.lowercased() }
    for rule in rules where lowered.count >= rule.from.count && Array(lowered.prefix(rule.from.count)) == rule.from {
      let rest = parts.dropFirst(rule.from.count).compactMap(PathSanitizer.component)
      return rest.reduce(URL(filePath: rule.to, directoryHint: .isDirectory)) { $0.appending(path: $1, directoryHint: .isDirectory) }.path
    }
    return nil
  }

  /// The folders of a path, with Windows' separators and drive letters understood, and "." and ".." left out so that a path
  /// can't climb out of the folder it's mapped to.
  public static func components(_ path: String) -> [String] {
    path.replacingOccurrences(of: "\\", with: "/").split(separator: "/").map(String.init).filter { $0 != "." && $0 != ".." && !$0.isEmpty }
  }

  /// Whether a path was written on Windows, so it can't be on this device as it is.
  public static func isWindowsPath(_ path: String) -> Bool {
    let scalars = Array(path.unicodeScalars.prefix(3))
    if path.hasPrefix("\\\\") { return true }
    return scalars.count >= 2 && scalars[1] == ":" && CharacterSet.letters.contains(scalars[0])
  }

  /// Where folders that aren't on this device probably are: inside the usual download folder, under the same last name if
  /// there's such a folder, and the download folder itself otherwise. Folders that are here keep their place.
  public static func suggestions(for folders: [String], downloads: URL, sourceDownloads: String? = nil) -> [FolderMapping] {
    var result: [FolderMapping] = []
    var seen = Set<String>()
    let files = FileManager.default
    if let sourceDownloads, !sourceDownloads.isEmpty, isWindowsPath(sourceDownloads) || !files.fileExists(atPath: sourceDownloads) {
      result.append(FolderMapping(from: sourceDownloads, to: downloads.path))
      seen.insert(components(sourceDownloads).map { $0.lowercased() }.joined(separator: "/"))
    }
    let known = FolderMap(result)
    for folder in folders {
      let key = components(folder).map { $0.lowercased() }.joined(separator: "/")
      guard !key.isEmpty, seen.insert(key).inserted, known.map(folder) == nil else { continue }
      if !isWindowsPath(folder), files.fileExists(atPath: folder) { continue }
      let name = components(folder).last.flatMap(PathSanitizer.component)
      if let name {
        let inside = downloads.appending(path: name, directoryHint: .isDirectory)
        var isFolder: ObjCBool = false
        if files.fileExists(atPath: inside.path, isDirectory: &isFolder), isFolder.boolValue {
          result.append(FolderMapping(from: folder, to: inside.path))
          continue
        }
      }
      result.append(FolderMapping(from: folder, to: downloads.path))
    }
    return result
  }
}
