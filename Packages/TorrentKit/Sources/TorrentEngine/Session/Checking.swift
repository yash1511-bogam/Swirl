import Foundation
import Synchronization

/// The engine's settings for regular checks of finished downloads (D2).
public struct CheckSettings: Sendable, Codable, Hashable {
  /// Whether finished downloads on this device are read again from time to time, and what's damaged is downloaded again.
  public var isRegular: Bool
  /// How many days after its last check a finished download is due for the next one.
  public var intervalDays: Int

  /// The choices the apps offer: every week, every month, every three months.
  public static let intervals = [7, 30, 90]
  public static let standardInterval = 30

  public init(isRegular: Bool = false, intervalDays: Int = standardInterval) {
    self.isRegular = isRegular
    self.intervalDays = intervalDays
  }

  /// Whatever can't be read keeps its usual value, so that settings of other versions still open.
  public init(from decoder: any Decoder) throws {
    let usual = CheckSettings()
    guard let c = try? decoder.container(keyedBy: CodingKeys.self) else {
      self = usual
      return
    }
    isRegular = (try? c.decodeIfPresent(Bool.self, forKey: .isRegular)) ?? usual.isRegular
    intervalDays = (try? c.decodeIfPresent(Int.self, forKey: .intervalDays)) ?? usual.intervalDays
  }

  private enum CodingKeys: String, CodingKey { case isRegular, intervalDays }

  /// Between a day and a year.
  public var tidied: CheckSettings {
    var settings = self
    settings.intervalDays = min(max(intervalDays, 1), 365)
    return settings
  }
}

/// Why a torrent's files are read and checked.
public enum CheckKind: String, Sendable, Codable, Hashable, CaseIterable {
  /// Everything, such as when the person asks, or files turn out to be missing. The transfer waits meanwhile.
  case full
  /// After an interruption, only what may have reached the disk after the last safe point. The transfer waits meanwhile.
  case recovery
  /// A finished download, read again from time to time while it goes on seeding.
  case regular
}

/// How far a check has come, for the apps.
public struct CheckStatus: Sendable, Hashable {
  public var kind: CheckKind
  /// From 0 to 1.
  public var progress: Double
  /// Seconds left at the speed of the last moments, while it runs and that's known.
  public var remaining: TimeInterval?
  /// Bytes read each second lately.
  public var rate: Double?
  /// The person paused it. It goes on from here when they resume it, also after Swirl was closed.
  public var isPaused: Bool
  /// It waits for another check on the same drive to finish, or for the device to cool down.
  public var isWaiting: Bool

  public init(kind: CheckKind, progress: Double, remaining: TimeInterval? = nil, rate: Double? = nil, isPaused: Bool = false, isWaiting: Bool = false) {
    self.kind = kind
    self.progress = progress
    self.remaining = remaining
    self.rate = rate
    self.isPaused = isPaused
    self.isWaiting = isWaiting
  }

  /// Whether it holds the transfer up, so that nothing is downloaded or uploaded until it's done.
  public var holdsTransfer: Bool { kind != .regular }
}

/// How far a check got, saved with the transfer so that it goes on from there after a restart.
struct SavedCheck: Codable, Sendable, Hashable {
  var kind: CheckKind
  /// Every piece before this one that the check reads is done.
  var next: Int
  /// The pieces before `next` that turned out right, as a bitfield over all pieces.
  var passed: Data?
  var isPaused = false
  /// How many pieces the torrent had, so that it's never applied to anything else.
  var pieceCount: Int
  /// What the apps show while it doesn't run.
  var progress: Double = 0

  init(kind: CheckKind, next: Int, passed: Data?, isPaused: Bool, pieceCount: Int, progress: Double) {
    self.kind = kind
    self.next = next
    self.passed = passed
    self.isPaused = isPaused
    self.pieceCount = pieceCount
    self.progress = progress
  }

