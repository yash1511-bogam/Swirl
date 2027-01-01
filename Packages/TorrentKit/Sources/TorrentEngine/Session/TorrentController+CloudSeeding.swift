import Foundation

/// What a transfer to the cloud keeps for sharing, seeding and playing from there while it runs.
struct ControllerCloudSeed {
  /// The pieces that can really be sent now, as far as peers were told. Nil for transfers on this device.
  var offerable: Bitfield?
  /// How many of them wait on this device on their way.
  var fromDevice = 0
  /// Reads what arrived at the place, for peers while seeding from the cloud, and for players.
  var reader: CloudReadStorage?
  /// Whether the reader counts in the transfer's own account, which there only is while it runs.
  var readerIsRunning = false
  /// The account the reads count for, once the place was reached.
  var account: String?
  /// The place takes files but can't give them back.
  var cannotRead = false
  /// When the files that arrived were last looked at, and the look that's under way.
  var lastLook: ContinuousClock.Instant?
  var looking: Task<Void, Never>?
  /// The month's limit for reading is reached until then.
  var limitUntil: Date?
  /// A check of the files in the cloud that's under way.
  var checkTask: Task<Void, Never>?
  /// Pieces fetched again for a player that passed their check, when that was last counted.
  var replayed = 0
  /// Where a player read last, and when.
  var playhead: (file: Int, offset: Int64, at: ContinuousClock.Instant)?
}

/// Sharing what goes to the cloud.
///
/// While it downloads, a transfer to the cloud offers the checked pieces that wait on this device for the upload, in
/// memory or in the buffer, and only those: peers hear of them once a second, so that a piece that's sent right away isn't
/// offered for nothing, and they hear that a piece isn't there anymore (BEP 54) as soon as it left. With seeding from the
/// cloud on, the pieces of files that arrived are offered as well, read from the service when peers ask for them
/// (`CloudReadStorage`), and the transfer doesn't end once everything arrived but seeds until its goals are reached. Files
/// that changed or are gone there stop being offered, and say so. A check reads what's there against the torrent, which is
/// also how a torrent whose files are there already starts. Players get a file from this device while it's here and from
/// the service once it arrived; what was sent already but can't be read there yet is fetched again for them.
extension TorrentController {
  /// How often the files that arrived are looked at, to notice changes.
  static let cloudLookInterval: Duration = .seconds(1800)
  /// How far ahead of a player pieces are fetched again.
  static let playWindow: Int64 = 16 << 20
  /// A player that hasn't asked for anything in this long has stopped.
  static let playIdle: Duration = .seconds(60)

  /// Whether a transfer to the cloud seeds from there once its files arrived.
  var seedsFromCloud: Bool { resume.destination != nil && environment.configuration().cloudSeeding.isOn }

  /// What uploads to peers read from: for a transfer to the cloud the reader, which has what's on this device first.
  var uploadSource: (any TorrentStorage)? {
    if let reader = cloudSeed.reader { return reader }
    return storage
  }

  // MARK: The reader

  /// The reader of the place the files went to, made when it's first needed. Nil if the place can't be reached or read.
  func cloudReader() -> CloudReadStorage? {
    guard resume.destination != nil, let info else { return nil }
    if let reader = cloudSeed.reader, cloudSeed.readerIsRunning == isRunning { return reader }
    // One from while it ran, or from before it started, counts in the wrong account.
    if let old = cloudSeed.reader { Task { await old.close() } }
    cloudSeed.reader = nil
    guard case .ready(let target, _) = resolveDestinations() else { return nil }
    guard let place = Self.readablePlace(target) else {
      cloudSeed.cannotRead = true
      return nil
    }
    cloudSeed.cannotRead = false
    cloudSeed.account = place.readingAccount
    // Without a running transfer there's no account of its own, and what's read counts as the session's cache.
    let memory = isRunning ? transferMemory : TransferMemory(budget: environment.memory, owner: ReadCache.account)
    let reader = CloudReadStorage(
      info: info, torrent: id, destination: place, renames: resume.renames, ledger: environment.cloudReads, memory: memory,
      limit: environment.configuration().cloudSeeding.limit
    ) { [weak self] event in
      Task { await self?.cloudReaderSaid(event) }
    }
    cloudSeed.reader = reader
    cloudSeed.readerIsRunning = isRunning
    return reader
  }

