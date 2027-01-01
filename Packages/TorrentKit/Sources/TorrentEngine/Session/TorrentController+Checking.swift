import Foundation

/// What a transfer's controller knows about checking its files. A check that holds the transfer up also sets
/// `checkTask` and `checkProgress` as before, so that nothing is downloaded or uploaded until it's done. While it's
/// paused, `checkTask` is a task that was cancelled: whoever waits for the check then knows that it didn't end.
struct ControllerChecking: Sendable {
  /// The check that's under way or paused, and what kind it is.
  var run: CheckRun?
  var kind: CheckKind?
  var isPaused = false
  /// A regular check goes on beside seeding and holds nothing up, so it has a task of its own.
  var regularTask: Task<Void, Never>?
  /// When progress was last saved, and last told, while the transfer doesn't run.
  var lastSave = ContinuousClock.now
  var lastTold = ContinuousClock.now
}

/// Checking a transfer's files (D2): everything, after an interruption only what may have changed since the last safe
/// point, and from time to time the finished ones. Pieces are read beside the storage, several at once on drives that
/// don't spin (CheckRun in Checking.swift), and how far a check got is saved, so that it goes on from there after a pause
/// or a restart. A transfer to a destination isn't checked here: its pieces are checked as they arrive.
extension TorrentController {
  // MARK: Starting

  /// Starts a check that holds the transfer up until it's done: everything (`full`), or after an interruption only what
  /// may have reached the disk after the last safe point (`recovery`). One that was under way when Swirl closed goes on
  /// from where it got to. A paused one stays paused until the person resumes it.
  func beginCheck(_ kind: CheckKind) {
    guard kind != .regular, let info, let disk = storage as? DiskStorage, resume.destination == nil else { return }
    guard !(checking.isPaused && checking.kind != .regular), checkTask == nil else { return }
    // A regular check makes way: this one reads all it would.
    endRegularCheck()
    if kind == .full {
      for key in Array(peers.keys) { disconnect(key, reason: "rechecking") }
      errorMessage = nil
      log(.info, String(localized: "Checking data"))
    } else {
      log(.info, String(localized: "Resuming after an interruption; checking recent data"))
    }
    let saved = resume.check.flatMap { $0.kind == kind && $0.pieceCount == info.pieceCount ? $0 : nil }
    checkProgress = saved?.progress ?? 0
    checking.kind = kind
    checking.isPaused = false
    environment.stateChanged()
    checkTask = Task { await self.runCheck(kind, info, disk, saved) }
  }

  /// The person asked for everything to be checked. A paused full check goes on, and a paused one after an interruption
  /// becomes a full one.
  func checkEverything() {
    if checking.isPaused, checking.kind == .full { return resumeCheck() }
    if checking.isPaused, checking.kind == .recovery { dropCheck() }
    recheck()
  }

  /// Starts a regular check of a finished download. It reads every piece that's there again while seeding goes on, and
  /// what turns out to be damaged is downloaded again.
  func beginRegularCheck(from saved: SavedCheck? = nil) {
    guard regularCheckDue(intervalDays: 1) != nil, let info, let disk = storage as? DiskStorage else { return }
    checking.kind = .regular
    checking.isPaused = false
    log(.info, String(localized: "Checking the finished download again"))
    checking.regularTask = Task { await self.runCheck(.regular, info, disk, saved) }
    environment.stateChanged()
  }

  /// When this transfer's next regular check is due. Nil if it can't have one now: one that isn't finished, isn't on this
  /// device, has a problem, or is being checked already.
  func regularCheckDue(intervalDays: Int) -> Date? {
    guard checking.kind == nil, checkTask == nil, checkProgress == nil, info != nil, storage is DiskStorage, resume.destination == nil,
      errorMessage == nil, hasPlace, isFinished
    else { return nil }
    return CheckSchedule.due(lastChecked: resume.lastChecked, completed: resume.completedDate, added: resume.addedDate, intervalDays: intervalDays)
  }

  var isCheckingRegularly: Bool { checking.kind == .regular && !checking.isPaused }

  // MARK: Running