  /// A damaged record starts the check again from the beginning, and never makes the transfer unreadable.
  init(from decoder: any Decoder) throws {
    let c = try? decoder.container(keyedBy: CodingKeys.self)
    kind = (try? c?.decodeIfPresent(CheckKind.self, forKey: .kind)) ?? .full
    // No torrent has more pieces than this, and a larger number can't be worked with safely.
    pieceCount = min(max((try? c?.decodeIfPresent(Int.self, forKey: .pieceCount)) ?? 0, 0), Int(Int32.max))
    next = min(max((try? c?.decodeIfPresent(Int.self, forKey: .next)) ?? 0, 0), pieceCount)
    // More bytes than the pieces need can't be a bitfield of them.
    let bits = (try? c?.decodeIfPresent(Data.self, forKey: .passed)) ?? nil
    passed = bits.flatMap { $0.count == (pieceCount + 7) / 8 ? $0 : nil }
    if passed == nil { next = 0 }
    isPaused = (try? c?.decodeIfPresent(Bool.self, forKey: .isPaused)) ?? false
    let shown = (try? c?.decodeIfPresent(Double.self, forKey: .progress)) ?? 0
    progress = shown.isFinite ? min(max(shown, 0), 1) : 0
  }

  private enum CodingKeys: String, CodingKey { case kind, next, passed, isPaused, pieceCount, progress }
}

/// What one of a torrent's files looked like at a safe point: its size, and when it was last changed.
struct FileStamp: Codable, Sendable, Hashable {
  var size: Int64
  var seconds: Int64
  var nanoseconds: Int64

  init(size: Int64, seconds: Int64, nanoseconds: Int64) {
    self.size = size
    self.seconds = seconds
    self.nanoseconds = nanoseconds
  }

  /// Three numbers, so that thousands of files take little room in the library.
  init(from decoder: any Decoder) throws {
    var c = try decoder.unkeyedContainer()
    size = try c.decode(Int64.self)
    seconds = try c.decode(Int64.self)
    nanoseconds = try c.decode(Int64.self)
  }

  func encode(to encoder: any Encoder) throws {
    var c = encoder.unkeyedContainer()
    try c.encode(size)
    try c.encode(seconds)
    try c.encode(nanoseconds)
  }
}

/// The files that were neither complete nor written lately at the last safe point, with what they looked like then. After
/// a crash, only files that look different now can hold pieces that arrived after it (DiskStorage+Checking.swift).
struct FileStamps: Codable, Sendable, Hashable {
  var files: [Int: FileStamp] = [:]

  /// No more than this many files are noted, and the rest are read after a crash as before.
  static let most = 4096
  /// Files that changed this shortly before a safe point may change again within the step of their file system's clock,
  /// which is two seconds on some drives, or hold data that arrived while the safe point was made. They're always checked.
  static let settling: TimeInterval = 60

  init(files: [Int: FileStamp] = [:]) { self.files = files }

  /// A damaged record notes nothing, which only means that more is read after a crash.
  init(from decoder: any Decoder) throws {
    let c = try? decoder.container(keyedBy: CodingKeys.self)
    let all = (try? c?.decodeIfPresent([Int: FileStamp].self, forKey: .files)) ?? nil
    files = (all ?? [:]).filter { $0.key >= 0 && $0.value.size >= 0 }
    if files.count > Self.most { files = [:] }
  }

  private enum CodingKeys: String, CodingKey { case files }
}

/// When the next regular check of a finished download is due.
enum CheckSchedule {
  /// So many days after its last check, or after it was finished if it was never checked, or after it was added.
  static func due(lastChecked: Date?, completed: Date?, added: Date, intervalDays: Int) -> Date {
    (lastChecked ?? completed ?? added).addingTimeInterval(TimeInterval(min(max(intervalDays, 1), 365)) * 86_400)
  }

  /// How often the session looks for downloads whose check is due.
  static let look: Duration = .seconds(15 * 60)
}

// MARK: - How fast

/// How fast checks may go now. At full speed on mains power, slower on battery, slower still in Low Power Mode or when the
/// device gets warm, and not at all while it's critically hot. Regular checks only start while the device is charging and cool.
final class CheckPace: Sendable {
  struct Plan: Sendable, Hashable {
    /// How many pieces are read at once.
    var workers: Int
    /// The part of the time spent reading. The rest is a rest after each piece.
    var share: Double
    /// It's too hot to read anything now.
    var isHalted: Bool
    /// Whether a regular check may start now.
    var allowsRegularChecks: Bool
  }

  private let device = Mutex(DeviceState())
  /// Whether it also asks the system itself, which tests leave out, so that the computer they run on changes nothing.
  private let followsSystem: Bool

  init(followsSystem: Bool = true) { self.followsSystem = followsSystem }

  /// What the app measured about its device: power and heat. Called by `TorrentSession.deviceChanged`.
  func update(device state: DeviceState) { device.withLock { $0 = state } }

