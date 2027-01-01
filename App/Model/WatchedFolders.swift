import Foundation
import Observation
import TorrentEngine

/// Watched folders as the apps see them, on every system: the folders in the settings (`AppSettings.watchedFolders`),
/// what each one did last, and adding what they bring. Which files count, when one is complete, what was added before and
/// what happens to a file then is decided by the engine's `FolderWatch`, the same way everywhere; what was taken in is
/// remembered in `WatchMemory.fileName`, which backups keep.
/// - Mac: FolderWatcher.swift looks at once when something changes (FSEvents), and regularly where no events come, such as
///   on network drives. Access to the folders lasts across restarts with security-scoped bookmarks.
/// - iPhone and iPad: apps can't watch folders in the background. Swirl looks when it opens, every half minute while it's
///   open, and when iOS lets it refresh in the background. The folders come from the Files app, with their bookmarks.
/// - Android: its app lists the folders it was given and reads their files (service/FolderWatch.kt), and the bridge takes the
///   same steps with them (Engine+WatchedFolders.swift), reporting each look with `note(_:for:)`.
/// - Swirl Server on Linux: folders have plain paths, and the engine's `PathFolderLooks` looks into them by itself, at once
///   when they change and every few seconds.
@Observable
@MainActor
final class WatchedFolderStore {
  /// What a folder did last, for its row.
  struct Status: Equatable {
    var lastLook: Date?
    /// Why it can't be looked into, or nil.
    var problem: String?
    /// Files that wait until they're complete.
    var waiting = 0
    /// What was added from it since Swirl started.
    var added = 0
    /// The last few that were added, the newest first.
    var recent: [String] = []
    /// The last few that were set aside, the newest first.
    var setAside: [WatchReport.Aside] = []
    /// What couldn't be done with files the last time, such as moving them.
    var failures: [String] = []
  }

  private(set) var statuses: [String: Status] = [:]
  /// The folders that are being looked into now.
  private(set) var looking: Set<String> = []

  /// Tells the person about files that couldn't be added, in each app's own way.
  @ObservationIgnored var onProblem: ((_ title: String, _ body: String) -> Void)?
  @ObservationIgnored let watching: FolderWatching
  @ObservationIgnored private let store: TorrentStore
  @ObservationIgnored private var hasStarted = false
  @ObservationIgnored private var hasFollowed = false
  @ObservationIgnored private var known: [String: WatchedFolder] = [:]
  @ObservationIgnored private var looksAgain: Set<String> = []
  @ObservationIgnored private var followUps: [String: Task<Void, Never>] = [:]
  @ObservationIgnored private var polling: Task<Void, Never>?
  #if os(Linux)
  @ObservationIgnored private var pathLooks: PathFolderLooks?
  #endif
  #if canImport(Darwin)
  /// The open folders by their IDs, and the ones the sandbox gave access to.
  private(set) var roots: [String: URL] = [:]
  @ObservationIgnored private var scoped: [String: URL] = [:]
  @ObservationIgnored private var targets: [String: URL] = [:]
  #endif

  init(store: TorrentStore, storageURL: URL) {
    self.store = store
    watching = FolderWatching(storage: storageURL)
  }

  private var settings: AppSettings { store.settings }
  var folders: [WatchedFolder] { settings.watchedFolders.folders }
  func folder(_ id: String) -> WatchedFolder? { settings.watchedFolders.folder(id) }

  /// Reads what was remembered, and looks into every folder.
  func start() {
    guard !hasStarted else { return }
    hasStarted = true
    let watching = self.watching
    let ids = Set(folders.map(\.id))
    follow()
    Task {
      await watching.start(known: ids)
      #if canImport(Darwin)
      lookAtAll()
      #elseif os(Linux)
      await startLookingByPath()
      #endif
    }
  }

  #if os(Linux)
  /// Swirl Server looks into the folders by their paths itself, as no app lists them there.
  private func startLookingByPath() async {
    let looks = PathFolderLooks(watching: watching, adding: adding) { [weak self] report, folder in await self?.note(report, for: folder) }
    pathLooks = looks
    await looks.follow(folders)
  }
  #endif

  /// Before the app ends.
  func stop() async {
    #if os(Linux)
    await pathLooks?.stop()
    #endif
    polling?.cancel()
    for task in followUps.values { task.cancel() }
    followUps = [:]
    await watching.flush()
  }

  // MARK: Editing

  func save(_ folder: WatchedFolder) {
    change { settings in
      if let index = settings.folders.firstIndex(where: { $0.id == folder.id }) { settings.folders[index] = folder } else { settings.folders.append(folder) }
    }
  }

