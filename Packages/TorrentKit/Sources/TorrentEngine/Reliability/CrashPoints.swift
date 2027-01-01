import Foundation
import Synchronization

/// The steps of writing, moving, uploading and saving where a test can make Swirl stop as if the app died there.
///
/// When an armed point is reached, everything in the test's folder is copied aside at that moment, as a crash or a forced
/// quit would leave it on the disk, and the test starts the engine again from that copy and checks that nothing that was
/// confirmed is lost, nothing is counted twice, and every move or journal is finished or undone. Writes in the folder wait
/// while the copy is made, so it never holds half of one, which a crash can't make either. Only debug builds have the hook:
/// in release builds every call below is empty.
enum CrashPoint: String, CaseIterable, Sendable {
  /// Blocks are in their files, which aren't synced, and the library doesn't know them.
  case blocksWritten = "write.blocks"
  /// What was checked is on the disk, and the library isn't told yet.
  case dataSynced = "write.synced"
  /// The library has the progress.
  case progressRecorded = "write.recorded"
  /// A new transfer is in the library, and its files weren't looked for yet.
  case transferAdded = "save.added"
  /// A transfer is gone from the library, and its files aren't deleted yet.
  case transferRemoved = "save.removed"
  /// A move is noted in the library, and nothing moved yet.
  case moveNoted = "move.noted"
  /// The copy on the other disk is complete under its hidden name.
  case moveCopied = "move.copied"
  /// The copy has its name, and the original is still there.
  case moveNamed = "move.named"
  /// The original is gone, and the library still has the old place.
  case moveOriginalRemoved = "move.removed"
  /// The library has the new place, and the note of the move is still there.
  case moveRecorded = "move.recorded"
  /// Parts reached the cloud since the last record, which doesn't have them yet.
  case uploadSent = "upload.sent"
  /// The library has how far the upload got, with the service's checkpoint.
  case uploadRecorded = "upload.recorded"
}

#if DEBUG
/// One crash a test is waiting for: a point, the folder it watches, and where the copy of that folder goes.
final class CrashArming: @unchecked Sendable {
  let point: CrashPoint
  /// The folder, with a slash at its end, as it was given and with its links resolved.
  let roots: [String]
  let root: URL
  let snapshot: URL
  /// Moves inside the folder copy their files as between two disks, so that one disk is enough for the test.
  let actsAsOtherDisk: Bool
  /// Writes in the folder hold it while they run, and the copy holds it while it's made. A thread that reaches a point while
  /// it writes there holds it already.
  fileprivate let lock = NSRecursiveLock()
  private let state: Mutex<(left: Int, fired: Bool, problem: String?)>

