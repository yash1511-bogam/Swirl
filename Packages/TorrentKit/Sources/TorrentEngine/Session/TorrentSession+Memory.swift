import Foundation

/// How much memory the engine may use for what's on its way, and on what kind of device.
public struct MemorySettings: Sendable, Codable, Hashable {
  /// Each app says what kind of device it runs on.
  public var deviceClass: MemoryClass
  /// The most to use, in bytes, instead of what the device can spare, such as for tests.
  public var limit: Int?
  /// Whether the session follows the system: Apple's systems saying they're short of memory, and what's left, read every
  /// so often. Tests turn it off, so that the computer they run on can't change what they measure.
  public var followsSystem: Bool

  public init(deviceClass: MemoryClass = .automatic, limit: Int? = nil, followsSystem: Bool = true) {
    self.deviceClass = deviceClass
    self.limit = limit
    self.followsSystem = followsSystem
  }

  /// What may be used at most: what the kind of device allows. What the system has left lowers what may be used now, from
  /// the start on and as it changes (`MemoryBudget.noteFree`).
  public var ceiling: Int { limit.map { max($0, 1 << 20) } ?? deviceClass.ceiling }

  /// Whether what the system has left is read: only without a limit of the settings' own.
  var readsFreeMemory: Bool { followsSystem && limit == nil }
}

/// Who's using how much memory, by use and by transfer, for the developer tools and the diagnostics report.
public struct MemoryReport: Sendable, Hashable {
  public struct Holder: Sendable, Hashable, Identifiable {
    /// The account's name, which is a transfer's ID for transfers.
    public var id: String
    /// The transfer's name, or the account's for what isn't a transfer.
    public var name: String
    public var isTransfer: Bool
    public var reserved: Int
    public var guaranteed: Int
    public var byUse: [MemoryUse: Int]
  }

  public var deviceClass: MemoryClass
  /// What may be used now, and at most on this device.
  public var limit: Int
  public var ceiling: Int
  public var reserved: Int
  /// The most that was counted at once since the app was opened.
  public var peak: Int
  /// What's promised to accounts, used or not.
  public var promised: Int
  /// How many wait for room.
  public var waiting: Int
  public var pressure: MemoryBudget.Pressure
  public var byUse: [MemoryUse: Int]
  /// The largest first.
  public var holders: [Holder]
  /// What the system said it has left the last time it was read, where it says.
  public var free: Int? = nil

  /// The same as plain lines, for a report that goes along with a problem. Names of transfers are left out of it.
  public var lines: [String] {
    func size(_ bytes: Int) -> String { String(format: "%.1f MB", Double(bytes) / 1_048_576) }
    func uses(_ all: [MemoryUse: Int]) -> String {
      MemoryUse.allCases.compactMap { use in all[use].flatMap { $0 > 0 ? "\(use.rawValue) \(size($0))" : nil } }.joined(separator: ", ")
    }
    var lines = [
      "Memory: \(size(reserved)) of \(size(limit)), at most \(size(ceiling)) (\(deviceClass.rawValue)), peak \(size(peak))",
      "Promised \(size(promised)), waiting \(waiting), pressure \(pressure.name)" + (free.map { ", free \(size($0))" } ?? ""),
    ]
    if !byUse.isEmpty { lines.append("By use: \(uses(byUse))") }
    for (index, holder) in holders.enumerated() {
      let what = holder.isTransfer ? "Transfer \(index + 1)" : holder.name
      lines.append("\(what): \(size(holder.reserved)) of \(size(holder.guaranteed)) promised\(holder.byUse.isEmpty ? "" : " (\(uses(holder.byUse)))")")
    }
    return lines
  }
}

/// What the session knows about memory.
struct SessionMemory: Sendable {
  /// While the system is very short of memory, the one transfer to a destination that may go on.
  var onlyDestination: TorrentID?
  /// Whether the queue looks again soon for transfers that wait for memory.
  var isLookingAgain = false
  /// Reads what the system has left every so often.
  var reading: Task<Void, Never>?
}

extension TorrentSession {
  /// How often what the system has left is read again. Android doesn't warn an app that's on screen since version
  /// 14, and iOS only shortly before it ends one, so this is how the budget follows the system meanwhile.
  static let readingPause: Duration = .seconds(30)

  /// Starts listening to the system's warnings, and reading what it has left, when the session starts.
  func startMemory() {
    memoryBudget.onPressure { [weak self] level in
      Task { await self?.reactToPressure(level) }
    }
    followSystem(configuration.memory.followsSystem)
    followReadings(configuration.memory)
  }

  func stopMemory() {
    followSystem(false)
    memoryState.reading?.cancel()
    memoryState.reading = nil
  }

  private func followSystem(_ isOn: Bool) {
    #if canImport(Darwin)
    if isOn { memoryBudget.followSystemPressure() } else { memoryBudget.stopFollowingSystemPressure() }
    #endif
  }