  /// Reads what the check is for, then does what it found.
  func runCheck(_ kind: CheckKind, _ info: TorrentInfo, _ disk: DiskStorage, _ saved: SavedCheck?) async {
    // What the storage still keeps for writing goes to the disk first, so that the check sees it.
    if kind != .regular { _ = await disk.flush() }
    let layout = StorageLayout(info: info)
    let have = picker?.have ?? Bitfield(count: info.pieceCount)
    let wanted: Bitfield
    switch kind {
    case .full: wanted = Bitfield(count: info.pieceCount, allSet: true)
    case .recovery: wanted = await disk.recoveryCandidates(have: have, stamps: resume.fileStamps)
    case .regular: wanted = have
    }
    let run = CheckRun(kind: kind, layout: layout, wanted: wanted, from: saved)
    // Paused or replaced while the pieces were worked out.
    guard checking.kind == kind, !checking.isPaused, !Task.isCancelled else { return }
    checking.run = run
    resume.check = run.saved(isPaused: false)
    resumeDirty = true
    // What uploads kept of it in memory may be what's checked now.
    environment.reading.cache.forget(id)
    let reader = await disk.checkReader(info: info)
    // The drive its files are on now, whose queue its writes take too.
    let drive = disk.executor.drive
    let isDone = await run.perform(reader, on: drive, pace: environment.reading.pace, memory: environment.memory) { [weak self] in
      Task { await self?.checkAdvanced(run) }
    }
    guard checking.run === run else { return }
    guard isDone, !Task.isCancelled else {
      // Paused, closing or removed: where it got to stays, to go on from there.
      resume.check = run.saved(isPaused: checking.isPaused)
      if kind != .regular, checkProgress != nil { checkProgress = run.status(isPaused: true).progress }
      resumeDirty = true
      return
    }
    // Files that were renamed or moved meanwhile were read where they had been: what failed there is read again where they are.
    let places = await disk.checkPlaces()
    let moved = Set(places.indices.filter { reader.places.indices.contains($0) && places[$0] != reader.places[$0] })
    if !moved.isEmpty {
      let passed = run.passed
      for piece in wanted.setIndices where !passed[piece] && layout.slices(piece: piece).contains(where: { moved.contains($0.fileIndex) }) {
        if await disk.verify(piece: piece, info: info) { run.markPassed(piece) }
      }
    }
    // Replaced meanwhile, such as a regular check by one that holds the transfer up, which mustn't lose its state.
    guard checking.run === run else { return }
    checking.run = nil
    checking.kind = nil
    // A pause that came in the last moment finds it done.
    checking.isPaused = false
    resume.check = nil
    switch kind {
    case .full:
      let found = run.passed
      if !hasPlace { await decidePlace(found) }
      recheckFinished(found)
    case .recovery:
      recoveryFinished(run.passed.setIndices)
    case .regular:
      regularCheckFinished(run)
    }
  }

  /// A regular check is done. What's damaged is forgotten, so that it's downloaded again, by a transfer that runs at once,
  /// and by one that's paused once the person resumes it.
  func regularCheckFinished(_ run: CheckRun) {
    checking.regularTask = nil
    resume.lastChecked = Date()
    let passed = run.passed
    let damaged = run.wanted.setIndices.filter { !passed[$0] && picker?.have[$0] == true }
    if damaged.isEmpty {
      log(.info, String(localized: "Check complete: everything is as it should be"))
    } else {
      // Peers that heard of them hear that they're gone (BEP 54), and what they asked for of them isn't sent.
      withdraw(damaged)
      for piece in damaged { picker?.setHave(piece, false) }
      recomputeWanted()
      log(.warning, String(localized: "Damaged pieces found on disk: \(damaged.count). They’re downloaded again."))
      // What uploads kept in memory may be the damaged data.
      environment.reading.cache.forget(id)
      for peer in peers.values {
        updateInterest(peer)
        fillRequests(peer)
      }
    }
    resumeDirty = true
    saveResume()
    environment.stateChanged()
  }

  /// A check read more pieces: tells the apps and saves where it got to.
  func checkAdvanced(_ run: CheckRun) {
    guard checking.run === run, !checking.isPaused else { return }
    if run.kind != .regular, checkProgress != nil { checkProgress = run.status(isPaused: false).progress }
    resume.check = run.saved(isPaused: false)
    resumeDirty = true
    let now = ContinuousClock.now
    // A transfer that runs saves itself every few seconds. One that doesn't is saved here, so that its check goes on after
    // a restart from about where it was.
    if !isRunning, now - checking.lastSave >= .seconds(10) {
      checking.lastSave = now
      saveResume()
    }
    // The session only looks every now and then at transfers that don't run.
    if !activity.isActive, now - checking.lastTold >= .seconds(2) {
      checking.lastTold = now
      environment.stateChanged()
    }
  }

  // MARK: Pausing

  /// Pauses the check. It goes on from where it got to when it's resumed, also after a restart. One that holds the
  /// transfer up keeps holding it.
  func pauseCheck() {
    guard let kind = checking.kind, !checking.isPaused else { return }
    checking.isPaused = true
    if let run = checking.run {
      resume.check = run.saved(isPaused: true)
      if kind != .regular, checkProgress != nil { checkProgress = run.status(isPaused: true).progress }
    } else if let info, resume.check?.kind != kind || resume.check?.pieceCount != info.pieceCount {
      // Paused before it read anything: it begins from the start when it's resumed, also after a restart.
      resume.check = SavedCheck(kind: kind, next: 0, passed: nil, isPaused: true, pieceCount: info.pieceCount, progress: 0)
    } else {
      resume.check?.isPaused = true
    }
    if kind == .regular {
      checking.regularTask?.cancel()
      checking.regularTask = nil
    } else {
      checkTask?.cancel()
    }
    log(.info, String(localized: "Check paused"))
    resumeDirty = true
    saveResume()
    environment.stateChanged()
  }