  /// A place that can give back what it took. A group of places of which none can has no account to read from
  /// (DestinationGroup+Reading.swift), and can't either.
  static func readablePlace(_ target: any TorrentDestination) -> (any ReadableTorrentDestination)? {
    guard let place = target as? any ReadableTorrentDestination, !place.readingAccount.isEmpty else { return nil }
    return place
  }

  /// Tells the reader what arrived and where, what's on this device, and what it may do.
  func syncReader(_ reader: CloudReadStorage) async {
    let progress = resume.stream ?? StreamProgress()
    var files: [Int: String?] = [:]
    for index in progress.finished where info?.files.indices.contains(index) == true { files.updateValue(progress.places?[index], forKey: index) }
    await reader.update(
      arrived: files, stream: stream, limit: environment.configuration().cloudSeeding.limit, seeds: seedsFromCloud,
      changed: resume.cloudSeed?.changed ?? [:])
  }

  /// The transfer stops: what it read goes, and peers are gone anyway.
  func endCloudSeeding() {
    if let reader = cloudSeed.reader { Task { await reader.close() } }
    cloudSeed.reader = nil
    cloudSeed.offerable = nil
    cloudSeed.fromDevice = 0
    cloudSeed.playhead = nil
    cloudSeed.looking?.cancel()
    cloudSeed.looking = nil
    cloudSeed.lastLook = nil
  }

  // MARK: Every second

  func cloudSeedTick() async {
    guard resume.destination != nil, isRunning, info != nil else { return }
    if let until = cloudSeed.limitUntil, Date() >= until || !isLimitReached { cloudSeed.limitUntil = nil }
    if let reader = cloudReader() {
      await syncReader(reader)
      if seedsFromCloud, cloudSeed.looking == nil, cloudSeed.lastLook.map({ ContinuousClock.now - $0 >= Self.cloudLookInterval }) ?? true {
        cloudSeed.lastLook = .now
        cloudSeed.looking = Task { await self.lookInCloud(reader) }
      }
    }
    guard isRunning else { return }
    await refreshCloudOffer(announcing: true)
    tendReplay()
  }

  /// Whether the month's limit for the account is reached now.
  private var isLimitReached: Bool {
    guard let account = cloudSeed.account, let limit = environment.configuration().cloudSeeding.limit else { return false }
    return environment.cloudReads.used(by: account) >= limit
  }

  /// Looks at the next files that arrived, to notice those that changed or are gone. What each looked like the first time
  /// is kept, also for the next start.
  private func lookInCloud(_ reader: CloudReadStorage) async {
    defer { cloudSeed.looking = nil }
    let (found, _) = await reader.look(seen: resume.cloudSeed?.seen ?? [:])
    guard !found.isEmpty else { return }
    var state = resume.cloudSeed ?? CloudSeedState()
    var seen = state.seen ?? [:]
    for (index, file) in found where seen[index] == nil { seen[index] = file }
    guard seen != state.seen ?? [:] else { return }
    state.seen = seen
    resume.cloudSeed = state
    resumeDirty = true
  }

  func cloudReaderSaid(_ event: CloudReadStorage.Event) async {
    guard resume.destination != nil, let info else { return }
    switch event {
    case .changed(let files):
      var state = resume.cloudSeed ?? CloudSeedState()
      var changed = state.changed ?? [:]
      for (index, isGone) in files.sorted(by: { $0.key < $1.key }) where changed[index] == nil && info.files.indices.contains(index) {
        changed[index] = isGone
        let name = info.files[index].name
        log(
          .warning,
          isGone
            ? String(localized: "“\(name)” is no longer in the cloud, so its pieces aren’t shared anymore.")
            : String(localized: "“\(name)” changed in the cloud, so its pieces aren’t shared anymore."))
      }
      state.changed = changed
      resume.cloudSeed = state
      resumeDirty = true
    case .limitReached:
      guard cloudSeed.limitUntil == nil else { return }
      cloudSeed.limitUntil = CloudReadLedger.nextMonth(after: Date())
      log(.info, String(localized: "This month’s limit for reading from the cloud is reached."))
    }
    await refreshCloudOffer(announcing: false)
    environment.stateChanged()
  }

  // MARK: What peers are offered

