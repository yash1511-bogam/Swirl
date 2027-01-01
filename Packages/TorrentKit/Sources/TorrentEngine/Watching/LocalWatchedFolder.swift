import Foundation
import TorrentCore

/// Why a watched folder can't be looked into, or a file in it can't be moved.
public enum WatchFolderProblem: Error, LocalizedError, Sendable, Equatable {
  /// It isn't there, such as on a drive that isn't connected.
  case missing
  case timedOut
  /// Swirl may not open it any more.
  case noAccess
  /// The folder that files are moved to can't be opened.
  case noTarget

  public var errorDescription: String? {
    switch self {
    case .missing: String(localized: "The folder isn’t there. If it’s on a drive or a server, connect it.")
    case .timedOut: String(localized: "The folder didn’t answer in time. If it’s on a server, check the connection.")
    case .noAccess: String(localized: "Swirl may not open this folder any more. Choose it again.")
    case .noTarget: String(localized: "Swirl may not open the folder that files are moved to. Choose it again.")
    }
  }
}

/// A watched folder with a path, as on Apple's devices: listing it, reading a file whole while making sure it didn't change
/// meanwhile, and doing with a file what `FolderWatch` says. Every call blocks, and a folder on a server can keep one waiting
/// for long, so `FolderWatching` runs them on threads of their own with time limits. Android's folders come from its
/// system's picker and have no paths; its app does the same with them (service/FolderWatch.kt).
public struct LocalWatchedFolder: Sendable {
  public var root: URL

  /// How deep subfolders are looked into.
  public static let maximumDepth = 8
  /// How many things one listing visits at most, files of every kind and folders.
  public static let maximumVisited = 100_000

  public init(root: URL) { self.root = root }