  /// What applies now, for a drive that can read `parallel` pieces at once.
  func plan(parallel: Int) -> Plan {
    let state = device.withLock { $0 }
    #if canImport(Darwin)
    // Apple's systems say it themselves, also on a Mac whose app doesn't report its heat.
    let system = followsSystem ? DeviceHeat(ProcessInfo.processInfo.thermalState) : nil
    let heat = system.map { max(state.heat ?? $0, $0) } ?? state.heat
    let isSavingPower = state.isSavingPower == true || (followsSystem && ProcessInfo.processInfo.isLowPowerModeEnabled)
    #else
    // Android's Battery Saver comes with what the app measured.
    let heat = state.heat, isSavingPower = state.isSavingPower ?? false
    #endif
    return Self.plan(isCharging: state.isCharging, isSavingPower: isSavingPower, heat: heat, parallel: parallel)
  }

  /// - Parameter isCharging: Nil where it isn't known, which counts as plugged in, as for a Mac without a battery.
  static func plan(isCharging: Bool?, isSavingPower: Bool, heat: DeviceHeat?, parallel: Int) -> Plan {
    let parallel = max(parallel, 1)
    let heat = heat ?? .nominal
    let onBattery = isCharging == false
    let allows = !onBattery && !isSavingPower && heat < .serious
    if heat >= .critical { return Plan(workers: 1, share: 0, isHalted: true, allowsRegularChecks: false) }
    if isSavingPower || heat >= .serious { return Plan(workers: 1, share: 0.25, isHalted: false, allowsRegularChecks: false) }
    if onBattery { return Plan(workers: max(parallel / 2, 1), share: 0.5, isHalted: false, allowsRegularChecks: false) }
    return Plan(workers: parallel, share: 1, isHalted: false, allowsRegularChecks: allows)
  }
}

// MARK: - Turns on a drive

/// Whose turn it is to check on each drive. A hard disk has one arm, so one check after the other; other drives take two at
/// once. Checks that hold a transfer up go before regular ones, which make way between pieces.
final class CheckGates: Sendable {
  static let shared = CheckGates()

  private struct Waiter {
    var id: UInt64
    var isUrgent: Bool
    var continuation: CheckedContinuation<Bool, Never>
  }

  private struct State {
    var inUse: [UInt64: Int] = [:]
    var waiters: [UInt64: [Waiter]] = [:]
    var next: UInt64 = 0
  }

  private let state = Mutex(State())

  /// How many checks may read from one drive at once.
  static func limit(for drive: Drive) -> Int { drive.isRotational ? 1 : 2 }

  /// Waits for a turn on a drive. False if the task was cancelled first.
  func enter(_ drive: UInt64, limit: Int, isUrgent: Bool) async -> Bool {
    let id = state.withLock { s -> UInt64 in
      defer { s.next += 1 }
      return s.next
    }
    return await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
        let answer: Bool? = state.withLock { s in
          if Task.isCancelled { return false }
          var waiting = s.waiters[drive] ?? []
          // An urgent one only waits behind others that are urgent too.
          let isBehind = isUrgent ? waiting.contains(where: \.isUrgent) : !waiting.isEmpty
          if s.inUse[drive, default: 0] < max(limit, 1), !isBehind {
            s.inUse[drive, default: 0] += 1
            return true
          }
          let waiter = Waiter(id: id, isUrgent: isUrgent, continuation: continuation)
          if isUrgent, let first = waiting.firstIndex(where: { !$0.isUrgent }) { waiting.insert(waiter, at: first) } else { waiting.append(waiter) }
          s.waiters[drive] = waiting
          return nil
        }
        if let answer { continuation.resume(returning: answer) }
      }
    } onCancel: {
      let waiting = state.withLock { s -> CheckedContinuation<Bool, Never>? in
        guard var list = s.waiters[drive], let index = list.firstIndex(where: { $0.id == id }) else { return nil }
        let waiter = list.remove(at: index)
        s.waiters[drive] = list.isEmpty ? nil : list
        return waiter.continuation
      }
      waiting?.resume(returning: false)
    }
  }

  /// Ends a turn, and gives it to who waited for it.
  func leave(_ drive: UInt64, limit: Int) {
    let next = state.withLock { s -> CheckedContinuation<Bool, Never>? in
      s.inUse[drive] = max(s.inUse[drive, default: 0] - 1, 0)
      guard var list = s.waiters[drive], !list.isEmpty, s.inUse[drive, default: 0] < max(limit, 1) else { return nil }
      let first = list.removeFirst()
      s.waiters[drive] = list.isEmpty ? nil : list
      s.inUse[drive, default: 0] += 1
      return first.continuation
    }
    next?.resume(returning: true)
  }

  /// Whether a check that holds a transfer up waits for this drive, so that a regular one makes way.
  func isWanted(_ drive: UInt64) -> Bool { state.withLock { $0.waiters[drive]?.contains(where: \.isUrgent) ?? false } }

  /// How many checks wait for a drive.
  func waiting(_ drive: UInt64) -> Int { state.withLock { $0.waiters[drive]?.count ?? 0 } }
}

