#if os(iOS) || os(visionOS)
import os
#endif
import Foundation
import Synchronization

/// What memory is used for, to show who's using how much.
public enum MemoryUse: String, Sendable, CaseIterable, Codable {
  /// Pieces on their way to a destination: arriving, complete, or waiting to be sent.
  case pieces
  /// Parts of files that are being uploaded, and what waits to become a part.
  case uploads
  /// Blocks that wait for a peer to take them.
  case peers
  /// What was read from disk for peers who'll ask for it.
  case cache
  /// Blocks that wait to be written to disk together with their neighbours.
  case writes
  /// Packets of uTP connections that weren't confirmed yet.
  case utp
  case webSeeds
  case webDownloads
  /// Blocks of pieces that are too large for memory, while they pass through.
  case spill
}

/// How much memory a kind of device can spare for data on its way.
public enum MemoryClass: String, Sendable, Codable, CaseIterable {
  /// A Mac, or else a phone.
  case automatic
  case phone
  case tablet
  case desktop
  /// Swirl Server, which does nothing else, and often has little memory of its own: a quarter of what's left is still the most.
  case server

  /// The most that's ever used, in bytes. What the system has left can lower it.
  public var ceiling: Int {
    switch self {
    case .phone: 96 << 20
    case .tablet: 192 << 20
    case .desktop: 384 << 20
    case .server: 512 << 20
    case .automatic:
      #if os(macOS)
      384 << 20
      #else
      96 << 20
      #endif
    }
  }
}

/// Memory that's counted for some bytes. It goes back when `release` is called, or when nobody keeps the hold anymore, so
/// that nothing stays counted after a transfer failed, was cancelled or was removed.
public final class MemoryHold: Sendable {
  private let budget: MemoryBudget
  let owner: String
  let serial: UInt64
  private let state: Mutex<(bytes: Int, use: MemoryUse)>

  fileprivate init(_ budget: MemoryBudget, owner: String, serial: UInt64, bytes: Int, use: MemoryUse) {
    self.budget = budget
    self.owner = owner
    self.serial = serial
    state = Mutex((bytes, use))
  }

  /// What's still counted.
  public var bytes: Int { state.withLock { $0.bytes } }

  /// Gives everything back.
  public func release() { release(.max) }

  /// Gives back part of it, such as what has safely arrived.
  public func release(_ count: Int) {
    let (given, use) = state.withLock { state -> (Int, MemoryUse) in
      let given = min(max(count, 0), state.bytes)
      state.bytes -= given
      return (given, state.use)
    }
    if given > 0 { budget.giveBack(given, owner: owner, serial: serial, use: use) }
  }

  /// Takes part of it out as a hold of its own, which can be handed to whoever keeps those bytes from now on.
  public func split(_ count: Int, as use: MemoryUse? = nil) -> MemoryHold {
    let (taken, old) = state.withLock { state -> (Int, MemoryUse) in
      let taken = min(max(count, 0), state.bytes)
      state.bytes -= taken
      return (taken, state.use)
    }
    let new = use ?? old
    if new != old, taken > 0 { budget.relabel(taken, owner: owner, serial: serial, from: old, to: new) }
    return MemoryHold(budget, owner: owner, serial: serial, bytes: taken, use: new)
  }

  deinit { release() }
}

/// The memory that the whole app may use for data on its way: pieces that aren't sent yet, parts being uploaded, blocks
/// waiting for peers, caches and buffers. Whoever wants to keep something large takes it from here first, and waits if
/// there's no room.
///
/// Everyone who works has an account. Part of an account is promised to it, so that it always gets on, however busy the
/// others are. What isn't promised to anyone is shared, and goes to whoever asks first. What's counted never exceeds the
/// limit: a promise is only made while there's room for it next to what's shared out already.
public final class MemoryBudget: Sendable {
  public enum Pressure: Int, Sendable, Comparable, CaseIterable {
    case normal, warning, critical
    public static func < (a: Pressure, b: Pressure) -> Bool { a.rawValue < b.rawValue }

    /// The name the Android app and the reports use.
    public var name: String {
      switch self {
      case .normal: "normal"
      case .warning: "warning"
      case .critical: "critical"
      }
    }

    public init?(name: String) {
      guard let found = Self.allCases.first(where: { $0.name == name }) else { return nil }
      self = found
    }

