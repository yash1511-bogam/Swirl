#if os(Android)
import Android
#elseif os(Linux)
import Glibc
#else
import Darwin
#endif
import Foundation
import Synchronization

/// A lock on a file in a folder that one process at a time holds. It's `flock`, which the system lets go of when the process
/// ends, however it ends, so a holder that crashed never keeps the next one out. Programs that the holder starts don't get it.
///
/// Whoever holds it writes a short note into the file that says who it is, so that whoever waits can tell the person. The note
/// only counts while the lock is held.
public final class FolderLock: Sendable {
  /// Who holds a lock.
  public enum Holder: String, Sendable, Codable, Hashable {
    /// An app with windows.
    case app
    /// The Mac's background part, which runs without windows.
    case background
    /// Swirl Server.
    case server
  }

  /// What the holder wrote into the lock's file.
  public struct Note: Sendable, Codable, Hashable {
    public var holder: Holder
    public var process: Int32
    public var since: Date

    public init(holder: Holder, process: Int32, since: Date) {
      self.holder = holder
      self.process = process
      self.since = since
    }

    /// More than a note of this size isn't read.
    static let largest = 512

    /// A note from the file, or nil if it can't be trusted: too large, not one, or for a process that can't be someone else's.
    init?(_ data: Data) {
      guard !data.isEmpty, data.count <= Self.largest, let note = try? JSONDecoder().decode(Self.self, from: data),
        note.process > 1, note.since.timeIntervalSinceReferenceDate.isFinite
      else { return nil }
      self = note
    }

    /// Whether it's another process than this one, which may be told to end.
    var isOtherProcess: Bool { process > 1 && process != getpid() }
  }

  /// Why a lock couldn't be used: the system's error number.
  public struct Failure: Error, Hashable {
    public var code: Int32
  }

  /// The file it's on.
  public let url: URL
  /// -1 once it's let go.
  private let descriptor: Mutex<Int32>

  private init(url: URL, descriptor: Int32) {
    self.url = url
    self.descriptor = Mutex(descriptor)
  }

  deinit { release() }

  /// Whether this one still holds it.
  public var isHolding: Bool { descriptor.withLock { $0 >= 0 } }

  /// Lets go of it. Waiting processes get it at once.
  public func release() {
    descriptor.withLock { file in
      guard file >= 0 else { return }
      _ = flock(file, LOCK_UN)
      _ = close(file)
      file = -1
    }
  }

  // MARK: Taking

  /// Takes it if nobody holds it, and notes who has it now. Nil while someone else holds it.
  public static func take(_ name: String, in folder: URL, as holder: Holder) throws -> FolderLock? {
    let url = folder.appending(path: name)
    let file = try lockFile(at: url, creating: true)
    guard flock(file, LOCK_EX | LOCK_NB) == 0 else {
      let code = errno
      _ = close(file)
      if code == EWOULDBLOCK { return nil }
      throw Failure(code: code)
    }
    return held(url, file, as: holder)
  }

  /// Tries again and again until it's free or the time is up. Nil if it isn't free by then. It waits on the calling thread,
  /// for a start that can't go on without the lock.
  public static func take(_ name: String, in folder: URL, as holder: Holder, within seconds: TimeInterval, every pause: TimeInterval = 0.05) throws
    -> FolderLock?
  {
    let clock = ContinuousClock()
    let end = clock.now + .milliseconds(Int64(min(max(seconds, 0), 86_400) * 1000))
    while true {
      if let lock = try take(name, in: folder, as: holder) { return lock }
      if clock.now >= end { return nil }
      Thread.sleep(forTimeInterval: max(pause, 0.001))
    }
  }

  /// Waits on a thread of its own until it's free, then takes it. It can't be cancelled: a process that no longer wants it ends,
  /// which ends the wait too.
  public static func wait(for name: String, in folder: URL, as holder: Holder) async throws -> FolderLock {
    let url = folder.appending(path: name)
    let file = try lockFile(at: url, creating: true)
    let code = await blocking(file, LOCK_EX)
    guard code == 0 else {
      _ = close(file)
      throw Failure(code: code)
    }
    return held(url, file, as: holder)
  }

  // MARK: Looking