/// One check's turn on its drive, which ends exactly once.
final class CheckTurn: Sendable {
  let gates: CheckGates
  let drive: UInt64
  let limit: Int
  private let holds = Mutex(true)

  init(gates: CheckGates, drive: UInt64, limit: Int) {
    self.gates = gates
    self.drive = drive
    self.limit = limit
  }

  func leave() {
    let held = holds.withLock { holds in
      defer { holds = false }
      return holds
    }
    if held { gates.leave(drive, limit: limit) }
  }

  /// Gives way to a check that holds a transfer up, and waits for another turn. False if it was stopped meanwhile.
  func makeWay() async -> Bool {
    guard gates.isWanted(drive) else { return true }
    leave()
    guard await gates.enter(drive, limit: limit, isUrgent: false) else { return false }
    holds.withLock { $0 = true }
    return true
  }
}

/// Tells the readers of a check to stop, also in the middle of a piece.
final class CheckStop: Sendable {
  private let flag = Mutex(false)
  var isSet: Bool { flag.withLock { $0 } }
  func set() { flag.withLock { $0 = true } }
}

/// Memory that one reader of a check fills again and again. Only one piece at a time uses it, which is why it can be handed
/// to the queue that reads.
final class CheckBuffer: @unchecked Sendable {
  let bytes: UnsafeMutableRawBufferPointer

  init(count: Int) { bytes = UnsafeMutableRawBufferPointer.allocate(byteCount: max(count, 1), alignment: 16) }

  deinit { bytes.deallocate() }
}

// MARK: - One check

/// One check of a torrent's files: which pieces it reads, in order, and what it found so far. Several readers take pieces
/// from it at once. Since they take them in order, everything before the earliest piece that's still being read is done,
/// which is what's saved, so that a check goes on from there after a restart.
final class CheckRun: Sendable {
  let kind: CheckKind
  let layout: StorageLayout
  /// The pieces it reads.
  let wanted: Bitfield
  /// How many bytes those are.
  let total: Int64

  /// Where the check buffers are counted in the memory budget.
  static let account = "Checks"
  /// What a reader makes do with if the budget can never give it a whole chunk.
  static let smallChunk = 64 << 10
  /// How many pieces a drive that doesn't spin reads at once: one per core, but no more than four, and one core stays free.
  static var parallelism: Int { min(max(ProcessInfo.processInfo.activeProcessorCount - 1, 1), 4) }

  /// Where pieces are read and hashed. Not on the threads that the controllers and the network share, because reading blocks.
  private static let readers = DispatchQueue(label: "Swirl.check", qos: .utility, attributes: .concurrent)
  /// Regular checks, which the system lets go slower.
  private static let background = DispatchQueue(label: "Swirl.check.background", qos: .background, attributes: .concurrent)

  private struct State {
    var cursor: Int
    var inFlight: Set<Int> = []
    /// Pieces that were handed out but not finished, such as when a pause came in the middle of one.
    var returned: [Int] = []
    var passed: Bitfield
    var done: Int64
    var finished: Int
    var isWaiting = false
    var samples: [(at: ContinuousClock.Instant, done: Int64)] = []
    var lastReport: ContinuousClock.Instant?
  }

  private let state: Mutex<State>