  func remove(_ id: String) { change { $0.folders.removeAll { $0.id == id } } }

  private func change(_ edit: (inout WatchedFolderSettings) -> Void) {
    var copy = settings.watchedFolders
    edit(&copy)
    copy.version = WatchedFolderSettings.currentVersion
    let tidied = copy.tidied
    if tidied != settings.watchedFolders { settings.watchedFolders = tidied }
  }

  var canAddMore: Bool { folders.count < WatchedFolderSettings.maximumFolders }

  /// Forgets folders that are gone, whichever screen, app or backup took them away, and looks into new and changed ones.
  private func follow() {
    let current = withObservationTracking { settings.watchedFolders.folders } onChange: { [weak self] in
      Task { @MainActor [weak self] in self?.follow() }
    }
    let before = known
    known = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    // The first time, `start` looks into all of them, once what was remembered is read.
    let isFirst = !hasFollowed
    hasFollowed = true
    guard !isFirst, before != known else { return }
    let ids = Set(known.keys)
    if before.keys.contains(where: { !ids.contains($0) }) {
      statuses = statuses.filter { ids.contains($0.key) }
      #if canImport(Darwin)
      for id in before.keys where !ids.contains(id) { close(id) }
      #endif
      let watching = self.watching
      Task { await watching.keep(only: ids) }
    }
    #if os(Linux)
    let looks = pathLooks
    Task { await looks?.follow(current) }
    #endif
    #if canImport(Darwin)
    for folder in current where before[folder.id] != folder {
      if let old = before[folder.id], old.path != folder.path || old.moveTo != folder.moveTo { close(folder.id) }
      if folder.isEnabled { look(at: folder.id) }
    }
    #endif
  }

  // MARK: Adding

  /// The options for what a folder brings: the usual place, its category, paused if it says so, and where it came from, which
  /// the categories' rules can ask about.
  func options(for folder: WatchedFolder) -> AddTorrentOptions {
    var options = AddTorrentOptions()
    options.save(to: settings.downloadLocation)
    options.category = settings.categories.category(folder.category).map { CategoryChoice.category($0.id) } ?? .automatic
    options.source = .watchedFolder(folder.id)
    options.startPaused = folder.addsPaused
    return options
  }

  /// Adds what a file brings, nobody being there to choose its options. What's among the transfers already counts as taken.
  var adding: FolderWatching.Adding {
    let session = store.session
    return { [weak self] contents, folder in
      guard let options = await self?.options(for: folder) else { return .failed(String(localized: "Swirl is closing.")) }
      return await Self.add(contents, options: options, to: session)
    }
  }

  nonisolated static func add(_ contents: WatchedContents, options: AddTorrentOptions, to session: TorrentSession) async -> WatchAddResult {
    switch contents {
    case .torrent(let data, _):
      do {
        _ = try await session.add(torrentFile: data, options: options)
        return .taken
      } catch {
        return result(of: error)
      }
    case .links(let links):
      var results: [WatchAddResult] = []
      for link in links {
        do {
          _ = try await session.add(magnet: link, options: options)
          results.append(.taken)
        } catch {
          results.append(result(of: error))
        }
      }
      // Links that were added are taken again later as being there, so one that may still work is worth another try.
      if let failed = results.first(where: { if case .failed = $0 { true } else { false } }) { return failed }
      return results.contains(.taken) ? .taken : results.first ?? .taken
    case .nothing, .damaged: return .taken
    }
  }

  nonisolated static func result(of error: any Error) -> WatchAddResult {
    switch error {
    case SessionError.duplicate: .taken
    case SessionError.invalidTorrent(let why): .refused(why)
    case is MagnetLink.ParseError, is MetainfoError: .refused(error.localizedDescription)
    default: .failed(error.localizedDescription)
    }
  }

  // MARK: What looks did

  /// What a look did: for the folder's row, and a notification about what couldn't be added.
  func note(_ report: WatchReport, for folder: WatchedFolder) {
    let before = statuses[folder.id]
    var status = before ?? Status()
    status.lastLook = Date()
    status.problem = report.problem
    status.waiting = report.waiting
    status.added += report.added.count
    status.recent = Array((report.added.reversed() + status.recent).prefix(5))
    status.setAside = Array((report.setAside.reversed() + status.setAside).prefix(5))
    status.failures = Array(report.failures.prefix(5))
    statuses[folder.id] = status
    guard settings.notifyOnErrors else { return }
    if let aside = report.setAside.first, report.setAside.count == 1 {
      onProblem?(
        String(localized: "“\(aside.name)” Wasn’t Added"),
        String(localized: "\(aside.reason) It’s in “\(FolderWatch.notAddedFolderName)” in “\(folder.name)”."))
    } else if report.setAside.count > 1 {
      onProblem?(
        String(localized: "Some Files Weren’t Added"),
        String(localized: "Files set aside: \(report.setAside.count). They’re in “\(FolderWatch.notAddedFolderName)” in “\(folder.name)”."))
    }
    // Once, until the folder can be looked into again.
    if let problem = report.problem, before?.problem == nil { onProblem?(String(localized: "Swirl Can’t Look into “\(folder.name)”"), problem) }
  }

