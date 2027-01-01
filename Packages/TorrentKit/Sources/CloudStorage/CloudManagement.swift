import Foundation
import Synchronization

/// What a service can do besides keeping files, so that the apps offer only that (`CloudDrive.capabilities`).
public struct CloudCapabilities: OptionSet, Sendable, Hashable, Codable {
  public let rawValue: Int
  public init(rawValue: Int) { self.rawValue = rawValue }

  public static let rename = CloudCapabilities(rawValue: 1 << 0)
  public static let move = CloudCapabilities(rawValue: 1 << 1)
  /// At the service, without going through this device. Copies to another connection always go through it (`CloudFileReader`).
  public static let copy = CloudCapabilities(rawValue: 1 << 2)
  public static let space = CloudCapabilities(rawValue: 1 << 3)
  public static let share = CloudCapabilities(rawValue: 1 << 4)
  public static let search = CloudCapabilities(rawValue: 1 << 5)
  /// Links to folders as well as to files.
  public static let shareFolders = CloudCapabilities(rawValue: 1 << 6)
  /// What's deleted goes to the service's bin first, where it can be brought back for a while.
  public static let trash = CloudCapabilities(rawValue: 1 << 7)

  /// Their names, as the Android bridge says them.
  public static let named: [(name: String, capability: CloudCapabilities)] = [
    ("rename", .rename), ("move", .move), ("copy", .copy), ("space", .space), ("share", .share), ("search", .search),
    ("shareFolders", .shareFolders), ("trash", .trash),
  ]

  public var names: [String] { Self.named.filter { contains($0.capability) }.map(\.name) }

  /// Names it doesn't know are left out.
  public init(names: some Sequence<String>) {
    let names = Set(names)
    self = Self.named.reduce(into: []) { if names.contains($1.name) { $0.insert($1.capability) } }
  }
}

/// How much room a storage has. Each is nil where the service doesn't say.
public struct CloudSpace: Codable, Sendable, Hashable {
  public var total: Int64?
  public var used: Int64?
  public var available: Int64?

  public init(total: Int64? = nil, used: Int64? = nil, available: Int64? = nil) {
    // Nothing a service says can be less than nothing.
    self.total = total.map { max($0, 0) }
    self.used = used.map { max($0, 0) }
    self.available = available.map { max($0, 0) }
  }

  /// What's free: as the service says, or what's left of the total.
  public var free: Int64? {
    if let available { return available }
    guard let total, let used else { return nil }
    return max(total - used, 0)
  }

  /// "12 GB free of 100 GB", for the browser. Nil when there's nothing to say.
  public var summary: String? {
    func bytes(_ count: Int64) -> String { ByteCountFormatter.string(fromByteCount: count, countStyle: .file) }
    switch (free, total, used) {
    case (let free?, let total?, _): return String(localized: "\(bytes(free)) free of \(bytes(total))")
    case (let free?, nil, _): return String(localized: "\(bytes(free)) free")
    case (nil, _, let used?): return String(localized: "\(bytes(used)) used")
    default: return nil
    }
  }
}

/// How long a link to a file lasts, where the service lets that be chosen (`CloudDrive.linkLifetimes`).
public enum CloudLinkLifetime: String, Codable, Sendable, CaseIterable, Identifiable {
  case hour, day, week, month, unlimited

  public var id: String { rawValue }

  /// Nil for links that last until they're removed at the service.
  public var duration: TimeInterval? {
    switch self {
    case .hour: 3600
    case .day: 86_400
    // The longest S3 allows for a signed address.
    case .week: 604_800
    case .month: 30 * 86_400
    case .unlimited: nil
    }
  }

  public var title: String {
    switch self {
    case .hour: String(localized: "One hour")
    case .day: String(localized: "One day")
    case .week: String(localized: "Seven days")
    case .month: String(localized: "30 days")
    case .unlimited: String(localized: "Until removed")
    }
  }

  /// When a link made now ends.
  public func end(from now: Date = .now) -> Date? { duration.map { now + $0 } }
}

/// Searching by name, the same way on every service.
public enum CloudSearch {
  /// The most that one search finds.
  public static let most = 500
  /// The most folders that a search walks through, on services that can't search by themselves, and how long it may take.
  static let folders = 2_000
  static let time: Duration = .seconds(90)

  /// What's searched for: without spaces around it, and short enough for every service. Nil if there's nothing.
  public static func query(_ text: String) -> String? {
    let text = text.trimmingCharacters(in: .whitespacesAndNewlines).filter { !$0.unicodeScalars.contains { $0.value < 32 || $0.value == 127 } }
    guard !text.isEmpty else { return nil }
    return String(text.prefix(200))
  }

  /// Whether a name has the text in it, whatever the case or accents, as people expect of a search field.
  public static func matches(_ name: String, _ text: String) -> Bool {
    name.range(of: text, options: [.caseInsensitive, .diacriticInsensitive]) != nil
  }
}

/// How many files one copy of a folder or one sync handles at most.
public enum CloudWalk {
  public static let most = 100_000
}

// MARK: What services can't do