  /// - Parameter saved: Where an earlier check of the same kind got to, before a pause or a restart.
  init(kind: CheckKind, layout: StorageLayout, wanted: Bitfield, from saved: SavedCheck? = nil) {
    self.kind = kind
    self.layout = layout
    self.wanted = wanted
    var total: Int64 = 0
    for piece in wanted.setIndices { total += Int64(layout.pieceSize(piece)) }
    self.total = total
    var passed = Bitfield(count: layout.pieceCount)
    var cursor = 0, done: Int64 = 0, finished = 0
    if let saved, saved.kind == kind, saved.pieceCount == layout.pieceCount, let bits = saved.passed.flatMap({ Bitfield(bytes: $0, count: layout.pieceCount) }) {
      cursor = min(max(saved.next, 0), layout.pieceCount)
      for piece in wanted.setIndices where piece < cursor {
        if bits[piece] { passed[piece] = true }
        done += Int64(layout.pieceSize(piece))
        finished += 1
      }
    }
    state = Mutex(State(cursor: cursor, passed: passed, done: done, finished: finished))
  }

  /// The pieces that turned out right so far.
  var passed: Bitfield { state.withLock { $0.passed } }

  /// Whether every piece it reads was read.
  var isComplete: Bool { state.withLock { $0.finished >= wanted.setCount } }

  /// Notes a piece that turned out right after all, when it was read again where its file is now.
  func markPassed(_ piece: Int) { state.withLock { $0.passed[piece] = true } }

  /// Hands out the next piece to read, nil once there's none left.
  func take() -> Int? {
    state.withLock { s in
      if let piece = s.returned.popLast() {
        s.inFlight.insert(piece)
        return piece
      }
      guard let piece = Self.nextWanted(&s, wanted) else { return nil }
      s.cursor = piece + 1
      s.inFlight.insert(piece)
      return piece
    }
  }

  /// Whether there's nothing left to hand out.
  var isExhausted: Bool { state.withLock { s in s.returned.isEmpty && Self.nextWanted(&s, wanted) == nil } }

  private static func nextWanted(_ s: inout State, _ wanted: Bitfield) -> Int? {
    while s.cursor < wanted.count, !wanted[s.cursor] { s.cursor += 1 }
    return s.cursor < wanted.count ? s.cursor : nil
  }

  /// Notes what a reader found. A piece that wasn't read to its end goes back, to be read again.
  func finish(_ piece: Int, passed: Bool, isRead: Bool) {
    state.withLock { s in
      s.inFlight.remove(piece)
      guard isRead else { return s.returned.append(piece) }
      if passed { s.passed[piece] = true }
      s.done += Int64(layout.pieceSize(piece))
      s.finished += 1
      let now = ContinuousClock.now
      if let last = s.samples.last, now - last.at < .milliseconds(500) { s.samples[s.samples.count - 1].done = s.done } else { s.samples.append((now, s.done)) }
      if s.samples.count > 40 { s.samples.removeFirst(s.samples.count - 40) }
    }
  }

  func setWaiting(_ isWaiting: Bool) {
    state.withLock { s in
      s.isWaiting = isWaiting
      // Time spent waiting says nothing about how fast it reads.
      if isWaiting { s.samples.removeAll() }
    }
  }

  /// Whether it's time to tell how far it got: twice a second, and at the end.
  func isDueToReport() -> Bool {
    state.withLock { s in
      let now = ContinuousClock.now
      guard s.finished >= wanted.setCount || s.lastReport.map({ now - $0 >= .milliseconds(500) }) ?? true else { return false }
      s.lastReport = now
      return true
    }
  }

  /// Everything before the earliest piece that's still being read, or that went back, is done.
  private static func frontier(_ s: State) -> Int { min(s.inFlight.min() ?? .max, s.returned.min() ?? .max, s.cursor) }

  /// How far it got, to be saved with the transfer.
  func saved(isPaused: Bool) -> SavedCheck {
    state.withLock { s in
      SavedCheck(
        kind: kind, next: min(Self.frontier(s), layout.pieceCount), passed: s.passed.bytes, isPaused: isPaused, pieceCount: layout.pieceCount,
        progress: total > 0 ? Double(s.done) / Double(total) : 1)
    }
  }

  /// How far it got, how fast, and how long the rest takes at that speed.
  func status(isPaused: Bool) -> CheckStatus {
    state.withLock { s in
      let progress = total > 0 ? min(Double(s.done) / Double(total), 1) : 1
      var rate: Double?
      if let first = s.samples.first, let last = s.samples.last {
        let seconds = Double((last.at - first.at).components.seconds) + Double((last.at - first.at).components.attoseconds) / 1e18
        // A few seconds at least, so that one fast piece doesn't promise too much.
        if seconds >= 2, last.done > first.done { rate = Double(last.done - first.done) / seconds }
      }
      let remaining = rate.map { Double(max(total - s.done, 0)) / $0 }
      return CheckStatus(kind: kind, progress: progress, remaining: isPaused || s.isWaiting ? nil : remaining, rate: rate, isPaused: isPaused, isWaiting: s.isWaiting)
    }
  }