  /// Works out what a transfer to the cloud can really send now, and tells peers. Pieces that aren't there anymore are
  /// withdrawn at once (BEP 54); new ones are only told when `announcing`, once a second, so that one that leaves again at
  /// once isn't offered for nothing.
  func refreshCloudOffer(announcing: Bool) async {
    guard resume.destination != nil, isRunning, let info else { return }
    var truth = Bitfield(count: info.pieceCount)
    var device = 0
    if let stream {
      let held = await stream.offerable()
      for piece in held.setIndices where piece < truth.count { truth[piece] = true }
      device = held.setCount
    }
    if let reader = cloudSeed.reader {
      let readable = await reader.readable()
      for piece in readable.setIndices where piece < truth.count { truth[piece] = true }
    }
    guard isRunning, self.info != nil else { return }
    let old = cloudSeed.offerable ?? Bitfield(count: info.pieceCount)
    // Withdrawn while peers still know them as offered, so that those that heard of them hear that they're gone.
    let gone = old.setIndices.filter { !truth[$0] }
    if !gone.isEmpty { withdraw(gone) }
    var next = Bitfield(count: info.pieceCount)
    if announcing {
      next = truth
    } else {
      for piece in old.setIndices where truth[piece] { next[piece] = true }
    }
    cloudSeed.offerable = next
    cloudSeed.fromDevice = device
    guard announcing else { return }
    // Withdrawn ones that are back, such as those of a file that has arrived now, and those that are new.
    let back = parts.withdrawn.filter { $0 < next.count && next[$0] }
    if !back.isEmpty { offerAgain(Array(back)) }
    let new = next.setIndices.filter { !old[$0] && !back.contains($0) }
    guard !new.isEmpty else { return }
    for peer in peers.values {
      for piece in new where peer.bitfield?[piece] != true { peer.send(.have(piece)) }
      peer.wire.heardPieces = true
    }
  }

  /// The stream finished: with seeding from the cloud, the transfer goes on from there, and otherwise it ends as before.
  /// - Returns: Whether it goes on.
  func keepsSeedingFromCloud() async -> Bool {
    guard seedsFromCloud, isRunning else { return false }
    guard let reader = cloudReader() else {
      if cloudSeed.cannotRead { log(.info, String(localized: "This place can’t be read back, so nothing is shared from there.")) }
      return false
    }
    await syncReader(reader)
    guard isRunning else { return true }
    await refreshCloudOffer(announcing: true)
    return true
  }

  /// Seeding from the cloud was turned off: transfers that only went on for it end, as they did before it existed.
  func cloudSeedingTurnedOff() {
    guard resume.destination != nil, isRunning, isFinished else { return }
    resume.userState = .stopped
    stop()
  }

  // MARK: Snapshot

  func applyCloudSeeding(to snapshot: inout TorrentSnapshot) {
    guard resume.destination != nil, let info else { return }
    let settings = environment.configuration().cloudSeeding
    if cloudSeed.account == nil, cloudSeed.reader == nil, !cloudSeed.cannotRead, case .ready(let target, _) = resolveDestinations() {
      // Once, so that what was read this month can be shown before anything is read.
      if let place = Self.readablePlace(target) { cloudSeed.account = place.readingAccount } else { cloudSeed.cannotRead = true }
    }
    let changed = resume.cloudSeed?.changed?.count ?? 0
    var notice: String?
    if let until = cloudSeed.limitUntil, settings.isOn {
      notice = String(localized: "This month’s limit for reading from the cloud is reached. Seeding from there starts again on \(until.formatted(date: .abbreviated, time: .omitted)).")
    } else if changed > 0 {
      notice = String(localized: "Files changed or removed in the cloud: \(changed). Their pieces aren’t shared anymore. Check the files in the cloud to send them again.")
    } else if cloudSeed.cannotRead, settings.isOn {
      notice = String(localized: "This place can’t be read back, so nothing is shared from there.")
    }
    snapshot.cloudSeeding = CloudSeedingStatus(
      isOn: settings.isOn && !cloudSeed.cannotRead, canRead: !cloudSeed.cannotRead, offered: isRunning ? offeredPieces?.setCount ?? 0 : 0,
      pieces: info.pieceCount, fromDevice: isRunning ? cloudSeed.fromDevice : 0,
      readThisMonth: cloudSeed.account.map { environment.cloudReads.used(by: $0) } ?? 0, monthlyLimit: settings.limit, changedFiles: changed,
      notice: notice)
  }

  /// What it would read from the service to reach its seeding goal, for the estimate before seeding from the cloud is on.
  func cloudSeedingNeed() -> (size: Int64, reading: Int64)? {
    guard resume.destination != nil, info != nil else { return nil }
    ensurePrepared()
    let size = wantedFileBytes
    let goal = resume.ratioLimit.flatMap { $0 > 0 && $0.isFinite ? $0 : nil } ?? 1
    // However large a goal someone set, the estimate stays one that can be added up with the others.
    let reading = max(Int64(min(goal * Double(size), Double(1 << 50))) - resume.uploadedTotal, 0)
    return (size, reading)
  }