extension CloudDrive {
  public var capabilities: CloudCapabilities { [] }
  public var linkLifetimes: [CloudLinkLifetime] { [] }
  public func rename(_ item: CloudItem, to name: String) async throws -> CloudItem { throw CloudError.unsupported }
  public func move(_ item: CloudItem, to folder: String) async throws -> CloudItem { throw CloudError.unsupported }
  public func copy(_ item: CloudItem, to folder: String) async throws -> CloudItem { throw CloudError.unsupported }
  public func space() async throws -> CloudSpace { throw CloudError.unsupported }
  public func shareLink(for item: CloudItem) async throws -> URL { throw CloudError.unsupported }
  /// Services whose links can't be given an end make the one they make.
  public func shareLink(for item: CloudItem, lasting lifetime: CloudLinkLifetime) async throws -> URL { try await shareLink(for: item) }
  public func search(_ text: String, in folder: String) async throws -> [CloudItem] { throw CloudError.unsupported }
}

// MARK: Shared by the services

extension CloudDrive {
  /// Where an item is once it has the new name, or nil if that's the name it has. Names that don't work everywhere are refused.
  func renamedPath(_ item: CloudItem, to name: String) throws -> String? {
    guard !item.path.isEmpty, CloudPath.isValidName(name), name == name.trimmingCharacters(in: .whitespacesAndNewlines) else {
      throw CloudError.invalidName
    }
    return name == item.name ? nil : CloudPath.join(CloudPath.parent(item.path), name)
  }

  /// Where an item goes in another folder, or nil if it's there already. A folder never goes into itself.
  func movedPath(_ item: CloudItem, into folder: String) throws -> String? {
    guard !item.path.isEmpty else { throw CloudError.invalidName }
    if item.isFolder, folder == item.path || folder.hasPrefix(item.path + "/") { throw CloudError.intoItself }
    return folder == CloudPath.parent(item.path) ? nil : CloudPath.join(folder, item.name)
  }

  /// Where a copy goes. In its own folder, its name is taken by the item itself.
  func copiedPath(_ item: CloudItem, into folder: String) throws -> String {
    guard let path = try movedPath(item, into: folder) else { throw CloudError.alreadyExists(item.name) }
    return path
  }

  /// Whether something other than `item` has this name in its folder, also something that's still on its way there, and
  /// whatever the case: some services don't tell "A" from "a".
  func isTaken(_ path: String, besides item: CloudItem? = nil) async throws -> Bool {
    let there: [CloudItem]
    do { there = try await list(CloudPath.parent(path)) } catch CloudError.notFound { return false }
    let name = CloudPath.name(path).lowercased()
    return CloudPath.taken(there.filter { $0.path != item?.path }).contains { $0.lowercased() == name }
  }

  /// Throws `alreadyExists` if the name is taken.
  func ensureFree(_ path: String, besides item: CloudItem? = nil) async throws {
    if try await isTaken(path, besides: item) { throw CloudError.alreadyExists(CloudPath.name(path)) }
  }

  /// The item as it's listed now, with its size and the service's identifier.
  func lookUp(_ path: String) async throws -> CloudItem {
    guard let item = try await list(CloudPath.parent(path)).first(where: { $0.path == path }) else { throw CloudError.notFound(CloudPath.name(path)) }
    return item
  }

  /// The same item somewhere else: what the service knows of it there, or what's known already.
  func moved(_ item: CloudItem, to path: String) async -> CloudItem {
    if let found = try? await lookUp(path) { return found }
    return CloudItem(path: path, isFolder: item.isFolder, size: item.size, modified: item.modified, remoteID: item.remoteID)
  }

  /// Looks through a folder and the folders inside it, nearest first, for services that can't search by themselves. It stops
  /// at `CloudSearch.most` results, after `CloudSearch.folders` folders or after `CloudSearch.time`.
  func searchByWalking(_ text: String, in folder: String) async throws -> [CloudItem] {
    guard let text = CloudSearch.query(text) else { return [] }
    let clock = ContinuousClock(), start = clock.now
    var found: [CloudItem] = [], waiting = [folder], index = 0
    while index < waiting.count, index < CloudSearch.folders, found.count < CloudSearch.most, clock.now - start < CloudSearch.time {
      try Task.checkCancellation()
      let current = waiting[index]
      index += 1
      let items: [CloudItem]
      do { items = try await list(current) } catch CloudError.notFound where current != folder {
        // A folder inside that's gone, or can't be read, doesn't stop the search.
        continue
      } catch CloudError.accessDenied where current != folder {
        continue
      }
      for item in items {
        if item.isFolder { waiting.append(item.path) }
        if CloudSearch.matches(item.name, text) { found.append(item) }
      }
    }
    return Array(found.prefix(CloudSearch.most))
  }

  /// Everything inside a folder, at any depth, files and folders, nearest first.
  /// - Throws: `CloudError.tooManyFiles` if there are more than `most`.
  public func everything(in folder: String, most: Int = CloudWalk.most) async throws -> [CloudItem] {
    var all: [CloudItem] = [], waiting = [folder], index = 0
    while index < waiting.count {
      try Task.checkCancellation()
      let items = try await list(waiting[index])
      index += 1
      for item in items {
        all.append(item)
        if item.isFolder { waiting.append(item.path) }
      }
      if all.count > most { throw CloudError.tooManyFiles(most) }
    }
    return all
  }
}

/// A value that several tasks change, one at a time.
final class Guarded<Value: Sendable>: Sendable {
  private let value: Mutex<Value>
  init(_ value: Value) { self.value = Mutex(value) }
  func withLock<Result: Sendable>(_ body: (inout Value) -> Result) -> Result { value.withLock { body(&$0) } }
}