  func resumeCheck() {
    guard let kind = checking.kind, checking.isPaused, let info, let disk = storage as? DiskStorage, resume.destination == nil else { return }
    var saved = checking.run?.saved(isPaused: false) ?? resume.check
    saved?.isPaused = false
    resume.check = saved
    checking.isPaused = false
    log(.info, String(localized: "Check resumed"))
    if kind == .regular {
      checking.regularTask = Task { await self.runCheck(.regular, info, disk, saved) }
    } else {
      checkTask = Task { await self.runCheck(kind, info, disk, saved) }
    }
    resumeDirty = true
    environment.stateChanged()
  }

  /// Forgets a check that's paused or under way, without doing anything with what it found.
  func dropCheck() {
    checkTask?.cancel()
    checkTask = nil
    checkProgress = nil
    endRegularCheck()
    checking.run = nil
    checking.kind = nil
    checking.isPaused = false
    resume.check = nil
  }

  /// Ends a regular check, such as when one that holds the transfer up begins, or regular checks were turned off.
  func endRegularCheck() {
    guard checking.kind == .regular else { return }
    checking.regularTask?.cancel()
    checking.regularTask = nil
    checking.run = nil
    checking.kind = nil
    checking.isPaused = false
    if resume.check?.kind == .regular { resume.check = nil }
  }

  /// The transfer is removed: its checks end, and are forgotten, also one of its files in the cloud.
  func endChecks() {
    dropCheck()
    cloudSeed.checkTask?.cancel()
  }

  /// Swirl is closing: checks stop where they are, and go on from there when it opens again.
  func suspendChecks() {
    if let run = checking.run { resume.check = run.saved(isPaused: checking.isPaused) }
    checking.regularTask?.cancel()
    if checking.kind != .regular, !checking.isPaused { checkTask?.cancel() }
  }

  /// After Swirl opened: a check that was under way goes on from where it got to, and one that was paused stays so.
  func continueSavedCheck() {
    guard let saved = resume.check else { return }
    guard let info, saved.pieceCount == info.pieceCount, storage is DiskStorage, resume.destination == nil else {
      resume.check = nil
      return
    }
    guard saved.isPaused else { return saved.kind == .regular ? beginRegularCheck(from: saved) : beginCheck(saved.kind) }
    checking.kind = saved.kind
    checking.isPaused = true
    if saved.kind != .regular {
      checkProgress = saved.progress
      checkTask = Self.pausedCheck()
    }
  }

  /// What `checkTask` is while a check that holds the transfer up is paused: a task that was cancelled.
  static func pausedCheck() -> Task<Void, Never> {
    let task = Task<Void, Never> { try? await Task.sleep(for: .seconds(3600)) }
    task.cancel()
    return task
  }

  /// How far a check has come, for the apps.
  var checkStatus: CheckStatus? {
    guard let kind = checking.kind else { return nil }
    if let run = checking.run { return run.status(isPaused: checking.isPaused) }
    // Paused since before Swirl was opened.
    return CheckStatus(kind: kind, progress: resume.check?.progress ?? checkProgress ?? 0, isPaused: checking.isPaused)
  }

  // MARK: Safe points

  /// Notes what the files that can still change look like, right after their data was put on the disk, so that a check
  /// after a crash only reads those that look different then.
  /// - Parameter since: When the progress that's saved with it was taken.
  func stampSafePoint(_ state: inout ResumeState, _ storage: (any TorrentStorage)?, since: Date) async {
    guard let disk = storage as? DiskStorage, let info, let bytes = state.have, let have = Bitfield(bytes: bytes, count: info.pieceCount) else { return }
    let stamps = await disk.stamps(have: have, settled: since)
    state.fileStamps = stamps
    resume.fileStamps = stamps
  }

  // MARK: Uploads

  /// How many bytes a peer has asked for already right after `request`, in the same piece, one block after the other.
  static func queuedAhead(after request: BlockRequest, in queue: [BlockRequest]) -> Int {
    var lengths: [Int: Int] = [:]
    for next in queue.prefix(64) where next.piece == request.piece { lengths[next.offset] = next.length }
    var end = request.offset + request.length, ahead = 0
    while let length = lengths[end], length > 0, ahead < 4 << 20 {
      ahead += length
      end += length
    }
    return ahead
  }
}