    /// What may be used while the system is this short of memory: half at a warning, a quarter at a serious one.
    func cap(of ceiling: Int) -> Int {
      switch self {
      case .normal: ceiling
      case .warning: max(ceiling / 2, 1)
      case .critical: max(ceiling / 4, 1)
      }
    }
  }

  /// Who's using how much, for the developer tools and the diagnostics report.
  public struct Usage: Sendable, Hashable {
    public struct Account: Sendable, Hashable {
      public var owner: String
      /// What's promised to it, used or not.
      public var guaranteed: Int
      public var reserved: Int
      public var byUse: [MemoryUse: Int]
    }

    /// What may be used now, and what may be used at most on this device.
    public var limit = 0
    public var ceiling = 0
    public var reserved = 0
    /// The most that was ever counted at once.
    public var peak = 0
    /// What's promised to accounts, used or not.
    public var promised = 0
    /// How many are waiting for room.
    public var waiting = 0
    public var pressure = Pressure.normal
    /// What the system said it has left the last time it was read, nil before that or where it doesn't say.
    public var free: Int?
    public var byUse: [MemoryUse: Int] = [:]
    public var byOwner: [String: Int] = [:]
    /// Every open account, the largest first.
    public var accounts: [Account] = []
    public init() {}
  }

  private struct Account {
    var serial: UInt64
    var guaranteed: Int
    var total = 0
    var uses: [MemoryUse: Int] = [:]
    /// What it takes from the shared part.
    var shared: Int { max(total - guaranteed, 0) }
  }

  private struct Waiter {
    var id: UInt64
    var owner: String
    var bytes: Int
    var use: MemoryUse
    var continuation: CheckedContinuation<MemoryHold?, Never>
  }

  private struct Opening {
    var id: UInt64
    var owner: String
    var guaranteed: Int
    var continuation: CheckedContinuation<Bool, Never>
  }

  private struct State {
    var ceiling: Int
    var limit: Int
    var accounts: [String: Account] = [:]
    var promised = 0
    var shared = 0
    /// Everything that's counted, the same as all accounts' totals together.
    var reserved = 0
    var peak = 0
    var waiters: [Waiter] = []
    var openings: [Opening] = []
    var next: UInt64 = 1
    /// What the system's own listener says, for as long as it says it.
    var sustained = Pressure.normal
    /// A warning that came once, and when it's over unless another one comes.
    var passing = Pressure.normal
    var passingUntil: ContinuousClock.Instant?
    /// The higher of the two, which is what counts.
    var pressure = Pressure.normal
    /// What the last reading of the memory the system has left allows, in the same steps, and that reading. It
    /// lowers the limit like a warning does, without asking anyone to let go of anything.
    var reading = Pressure.normal
    var free: Int?
    var isRecovering = false
    var handlers: [UInt64: @Sendable (Pressure) -> Void] = [:]
  }

  private let state: Mutex<State>
  /// How long the limit waits before it grows by another tenth, once the system is calm again.
  private let recoveryPause: Duration
  /// How long a warning that comes once counts, unless another one comes.
  private let warningsLast: Duration
  #if canImport(Darwin)
  private let listeners = Mutex<[any DispatchSourceMemoryPressure]>([])
  #endif

  /// - Parameters:
  ///   - limit: The most that may be kept, in bytes.
  ///   - recoveryPause: How long the limit waits before growing by a tenth after the system was short of memory.
  ///   - warningsLast: How long a warning that the system gives only once counts.
  public init(limit: Int, recoveryPause: Duration = .seconds(10), warningsLast: Duration = .seconds(60)) {
    let limit = max(limit, 1 << 20)
    state = Mutex(State(ceiling: limit, limit: limit))
    self.recoveryPause = recoveryPause
    self.warningsLast = warningsLast
  }

  /// What this device can spare: its kind's upper limit, or less if the system says that little is left.
  public static func limit(for kind: MemoryClass, available: Int? = nil) -> Int {
    let available = available ?? availableMemory()
    // A quarter of what's left, so that the rest of the app and the system keep theirs.
    return max(min(kind.ceiling, available / 4), 32 << 20)
  }

  /// How much memory the system says this app can still use, or all the device has where it doesn't say.
  public static func availableMemory() -> Int { freeMemory() ?? Int(clamping: ProcessInfo.processInfo.physicalMemory) }