  #if canImport(Darwin)
  /// The words for a folder's row. Android's app has its own, from the `watchedFolders` event.
  func summary(of folder: WatchedFolder) -> String {
    guard folder.isEnabled else { return String(localized: "Off") }
    let status = statuses[folder.id]
    if let problem = status?.problem { return problem }
    if looking.contains(folder.id) { return String(localized: "Looking…") }
    var parts: [String] = []
    if let status, status.added > 0 { parts.append(String(localized: "Added: \(status.added)")) }
    if let status, status.waiting > 0 { parts.append(String(localized: "Waiting until complete: \(status.waiting)")) }
    if let date = status?.lastLook {
      // A value of its own, so that Android's word list finds the key (Android/tools/strings.py).
      let when = date.formatted(.relative(presentation: .named))
      parts.append(String(localized: "Looked \(when)"))
    } else {
      parts.append(String(localized: "Not looked into yet"))
    }
    return parts.joined(separator: " · ")
  }
  #endif

  /// A folder from a backup as this device can use it, or nil when it's another system's: Apple's devices and Swirl Server
  /// need its path, Android the folder that was picked there. Paths are mapped like the backup's other folders.
  nonisolated static func restored(_ folder: WatchedFolder, map: (String) -> String?) -> WatchedFolder? {
    var folder = folder
    #if os(Android)
    guard !(folder.tree ?? "").isEmpty else { return nil }
    if (folder.moveTo?.tree ?? "").isEmpty { folder.moveTo = nil }
    #else
    guard let path = folder.path, !path.isEmpty else { return nil }
    folder.path = map(path) ?? path
    if let target = folder.moveTo?.path, !target.isEmpty { folder.moveTo?.path = map(target) ?? target } else { folder.moveTo = nil }
    #endif
    return folder
  }

  #if canImport(Darwin)
  // MARK: Looking, where folders have paths

  #if os(macOS)
  private static let creation: URL.BookmarkCreationOptions = .withSecurityScope
  private static let resolution: URL.BookmarkResolutionOptions = .withSecurityScope
  #else
  // Folders from the Files app come with their access, which their bookmarks keep.
  private static let creation: URL.BookmarkCreationOptions = []
  private static let resolution: URL.BookmarkResolutionOptions = []
  #endif

  /// A folder the person picked: on a Mac with an open panel, on iPhone and iPad in the Files app. One that's watched already
  /// is given back as it is.
  @discardableResult
  func add(picked url: URL) -> WatchedFolder? {
    if let existing = folders.first(where: { $0.path == url.path }) { return existing }
    guard canAddMore else { return nil }
    var folder = WatchedFolder(name: url.lastPathComponent, path: url.path)
    keep(url, for: folder.id)
    folder.bookmark = try? url.bookmarkData(options: Self.creation, includingResourceValuesForKeys: nil, relativeTo: nil)
    save(folder)
    return folder
  }

  /// Another folder in a folder's place, or the same one again after Swirl lost access to it.
  func choose(_ id: String, picked url: URL) {
    guard var folder = folder(id) else { return }
    let isAnother = folder.path != url.path
    close(id)
    keep(url, for: id)
    folder.path = url.path
    folder.name = url.lastPathComponent
    folder.bookmark = try? url.bookmarkData(options: Self.creation, includingResourceValuesForKeys: nil, relativeTo: nil)
    statuses[id]?.problem = nil
    // What another folder has is new. The same one keeps what it remembers, so nothing in it is added twice.
    if isAnother {
      let watching = self.watching
      Task { await watching.forget(id) }
    }
    save(folder)
  }

  /// Where a folder's files go when they're moved, or nil for a folder inside it.
  func setMoveTarget(_ id: String, picked url: URL?) {
    guard var folder = folder(id) else { return }
    if let url {
      // A bookmark can only be made while the folder is open. It's opened again for each look.
      let isScoped = url.startAccessingSecurityScopedResource()
      defer { if isScoped { url.stopAccessingSecurityScopedResource() } }
      folder.moveTo = WatchedPlace(
        name: url.lastPathComponent, path: url.path, bookmark: try? url.bookmarkData(options: Self.creation, includingResourceValuesForKeys: nil, relativeTo: nil))
    } else {
      folder.moveTo = nil
    }
    save(folder)
  }