  fileprivate init(_ point: CrashPoint, root: URL, hit: Int, actsAsOtherDisk: Bool) {
    self.point = point
    self.root = root
    let paths = [root.standardizedFileURL.path, root.resolvingSymlinksInPath().standardizedFileURL.path]
    roots = Array(Set(paths.map { $0.hasSuffix("/") ? $0 : $0 + "/" }))
    snapshot = root.deletingLastPathComponent().appending(path: ".\(root.lastPathComponent).crash-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
    self.actsAsOtherDisk = actsAsOtherDisk
    state = Mutex<(left: Int, fired: Bool, problem: String?)>((left: max(hit, 1), fired: false, problem: nil))
  }

  func covers(_ path: String) -> Bool {
    let path = URL(filePath: path).standardizedFileURL.path
    return roots.contains { path.hasPrefix($0) || path + "/" == $0 }
  }

  /// Whether the crash happened, and the copy is ready.
  var hasFired: Bool { state.withLock { $0.fired } }

  /// Why the copy couldn't be made, if it couldn't.
  var problem: String? { state.withLock { $0.problem } }

  /// Waits until the point was reached, at most `limit`.
  func waitUntilFired(atMost limit: Duration = .seconds(60)) async -> Bool {
    let deadline = ContinuousClock.now + limit
    while ContinuousClock.now < deadline {
      if hasFired { return true }
      try? await Task.sleep(for: .milliseconds(20))
    }
    return hasFired
  }

  /// Puts the copy where the folder was, once whatever ran in it was shut down: what the next start finds is what the
  /// crash left. Throws if the point was never reached.
  func restore() throws {
    guard hasFired, problem == nil else { throw CocoaError(.fileNoSuchFile) }
    let files = FileManager.default
    try? files.removeItem(at: root)
    try files.moveItem(at: snapshot, to: root)
  }

  /// Stops watching, and removes a copy that's left.
  func disarm() {
    CrashPoints.remove(self)
    try? FileManager.default.removeItem(at: snapshot)
  }

  fileprivate func reached(_ point: CrashPoint) {
    guard point == self.point else { return }
    lock.lock()
    defer { lock.unlock() }
    let isNow = state.withLock { state -> Bool in
      guard !state.fired else { return false }
      state.left -= 1
      return state.left == 0
    }
    guard isNow else { return }
    let problem = Self.copy(root, to: snapshot)
    state.withLock {
      $0.fired = true
      $0.problem = problem
    }
  }

  /// The folder as it is now, without SQLite's shared memory, which belongs to the connections that are open and is made
  /// again by the next one.
  private static func copy(_ from: URL, to: URL) -> String? {
    let files = FileManager.default
    do {
      try? files.removeItem(at: to)
      try files.createDirectory(at: to, withIntermediateDirectories: true)
      for name in try files.contentsOfDirectory(atPath: from.path) where !name.hasSuffix("-shm") && !name.contains(".crash-") {
        try files.copyItem(at: from.appending(path: name), to: to.appending(path: name))
      }
      return nil
    } catch {
      return String(describing: error)
    }
  }
}

/// Held by a write in a watched folder until it's done: see `CrashPoints.writing`.
struct CrashHold {
  fileprivate let arming: CrashArming
  func end() { arming.lock.unlock() }
}

enum CrashPoints {
  private static let armings = Mutex<[CrashArming]>([])

  /// Makes the `hit`th time that `point` is reached in `root` the crash. Disarm it when the test is done.
  static func arm(_ point: CrashPoint, under root: URL, hit: Int = 1, actsAsOtherDisk: Bool = false) -> CrashArming {
    let arming = CrashArming(point, root: root, hit: hit, actsAsOtherDisk: actsAsOtherDisk)
    armings.withLock { $0.append(arming) }
    return arming
  }

  fileprivate static func remove(_ arming: CrashArming) { armings.withLock { $0.removeAll { $0 === arming } } }

  private static func matching(_ path: () -> String) -> [CrashArming] {
    let all = armings.withLock { $0 }
    guard !all.isEmpty else { return [] }
    let path = path()
    return all.filter { $0.covers(path) }
  }

  /// The engine passes a step of its work in the folder `path` is in.
  static func reach(_ point: CrashPoint, at path: @autoclosure () -> String) {
    for arming in matching(path) { arming.reached(point) }
  }

  /// A write to `path` begins: it ends with `end()` on what this returns. Nil if no test watches there.
  static func writing(at path: @autoclosure () -> String) -> CrashHold? {
    guard let arming = matching(path).first else { return nil }
    arming.lock.lock()
    return CrashHold(arming: arming)
  }

  /// Whether a move to `path` copies its files as it would to another disk, for tests on a single one.
  static func isAnotherDisk(_ path: @autoclosure () -> String) -> Bool { matching(path).contains { $0.actsAsOtherDisk } }
}
#else
struct CrashHold {
  func end() {}
}

enum CrashPoints {
  @inline(__always) static func reach(_ point: CrashPoint, at path: @autoclosure () -> String) {}
  @inline(__always) static func writing(at path: @autoclosure () -> String) -> CrashHold? { nil }
  @inline(__always) static func isAnotherDisk(_ path: @autoclosure () -> String) -> Bool { false }
}
#endif