  /// How much memory the system says this app can still use now, or nil where it doesn't say. A Mac compresses and swaps
  /// memory rather than saying what's free, and says when it's short instead (`followSystemPressure`).
  public static func freeMemory() -> Int? {
    #if os(iOS) || os(visionOS)
    let free = os_proc_available_memory()
    return free > 0 ? free : nil
    #elseif !canImport(Darwin)
    // The kernel's own file, which is small. A number that doesn't make sense counts as nothing said.
    guard let text = try? String(contentsOfFile: "/proc/meminfo", encoding: .utf8), text.utf8.count <= 64 << 10 else { return nil }
    for line in text.split(separator: "\n") where line.hasPrefix("MemAvailable:") {
      guard let kilobytes = Int(line.dropFirst("MemAvailable:".count).split(separator: " ").first ?? ""), kilobytes > 0,
        kilobytes < Int.max / 1024
      else { return nil }
      return kilobytes * 1024
    }
    return nil
    #else
    return nil
    #endif
  }

  // MARK: Accounts

  /// What may be used now. Lower than `ceiling` while the system is short of memory.
  public var limit: Int { state.withLock { $0.limit } }
  public var ceiling: Int { state.withLock { $0.ceiling } }

  /// The largest piece that's kept in memory as a whole. Larger ones pass through a few blocks at a time.
  public var largestPieceInMemory: Int { ceiling / 6 }

  /// The most that can ever be promised to one account, so that others can still start.
  public var largestPromise: Int { ceiling * 3 / 4 }

  /// Changes the most that may be used, such as when the settings say that this is another kind of device.
  public func setCeiling(_ ceiling: Int) {
    let resumed = state.withLock { s -> [@Sendable () -> Void] in
      s.ceiling = max(ceiling, 1 << 20)
      let cap = Self.cap(s)
      // While the system is short of memory, it isn't the moment to take more.
      s.limit = max(s.pressure, s.reading) == .normal && !s.isRecovering ? cap : min(s.limit, cap)
      return Self.serve(&s, self)
    }
    for resume in resumed { resume() }
    recoverIfNeeded()
  }

  /// What may be used at most now: the ceiling, or a half or a quarter of it while the system is short of memory or the
  /// last reading said that little is left.
  private static func cap(_ s: State) -> Int { max(s.pressure, s.reading).cap(of: s.ceiling) }

  /// Opens an account and promises it `guaranteed` bytes, or changes what an open one is promised.
  /// - Parameters:
  ///   - creating: False to only change an account that's open, so that one that was closed meanwhile stays closed.
  ///   - leaving: Room that has to stay neither promised nor shared out next to a larger promise, so that others can
  ///     still start, as for files that go beside others.
  /// - Returns: False if so much can't be promised now. Then nothing changes, and whoever asked waits and tries again.
  @discardableResult
  public func open(_ owner: String, guaranteed: Int, creating: Bool = true, leaving: Int = 0) -> Bool {
    let (isOpen, resumed) = state.withLock { s -> (Bool, [@Sendable () -> Void]) in
      guard creating || s.accounts[owner] != nil, Self.open(owner, max(guaranteed, 0), leaving: max(leaving, 0), in: &s) else { return (false, []) }
      // A larger promise can be what someone waited for.
      return (true, Self.serve(&s, self))
    }
    for resume in resumed { resume() }
    return isOpen
  }

  /// Whether `open` would promise so much now. Nothing changes.
  public func canOpen(_ owner: String, guaranteed: Int) -> Bool {
    state.withLock { s in Self.fits(owner, max(guaranteed, 0), s) }
  }

  /// What's promised to an account, or nil if it isn't open.
  public func guaranteed(to owner: String) -> Int? { state.withLock { $0.accounts[owner]?.guaranteed } }

  private static func fits(_ owner: String, _ guaranteed: Int, _ s: State, leaving: Int = 0) -> Bool {
    let account = s.accounts[owner]
    let before = account?.guaranteed ?? 0
    // Never all of it for one, or nobody else could start.
    let wanted = min(guaranteed, s.ceiling * 3 / 4)
    // Promising less always works. What's then counted beyond the promise is shared, and takes no more than before.
    if wanted <= before { return true }
    // A promise is room that's set aside, so it has to fit next to what others take from the shared part already.
    let shared = s.shared - (account?.shared ?? 0) + max((account?.total ?? 0) - wanted, 0)
    return s.promised - before + wanted + shared + leaving <= s.limit
  }