  // MARK: Players

  /// A player reads at this place of a file of a transfer to the cloud. What the upload doesn't have and the service can't
  /// give yet is fetched again for it, and comes before everything else.
  func focusCloudPlayback(file index: Int, offset: Int64) async {
    guard resume.destination != nil, let info, info.files.indices.contains(index) else { return }
    let now = ContinuousClock.now
    // A player asks for every few hundred kilobytes; the window only moves on now and then.
    if let last = cloudSeed.playhead, last.file == index, abs(last.offset - offset) < 1 << 20, now - last.at < .seconds(2) { return }
    cloudSeed.playhead = (index, offset, now)
    guard isRunning, let stream else { return }
    if let reader = cloudReader() {
      await syncReader(reader)
      // All of it comes from the service.
      if await reader.isUsable(file: index) {
        stream.replay.want([], memory: transferMemory)
        return
      }
    }
    let layout = StorageLayout(info: info)
    let file = info.files[index]
    guard file.length > 0, offset >= 0, offset < file.length else { return }
    let first = layout.piece(forFile: index, offset: offset)
    let last = layout.piece(forFile: index, offset: min(offset + Self.playWindow, file.length - 1))
    var wanted: [(piece: Int, size: Int)] = []
    for piece in first...last {
      // What the upload holds comes with it; what was fetched again stays.
      let isHeld = await stream.holds(piece)
      if stream.replay.holds(piece) || !isHeld { wanted.append((piece, layout.pieceSize(piece))) }
    }
    guard isRunning, self.stream === stream else { return }
    stream.replay.want(wanted, memory: transferMemory)
    picker?.deadlineWindow = first..<(last + 1)
    await updateWindow()
  }

  /// A player that went away lets go of what was fetched for it, and pieces fetched again are counted once.
  private func tendReplay() {
    guard let stream else { return }
    if let playhead = cloudSeed.playhead, ContinuousClock.now - playhead.at > Self.playIdle {
      cloudSeed.playhead = nil
      stream.replay.clear()
      picker?.deadlineWindow = nil
    }
    let passed = stream.replay.passed
    guard passed != cloudSeed.replayed else { return }
    cloudSeed.replayed = passed
    // A piece that was fetched again counted as downloaded once more.
    recomputeWanted()
  }

  /// Whether a player can have these bytes now: for a transfer to the cloud from this device or from the service.
  func canPlay(file index: Int, offset: Int64, length: Int64) async -> Bool {
    guard resume.destination != nil else { return isAvailable(file: index, offset: offset, length: length) }
    guard let reader = cloudReader() else { return false }
    await syncReader(reader)
    return await reader.canPlay(file: index, offset: offset, length: length)
  }

  /// Bytes of a file of a transfer to the cloud for a player, through the one reader that switches between this device and
  /// the service.
  func cloudFileBytes(file index: Int, offset: Int64, length: Int) async -> Data? {
    guard let reader = cloudReader() else { return nil }
    await syncReader(reader)
    return await reader.fileBytes(file: index, offset: offset, length: length)
  }

  // MARK: Checking what's in the cloud

  /// Reads the files at the place and checks them against the torrent. Those that are right count as arrived, also ones
  /// that were there before, and those that aren't are sent again. A running transfer stops for it and starts again after.
  func checkCloud() {
    guard resume.destination != nil, info != nil, cloudSeed.checkTask == nil, checkProgress == nil else { return }
    cloudSeed.checkTask = Task { await self.runCloudCheck(first: false) }
  }

  /// It was added to a place that may have its files already: they're checked before anything is sent.
  func lookInCloudFirst() {
    picker?.allowedPieces = []
    guard cloudSeed.checkTask == nil, checkProgress == nil else { return }
    cloudSeed.checkTask = Task { await self.runCloudCheck(first: true) }
  }