  // MARK: Reading

  /// Reads the pieces that are left, with as many readers as the drive and the device allow, and only during this check's
  /// turns on its drive. A hard disk's pieces are read on its own queue, one after the other, between what's written to it.
  /// - Parameter report: Called after pieces were read, at most twice a second.
  /// - Returns: Whether every piece was read. False if it was stopped first.
  func perform(
    _ reader: CheckReader, on drive: Drive, pace: CheckPace, memory: MemoryBudget, gates: CheckGates = .shared, report: @escaping @Sendable () -> Void
  ) async -> Bool {
    let stop = CheckStop()
    return await withTaskCancellationHandler {
      let limit = CheckGates.limit(for: drive)
      setWaiting(true)
      report()
      guard await gates.enter(drive.id, limit: limit, isUrgent: kind != .regular) else { return false }
      let turn = CheckTurn(gates: gates, drive: drive.id, limit: limit)
      defer { turn.leave() }
      setWaiting(false)
      memory.open(Self.account, guaranteed: 0)
      // A regular check is maintenance, and one reader is gentle enough for it.
      let parallel = kind == .regular || drive.isRotational ? 1 : Self.parallelism
      let queue = drive.isRotational ? drive.queue : kind == .regular ? Self.background : Self.readers
      await withTaskGroup(of: Void.self) { group in
        for index in 0..<parallel {
          group.addTask { await self.read(index, parallel, reader, queue, pace, memory, turn, stop, report) }
        }
      }
      reader.closeFiles()
      report()
      return !stop.isSet && isComplete
    } onCancel: {
      stop.set()
    }
  }

  /// One reader: takes pieces until there are none left, rests while the device asks for fewer readers or a pause, and
  /// makes way for checks that hold a transfer up.
  private func read(
    _ index: Int, _ parallel: Int, _ reader: CheckReader, _ queue: DispatchQueue, _ pace: CheckPace, _ memory: MemoryBudget, _ turn: CheckTurn,
    _ stop: CheckStop, _ report: @escaping @Sendable () -> Void
  ) async {
    // The first reader waits for room for its chunk; the others only read if there's room now.
    var hold: MemoryHold?
    if index == 0 { hold = await memory.take(reader.chunk, for: Self.account, as: .cache) } else { hold = memory.takeNow(reader.chunk, for: Self.account, as: .cache) }
    defer { hold?.release() }
    if index > 0, hold == nil { return }
    let buffer = CheckBuffer(count: hold?.bytes ?? min(Self.smallChunk, reader.chunk))
    while !stop.isSet {
      let plan = pace.plan(parallel: parallel)
      // A regular check only goes on while the device is charging and cool.
      let waits = plan.isHalted || kind == .regular && !plan.allowsRegularChecks
      if waits || index >= plan.workers {
        guard !isExhausted else { return }
        if waits, index == 0 {
          setWaiting(true)
          report()
        }
        // A regular check that waits for the charger or for the device to cool doesn't keep a check that holds a transfer
        // up from the drive meanwhile.
        if waits, kind == .regular, !(await turn.makeWay()) { return }
        try? await Task.sleep(for: .seconds(waits ? 5 : 2))
        continue
      }
      if index == 0, state.withLock({ $0.isWaiting }) { setWaiting(false) }
      if kind == .regular {
        setWaiting(turn.gates.isWanted(turn.drive))
        guard await turn.makeWay() else { return }
        setWaiting(false)
      }
      guard let piece = take() else { return }
      let started = ContinuousClock.now
      let passed = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
        queue.async { continuation.resume(returning: reader.verify(piece, in: buffer, stop: stop)) }
      }
      // A piece that was stopped in the middle says nothing.
      finish(piece, passed: passed, isRead: !stop.isSet)
      if isDueToReport() { report() }
      if plan.share > 0, plan.share < 1 {
        let rest = (ContinuousClock.now - started) * ((1 - plan.share) / plan.share)
        try? await Task.sleep(for: min(rest, .seconds(2)))
      }
    }
  }
}
