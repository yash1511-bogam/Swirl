import Foundation

/// What one look into a watched folder did, for the app to show and to tell.
public struct WatchReport: Sendable, Hashable {
  /// A file that was set aside, and why.
  public struct Aside: Sendable, Hashable {
    public var name: String
    public var reason: String
    public init(name: String, reason: String) {
      self.name = name
      self.reason = reason
    }
  }

  /// The names of what was added.
  public var added: [String] = []
  public var setAside: [Aside] = []
  /// What couldn't be done with files after they were taken in, in words.
  public var failures: [String] = []
  /// Why the folder couldn't be looked into, or nil.
  public var problem: String?
  /// Files that wait until they're complete, or until they may be tried again.
  public var waiting = 0
  /// When to look again for them, in seconds since 1970.
  public var again: Double?

  public init() {}
}

/// Keeps a `FolderWatch` for every watched folder, saves what they remember (`WatchMemory`), and runs a whole look into a
/// folder that has a path. Android's app takes the same steps one by one through the bridge: `plan`, `take`, `finished`.
public actor FolderWatching {
  /// Adds what a file has. The apps decide the options: the usual place, the folder's category, and where it came from.
  public typealias Adding = @Sendable (WatchedContents, WatchedFolder) async -> WatchAddResult

  /// How long a listing, a read and a move may take before the folder counts as not answering.
  static let listingTime: Double = 60
  static let fileTime: Double = 30

  private let storage: URL
  private var watches: [String: FolderWatch] = [:]
  private var loading: Task<(WatchMemory, Bool), Never>?
  private var isLoaded = false
  /// Folders that were watched when the memory turned out to be damaged.
  private var known: Set<String> = []
  private var damagedAt: Double?
  private var looking: Set<String> = []
  private var saving: Task<Void, Never>?
  private var isDirty = false

  /// - Parameter storage: Where the memory is kept, `WatchMemory.fileName` in the app's own folder.
  public init(storage: URL) { self.storage = storage }

  /// Reads what was remembered. `known` are the folders there are, which, if it can't be read, only note what they have now
  /// the next time, rather than add it all again.
  public func start(known ids: Set<String>) async {
    known = ids
    await loaded()
  }

  /// Forgets the folders that aren't watched any more.
  public func keep(only ids: Set<String>) async {
    await loaded()
    let gone = watches.keys.filter { !ids.contains($0) }
    guard !gone.isEmpty else { return }
    for id in gone { watches[id] = nil }
    scheduleSave()
  }

  /// Forgets what one folder took in, such as when the person chose another folder in its place.
  public func forget(_ id: String) async {
    await loaded()
    watches[id]?.forgetAll()
    scheduleSave()
  }

  /// The folders that Swirl made inside a watched one, which listings can leave out.
  public func ownFolders(of id: String) async -> Set<String> {
    await loaded()
    return watches[id]?.ownFolders ?? FolderWatch().ownFolders
  }

  /// What a folder remembers, for tests and for showing.
  public func memory(of id: String) async -> FolderMemory? {
    await loaded()
    return watches[id]?.memory
  }

  // MARK: Steps

  public func plan(_ folder: WatchedFolder, listing: WatchedListing, now: Double) async -> WatchPlan {
    await loaded()
    let plan = update(folder.id) { $0.plan(listing, for: folder, now: now) }
    scheduleSave()
    return plan
  }

  /// What was read of a file, added if it should be: what to do with it now, or nil for nothing; the name of what was
  /// added; and when to look at it again, while it waits.
  public func take(_ folder: WatchedFolder, entry: WatchedEntry, read: WatchRead, now: @Sendable () -> Double, adding: Adding) async -> (
    action: WatchAction?, added: String?, again: Double?
  ) {
    await loaded()
    var step = update(folder.id) { $0.take(entry, read, for: folder, now: now()) }
    var added: String?
    if case .add(let contents, let hash) = step {
      let result = await adding(contents, folder)
      if result == .taken { added = contents.title ?? entry.name }
      step = update(folder.id) { $0.added(entry, hash: hash, result, for: folder, now: now()) }
    }
    scheduleSave()
    switch step {
    case .act(let action): return (action, added, nil)
    case .wait: return (nil, added, watches[folder.id]?.nextLook(at: entry.path))
    case .skip, .add: return (nil, added, nil)
    }
  }

  public func finished(_ folder: WatchedFolder, entry: WatchedEntry, action: WatchAction, succeeded: Bool) async {
    await loaded()
    update(folder.id) { $0.finished(entry, action, succeeded: succeeded) }
    scheduleSave()
  }

  // MARK: A whole look

  /// Lists a folder with a path, reads what's ready, adds it and does with each file what the folder's setting says, as
  /// often as it takes to get through everything that's ready. Nothing happens while the same folder is being looked at.
  /// - Parameter target: The folder that `.move` names, opened by the app; nil when it can't be.
  public func look(
    _ folder: WatchedFolder, at local: LocalWatchedFolder, target: URL?, now: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 },
    adding: Adding
  ) async -> WatchReport {
    await loaded()
    var report = WatchReport()
    guard looking.insert(folder.id).inserted else { return report }
    defer { looking.remove(folder.id) }
    // A thousand files take ten rounds; this many is a folder that never stops getting new ones.
    for _ in 0..<100 {
      let own = watches[folder.id]?.ownFolders ?? FolderWatch().ownFolders
      let listing: WatchedListing
      do {
        listing = try await Self.blocking(within: Self.listingTime) { try local.list(includesSubfolders: folder.includesSubfolders, skipping: own) }
      } catch {
        report.problem = error.localizedDescription
        break
      }
      let plan = await self.plan(folder, listing: listing, now: now())
      report.waiting = plan.waiting
      report.again = plan.again
      for entry in plan.read {
        let limit = WatchedFileKind.of(entry.name)?.limit ?? WatchedContents.textLimit
        let read = (try? await Self.blocking(within: Self.fileTime) { local.read(entry, limit: limit) }) ?? .unreadable(WatchFolderProblem.timedOut.localizedDescription)
        let (action, added, again) = await take(folder, entry: entry, read: read, now: now, adding: adding)
        if let added { report.added.append(added) }
        if let again {
          report.waiting += 1
          report.again = min(report.again ?? again, again)
        }
        guard let action else { continue }
        var succeeded = true
        do {
          try await Self.blocking(within: Self.fileTime) { try local.perform(action, on: entry, target: target) }
        } catch {
          succeeded = false
          // A file that couldn't be set aside stays where it is, and still wasn't added for its reason.
          var why = error.localizedDescription
          if case .setAside(_, let reason) = action { why = reason + " " + why }
          report.failures.append(String(localized: "“\(entry.name)”: \(why)"))
        }
        if succeeded, case .setAside(_, let reason) = action { report.setAside.append(WatchReport.Aside(name: entry.name, reason: reason)) }
        await finished(folder, entry: entry, action: action, succeeded: succeeded)
      }
      // More that are ready wait for the next round; files that aren't ready yet are the app's to look at again.
      guard !plan.read.isEmpty, let again = plan.again, again <= now() else { break }
    }
    await flush()
    return report
  }

  /// Runs blocking file work on a thread of its own, and stops waiting after `seconds`: a server that went away can keep a
  /// call waiting for minutes. The call itself can't be stopped, and ends on its own later.
  static func blocking<T: Sendable>(within seconds: Double, _ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, any Error>) in
      let once = Locked(false)
      let finish: @Sendable (Result<T, any Error>) -> Void = { result in
        let isFirst = once.withLock { isDone in
          defer { isDone = true }
          return !isDone
        }
        if isFirst { continuation.resume(with: result) }
      }
      DispatchQueue.global(qos: .utility).async { finish(Result(catching: work)) }
      DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds) { finish(.failure(WatchFolderProblem.timedOut)) }
    }
  }

  // MARK: Memory

  @discardableResult
  private func update<R>(_ id: String, _ body: (inout FolderWatch) -> R) -> R {
    if watches[id] == nil {
      // After the memory was found damaged, what the folders have now was most likely taken in before.
      watches[id] = FolderWatch(memory: FolderMemory(relearnBefore: known.contains(id) ? damagedAt : nil))
    }
    return body(&watches[id]!)
  }

  private func loaded() async {
    if isLoaded { return }
    let task = loading ?? Task.detached { [storage] in Self.read(storage) }
    loading = task
    let (memory, isDamaged) = await task.value
    guard !isLoaded else { return }
    isLoaded = true
    if isDamaged { damagedAt = Date().timeIntervalSince1970 }
    for (id, folder) in memory.folders { watches[id] = FolderWatch(memory: folder) }
  }

  /// What was saved, and whether it was there but couldn't be read. A damaged file is kept aside.
  static func read(_ url: URL) -> (WatchMemory, Bool) {
    guard FileManager.default.fileExists(atPath: url.path) else { return (WatchMemory(), false) }
    if let data = try? Data(contentsOf: url), data.count <= 64 << 20, let memory = try? JSONDecoder().decode(WatchMemory.self, from: data) {
      return (memory, false)
    }
    let aside = url.deletingLastPathComponent().appending(path: "Watched Folders.damaged-\(Int(Date().timeIntervalSince1970)).json", directoryHint: .notDirectory)
    try? FileManager.default.moveItem(at: url, to: aside)
    return (WatchMemory(), true)
  }

  private func scheduleSave() {
    isDirty = true
    guard saving == nil else { return }
    saving = Task { [weak self] in
      try? await Task.sleep(for: .seconds(1))
      await self?.flush()
    }
  }

  /// Saves what's remembered now, such as before the app ends.
  public func flush() async {
    saving?.cancel()
    saving = nil
    guard isDirty, isLoaded else { return }
    isDirty = false
    var memory = WatchMemory()
    memory.folders = watches.mapValues(\.memory)
    guard let data = try? JSONEncoder().encode(memory) else { return }
    let url = storage
    do {
      try await Self.blocking(within: Self.fileTime) { try data.write(to: url, options: .atomic) }
    } catch {
      // Tried again with the next change.
      isDirty = true
    }
  }
}
