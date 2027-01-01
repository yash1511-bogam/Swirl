import Foundation

/// Looks into watched folders that have plain paths by itself, where no app lists them and nothing says when they
/// change: Swirl Server on Linux. Each folder is looked into at once when it's added or changed, again every few seconds,
/// and as soon as files that weren't complete yet may be. What it finds goes through the same `FolderWatching` as on every
/// other system, so each file is added once, one that keeps failing is set aside, and each is left, deleted or moved as its
/// folder says.
public actor PathFolderLooks {
  /// Tells the app what a look did, for the folder's row.
  public typealias Report = @Sendable (WatchReport, WatchedFolder) async -> Void

  private let watching: FolderWatching
  private let adding: FolderWatching.Adding
  private let report: Report
  private let interval: Duration
  private let now: @Sendable () -> Double
  /// The folders that are on and have a path, by their IDs.
  private var folders: [String: WatchedFolder] = [:]
  private var looking: Set<String> = []
  /// Folders that changed or were asked for while they were being looked into.
  private var looksAgain: Set<String> = []
  private var followUps: [String: Task<Void, Never>] = [:]
  private var loop: Task<Void, Never>?

  /// - Parameters:
  ///   - interval: How often every folder is looked into, which tests make longer or shorter.
  ///   - now: Seconds since 1970, which tests choose.
  public init(
    watching: FolderWatching, interval: Duration = .seconds(10), now: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 },
    adding: @escaping FolderWatching.Adding, report: @escaping Report
  ) {
    self.watching = watching
    self.interval = interval
    self.now = now
    self.adding = adding
    self.report = report
  }

  /// The folders as the settings have them now. New and changed ones are looked into at once; those that went, were turned
  /// off or have no path any more aren't looked into from now on.
  public func follow(_ all: [WatchedFolder]) {
    let before = folders
    folders = Dictionary(all.filter { $0.isEnabled && !($0.path ?? "").isEmpty }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    for id in before.keys where folders[id] == nil { followUps.removeValue(forKey: id)?.cancel() }
    for (id, folder) in folders where before[id] != folder { look(at: id) }
    if loop == nil { startLoop() }
  }

  /// Looks into a folder now, or right after the look that's under way.
  public func look(at id: String) {
    guard folders[id] != nil else { return }
    guard looking.insert(id).inserted else {
      looksAgain.insert(id)
      return
    }
    Task { await lookAndWait(id) }
  }

  /// Stops looking, such as before the server ends.
  public func stop() {
    loop?.cancel()
    loop = nil
    for task in followUps.values { task.cancel() }
    followUps = [:]
    folders = [:]
    looksAgain = []
  }

  private func startLoop() {
    let interval = self.interval
    loop = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: interval)
        guard !Task.isCancelled, let self else { return }
        await self.lookAtAll()
      }
    }
  }

  private func lookAtAll() {
    for id in folders.keys { look(at: id) }
  }

  private func lookAndWait(_ id: String) async {
    guard let folder = folders[id], let path = folder.path, !path.isEmpty else {
      looking.remove(id)
      return
    }
    let root = URL(filePath: path, directoryHint: .isDirectory)
    // The folder `.move` names. Without one, files go to a folder inside this one.
    let target = folder.afterwards == .move ? folder.moveTo?.path.flatMap { $0.isEmpty ? nil : URL(filePath: $0, directoryHint: .isDirectory) } : nil
    let result = await watching.look(folder, at: LocalWatchedFolder(root: root), target: target, now: now, adding: adding)
    looking.remove(id)
    // Changed or taken away meanwhile.
    guard let current = folders[id] else { return }
    await report(result, current)
    followUps.removeValue(forKey: id)?.cancel()
    if looksAgain.remove(id) != nil { return look(at: id) }
    guard let again = result.again else { return }
    // Files that aren't complete yet are looked at once they may be.
    let delay = min(max(again - now(), 0.5), 3_600)
    followUps[id] = Task { [weak self] in
      try? await Task.sleep(for: .seconds(delay))
      guard !Task.isCancelled else { return }
      await self?.followedUp(id)
    }
  }

  private func followedUp(_ id: String) {
    followUps[id] = nil
    look(at: id)
  }
}