  /// The files that may be for Swirl. Hidden files and folders, packages, links, and Swirl's own folders are left out.
  public func list(includesSubfolders: Bool, skipping own: Set<String>) throws -> WatchedListing {
    let files = FileManager.default
    var isFolder: ObjCBool = false
    // A drive that's gone isn't an empty folder: then nothing is forgotten.
    guard files.fileExists(atPath: root.path, isDirectory: &isFolder), isFolder.boolValue else { throw WatchFolderProblem.missing }
    let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .isPackageKey, .isHiddenKey, .fileSizeKey, .contentModificationDateKey]
    var entries: [WatchedEntry] = []
    var isComplete = true
    var visited = 0
    func walk(_ folder: URL, prefix: String, depth: Int) throws {
      let items: [URL]
      do {
        items = try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys), options: [])
      } catch {
        if depth == 0 {
          if (error as? CocoaError)?.code == .fileReadNoPermission { throw WatchFolderProblem.noAccess }
          throw error
        }
        isComplete = false
        return
      }
      for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
        visited += 1
        guard visited <= Self.maximumVisited, entries.count < FolderWatch.maximumEntries else {
          isComplete = false
          return
        }
        let name = item.lastPathComponent
        guard !name.hasPrefix("."), let values = try? item.resourceValues(forKeys: keys) else { continue }
        if values.isSymbolicLink == true || values.isHidden == true { continue }
        if values.isDirectory == true {
          guard includesSubfolders, values.isPackage != true, !(depth == 0 && own.contains(name)) else { continue }
          guard depth + 1 < Self.maximumDepth else {
            isComplete = false
            continue
          }
          try walk(item, prefix: prefix + name + "/", depth: depth + 1)
        } else if values.isRegularFile == true, WatchedFileKind.of(name) != nil {
          entries.append(
            WatchedEntry(path: prefix + name, size: Int64(values.fileSize ?? 0), modified: values.contentModificationDate?.timeIntervalSince1970 ?? 0))
        }
      }
    }
    try walk(root, prefix: "", depth: 0)
    return WatchedListing(entries: entries, isComplete: isComplete)
  }

  /// Reads a file whole, up to `limit`, but only if it's still as the listing saw it, and stays so while it's read.
  public func read(_ entry: WatchedEntry, limit: Int) -> WatchRead {
    var result = WatchRead.changed
    coordinate(reading: url(of: entry.path)) { result = Self.read($0, as: entry, limit: limit) } failed: { result = .unreadable($0.localizedDescription) }
    return result
  }

  private static func read(_ file: URL, as entry: WatchedEntry, limit: Int) -> WatchRead {
    guard let before = state(of: file) else { return .unreadable(String(localized: "The file is gone.")) }
    guard before == (entry.size, entry.modified) else { return .changed }
    guard entry.size <= Int64(limit) else { return .tooLarge }
    do {
      let handle = try FileHandle(forReadingFrom: file)
      defer { try? handle.close() }
      let data = try handle.read(upToCount: limit + 1) ?? Data()
      guard data.count <= limit else { return .tooLarge }
      guard Int64(data.count) == entry.size, let after = state(of: file), after == (entry.size, entry.modified) else { return .changed }
      return .data(data)
    } catch {
      return .unreadable(error.localizedDescription)
    }
  }

  /// Does what `FolderWatch` said with a file. `target` is the folder that `.move` names, opened by the app.
  public func perform(_ action: WatchAction, on entry: WatchedEntry, target: URL?) throws {
    let file = url(of: entry.path)
    switch action {
    case .leave: return
    case .delete: try delete(file)
    case .moveInside(let name): try move(file, into: root.appending(path: name, directoryHint: .isDirectory))
    case .move:
      guard let target else { throw WatchFolderProblem.noTarget }
      try move(file, into: target)
    case .setAside(let name, let reason):
      let moved = try move(file, into: root.appending(path: name, directoryHint: .isDirectory))
      // The note helps, but the file is out of the way without it too.
      let note = moved.deletingLastPathComponent().appending(path: moved.lastPathComponent + ".txt", directoryHint: .notDirectory)
      if !FileManager.default.fileExists(atPath: note.path) {
        try? Data(FolderWatch.note(for: entry.name, reason: reason).utf8).write(to: note, options: .withoutOverwriting)
      }
    }
  }

  /// Inside the folder, and never outside it: `FolderWatch.kind` only lets plain paths through.
  func url(of path: String) -> URL { root.appending(path: path, directoryHint: .notDirectory) }

  static func state(of file: URL) -> (Int64, Double)? {
    // A URL keeps the values it was asked for, so a new one is made each time: the second look has to see the file again.
    let fresh = URL(filePath: file.path, directoryHint: .notDirectory)
    guard let values = try? fresh.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]), values.isRegularFile == true
    else { return nil }
    return (Int64(values.fileSize ?? 0), values.contentModificationDate?.timeIntervalSince1970 ?? 0)
  }

  private func delete(_ file: URL) throws {
    var problem: (any Error)?
    coordinate(writing: file, moving: false) { file in
      #if os(Android) || os(Linux)
      do { try FileManager.default.removeItem(at: file) } catch { problem = error }
      #else
      do {
        try FileManager.default.trashItem(at: file, resultingItemURL: nil)
      } catch {
        // Servers and some drives have no Trash.
        do { try FileManager.default.removeItem(at: file) } catch { problem = error }
      }
      #endif
    } failed: { problem = $0 }
    if let problem { throw problem }
  }

  /// Moves a file into a folder, which is made if it's missing, under a name that's free there. Nothing is ever replaced.
  @discardableResult
  private func move(_ file: URL, into folder: URL) throws -> URL {
    let files = FileManager.default
    try files.createDirectory(at: folder, withIntermediateDirectories: true)
    guard let free = NamePattern.freeName(file.lastPathComponent, isFile: true, isTaken: { files.fileExists(atPath: folder.appending(path: $0).path) }) else {
      throw CocoaError(.fileWriteFileExists)
    }
    let target = folder.appending(path: free, directoryHint: .notDirectory)
    var problem: (any Error)?
    coordinate(writing: file, moving: true) { file in
      // Moving never replaces a file that's there: then it fails, and the file stays where it was.
      do { try files.moveItem(at: file, to: target) } catch { problem = error }
    } failed: { problem = $0 }
    if let problem { throw problem }
    return target
  }

  /// Files in the Files app and in iCloud Drive belong to their provider as well, which has to be asked first. Android has
  /// no such thing.
  private func coordinate(reading file: URL, _ body: (URL) -> Void, failed: (any Error) -> Void) {
    #if os(Android) || os(Linux)
    body(file)
    #else
    var error: NSError?
    NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: file, options: [.withoutChanges], error: &error, byAccessor: body)
    if let error { failed(error) }
    #endif
  }

  private func coordinate(writing file: URL, moving: Bool, _ body: (URL) -> Void, failed: (any Error) -> Void) {
    #if os(Android) || os(Linux)
    body(file)
    #else
    var error: NSError?
    NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: file, options: moving ? .forMoving : .forDeleting, error: &error, byAccessor: body)
    if let error { failed(error) }
    #endif
  }
}