  private func keep(_ url: URL, for id: String) {
    roots[id] = url
    if url.startAccessingSecurityScopedResource() { scoped[id] = url }
  }

  private func close(_ id: String) {
    roots[id] = nil
    scoped.removeValue(forKey: id)?.stopAccessingSecurityScopedResource()
    targets.removeValue(forKey: id)?.stopAccessingSecurityScopedResource()
  }

  /// The folder with the sandbox's access, from its bookmark, which also finds it after it was moved or renamed. Nil if
  /// there's no way to it.
  func root(of folder: WatchedFolder) -> URL? {
    if let url = roots[folder.id] { return url }
    if let bookmark = folder.bookmark, case let (url, fresh)? = Self.resolve(bookmark) {
      keep(url, for: folder.id)
      if fresh != nil || url.path != folder.path {
        var moved = folder
        moved.path = url.path
        moved.bookmark = fresh ?? folder.bookmark
        save(moved)
      }
      return url
    }
    guard let path = folder.path else { return nil }
    let url = URL(filePath: path, directoryHint: .isDirectory)
    roots[folder.id] = url
    return url
  }

  private func target(of folder: WatchedFolder) -> URL? {
    if let url = targets[folder.id] { return url }
    guard let place = folder.moveTo else { return nil }
    if let bookmark = place.bookmark, case let (url, _)? = Self.resolve(bookmark) {
      if url.startAccessingSecurityScopedResource() { targets[folder.id] = url }
      return url
    }
    return place.path.map { URL(filePath: $0, directoryHint: .isDirectory) }
  }

  /// The URL a bookmark leads to, and a new bookmark when the old one is out of date.
  private static func resolve(_ bookmark: Data) -> (URL, Data?)? {
    var isStale = false
    guard let url = try? URL(resolvingBookmarkData: bookmark, options: resolution, relativeTo: nil, bookmarkDataIsStale: &isStale) else { return nil }
    guard isStale else { return (url, nil) }
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    return (url, try? url.bookmarkData(options: creation, includingResourceValuesForKeys: nil, relativeTo: nil))
  }

  /// Looks into a folder now. One that's being looked into is looked into again right after.
  func look(at id: String) {
    Task { await lookAndWait(id) }
  }

  /// Opens a folder again from its bookmark, such as after it was moved or its drive came back, and looks into it.
  func reopen(_ id: String) {
    if !looking.contains(id) { close(id) }
    look(at: id)
  }

  func lookAtAll() {
    for folder in folders where folder.isEnabled { look(at: folder.id) }
  }

  private func lookAndWait(_ id: String) async {
    guard let folder = folder(id), folder.isEnabled else { return }
    guard looking.insert(id).inserted else {
      looksAgain.insert(id)
      return
    }
    var report = WatchReport()
    if let root = root(of: folder) {
      let target = folder.afterwards == .move ? self.target(of: folder) : nil
      report = await watching.look(folder, at: LocalWatchedFolder(root: root), target: target, adding: adding)
    } else {
      report.problem = WatchFolderProblem.noAccess.localizedDescription
    }
    looking.remove(id)
    // Changed or taken away meanwhile.
    guard let current = self.folder(id) else { return }
    note(report, for: current)
    followUps[id]?.cancel()
    followUps[id] = nil
    if looksAgain.remove(id) != nil {
      look(at: id)
    } else if let again = report.again {
      // Files that aren't complete yet are looked at once they may be.
      let delay = min(max(again - Date().timeIntervalSince1970, 0.5), 3_600)
      followUps[id] = Task { [weak self] in
        try? await Task.sleep(for: .seconds(delay))
        guard !Task.isCancelled else { return }
        self?.followUps[id] = nil
        self?.look(at: id)
      }
    }
  }

  /// iPhone and iPad: looks now, and every half minute while Swirl is open. Apps there can't watch folders otherwise.
  func cameToFront() {
    lookAtAll()
    polling?.cancel()
    polling = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(30))
        guard !Task.isCancelled else { return }
        self?.lookAtAll()
      }
    }
  }

  func wentAway() {
    polling?.cancel()
    polling = nil
    let watching = self.watching
    Task { await watching.flush() }
  }

  /// A background refresh on iPhone and iPad: every folder, one after another, until all were looked into.
  func refresh() async {
    for folder in folders where folder.isEnabled {
      guard !Task.isCancelled else { return }
      await lookAndWait(folder.id)
    }
  }
  #endif
}
