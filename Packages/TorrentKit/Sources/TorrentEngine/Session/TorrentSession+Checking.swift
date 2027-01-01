import Foundation

/// Checks of the transfers' files, as the session sees them (D2): pausing and resuming them, going on with them after a
/// restart, and regular checks of finished downloads, which start one at a time, the most overdue first, while the device
/// is charging and cool. The checks themselves are TorrentController+Checking.swift.
extension TorrentSession {
  /// Checks that were under way when Swirl closed go on, and the look for due regular checks begins. Called by `start`.
  func startChecks() async {
    reading.pace.update(device: queue.device)
    for id in order { await controllers[id]?.continueSavedCheck() }
    let task = Task { [weak self] in
      while !Task.isCancelled {
        // Not kept while it sleeps, so that a session that's gone isn't held on to.
        do {
          guard let session = self else { return }
          await session.startDueRegularCheck()
        }
        try? await Task.sleep(for: CheckSchedule.look)
      }
    }
    let old = reading.schedule.withLock { schedule in
      defer { schedule = task }
      return schedule
    }
    old?.cancel()
  }

  /// Swirl is closing: checks stop where they are, to go on from there next time. Called by `shutdown` before transfers stop.
  func stopChecks() async {
    let schedule = reading.schedule.withLock { schedule in
      defer { schedule = nil }
      return schedule
    }
    schedule?.cancel()
    for id in order { await controllers[id]?.suspendChecks() }
  }

  /// Pauses the checks of these transfers. They go on from where they got to when they're resumed, also after a restart.
  public func pauseChecking(_ ids: [TorrentID]) async {
    for id in ids { await controllers[id]?.pauseCheck() }
    wake()
  }

  public func resumeChecking(_ ids: [TorrentID]) async {
    for id in ids { await controllers[id]?.resumeCheck() }
    wake()
  }

  /// Regular checks were turned on or off, or are due at another interval.
  func checkSettingsChanged(from old: CheckSettings, to new: CheckSettings) async {
    guard new != old else { return }
    if new.isRegular {
      await startDueRegularCheck()
    } else {
      for id in order { await controllers[id]?.endRegularCheck() }
    }
  }

  /// Starts the regular check of the finished download that's most overdue, if regular checks are on, none runs, and the
  /// device is charging and cool.
  func startDueRegularCheck() async {
    let settings = configuration.checking.tidied
    guard settings.isRegular, reading.pace.plan(parallel: 1).allowsRegularChecks else { return }
    let now = Date()
    var first: (id: TorrentID, due: Date)?
    for id in order {
      guard let controller = controllers[id] else { continue }
      if await controller.isCheckingRegularly { return }
      guard let due = await controller.regularCheckDue(intervalDays: settings.intervalDays), due <= now else { continue }
      if first.map({ due < $0.due }) ?? true { first = (id, due) }
    }
    if let first { await controllers[first.id]?.beginRegularCheck() }
  }
}
