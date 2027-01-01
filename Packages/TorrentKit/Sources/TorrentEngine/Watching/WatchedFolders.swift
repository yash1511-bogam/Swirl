import Foundation

/// Folders that Swirl looks into for torrent files and magnet links, as the apps keep them in their settings
/// (`AppSettings.watchedFolders`). Saved as JSON with a version, so that later versions and backups can read it. What was
/// found in them is remembered apart from this, in `WatchMemory`.
public struct WatchedFolderSettings: Sendable, Codable, Hashable {
  /// The version this one writes. Older ones are read as well; what a newer one adds is left out.
  public static let currentVersion = 1
  /// So that a damaged or hostile settings file can't make Swirl look into thousands of folders.
  public static let maximumFolders = 50

  public var version = WatchedFolderSettings.currentVersion
  /// In the order people see them.
  public var folders: [WatchedFolder] = []

  public init(folders: [WatchedFolder] = []) { self.folders = folders }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
    folders = try c.decodeIfPresent([Lenient<WatchedFolder>].self, forKey: .folders)?.compactMap(\.value) ?? []
  }

  private enum CodingKeys: String, CodingKey { case version, folders }

  public func folder(_ id: String?) -> WatchedFolder? {
    guard let id else { return nil }
    return folders.first { $0.id == id }
  }

  /// Without what's too much, folders that are there twice, and folders that say nowhere where they are.
  public var tidied: WatchedFolderSettings {
    var result = self
    var seen = Set<String>()
    result.folders = folders.filter { !$0.id.isEmpty && $0.hasPlace && seen.insert($0.id).inserted }.prefix(Self.maximumFolders).map(\.tidied)
    return result
  }
}

/// One folder that Swirl looks into, with what it does with what it finds there.
public struct WatchedFolder: Sendable, Codable, Hashable, Identifiable {
  public var id: String
  /// What people see: the folder's own name.
  public var name: String
  /// Where it is, on the systems that have paths for it: the Mac, iPhone and iPad.
  public var path: String?
  /// How Apple's devices keep access to it after a restart: a security-scoped bookmark on the Mac, and the Files app's on
  /// iPhone and iPad. It also finds the folder after it was moved or renamed.
  public var bookmark: Data?
  /// Android's: the folder's tree from the system's picker, with a permission that lasts.
  public var tree: String?
  public var isEnabled = true
  /// The category for what's added from it. Nil lets the rules choose, which can ask about this folder.
  public var category: String?
  public var includesSubfolders = false
  public var afterwards: WatchedFileAction = .leave
  /// Where `afterwards == .move` puts the files. Nil is a folder inside this one, which Swirl makes and never looks into.
  public var moveTo: WatchedPlace?
  /// Adds what it finds paused, to be looked at first.
  public var addsPaused = false

  public init(id: String = UUID().uuidString, name: String, path: String? = nil, bookmark: Data? = nil, tree: String? = nil) {
    self.id = id
    self.name = name
    self.path = path
    self.bookmark = bookmark
    self.tree = tree
  }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(String.self, forKey: .id)
    name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
    path = try c.decodeIfPresent(String.self, forKey: .path)
    bookmark = try? c.decodeIfPresent(Data.self, forKey: .bookmark)
    tree = try c.decodeIfPresent(String.self, forKey: .tree)
    isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
    category = try c.decodeIfPresent(String.self, forKey: .category)
    includesSubfolders = try c.decodeIfPresent(Bool.self, forKey: .includesSubfolders) ?? false
    // What a later version adds is unknown here, and a file is never deleted when it isn't certain that it should be.
    afterwards = (try? c.decodeIfPresent(WatchedFileAction.self, forKey: .afterwards)) ?? .leave
    moveTo = try? c.decodeIfPresent(WatchedPlace.self, forKey: .moveTo)
    addsPaused = try c.decodeIfPresent(Bool.self, forKey: .addsPaused) ?? false
  }

  private enum CodingKeys: String, CodingKey {
    case id, name, path, bookmark, tree, isEnabled, category, includesSubfolders, afterwards, moveTo, addsPaused
  }

  /// Whether it says where it is, on any system.
  public var hasPlace: Bool { !(path ?? "").isEmpty || !(tree ?? "").isEmpty }

  var tidied: WatchedFolder {
    var result = self
    result.name = String(name.prefix(255))
    return result
  }
}

/// What happens to a file once what's in it was added.
public enum WatchedFileAction: String, Sendable, Codable, CaseIterable {
  /// It stays where it is. Swirl remembers it, and doesn't add it again.
  case leave
  /// To the Trash where there is one, and deleted where there's none.
  case delete
  /// Into another folder, under a name that's free there.
  case move
}

/// A folder outside the watched one, the way each system names it.
public struct WatchedPlace: Sendable, Codable, Hashable {
  public var name: String
  public var path: String?
  public var bookmark: Data?
  public var tree: String?

  public init(name: String, path: String? = nil, bookmark: Data? = nil, tree: String? = nil) {
    self.name = name
    self.path = path
    self.bookmark = bookmark
    self.tree = tree
  }
}
