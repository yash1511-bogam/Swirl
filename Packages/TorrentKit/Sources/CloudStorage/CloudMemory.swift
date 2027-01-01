import Foundation
import Synchronization

/// Memory that's counted for bytes on their way. Whoever keeps the bytes gives it back when they're gone.
public protocol CloudMemoryHold: Sendable {
  /// Gives back this many of its bytes. Whatever is left goes back when nobody keeps the hold anymore.
  func release(_ bytes: Int)
}

/// What one writer, or everything that one transfer sends, may keep in memory.
public protocol CloudMemoryAccount: Sendable {
  /// Counts `bytes`, waiting until there's room for them. Nil if there never will be for so much at once, if the account
  /// was closed, or if the task was cancelled.
  func hold(_ bytes: Int) async -> (any CloudMemoryHold)?
  /// The same, but only if there's room right now.
  func holdNow(_ bytes: Int) -> (any CloudMemoryHold)?
  /// The most it could ever keep at once, if nobody else needed any.
  var most: Int { get }
  /// The writer is done. Everything it still had counted goes back.
  func close()
}

/// The app's memory for everything that's on its way somewhere. CloudStorage doesn't know the torrent engine, whose
/// budget this is, so the app hands it over as this.
public protocol CloudMemory: Sendable {
  /// Opens an account that's promised `need` bytes, and waits for that while too many others are busy.
  /// - Throws: `CloudError.notEnoughMemory` if so much can never be promised, and `CancellationError` if the task ends first.
  func open(need: Int) async throws -> any CloudMemoryAccount
}

public enum CloudMemoryScope {
  private static let memory = Mutex<(any CloudMemory)?>(nil)

  /// For every writer that isn't told otherwise. Set once, when the app starts. Without it, nothing is counted.
  public static var shared: (any CloudMemory)? {
    get { memory.withLock { $0 } }
    set { memory.withLock { $0 = newValue } }
  }

  /// The account of whoever is opening a writer right now, such as one transfer. A writer made inside keeps it. Whoever
  /// sets it has made room in it for the writer's `memoryNeed`, so the writer opens no account of its own.
  @TaskLocal public static var current: (any CloudMemoryAccount)?
}

extension CloudWriter {
  public func write(_ data: Data, counted hold: any CloudMemoryHold) async throws {
    // A writer that keeps nothing has sent them by the time it returns, with whatever else the hold counted.
    defer { hold.release(.max) }
    try await write(data)
  }

  public var memoryNeed: Int { 0 }
}

/// What one writer has counted. All of it goes back when the writer is done, also after an error, or when it was cancelled
/// or forgotten.
final class WriterMemory: Sendable {
  private struct State {
    var next: UInt64 = 1
    /// What's still counted of each of the writer's own holds.
    var holds: [UInt64: (hold: any CloudMemoryHold, bytes: Int)] = [:]
    var held = 0
    var isClosed = false
  }

  private let account: (any CloudMemoryAccount)?
  /// An account of its own, which it closes at the end, rather than one it was given.
  private let isOwn: Bool
  /// What the writer needs at least to get on. Whoever made the account has made room for that much.
  let need: Int
  private let state = Mutex(State())

  private init(_ account: (any CloudMemoryAccount)?, isOwn: Bool, need: Int) {
    self.account = account
    self.isOwn = isOwn
    self.need = need
  }

  /// Counts nothing, for writers that keep nothing.
  static var uncounted: WriterMemory { WriterMemory(nil, isOwn: false, need: 0) }

  /// The account a new writer uses: the one it's opened in, or one of its own from the app's memory. Without either,
  /// nothing is counted.
  static func open(need: Int) async throws -> WriterMemory {
    if let given = CloudMemoryScope.current { return WriterMemory(given, isOwn: false, need: need) }
    guard let memory = CloudMemoryScope.shared else { return WriterMemory(nil, isOwn: false, need: need) }
    return WriterMemory(try await memory.open(need: max(need, 1)), isOwn: true, need: need)
  }

  /// What the writer keeps counted now, of its own.
  var held: Int { state.withLock { $0.held } }

