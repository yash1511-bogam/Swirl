import Foundation
import TorrentCore

/// One file as a folder's listing shows it.
public struct WatchedEntry: Sendable, Hashable, Codable {
  /// Inside the watched folder, with "/" between folders.
  public var path: String
  public var size: Int64
  /// When it was last changed, in seconds since 1970.
  public var modified: Double

  public init(path: String, size: Int64, modified: Double) {
    self.path = path
    self.size = size
    self.modified = modified
  }

  public var name: String { path.split(separator: "/").last.map(String.init) ?? path }
}

/// What a look into a folder found: the files that may be for Swirl.
public struct WatchedListing: Sendable {
  public var entries: [WatchedEntry]
  /// False when a part couldn't be read or there was too much. Nothing is forgotten then for seeming gone.
  public var isComplete: Bool

  public init(entries: [WatchedEntry], isComplete: Bool) {
    self.entries = entries
    self.isComplete = isComplete
  }
}

/// What Swirl remembers of its watched folders, so that nothing is added twice, also after a restart. Saved as JSON with a
/// version in the app's own folder, which backups keep (`BackupPart.storeFiles`).
public struct WatchMemory: Sendable, Codable, Hashable {
  public static let currentVersion = 1
  public static let fileName = "Watched Folders.json"

  public var version = WatchMemory.currentVersion
  /// By the folder's ID.
  public var folders: [String: FolderMemory] = [:]

  public init() {}

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
    folders = try c.decodeIfPresent([String: FolderMemory].self, forKey: .folders) ?? [:]
  }

  private enum CodingKeys: String, CodingKey { case version, folders }
}

/// What one folder remembers.
public struct FolderMemory: Sendable, Codable, Hashable {
  /// The files in it that were taken in, by their paths in it. A file that's gone is forgotten, so that it's added again
  /// when it comes back.
  public var files: [String: RememberedFile] = [:]
  /// The folders that Swirl made in it, for files it moved there. It never looks into them.
  public var ownFolders: [String] = []
  /// Set when the memory couldn't be read: files changed before this time, in seconds since 1970, are only noted, so that
  /// nothing that was added before is added again.
  public var relearnBefore: Double?

  public init(relearnBefore: Double? = nil) { self.relearnBefore = relearnBefore }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    files = try c.decodeIfPresent([String: Lenient<RememberedFile>].self, forKey: .files)?.compactMapValues(\.value) ?? [:]
    ownFolders = try c.decodeIfPresent([String].self, forKey: .ownFolders) ?? []
    relearnBefore = try c.decodeIfPresent(Double.self, forKey: .relearnBefore)
  }

  private enum CodingKeys: String, CodingKey { case files, ownFolders, relearnBefore }
}

public struct RememberedFile: Sendable, Codable, Hashable {
  public enum Outcome: String, Sendable, Codable {
    /// What's in it is among the transfers, or was when it was added.
    case added
    /// It's damaged, and couldn't be moved aside.
    case damaged
    /// There's nothing for Swirl in it.
    case nothing
  }

  public var size: Int64
  public var modified: Double
  /// SHA-256 of what was in it, in hex.
  public var hash: String
  public var outcome: Outcome
  /// When it was taken in, in seconds since 1970.
  public var date: Double

  public init(size: Int64, modified: Double, hash: String, outcome: Outcome, date: Double) {
    self.size = size
    self.modified = modified
    self.hash = hash
    self.outcome = outcome
    self.date = date
  }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    size = try c.decode(Int64.self, forKey: .size)
    modified = try c.decode(Double.self, forKey: .modified)
    hash = try c.decodeIfPresent(String.self, forKey: .hash) ?? ""
    // What a later version adds counts as added, so that nothing is added twice.
    outcome = (try? c.decode(Outcome.self, forKey: .outcome)) ?? .added
    date = try c.decodeIfPresent(Double.self, forKey: .date) ?? 0
  }

  private enum CodingKeys: String, CodingKey { case size, modified, hash, outcome, date }
}

/// What reading a file gave.
public enum WatchRead: Sendable, Hashable {
  case data(Data)
  /// It changed while it was read, so it isn't complete yet.
  case changed
  case tooLarge
  /// In the system's words.
  case unreadable(String)
}

/// What to read now, and when to look again.
public struct WatchPlan: Sendable, Hashable {
  public var read: [WatchedEntry] = []
  /// When files that aren't ready yet should be looked at again, in seconds since 1970. Nil when nothing waits.
  public var again: Double?
  /// Files that wait until they stay the same, or until they may be tried again.
  public var waiting = 0
}

