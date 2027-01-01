import Foundation
import Testing

@testable import TorrentEngine

/// Swirl Server's watched folders have plain paths, which it looks into by itself: every file is added once, however
/// often it looks, and what the folder says happens to it afterwards. The clock is the test's, so nothing waits for real.
@Suite("Watched folders with plain paths", .serialized, .timeLimit(.minutes(2)))
struct PathFolderLooksTests {
  /// Deleting isn't tried here: on a Mac it puts the files in the person's Trash.
  @Test(arguments: [WatchedFileAction.move, .leave]) func addsEveryFileOnceAndDoesWhatTheFolderSays(_ afterwards: WatchedFileAction) async throws {
    let base = FileManager.default.temporaryDirectory.appending(path: "SwirlPathFolders-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: base) }
    let root = base.appending(path: "Watched", directoryHint: .isDirectory), done = base.appending(path: "Done", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: done, withIntermediateDirectories: true)
    let names = (1...5).map { "\($0).magnet" }
    for (index, name) in names.enumerated() {
      let hash = String(repeating: String(index + 1), count: 40)
      try Data("magnet:?xt=urn:btih:\(hash)\n".utf8).write(to: root.appending(path: name))
    }
    var folder = WatchedFolder(name: "Watched", path: root.path)
    folder.afterwards = afterwards
    if afterwards == .move { folder.moveTo = WatchedPlace(name: "Done", path: done.path) }

    let clock = Locked(Date().timeIntervalSince1970 + 3_600)
    let added = Locked<[String]>([])
    let reports = Locked<[WatchReport]>([])
    let watching = FolderWatching(storage: base.appending(path: WatchMemory.fileName))
    await watching.start(known: [folder.id])
    let adding: FolderWatching.Adding = { contents, _ in
      if case .links(let links) = contents { added.withLock { $0 += links } }
      return .taken
    }
    let looks = PathFolderLooks(watching: watching, interval: .seconds(3_600), now: { clock.withLock { $0 } }, adding: adding) { report, _ in
      reports.withLock { $0.append(report) }
    }
    defer { Task { await looks.stop() } }
    // The first look sees the files; they're read once they stayed the same for a while.
    await looks.follow([folder])
    try await Self.wait { reports.withLock { $0.count } >= 1 }
    #expect(added.withLock { $0.isEmpty })
    for round in 2...4 {
      clock.withLock { $0 += FolderWatch.settleTime + 1 }
      await looks.look(at: folder.id)
      try await Self.wait { reports.withLock { $0.count } >= round }
    }
    // Each one once, however often it looked.
    #expect(added.withLock { $0.count } == names.count)
    let left = Set((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [])
    let moved = Set((try? FileManager.default.contentsOfDirectory(atPath: done.path)) ?? [])
    switch afterwards {
    case .move: #expect(moved == Set(names) && left.isDisjoint(with: names))
    case .delete: #expect(left.isDisjoint(with: names) && moved.isEmpty)
    case .leave: #expect(Set(names).isSubset(of: left))
    }
    #expect(reports.withLock { $0.allSatisfy { $0.problem == nil && $0.failures.isEmpty } })
    await looks.stop()
  }

  @Test func onlyFoldersThatAreOnAndHaveAPathAreLookedInto() async throws {
    let base = FileManager.default.temporaryDirectory.appending(path: "SwirlPathFolders-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: base) }
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let reports = Locked<[String]>([])
    let watching = FolderWatching(storage: base.appending(path: WatchMemory.fileName))
    let looks = PathFolderLooks(watching: watching, interval: .seconds(3_600), adding: { _, _ in .taken }) { _, folder in
      reports.withLock { $0.append(folder.id) }
    }
    defer { Task { await looks.stop() } }
    var off = WatchedFolder(name: "Off", path: base.path)
    off.isEnabled = false
    let android = WatchedFolder(name: "Picked", tree: "content://tree/1")
    let on = WatchedFolder(name: "On", path: base.appending(path: "Missing").path)
    await looks.follow([off, android, on])
    try await Self.wait { !reports.withLock { $0.isEmpty } }
    // A folder that isn't there says so, and is looked into again later.
    #expect(reports.withLock { $0 } == [on.id])
    await looks.stop()
  }

  /// Waits for something that happens on its own soon, for ten seconds at most.
  private static func wait(_ condition: @Sendable () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !condition() {
      guard ContinuousClock.now < deadline else { return }
      try await Task.sleep(for: .milliseconds(5))
    }
  }
}