  /// Whether someone holds it now. It takes nothing, but for a moment it shares the lock, so a process that tries to take it
  /// right then has to try again.
  public static func isHeld(_ name: String, in folder: URL) -> Bool {
    guard let file = try? lockFile(at: folder.appending(path: name), creating: false) else { return false }
    defer { _ = close(file) }
    guard flock(file, LOCK_SH | LOCK_NB) == 0 else { return errno == EWOULDBLOCK }
    _ = flock(file, LOCK_UN)
    return false
  }

  /// Waits on a thread of its own until nobody holds it, without taking it.
  public static func waitUntilFree(_ name: String, in folder: URL) async {
    guard let file = try? lockFile(at: folder.appending(path: name), creating: false) else { return }
    if await blocking(file, LOCK_SH) == 0 { _ = flock(file, LOCK_UN) }
    _ = close(file)
  }

  /// Who holds it, as they wrote. Nil when nobody does, or when what's in the file can't be trusted.
  public static func note(_ name: String, in folder: URL) -> Note? {
    guard isHeld(name, in: folder), let file = try? lockFile(at: folder.appending(path: name), creating: false) else { return nil }
    defer { _ = close(file) }
    var bytes = [UInt8](repeating: 0, count: Note.largest + 1)
    let count = bytes.withUnsafeMutableBytes { pread(file, $0.baseAddress!, $0.count, 0) }
    guard count > 0 else { return nil }
    return Note(Data(bytes.prefix(count)))
  }

  // MARK: The file

  /// Says who holds it now, in place of what the one before wrote.
  func writeNote(_ note: Note) {
    guard let data = try? JSONEncoder().encode(note), data.count <= Note.largest else { return }
    descriptor.withLock { file in
      guard file >= 0 else { return }
      _ = ftruncate(file, 0)
      _ = data.withUnsafeBytes { pwrite(file, $0.baseAddress!, $0.count, 0) }
    }
  }

  private static func held(_ url: URL, _ file: Int32, as holder: Holder) -> FolderLock {
    let lock = FolderLock(url: url, descriptor: file)
    lock.writeNote(Note(holder: holder, process: getpid(), since: .now))
    return lock
  }

  /// Opens the lock's file. Never through a link, and never into a program the holder starts.
  private static func lockFile(at url: URL, creating: Bool) throws -> Int32 {
    if creating { try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true) }
    let file = open(url.path, (creating ? O_RDWR | O_CREAT : O_RDONLY) | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard file >= 0 else { throw Failure(code: errno) }
    return file
  }

  /// Waiting for a lock holds up a thread, so it isn't one of the few that Swift's tasks share.
  private static let waiting = DispatchQueue(label: "Swirl.folder-lock", qos: .utility, attributes: .concurrent)

  /// `flock` that waits, on a thread of `waiting`. 0, or the system's error number.
  private static func blocking(_ file: Int32, _ operation: Int32) async -> Int32 {
    await withCheckedContinuation { continuation in
      waiting.async {
        var result = flock(file, operation)
        while result != 0 && errno == EINTR { result = flock(file, operation) }
        continuation.resume(returning: result == 0 ? 0 : errno)
      }
    }
  }
}

/// How Swirl's app and its background part on a Mac share one library: one of them runs it at a time, and an app that opens
/// always gets it. Two locks in the library's folder say everything, whatever the order of events:
///
/// - `Library.lock` is held by whoever runs the engine.
/// - `App.lock` is held by an app with windows for as long as it's open, also while it waits for the library. So the background
///   part only waits while an app is open, and it knows at any moment that it has to give the library back, even if it missed
///   the request.
public enum LibraryHandOver {
  public static let libraryLock = "Library.lock"
  public static let appLock = "App.lock"

  /// What an app holds from its start until it ends.
  public struct AppClaim: Sendable {
    public let app: FolderLock
    public let library: FolderLock
  }

  /// What became of an app's claim.
  public enum Opening: Sendable {
    /// The library is this app's now.
    case ready(AppClaim)
    /// Another app with windows has the library, such as a second copy of Swirl.
    case anotherApp(FolderLock.Note?)
    /// Its holder didn't give it back, not even after it was told to end.
    case busy(FolderLock.Note?)
  }