/// What to do next with a file that was read.
public enum WatchStep: Sendable, Hashable {
  /// Nothing now. It's looked at again later.
  case wait
  /// Nothing, until it changes.
  case skip
  /// Add what's in it, then say how that went with `FolderWatch.added`.
  case add(WatchedContents, hash: String)
  /// Do this with the file, then say whether it worked with `FolderWatch.finished`.
  case act(WatchAction)
}

/// What happens to a file after it was taken in, or set aside.
public enum WatchAction: Sendable, Hashable {
  case leave
  /// To the Trash where there is one, and deleted where there's none.
  case delete
  /// Into the folder of this name inside the watched one, which `FolderWatch` never looks into, under a name that's free.
  case moveInside(String)
  /// Into another folder, under a name that's free there.
  case move(WatchedPlace)
  /// Into the folder of this name inside the watched one, under a name that's free there, with a text beside it that says
  /// why: named like the file with ".txt" added, and with `FolderWatch.note`.
  case setAside(folder: String, reason: String)
}

/// How adding what a file has went.
public enum WatchAddResult: Sendable, Hashable {
  /// It's among the transfers now, also when it was there before.
  case taken
  /// The engine says it can't be added, in its words. It's set aside.
  case refused(String)
  /// It couldn't be added now, for a reason that may pass, such as a folder that isn't there. It's tried again later.
  case failed(String)
}

/// Everything about one watched folder that's decided the same way on every system: which files count, when one is complete,
/// what was added before, and what happens to a file then. The apps only list the folder, read its files, add what this says
/// and move files: Apple's devices with `LocalWatchedFolder` and `FolderWatching.look`, Android's app through the bridge.
///
/// A file is read once it stayed the same for `settleTime`, and only counts once it parses: a file that doesn't, and may still
/// be being written, gets `parsePatience`. Files are known by their path and the SHA-256 of what's in them, so a file that's
/// left in place, or a copy of it, isn't added again. Damaged files are set aside once, with a note that says why.
public struct FolderWatch: Sendable {
  /// How long a file has to stay the same before it's read, in seconds.
  public static let settleTime: Double = 2
  /// How long a file that doesn't parse may still be being written, before it counts as damaged.
  public static let parsePatience: Double = 30
  /// A text file whose last line has no end yet may still grow.
  public static let lineGrace: Double = 10
  /// Files handed out in one plan. The next plan follows at once, so a thousand files at once are all taken in.
  public static let readsPerPlan = 100
  /// A listing is only looked at this far.
  public static let maximumEntries = 10_000
  /// Files remembered per folder: more than a listing has, so nothing that's still there is forgotten.
  public static let maximumRemembered = 20_000
  /// How often adding is tried when it fails for a reason that may pass.
  public static let maximumTries = 3
  /// A file handed out to be read that never came back, such as when the app was ended, is handed out again after this.
  public static let abandonedAfter: Double = 600
  /// A file changed this far in the future has a wrong clock behind it, such as a server's, and its time isn't waited for.
  static let skew: Double = 60

  /// The folder inside the watched one for files that were added, when they're moved and no other folder was chosen.
  public static var addedFolderName: String { String(localized: "Added to Swirl") }
  /// The folder inside the watched one for files that couldn't be added.
  public static var notAddedFolderName: String { String(localized: "Not Added to Swirl") }

  /// The text beside a file that was set aside.
  public static func note(for name: String, reason: String) -> String {
    String(localized: "Swirl didn’t add “\(name)”. \(reason)") + "\n"
  }

  public private(set) var memory: FolderMemory
  private var sightings: [String: Sighting] = [:]
  private var handedOut: [String: Double] = [:]
  /// The paths of what's remembered, by the hash of what's in them.
  private var byHash: [String: Set<String>] = [:]

  /// A file as it was first seen in this state, and how often it was tried.
  struct Sighting: Sendable {
    var size: Int64
    var modified: Double
    var since: Double
    var tries = 0
    var notBefore: Double = 0
  }

  public init(memory: FolderMemory = FolderMemory()) {
    self.memory = memory
    for (path, file) in memory.files { byHash[file.hash, default: []].insert(path) }
  }

  /// The folders it never looks into: the ones it made, and the ones it would make now.
  public var ownFolders: Set<String> { Set(memory.ownFolders + [Self.addedFolderName, Self.notAddedFolderName]) }