  private static func open(_ owner: String, _ guaranteed: Int, leaving: Int = 0, in s: inout State) -> Bool {
    guard fits(owner, guaranteed, s, leaving: leaving) else { return false }
    let before = s.accounts[owner]?.guaranteed ?? 0
    let wanted = min(guaranteed, s.ceiling * 3 / 4)
    if var account = s.accounts[owner] {
      s.shared -= account.shared
      account.guaranteed = wanted
      s.shared += account.shared
      s.accounts[owner] = account
    } else {
      s.accounts[owner] = Account(serial: s.next, guaranteed: wanted)
      s.next += 1
    }
    s.promised += wanted - before
    return true
  }

  /// Like `open`, but waits until so much can be promised. False if the task was cancelled first, or if the account was
  /// closed meanwhile.
  public func openWhenPossible(_ owner: String, guaranteed: Int, creating: Bool = true) async -> Bool {
    let id = state.withLock { s -> UInt64 in
      defer { s.next += 1 }
      return s.next
    }
    return await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
        let answer: Bool? = state.withLock { s in
          if Task.isCancelled || (!creating && s.accounts[owner] == nil) { return false }
          if Self.open(owner, max(guaranteed, 0), in: &s) { return true }
          s.openings.append(Opening(id: id, owner: owner, guaranteed: max(guaranteed, 0), continuation: continuation))
          return nil
        }
        if let answer { continuation.resume(returning: answer) }
      }
    } onCancel: {
      let waiting = state.withLock { s -> CheckedContinuation<Bool, Never>? in
        guard let index = s.openings.firstIndex(where: { $0.id == id }) else { return nil }
        return s.openings.remove(at: index).continuation
      }
      waiting?.resume(returning: false)
    }
  }

  public func isOpen(_ owner: String) -> Bool { state.withLock { $0.accounts[owner] != nil } }

  /// Closes an account. Everything it had counted goes back at once, and whoever waited for it gets nothing.
  public func close(_ owner: String) {
    let resumed = state.withLock { s -> [@Sendable () -> Void] in
      var resumed: [@Sendable () -> Void] = []
      // Whoever waited to open it doesn't any more.
      for opening in s.openings where opening.owner == owner { resumed.append { opening.continuation.resume(returning: false) } }
      s.openings.removeAll { $0.owner == owner }
      guard let account = s.accounts.removeValue(forKey: owner) else { return resumed }
      s.promised -= account.guaranteed
      s.shared -= account.shared
      s.reserved -= account.total
      for waiter in s.waiters where waiter.owner == owner { resumed.append { waiter.continuation.resume(returning: nil) } }
      s.waiters.removeAll { $0.owner == owner }
      return resumed + Self.serve(&s, self)
    }
    for resume in resumed { resume() }
  }

  // MARK: Taking and giving back

  /// Counts `bytes` if there's room right now.
  public func takeNow(_ bytes: Int, for owner: String, as use: MemoryUse) -> MemoryHold? {
    state.withLock { s in
      guard Self.canGrant(bytes, to: owner, s, isQueued: false) else { return nil }
      return Self.grant(bytes, to: owner, as: use, in: &s, self)
    }
  }

  /// Counts `bytes`, waiting until there's room.
  /// - Returns: Nil if the account isn't open, if there will never be room for so much at once, or if the task was cancelled.
  public func take(_ bytes: Int, for owner: String, as use: MemoryUse) async -> MemoryHold? {
    let id = state.withLock { s -> UInt64 in
      defer { s.next += 1 }
      return s.next
    }
    return await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: CheckedContinuation<MemoryHold?, Never>) in
        let answer: MemoryHold?? = state.withLock { s in
          guard !Task.isCancelled, let account = s.accounts[owner] else { return .some(nil) }
          if Self.canGrant(bytes, to: owner, s, isQueued: false) { return .some(Self.grant(bytes, to: owner, as: use, in: &s, self)) }
          // More than this account could ever have, even alone.
          if bytes > account.guaranteed + max(s.ceiling - s.promised, 0) { return .some(nil) }
          s.waiters.append(Waiter(id: id, owner: owner, bytes: bytes, use: use, continuation: continuation))
          return .none
        }
        if let answer { continuation.resume(returning: answer) }
      }
    } onCancel: {
      let waiting = state.withLock { s -> CheckedContinuation<MemoryHold?, Never>? in
        guard let index = s.waiters.firstIndex(where: { $0.id == id }) else { return nil }
        return s.waiters.remove(at: index).continuation
      }
      waiting?.resume(returning: nil)
    }
  }

  /// Whether an account may count `bytes` more: always within what it's promised, and otherwise if the shared part has
  /// room and nobody has waited longer for it, neither for room nor for a promise that would fit once shared room comes
  /// back. Never beyond the limit, which only matters while the system is short of memory: promises fit within it otherwise.
  private static func canGrant(_ bytes: Int, to owner: String, _ s: State, isQueued: Bool) -> Bool {
    guard bytes >= 0, let account = s.accounts[owner], s.reserved + bytes <= s.limit else { return false }
    let extra = max(account.total + bytes - account.guaranteed, 0) - account.shared
    // While the limit is lower than what's promised and shared out, not every promise can be kept at once. Then whoever
    // waited longest goes first, also within its promise, so that what's given back a little at a time adds up for the
    // one transfer that goes on, rather than going to whoever asks again soonest.
    if extra <= 0 { return isQueued || s.waiters.isEmpty || s.promised + s.shared <= s.limit }
    guard s.shared + extra <= s.limit - s.promised else { return false }
    return isQueued || s.waiters.isEmpty && !s.openings.contains { waitsForShared($0, s) }
  }

  /// Whether a promise that's waited for would fit if nothing were shared out, so that taking from the shared part now
  /// would only keep it waiting longer.
  private static func waitsForShared(_ opening: Opening, _ s: State) -> Bool {
    let before = s.accounts[opening.owner]?.guaranteed ?? 0
    return s.promised - before + min(opening.guaranteed, s.ceiling * 3 / 4) <= s.limit
  }

  private static func grant(_ bytes: Int, to owner: String, as use: MemoryUse, in s: inout State, _ budget: MemoryBudget) -> MemoryHold? {
    guard var account = s.accounts[owner] else { return nil }
    s.shared -= account.shared
    account.total += bytes
    account.uses[use, default: 0] += bytes
    s.shared += account.shared
    s.accounts[owner] = account
    s.reserved += bytes
    s.peak = max(s.peak, s.reserved)
    return MemoryHold(budget, owner: owner, serial: account.serial, bytes: bytes, use: use)
  }

  /// Gives room to those who waited, the one who waited longest first. What has to happen outside the lock is returned.
  private static func serve(_ s: inout State, _ budget: MemoryBudget) -> [@Sendable () -> Void] {
    var resumed: [@Sendable () -> Void] = []
    while let first = s.waiters.first, canGrant(first.bytes, to: first.owner, s, isQueued: true) {
      s.waiters.removeFirst()
      let hold = grant(first.bytes, to: first.owner, as: first.use, in: &s, budget)
      resumed.append { first.continuation.resume(returning: hold) }
    }
    var index = 0
    while index < s.openings.count {
      let opening = s.openings[index]
      if open(opening.owner, opening.guaranteed, in: &s) {
        s.openings.remove(at: index)
        resumed.append { opening.continuation.resume(returning: true) }
      } else {
        index += 1
      }
    }
    return resumed
  }

  fileprivate func giveBack(_ bytes: Int, owner: String, serial: UInt64, use: MemoryUse) {
    let resumed = state.withLock { s -> [@Sendable () -> Void] in
      // An account that was closed has given everything back already, also if another one has its name now.
      guard var account = s.accounts[owner], account.serial == serial else { return [] }
      let given = min(bytes, account.total)
      s.shared -= account.shared
      account.total -= given
      account.uses[use] = max((account.uses[use] ?? 0) - given, 0)
      s.shared += account.shared
      s.accounts[owner] = account
      s.reserved -= given
      return Self.serve(&s, self)
    }
    for resume in resumed { resume() }
  }

  fileprivate func relabel(_ bytes: Int, owner: String, serial: UInt64, from old: MemoryUse, to new: MemoryUse) {
    state.withLock { s in
      guard var account = s.accounts[owner], account.serial == serial else { return }
      let moved = min(bytes, account.uses[old] ?? 0)
      account.uses[old] = (account.uses[old] ?? 0) - moved
      account.uses[new, default: 0] += moved
      s.accounts[owner] = account
    }
  }

  // MARK: Looking at it

  public var usage: Usage {
    state.withLock { s in
      var usage = Usage()
      usage.limit = s.limit
      usage.ceiling = s.ceiling
      usage.reserved = s.reserved
      usage.peak = s.peak
      usage.promised = s.promised
      usage.waiting = s.waiters.count + s.openings.count
      usage.pressure = s.pressure
      usage.free = s.free
      for (owner, account) in s.accounts {
        let uses = account.uses.filter { $0.value > 0 }
        if account.total > 0 { usage.byOwner[owner] = account.total }
        for (use, bytes) in uses { usage.byUse[use, default: 0] += bytes }
        usage.accounts.append(Usage.Account(owner: owner, guaranteed: account.guaranteed, reserved: account.total, byUse: uses))
      }
      usage.accounts.sort { ($0.reserved, $0.guaranteed, $1.owner) > ($1.reserved, $1.guaranteed, $0.owner) }
      return usage
    }
  }

  /// What's counted right now, in bytes.
  public var reserved: Int { state.withLock { $0.reserved } }

  /// What one account has counted, or nil if it isn't open.
  public func reserved(by owner: String) -> Int? { state.withLock { $0.accounts[owner]?.total } }

  /// Starts measuring the most that's counted at once afresh.
  public func resetPeak() { state.withLock { $0.peak = $0.reserved } }

  // MARK: When the system runs low

  /// Tells the budget what the system says about its memory, for as long as it says so: a listener that also tells when
  /// it's over uses this.
  ///
  /// At a warning half of it is left, and at a serious one a quarter. Nothing that's counted is taken away: there's just
  /// no room for more until enough was given back. Afterwards it grows back slowly.
  public func setPressure(_ pressure: Pressure) {
    change { s in s.sustained = pressure }
  }

  /// Tells the budget about a warning that the system gives only once, as iOS and Android do. It counts until no other
  /// one came for a while. Normal ends it at once, but the limit still grows back slowly.
  public func notePressure(_ pressure: Pressure) {
    let until = ContinuousClock.now + warningsLast
    change { s in
      if pressure == .normal {
        s.passing = .normal
        s.passingUntil = nil
      } else {
        s.passing = max(pressure, s.passingUntil == nil ? .normal : s.passing)
        s.passingUntil = until
      }
    }
  }

  private func change(_ update: (inout State) -> Void) {
    let (handlers, level, resumed) = state.withLock { s -> ([@Sendable (Pressure) -> Void], Pressure, [@Sendable () -> Void]) in
      let before = s.pressure
      update(&s)
      Self.settle(&s, now: .now)
      return (s.pressure != before ? Array(s.handlers.values) : [], s.pressure, Self.serve(&s, self))
    }
    for resume in resumed { resume() }
    for handler in handlers { handler(level) }
    recoverIfNeeded()
  }

  /// Works out which pressure counts now, and lowers the limit at once if it got worse.
  private static func settle(_ s: inout State, now: ContinuousClock.Instant) {
    if let until = s.passingUntil, until <= now {
      s.passing = .normal
      s.passingUntil = nil
    }
    s.pressure = max(s.sustained, s.passing)
    s.limit = min(s.limit, Self.cap(s))
  }

  public var pressure: Pressure { state.withLock { $0.pressure } }

  /// Whether the last reading of what the system has left lowered what may be used.
  public var isLowOnFreeMemory: Bool { state.withLock { $0.reading > .normal } }

  // MARK: What the system has left

  /// Tells the budget what the system says is left now, as it's read every so often. What may be used follows it in
  /// the steps of a warning: all of the ceiling while a quarter of what's left, together with what's counted here, holds
  /// it, half while that holds half, and a quarter below. A lower step only stops more from being given out: nothing that's
  /// counted is taken back, and nobody is asked to let go of anything, as at a warning. A higher one grows back by a tenth
  /// every little while, as after a warning.
  public func noteFree(_ bytes: Int) {
    let resumed = state.withLock { s -> [@Sendable () -> Void] in
      // A reading that was under way while the readings were stopped comes too late. Being decided under the lock that
      // `stopReading` takes, it can't come after that.
      guard !Task.isCancelled else { return [] }
      s.free = max(bytes, 0)
      s.reading = Self.step(free: bytes, reserved: s.reserved, ceiling: s.ceiling, before: s.reading)
      // Only lower at once. Warnings that end are left to `recoverIfNeeded`, which tells whoever listens.
      s.limit = min(s.limit, Self.cap(s))
      return Self.serve(&s, self)
    }
    for resume in resumed { resume() }
    recoverIfNeeded()
  }

  /// Nothing is read any more, such as when the settings give a limit of their own. What may be used grows back.
  public func stopReading() {
    state.withLock { s in
      s.reading = .normal
      s.free = nil
    }
    recoverIfNeeded()
  }

  /// The step a reading allows. What's counted here is part of what the system no longer has, so it's added back, and
  /// the budget doesn't shrink for its own use. Getting better takes an eighth of the ceiling more than getting worse, so
  /// that readings close to a step don't move the limit back and forth.
  static func step(free: Int, reserved: Int, ceiling: Int, before: Pressure) -> Pressure {
    // A quarter, as `limit(for:)` takes, so that the rest of the app and the system keep theirs.
    let room = max(free, 0) / 4 + max(reserved, 0) / 4
    let margin = max(ceiling, 0) / 8
    if room >= ceiling + (before > .normal ? margin : 0) { return .normal }
    if room >= ceiling / 2 + (before > .warning ? margin : 0) { return .warning }
    return .critical
  }

  /// Calls `handler` whenever the system gets short of memory or recovers. Whoever keeps something that can be made
  /// again, such as a cache, lets go of it then.
  /// - Returns: What to pass to `removeHandler`.
  @discardableResult
  public func onPressure(_ handler: @escaping @Sendable (Pressure) -> Void) -> UInt64 {
    state.withLock { s in
      defer { s.next += 1 }
      s.handlers[s.next] = handler
      return s.next
    }
  }

  public func removeHandler(_ id: UInt64) { state.withLock { $0.handlers[id] = nil } }

  /// Grows the limit back by a tenth of the device's every little while, as long as the system stays calm, and ends a
  /// warning that was given once when its time is up.
  private func recoverIfNeeded() {
    let isStarting = state.withLock { s -> Bool in
      guard !s.isRecovering, s.limit < Self.cap(s) || s.passingUntil != nil else { return false }
      s.isRecovering = true
      return true
    }
    guard isStarting else { return }
    let pause = recoveryPause
    Task { [weak self] in
      while true {
        try? await Task.sleep(for: pause)
        guard let self else { return }
        let (isDone, handlers, level, resumed) = self.state.withLock { s -> (Bool, [@Sendable (Pressure) -> Void], Pressure, [@Sendable () -> Void]) in
          let before = s.pressure
          Self.settle(&s, now: .now)
          let cap = Self.cap(s)
          if s.limit < cap { s.limit = min(cap, s.limit + max(s.ceiling / 10, 1)) }
          // Decided under the same lock that a new warning takes, so that none of them is left without someone to end it.
          let isDone = s.limit >= cap && s.passingUntil == nil
          if isDone { s.isRecovering = false }
          return (isDone, s.pressure != before ? Array(s.handlers.values) : [], s.pressure, Self.serve(&s, self))
        }
        for resume in resumed { resume() }
        for handler in handlers { handler(level) }
        if isDone { return }
      }
    }
  }
}

#if canImport(Darwin)
extension MemoryBudget {
  /// Listens to the system's own warnings about memory. On Apple devices they come as events, also to apps in the
  /// background, and they say when it's over. It listens until `stopFollowingSystemPressure`.
  public func followSystemPressure() {
    let queue = DispatchQueue(label: "Swirl.memory")
    let levels: [(DispatchSource.MemoryPressureEvent, Pressure)] = [(.normal, .normal), (.warning, .warning), (.critical, .critical)]
    let sources = levels.map { event, pressure in
      // One for each level, so that none of them has to be asked which it was.
      let source = DispatchSource.makeMemoryPressureSource(eventMask: event, queue: queue)
      source.setEventHandler { [weak self] in self?.setPressure(pressure) }
      source.resume()
      return source
    }
    let old = listeners.withLock { listening in
      defer { listening = sources }
      return listening
    }
    for source in old { source.cancel() }
  }

  public func stopFollowingSystemPressure() {
    let old = listeners.withLock { listening in
      defer { listening = [] }
      return listening
    }
    for source in old { source.cancel() }
  }
}
#endif