  /// Counts bytes that the writer is about to keep. It waits for room as long as the writer keeps no more than it needs,
  /// or when told to, and otherwise only takes what's free right now.
  /// - Returns: Nil if there's no room right now, and the writer has to give something back first.
  /// - Throws: `CloudError.notEnoughMemory` if there never will be room for so much, `CancellationError` if the task ended.
  func take(_ bytes: Int, waiting: Bool = false) async throws -> Counted? {
    guard bytes > 0, let account else { return Counted(bytes: bytes) }
    guard state.withLock({ !$0.isClosed }) else { throw CancellationError() }
    let held = state.withLock { $0.held }
    if held + bytes > account.most {
      // Parts of its own that are still on their way can make room by arriving. Only without any, it never fits.
      guard !waiting, bytes <= account.most else { throw CloudError.notEnoughMemory(Int64(bytes)) }
      return nil
    }
    let mayWait = waiting || held + bytes <= need
    let hold = mayWait ? await account.hold(bytes) : account.holdNow(bytes)
    guard let hold else {
      guard mayWait else { return nil }
      try Task.checkCancellation()
      throw state.withLock { $0.isClosed } ? CancellationError() : CloudError.notEnoughMemory(Int64(bytes))
    }
    let id: UInt64? = state.withLock { state in
      guard !state.isClosed else { return nil }
      defer { state.next += 1 }
      state.holds[state.next] = (hold, bytes)
      state.held += bytes
      return state.next
    }
    guard let id else {
      // Closed while it waited.
      hold.release(bytes)
      throw CancellationError()
    }
    return Counted(memory: self, id: id, bytes: bytes)
  }

  fileprivate func release(_ id: UInt64, _ count: Int) {
    let given = state.withLock { state -> (any CloudMemoryHold, Int)? in
      guard var entry = state.holds[id] else { return nil }
      let given = min(max(count, 0), entry.bytes)
      entry.bytes -= given
      state.held -= given
      state.holds[id] = entry.bytes > 0 ? entry : nil
      return (entry.hold, given)
    }
    if let (hold, bytes) = given, bytes > 0 { hold.release(bytes) }
  }

  /// Gives everything back. Holds that are still around count nothing from now on.
  func close() {
    let (holds, wasOpen) = state.withLock { state -> ([(hold: any CloudMemoryHold, bytes: Int)], Bool) in
      guard !state.isClosed else { return ([], false) }
      state.isClosed = true
      state.held = 0
      defer { state.holds = [:] }
      return (Array(state.holds.values), true)
    }
    for (hold, bytes) in holds { hold.release(bytes) }
    if isOwn, wasOpen { account?.close() }
  }

  deinit { close() }
}

/// Bytes that a writer keeps, counted until they're given back or until nobody has them anymore.
final class Counted: Sendable {
  private enum Source: Sendable {
    case none
    case own(WriterMemory, UInt64)
    /// From whoever handed the bytes over, who had counted them already.
    case given(any CloudMemoryHold)
  }

  private let source: Source
  private let left: Mutex<Int>

  /// Counts nothing, where nothing is counted.
  init(bytes: Int) {
    source = .none
    left = Mutex(max(bytes, 0))
  }

  fileprivate init(memory: WriterMemory, id: UInt64, bytes: Int) {
    source = .own(memory, id)
    left = Mutex(bytes)
  }

  /// For bytes that someone else counted, and whose memory the writer takes over.
  init(given hold: any CloudMemoryHold, bytes: Int) {
    source = .given(hold)
    left = Mutex(max(bytes, 0))
  }

  var bytes: Int { left.withLock { $0 } }

  func release(_ count: Int = .max) {
    let (given, isLast) = left.withLock { left -> (Int, Bool) in
      let given = min(max(count, 0), left)
      left -= given
      return (given, left == 0)
    }
    guard given > 0 else { return }
    switch source {
    case .none: break
    case .own(let memory, let id): memory.release(id, given)
    // Whoever handed them over may have counted a little more than these bytes. That goes back with the last of them.
    case .given(let hold): hold.release(isLast ? .max : given)
    }
  }

  deinit { release() }
}