  /// What kind of file this is for Swirl, if it's one that counts in this folder. Paths that would lead out of the folder,
  /// hidden folders and Swirl's own folders don't count.
  public static func kind(of path: String, in folder: WatchedFolder, own: Set<String>) -> WatchedFileKind? {
    let parts = path.split(separator: "/", omittingEmptySubsequences: false)
    guard let name = parts.last, !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return nil }
    if parts.count > 1 {
      guard folder.includesSubfolders, parts.count <= LocalWatchedFolder.maximumDepth + 1, !own.contains(String(parts[0])) else { return nil }
      guard !parts.dropLast().contains(where: { $0.hasPrefix(".") }) else { return nil }
    }
    return WatchedFileKind.of(String(name))
  }

  // MARK: Planning

  /// Which files to read now. Files are only read once they stayed the same for a while, and what's known isn't read again.
  public mutating func plan(_ listing: WatchedListing, for folder: WatchedFolder, now: Double) -> WatchPlan {
    let own = ownFolders
    var present = Set<String>()
    var ready: [WatchedEntry] = []
    var plan = WatchPlan()
    func soon(_ time: Double) { plan.again = min(plan.again ?? time, time) }
    for entry in listing.entries.prefix(Self.maximumEntries) {
      guard Self.kind(of: entry.path, in: folder, own: own) != nil, present.insert(entry.path).inserted else { continue }
      if let known = memory.files[entry.path], known.size == entry.size, known.modified == entry.modified { continue }
      if let given = handedOut[entry.path], now - given < Self.abandonedAfter { continue }
      guard let sighting = sightings[entry.path], sighting.size == entry.size, sighting.modified == entry.modified else {
        sightings[entry.path] = Sighting(size: entry.size, modified: entry.modified, since: now)
        plan.waiting += 1
        soon(now + Self.settleTime)
        continue
      }
      // The same for a while, and not changed just now either. A clock far ahead isn't waited for.
      var readyAt = max(sighting.since + Self.settleTime, sighting.notBefore)
      if entry.modified <= now + Self.skew { readyAt = max(readyAt, entry.modified + Self.settleTime) }
      // An empty file is mostly one that's just being made. Only one that stays empty is looked at.
      if entry.size == 0 { readyAt = max(readyAt, sighting.since + Self.parsePatience) }
      if now < readyAt {
        plan.waiting += 1
        soon(readyAt)
        continue
      }
      ready.append(entry)
    }
    // What's gone isn't remembered any more, so that it's added again if it comes back. Only after a listing that saw
    // everything, and only in the part of the folder that it looked at.
    if listing.isComplete {
      for path in Array(memory.files.keys) where !present.contains(path) && (folder.includesSubfolders || !path.contains("/")) { forget(path) }
      if memory.relearnBefore != nil, plan.waiting == 0, ready.isEmpty { memory.relearnBefore = nil }
    }
    sightings = sightings.filter { present.contains($0.key) }
    handedOut = handedOut.filter { present.contains($0.key) && now - $0.value < Self.abandonedAfter }
    // In the order they came, so that a series arrives in its order.
    ready.sort { $0.modified != $1.modified ? $0.modified < $1.modified : $0.path < $1.path }
    plan.read = Array(ready.prefix(Self.readsPerPlan))
    for entry in plan.read { handedOut[entry.path] = now }
    if ready.count > plan.read.count {
      plan.waiting += ready.count - plan.read.count
      soon(now)
    }
    return plan
  }

  // MARK: Taking files in

  /// What a file that was read has, and what to do with it.
  public mutating func take(_ entry: WatchedEntry, _ read: WatchRead, for folder: WatchedFolder, now: Double) -> WatchStep {
    handedOut[entry.path] = nil
    guard let kind = Self.kind(of: entry.path, in: folder, own: ownFolders) else { return .skip }
    var sighting = sightings[entry.path] ?? Sighting(size: entry.size, modified: entry.modified, since: now)
    switch read {
    case .changed:
      // A sighting that fits no file, so that it starts again.
      sightings[entry.path] = Sighting(size: -1, modified: -1, since: now)
      return .wait
    case .tooLarge:
      if kind == .text {
        remember(entry, hash: "", .nothing, now: now)
        return .skip
      }
      return setAside(entry, hash: "", .tooLarge, now: now)
    case .unreadable(let why):
      return tryAgain(entry, &sighting, now: now) ?? setAside(entry, hash: "", .unreadable(why), now: now)
    case .data(let data):
      let hash = Hashing.sha256(data).hexString
      let contents = WatchedContents.read(data, kind: kind)
      let unchanged = now - sighting.since
      switch contents {
      case .nothing:
        sightings[entry.path] = nil
        remember(entry, hash: hash, .nothing, now: now)
        return .skip
      case .damaged(let problem):
        // Something that writes slowly, with pauses, may not be done with it yet.
        if problem.mayBeUnfinished, unchanged < Self.parsePatience {
          sighting.notBefore = sighting.since + Self.parsePatience
          sightings[entry.path] = sighting
          return .wait
        }
        return setAside(entry, hash: hash, problem, now: now)
      case .torrent, .links:
        if kind != .torrent, data.last != 0x0A, data.last != 0x0D, unchanged < Self.lineGrace {
          sighting.notBefore = sighting.since + Self.lineGrace
          sightings[entry.path] = sighting
          return .wait
        }
        if let before = memory.relearnBefore, entry.modified < before {
          sightings[entry.path] = nil
          remember(entry, hash: hash, .added, now: now)
          return .skip
        }
        // The same as something taken in from this folder that's still there: a copy, or the same file touched again.
        if byHash[hash]?.contains(where: { memory.files[$0]?.outcome == .added }) == true {
          sightings[entry.path] = nil
          remember(entry, hash: hash, .added, now: now)
          return .act(action(for: folder))
        }
        sightings[entry.path] = sighting
        return .add(contents, hash: hash)
      }
    }
  }

  /// How adding went, and what to do with the file now.
  public mutating func added(_ entry: WatchedEntry, hash: String, _ result: WatchAddResult, for folder: WatchedFolder, now: Double) -> WatchStep {
    switch result {
    case .taken:
      sightings[entry.path] = nil
      remember(entry, hash: hash, .added, now: now)
      return .act(action(for: folder))
    case .refused(let why): return setAside(entry, hash: hash, .notAdded(why), now: now)
    case .failed(let why):
      var sighting = sightings[entry.path] ?? Sighting(size: entry.size, modified: entry.modified, since: now)
      return tryAgain(entry, &sighting, now: now) ?? setAside(entry, hash: hash, .notAdded(why), now: now)
    }
  }

  /// After the app did what `act` said. A file that was moved, deleted or set aside is forgotten, so that it's added again
  /// if it comes back. One that couldn't be stays remembered, so that it isn't tried again until it changes.
  public mutating func finished(_ entry: WatchedEntry, _ action: WatchAction, succeeded: Bool) {
    guard succeeded, action != .leave else { return }
    forget(entry.path)
  }

  /// When a file that waits may be read, in seconds since 1970, or nil when nothing is known of it.
  public func nextLook(at path: String) -> Double? {
    guard let sighting = sightings[path] else { return nil }
    return max(sighting.since + Self.settleTime, sighting.notBefore)
  }

  /// Forgets every file, such as when the person chose another folder in its place.
  public mutating func forgetAll() {
    memory.files = [:]
    byHash = [:]
    sightings = [:]
  }

  private mutating func action(for folder: WatchedFolder) -> WatchAction {
    switch folder.afterwards {
    case .leave: return .leave
    case .delete: return .delete
    case .move:
      if let place = folder.moveTo { return .move(place) }
      return .moveInside(own(Self.addedFolderName))
    }
  }

  private mutating func setAside(_ entry: WatchedEntry, hash: String, _ problem: WatchProblem, now: Double) -> WatchStep {
    sightings[entry.path] = nil
    remember(entry, hash: hash, .damaged, now: now)
    return .act(.setAside(folder: own(Self.notAddedFolderName), reason: problem.explanation))
  }

  /// Waits longer after each try, or nil once it was tried often enough.
  private mutating func tryAgain(_ entry: WatchedEntry, _ sighting: inout Sighting, now: Double) -> WatchStep? {
    sighting.tries += 1
    guard sighting.tries < Self.maximumTries else { return nil }
    sighting.notBefore = now + (sighting.tries == 1 ? 60 : 600)
    sightings[entry.path] = sighting
    return .wait
  }

  /// Notes a folder that Swirl makes inside the watched one, so that it's never looked into, also under another language.
  private mutating func own(_ name: String) -> String {
    if !memory.ownFolders.contains(name), memory.ownFolders.count < 20 { memory.ownFolders.append(name) }
    return name
  }

  private mutating func remember(_ entry: WatchedEntry, hash: String, _ outcome: RememberedFile.Outcome, now: Double) {
    forget(entry.path)
    memory.files[entry.path] = RememberedFile(size: entry.size, modified: entry.modified, hash: hash, outcome: outcome, date: now)
    byHash[hash, default: []].insert(entry.path)
    guard memory.files.count > Self.maximumRemembered else { return }
    // The oldest go first, a tenth at a time.
    let oldest = memory.files.sorted { $0.value.date < $1.value.date }.prefix(Self.maximumRemembered / 10).map(\.key)
    for path in oldest { forget(path) }
  }

  private mutating func forget(_ path: String) {
    guard let old = memory.files.removeValue(forKey: path) else { return }
    byHash[old.hash]?.remove(path)
    if byHash[old.hash]?.isEmpty == true { byHash[old.hash] = nil }
  }
}