  private func runCloudCheck(first: Bool) async {
    guard let info else { return checkEnded(first: first, restart: false) }
    // A place that can't be read leaves the transfer as it is.
    guard case .ready(let target, _) = resolveDestinations(), let place = Self.readablePlace(target) else {
      log(.warning, String(localized: "The files in the cloud can’t be read from here, so they can’t be checked."))
      return checkEnded(first: first, restart: false)
    }
    let wasRunning = isRunning
    if !first {
      if wasRunning { await stop(announce: false)?.save.value }
      // The stream from before knows best how far it got. The next start begins from what the check found instead.
      if let stream {
        resume.stream = await stream.remember()
        // What it still ends at the destination is over before the files there are looked at, and before a next stream
        // can open any of them, since it won't know about this one.
        await stream.stillEnding()?.value
        if self.stream === stream {
          self.stream = nil
          storage = nil
        }
      }
    }
    checkProgress = 0
    environment.stateChanged()
    log(.info, String(localized: "Checking the files in the cloud"))
    var progress = resume.stream ?? StreamProgress()
    // The files that are on their way have no file there yet, and go on where they got to.
    var files: [Int: String?] = [:]
    let onTheirWay = progress.onTheirWay
    for index in wantedFiles where !onTheirWay.contains(index) && info.files[index].length > 0 {
      files.updateValue(progress.finished.contains(index) ? progress.places?[index] : nil, forKey: index)
    }
    let paths = Self.destinationPaths(info, renames: resume.renames)
    let result = await CloudCheck.run(
      info: info, destination: place, files: files, paths: paths, memory: TransferMemory(budget: environment.memory, owner: ReadCache.account),
      ledger: environment.cloudReads
    ) { [weak self] fraction in
      Task { await self?.updateCheckProgress(fraction) }
    }
    // The transfer was removed meanwhile (`endChecks`): nothing more happens, and it doesn't start again.
    guard !Task.isCancelled else {
      cloudSeed.checkTask = nil
      checkProgress = nil
      return
    }
    guard !result.isIncomplete else {
      log(.warning, String(localized: "The files in the cloud couldn’t all be read, so nothing was changed. Try again later."))
      return checkEnded(first: first, restart: wasRunning)
    }
    var state = resume.cloudSeed ?? CloudSeedState()
    var seen = state.seen ?? [:], changed = state.changed ?? [:]
    for (index, file) in result.passed {
      progress.finished.insert(index)
      progress.places = (progress.places ?? [:]).merging([index: file.place]) { $1 }
      progress.checks = (progress.checks ?? [:]).merging([index: .checked]) { $1 }
      seen[index] = file
      changed[index] = nil
    }
    for index in result.failed where progress.finished.contains(index) {
      // It's sent again. What's there under its name isn't replaced: the new one gets another free name.
      progress.finished.remove(index)
      progress.places?[index] = nil
      progress.checks?[index] = nil
      seen[index] = nil
      changed[index] = nil
    }
    state.seen = seen.isEmpty ? nil : seen
    state.changed = changed.isEmpty ? nil : changed
    if first { state.looksFirst = nil }
    resume.cloudSeed = state.isEmpty ? nil : state
    resume.stream = progress
    if let made = try? sender() {
      let have = await made.sent()
      picker?.resetHave(have)
    }
    recomputeWanted()
    let complete = wantedFiles.filter { progress.finished.contains($0) || info.files[$0].length == 0 }.count
    log(.info, String(localized: "Files that are complete in the cloud: \(complete) of \(wantedFiles.count)"))
    // What it read before is of other files now.
    if let reader = cloudSeed.reader { Task { await reader.close() } }
    cloudSeed.reader = nil
    checkEnded(first: first, restart: wasRunning)
  }

  private func checkEnded(first: Bool, restart: Bool) {
    cloudSeed.checkTask = nil
    checkProgress = nil
    if first, resume.cloudSeed?.looksFirst == true {
      resume.cloudSeed?.looksFirst = nil
      if resume.cloudSeed?.isEmpty == true { resume.cloudSeed = nil }
    }
    // Everything is there now, and nothing is shared from there: it ends as an upload that finished does, since it
    // couldn't start again.
    let isDone = !first && resume.userState == .active && isFinished && !seedsFromCloud
    if isDone {
      if resume.completedDate == nil { finished() }
      resume.userState = .stopped
    }
    resumeDirty = true
    saveResume()
    if first {
      // Now what's missing is sent.
      if isRunning { beginStream() }
    } else if restart, !isDone, resume.userState == .active {
      start()
    }
    environment.stateChanged()
  }

  /// Every file's folders and name as the destination gets them: in the torrent's own folder, with the names it was sent with.
  static func destinationPaths(_ info: TorrentInfo, renames: [Int: [String]]) -> [[String]] {
    var paths = info.files.map(\.path)
    for (index, path) in renames where paths.indices.contains(index) {
      let safe = PathSanitizer.path(path)
      if !safe.isEmpty { paths[index] = safe }
    }
    return info.isMultiFile ? paths.map { [info.name] + $0 } : paths
  }
}