  /// What an app shows while it waits.
  public enum Waiting: Sendable, Hashable {
    /// The background part was asked, and saves before it lets go.
    case handingOver
    /// It didn't answer in time, and is being ended.
    case ending
  }

  /// How long an app waits, in seconds.
  public struct Patience: Sendable, Hashable {
    /// Before it shows that it waits.
    public var quiet: TimeInterval
    /// For the background part to save and let go, counted from the request.
    public var handOver: TimeInterval
    /// For it to end once it's told to.
    public var ending: TimeInterval
    /// For it to be gone once it's ended at once.
    public var killed: TimeInterval
    /// For the app's own lock, which the background part only shares for a moment.
    public var appLock: TimeInterval
    /// Between tries.
    public var pause: TimeInterval

    public init(quiet: TimeInterval, handOver: TimeInterval, ending: TimeInterval, killed: TimeInterval, appLock: TimeInterval, pause: TimeInterval) {
      self.quiet = quiet
      self.handOver = handOver
      self.ending = ending
      self.killed = killed
      self.appLock = appLock
      self.pause = pause
    }

    /// Saving takes a second or two; the rest is for a disk that's slow or a background part that hangs.
    public static let standard = Patience(quiet: 0.4, handOver: 20, ending: 8, killed: 3, appLock: 1, pause: 0.05)
  }

  /// Takes the library for an app that opens. It waits on the calling thread, because an app can't show a library it doesn't
  /// have yet.
  /// - Parameters:
  ///   - ask: Tells the background part to give the library back. On the Mac a Darwin notification.
  ///   - waiting: Called when the wait becomes something to show.
  ///   - end: Sends a signal to a background part that doesn't answer. `kill`, unless a test listens instead.
  public static func claimForApp(
    in folder: URL, patience: Patience = .standard, ask: () -> Void, waiting: (Waiting) -> Void,
    end: (Int32, Int32) -> Void = { _ = kill($0, $1) }
  ) throws -> Opening {
    guard let app = try FolderLock.take(appLock, in: folder, as: .app, within: patience.appLock, every: patience.pause) else {
      return .anotherApp(FolderLock.note(appLock, in: folder))
    }
    func takeLibrary(within seconds: TimeInterval) throws -> FolderLock? {
      try FolderLock.take(libraryLock, in: folder, as: .app, within: seconds, every: patience.pause)
    }
    if let library = try FolderLock.take(libraryLock, in: folder, as: .app) { return .ready(AppClaim(app: app, library: library)) }
    ask()
    if let library = try takeLibrary(within: patience.quiet) { return .ready(AppClaim(app: app, library: library)) }
    waiting(.handingOver)
    if let library = try takeLibrary(within: max(patience.handOver - patience.quiet, 0)) { return .ready(AppClaim(app: app, library: library)) }
    // Only a background part is ended: an app is someone's window, and a server someone else's.
    guard let holder = FolderLock.note(libraryLock, in: folder), holder.holder == .background, holder.isOtherProcess else {
      app.release()
      return .busy(FolderLock.note(libraryLock, in: folder))
    }
    waiting(.ending)
    end(holder.process, SIGTERM)
    if let library = try takeLibrary(within: patience.ending) { return .ready(AppClaim(app: app, library: library)) }
    // What it hadn't saved yet is found again at the next start, as after a crash.
    end(holder.process, SIGKILL)
    if let library = try takeLibrary(within: patience.killed) { return .ready(AppClaim(app: app, library: library)) }
    app.release()
    return .busy(FolderLock.note(libraryLock, in: folder))
  }

  /// Waits until no app is open and the library is free, then takes it for the background part. It can't be cancelled: the
  /// process ends instead, which lets go of everything.
  public static func claimForBackground(in folder: URL) async throws -> FolderLock {
    while true {
      await FolderLock.waitUntilFree(appLock, in: folder)
      let library = try await FolderLock.wait(for: libraryLock, in: folder, as: .background)
      // An app may have opened while this waited for the library. Then it's the app's.
      if !FolderLock.isHeld(appLock, in: folder) { return library }
      library.release()
      try? await Task.sleep(for: .milliseconds(200))
    }
  }

  /// Whether an app with windows is open, so that the background part gives the library back.
  public static func appIsOpen(in folder: URL) -> Bool { FolderLock.isHeld(appLock, in: folder) }
}