  /// Reads what the system has left at once and then every so often, away from the session, and lets the budget follow
  /// it. Where the system doesn't say, as on the Mac, there's nothing to read, and its warnings are all there is.
  private func followReadings(_ settings: MemorySettings) {
    // Cancelled first, so that a reading it's still making can't count once the readings stopped.
    memoryState.reading?.cancel()
    memoryState.reading = nil
    let budget = memoryBudget, pause = Self.readingPause
    guard started, settings.readsFreeMemory else { return budget.stopReading() }
    memoryState.reading = Task.detached(priority: .utility) {
      while !Task.isCancelled, let free = MemoryBudget.freeMemory() {
        budget.noteFree(free)
        try? await Task.sleep(for: pause)
      }
    }
  }

  /// The app came to the front. What the system has left may have changed a lot meanwhile, so it's read again at once
  /// rather than at the next turn.
  public func appCameToFront() async {
    guard started, configuration.memory.readsFreeMemory else { return }
    let budget = memoryBudget
    await Task.detached(priority: .userInitiated) {
      if let free = MemoryBudget.freeMemory() { budget.noteFree(free) }
    }.value
  }

  /// The settings say that this is another kind of device, or give another limit.
  func memorySettingsChanged(from old: MemorySettings, to new: MemorySettings) async {
    guard new != old else { return }
    if new.followsSystem != old.followsSystem, started { followSystem(new.followsSystem) }
    if new.readsFreeMemory != old.readsFreeMemory { followReadings(new) }
    guard new.deviceClass != old.deviceClass || new.limit != old.limit else { return }
    memoryBudget.setCeiling(new.ceiling)
    for id in order { await controllers[id]?.memoryClassChanged() }
  }

  /// Tells the engine that the system is short of memory, or isn't any more. This is the one way in for every system:
  /// iOS's memory warning, Android's levels, and the developer tools. Apple's systems are also listened to by the session
  /// itself. A warning counts for a while unless another one comes, and normal ends it at once, though the memory that
  /// may be used grows back slowly.
  public func memoryPressure(_ level: MemoryBudget.Pressure) async {
    let before = memoryBudget.pressure
    memoryBudget.notePressure(level)
    // A change reaches `reactToPressure` by itself. Another warning at the same level still asks for memory back.
    if memoryBudget.pressure == before { await reactToPressure(before) }
  }

  /// At a warning nothing new is started and what nothing was asked for yet goes; at a serious one everything that wasn't
  /// checked goes, and only one transfer to a destination goes on. The others wait in the queue until there's enough again.
  func reactToPressure(_ level: MemoryBudget.Pressure) async {
    if level != .critical { memoryState.onlyDestination = nil }
    for id in order { await controllers[id]?.memoryPressure(level) }
    requestQueueUpdate()
  }

  /// Asked by the queue before it runs a transfer. A transfer to a destination only starts once what it needs can be
  /// promised, and while the system is very short of memory only one of them goes on. One that waits says why.
  func memoryAllowsStart(_ controller: TorrentController) async -> Bool {
    guard await controller.memoryAllowsStart() else {
      // Pieces that never fit don't fit any sooner for asking again.
      if await controller.memoryNeed != nil { lookAgainForMemory() }
      return false
    }
    guard memoryBudget.pressure == .critical, await controller.goesToDestination else { return true }
    // The queue asks in its order, so the first one that can go on is the one that does, until it stops.
    if let only = memoryState.onlyDestination, only != controller.id, let other = controllers[only], await other.isRunning {
      lookAgainForMemory()
      return false
    }
    memoryState.onlyDestination = controller.id
    return true
  }

  /// Memory can come free without anything else changing, such as when an upload that isn't a torrent ends. While
  /// something waits for it, the queue looks again every few seconds.
  func lookAgainForMemory() {
    guard !memoryState.isLookingAgain else { return }
    memoryState.isLookingAgain = true
    Task { [weak self] in
      try? await Task.sleep(for: .seconds(5))
      await self?.lookedAgainForMemory()
    }
  }

  private func lookedAgainForMemory() {
    memoryState.isLookingAgain = false
    requestQueueUpdate()
  }

  /// Who's using how much memory now, by use and by transfer.
  public func memoryUsage() async -> MemoryReport {
    let usage = memoryBudget.usage
    var holders: [MemoryReport.Holder] = []
    for account in usage.accounts {
      let name = await controllers[TorrentID(rawValue: account.owner)]?.memoryName
      holders.append(
        MemoryReport.Holder(
          id: account.owner, name: name ?? account.owner, isTransfer: name != nil, reserved: account.reserved, guaranteed: account.guaranteed,
          byUse: account.byUse))
    }
    return MemoryReport(
      deviceClass: configuration.memory.deviceClass, limit: usage.limit, ceiling: usage.ceiling, reserved: usage.reserved, peak: usage.peak,
      promised: usage.promised, waiting: usage.waiting, pressure: usage.pressure, byUse: usage.byUse, holders: holders, free: usage.free)
  }
}
