import Foundation

/// What a transfer's controller knows about the way of its files to the cloud, next to its stream.
struct ControllerCloud: Sendable {
  /// How fast the download may go so that it follows a slower upload, and what it was held to last.
  var pace = UploadPace()
  var paceRate: Int?
  /// When a stream whose destination failed is tried again, and why it stopped.
  var retry = DestinationRetry()
  /// The next start of the stream goes on with the same one, which keeps what waits in its buffer, rather than reading
  /// what was saved. Only while the transfer runs.
  var reusesStream = false
  /// How often a stream was started, so that a start that waited meanwhile notices a later one and leaves it to that.
  var streamStarts = 0
  /// Copies of what's saved on this device that go to other places, by the name of their place.
  var copies: [String: DestinationMirror] = [:]
  var copyRetries: [String: DestinationRetry] = [:]
  var copyTasks: [String: Task<Void, Never>] = [:]
  /// Why a copy waits, in the words people see.
  var copyNotices: [String: String] = [:]
  /// What the last second measured of the upload half.
  var sending: SendingProgress?
}

/// Downloading and uploading, separated. A transfer straight to the cloud downloads as fast as its swarm sends while
/// what waits for the upload is below its target, and then follows the upload smoothly (`UploadPace`), held through its
/// share of the global limit. A service that's down is tried again with growing breaks for days (`DestinationRetry`),
/// and expired sign-ins, full storage and missing rights wait for the person and say what to do. A transfer that's saved
/// on this device can send copies to other places too, which read the files here at their own pace (`DestinationMirror`).
/// More than one place without a copy here goes through a `DestinationGroup`. The snapshot has the upload half's own
/// progress, speed and remaining time, and the transfer's remaining time is the slower half's.
extension TorrentController {
  /// The limits for what goes to the cloud.
  var cloudLimiter: LimiterChain { LimiterChain(limiters: [environment.cloudUpload]) }

  /// How many places the files go to, the copy on this device not counted.
  var placeCount: Int { (resume.destination == nil ? 0 : 1) + (resume.copies?.count ?? 0) }

  /// What the account has to be promised for copies of what's saved here: each copy's sink and what it reads at once.
  var copiesMemoryNeed: Int {
    guard resume.destination == nil else { return 0 }
    return min(resume.copies?.count ?? 0, DestinationGroup.most) * (TransferNeeds.sink + DestinationMirror.chunk)
  }

  /// Whether every copy of what's saved here arrived at its place, or can't, so that a seeding goal may stop the transfer.
  var copiesArrived: Bool {
    guard resume.destination == nil, let copies = resume.copies, !copies.isEmpty else { return true }
    let wanted = wantedFiles
    return copies.allSatisfy { name in
      wanted.isSubset(of: resume.copyProgress?[name]?.finished ?? []) || cloud.copyRetries[name]?.problem == .permanent
        || cloud.copies[name] == nil && cloud.copyNotices[name] != nil
    }
  }

  /// The sinks of a transfer straight to the cloud, which are as many as its places.
  var streamSinkNeed: Int { TransferNeeds.sink * max(min(placeCount, DestinationGroup.most), 1) }

  /// The place a transfer's files go to straight from the download, or a group of all of them when there are more.
  func resolveDestinations() -> TorrentDestinationResult {
    guard let first = resume.destination else { return .unavailable(message: "") }
    let names = Array(([first] + (resume.copies ?? [])).prefix(DestinationGroup.most))
    guard names.count > 1 else { return environment.destination(first) }
    var members: [DestinationGroup.Member] = []
    for name in names {
      switch environment.destination(name) {
      case .unavailable(let message): return .unavailable(message: message)
      case .ready(let destination, let isTemporary): members.append(DestinationGroup.Member(destination: destination, isTemporary: isTemporary))
      }
    }
    let group = DestinationGroup(members)
    return .ready(group) { group.isTemporary($0) }
  }

  /// How large the buffer of a transfer straight to the cloud may be now. Its room is taken when it opens, and other
  /// transfers' buffers count as taken.
  func streamBuffer() -> Int64? {
    let configuration = environment.configuration()
    return configuration.cloud.bufferSize(available: PieceSpill.freeForBuffers(), keepFree: configuration.disk.reserve)
  }

  // MARK: Retrying

  /// The stream stopped for a problem that's worth trying again: soon at first, then with growing breaks, for days, and
  /// every half hour for one that waits for the person. Everything that arrived is kept.
  func streamFailed(_ message: String, problem: DestinationProblem) {
    let delay = cloud.retry.failed(problem, now: Date(), jitter: Double.random(in: 0..<1)) ?? DestinationRetry.longest
    streamNotice = Self.notice(message, problem, retryAt: cloud.retry.next)
    streamRetry?.cancel()
    streamRetry = Task { [weak self] in
      try? await Task.sleep(for: .seconds(delay))
      guard !Task.isCancelled else { return }
      await self?.retryStream()
    }
  }

  /// Something arrived, so the next problem starts with a short break again.
  func streamGotOn() {
    guard cloud.retry.failures > 0 else { return }
    cloud.retry.succeeded()
  }

  /// What people see while it waits to try again.
  static func notice(_ message: String, _ problem: DestinationProblem, retryAt: Date?) -> String {
    if let advice = problem.advice { return "\(message) \(advice)" }
    guard problem == .temporary, let retryAt else { return message }
    return String(localized: "\(message) Swirl tries again at \(retryTime(retryAt)).")
  }

  static func retryTime(_ date: Date, now: Date = Date()) -> String {
    Calendar.current.isDate(date, inSameDayAs: now)
      ? date.formatted(date: .omitted, time: .shortened) : date.formatted(date: .abbreviated, time: .shortened)
  }

  // MARK: Every second

  func cloudTick() async {
    guard isRunning else { return }
    // What peers are offered, seeding and playing from the cloud: TorrentController+CloudSeeding.swift.
    await cloudSeedTick()
    // It may have stopped meanwhile, which ended its copies and its pace.
    guard isRunning else { return }
    if let stream {
      await paceStream(stream)
    } else if resume.destination == nil, !(resume.copies ?? []).isEmpty {
      await tickCopies()
    }
  }

  /// The download follows the upload once what waits gets close to full.
  private func paceStream(_ stream: StreamingStorage) async {
    let level = await stream.level()
    let sending = await stream.sending()
    guard isRunning, self.stream === stream else { return }
    var meter = downloadMeter
    let downloaded = meter.rate()
    let pace = isFinished ? nil : cloud.pace.next(waiting: level.waiting, capacity: level.capacity, uploaded: sending.rate, downloaded: downloaded)
    applyPace(pace)
    let remaining = max(sending.total - sending.sent, 0)
    cloud.sending = SendingProgress(
      sentSize: sending.sent, totalSize: sending.total, rate: sending.rate,
      eta: remaining > 0 && sending.rate > 512 ? Double(remaining) / sending.rate : nil, places: max(placeCount, 1), waiting: level.waiting,
      capacity: level.capacity, bufferSize: stream.bufferSize, pace: pace, problem: cloud.retry.problem, retryAt: cloud.retry.next)
  }

  /// Holds the download to a pace, together with its share of the global limit.
  func applyPace(_ pace: Int?) {
    guard pace != cloud.paceRate else { return }
    cloud.paceRate = pace
    shareDownload.setRate(Self.slower(downloadShare, pace))
  }

  /// The stricter of two limits, where nil is none.
  static func slower(_ first: Int?, _ second: Int?) -> Int? {
    switch (first, second) {
    case (let first?, let second?): min(first, second)
    case (let only?, nil), (nil, let only?): only
    case (nil, nil): nil
    }
  }

  // MARK: Copies of what's saved here

  private func tickCopies() async {
    guard let info, let picker, let storage, hasPlace else { return }
    let wanted = wantedFiles, have = picker.have
    var sent: Int64 = 0, total: Int64 = 0, rate: Double = 0, eta: TimeInterval?, slowest = 2.0
    for name in (resume.copies ?? []).prefix(DestinationGroup.most) {
      // A transfer that stopped meanwhile ended its copies, and starts none again.
      guard isRunning else { return }
      if cloud.copies[name] == nil, cloud.copyTasks[name] == nil { startCopy(name, info: info, storage: storage, wanted: wanted, have: have) }
      guard let mirror = cloud.copies[name] else { continue }
      await mirror.update(wanted: wanted, have: have)
      // Noted every few seconds, so that a copy isn't sent again from the start if the app ends now.
      if tickCount % 5 == 0 {
        let progress = await mirror.remember()
        if resume.copyProgress?[name] != progress {
          resume.copyProgress = (resume.copyProgress ?? [:]).merging([name: progress]) { $1 }
          resumeDirty = true
        }
      }
      let copySent = await mirror.sent, copyRate = await mirror.rate()
      let copyTotal = wanted.reduce(Int64(0)) { $0 + (info.files.indices.contains($1) ? info.files[$1].length : 0) }
      let fraction = copyTotal > 0 ? Double(copySent) / Double(copyTotal) : 1
      // The slowest copy is what's shown, with all of their speeds together.
      if fraction < slowest {
        slowest = fraction
        sent = copySent
        total = copyTotal
        eta = copySent < copyTotal && copyRate > 512 ? Double(copyTotal - copySent) / copyRate : nil
      }
      rate += copyRate
    }
    guard isRunning else { return }
    let problem = cloud.copyRetries.values.compactMap(\.problem).first
    cloud.sending = SendingProgress(
      sentSize: sent, totalSize: total, rate: rate, eta: eta, places: placeCount, keepsCopy: true, problem: problem,
      retryAt: cloud.copyRetries.values.compactMap(\.next).min())
  }

  private func startCopy(_ name: String, info: TorrentInfo, storage: any TorrentStorage, wanted: Set<Int>, have: Bitfield) {
    switch environment.destination(name) {
    case .unavailable(let message):
      // It's looked for again in a second, which costs nothing.
      cloud.copyNotices[name] = message
    case .ready(let destination, let isTemporary):
      let mirror = DestinationMirror(
        name: name, info: info, destination: destination, isTemporary: isTemporary, progress: resume.copyProgress?[name] ?? StreamProgress(),
        renames: resume.renames, source: storage, memory: transferMemory, limiter: cloudLimiter
      ) { [weak self] event in
        Task { await self?.copyChanged(name, event) }
      }
      cloud.copies[name] = mirror
      cloud.copyNotices[name] = nil
      Task { await mirror.start(wanted: wanted, have: have) }
    }
  }

  func copyChanged(_ name: String, _ event: DestinationMirror.Event) async {
    guard isRunning, let mirror = cloud.copies[name] else { return }
    switch event {
    case .advanced:
      cloud.copyRetries[name] = nil
      cloud.copyNotices[name] = nil
    case .finished:
      // Where it got to is asked first, so that nothing another copy notes meanwhile is written over.
      let progress = await mirror.progress
      guard isRunning, cloud.copies[name] === mirror else { return }
      cloud.copyRetries[name] = nil
      cloud.copyNotices[name] = nil
      resume.copyProgress = (resume.copyProgress ?? [:]).merging([name: progress]) { $1 }
      log(.info, String(localized: "The copy in the cloud is complete."))
      saveResume()
    case .failed(let message, let problem):
      let progress = await mirror.progress
      guard isRunning, cloud.copies[name] === mirror else { return }
      resume.copyProgress = (resume.copyProgress ?? [:]).merging([name: progress]) { $1 }
      resumeDirty = true
      log(.warning, message)
      var retry = cloud.copyRetries[name] ?? DestinationRetry()
      let delay = retry.failed(problem, now: Date(), jitter: Double.random(in: 0..<1))
      cloud.copyRetries[name] = retry
      cloud.copyNotices[name] = Self.notice(message, problem, retryAt: retry.next)
      // One that can't go on stays as it is, and says why, until the transfer starts again or its place changes.
      guard let delay else { return environment.stateChanged() }
      cloud.copyTasks[name]?.cancel()
      cloud.copyTasks[name] = Task { [weak self] in
        try? await Task.sleep(for: .seconds(delay))
        guard !Task.isCancelled else { return }
        await self?.restartCopy(name)
      }
    }
    environment.stateChanged()
  }

  /// The copy is made again from where it got to, with its place as it's reached now.
  func restartCopy(_ name: String) async {
    cloud.copyTasks[name] = nil
    guard let mirror = cloud.copies[name] else { return }
    // It stays until it has stopped, so that no other one starts for the same place meanwhile.
    let progress = await mirror.stop()
    guard cloud.copies[name] === mirror else { return }
    cloud.copies[name] = nil
    resume.copyProgress = (resume.copyProgress ?? [:]).merging([name: progress]) { $1 }
    resumeDirty = true
  }

  /// The places of copies may be reached in another way now, so those that wait try again at once, and so do those that
  /// couldn't go on.
  func restartCopies() {
    for name in Array(cloud.copyRetries.keys) where cloud.copyTasks[name] != nil || cloud.copyRetries[name]?.problem == .permanent {
      cloud.copyTasks.removeValue(forKey: name)?.cancel()
      cloud.copyRetries[name]?.tryingNow()
      Task { await restartCopy(name) }
    }
  }

  /// The transfer stops, and its copies with it. What arrived stays, and they go on from there next time.
  func stopCopies() {
    let copies = cloud.copies
    cloud.copies = [:]
    for task in cloud.copyTasks.values { task.cancel() }
    cloud.copyTasks = [:]
    cloud.copyRetries = [:]
    cloud.copyNotices = [:]
    cloud.sending = nil
    cloud.pace = UploadPace()
    // Its share of the limits lets go of the pace too, or the next start would download at that pace.
    applyPace(nil)
    cloud.reusesStream = false
    for (name, mirror) in copies {
      Task { [weak self] in
        let progress = await mirror.stop()
        await self?.noteCopy(name, progress)
      }
    }
  }

  private func noteCopy(_ name: String, _ progress: StreamProgress) {
    resume.copyProgress = (resume.copyProgress ?? [:]).merging([name: progress]) { $1 }
    resumeDirty = true
  }

  /// The transfer is removed with its files: unfinished copies are removed from their places too. Finished ones stay.
  func cancelCopies() async {
    guard resume.destination == nil, let info, let storage else { return }
    for name in (resume.copies ?? []).prefix(DestinationGroup.most) {
      guard let progress = resume.copyProgress?[name], progress.current != nil, case .ready(let destination, let isTemporary) = environment.destination(name) else { continue }
      let mirror = DestinationMirror(
        name: name, info: info, destination: destination, isTemporary: isTemporary, progress: progress, renames: resume.renames, source: storage,
        memory: nil, limiter: LimiterChain(limiters: [])) { _ in }
      await mirror.deleteUnfinished()
      // Waited for first: the assignment would hold `resume` meanwhile, which others change.
      let left = await mirror.progress
      resume.copyProgress?[name] = left
    }
  }

  // MARK: Snapshot

  /// The upload half's own progress, speed and remaining time, and the slower half's remaining time for the transfer.
  func applySending(to snapshot: inout TorrentSnapshot) {
    guard placeCount > 0, let info else { return }
    var measured = isRunning ? cloud.sending : nil
    if measured == nil {
      // From what was saved, while it doesn't run.
      let wanted = wantedFiles
      let total = wanted.reduce(Int64(0)) { $0 + (info.files.indices.contains($1) ? info.files[$1].length : 0) }
      let arrived: (StreamProgress?) -> Int64 = { progress in
        wanted.reduce(Int64(0)) { $0 + (progress?.finished.contains($1) == true && info.files.indices.contains($1) ? info.files[$1].length : 0) }
      }
      let sent = resume.destination != nil ? arrived(resume.stream) : (resume.copies ?? []).map { arrived(resume.copyProgress?[$0]) }.min() ?? 0
      measured = SendingProgress(sentSize: sent, totalSize: total, places: placeCount, keepsCopy: resume.destination == nil)
    }
    guard let sending = measured else { return }
    snapshot.sending = sending
    // A transfer straight to the cloud is only done when the slower half is.
    if resume.destination != nil, let eta = sending.eta, snapshot.activity == .downloading { snapshot.eta = max(snapshot.eta ?? 0, eta) }
    if snapshot.notice == nil, let notice = cloud.copyNotices.sorted(by: { $0.key < $1.key }).first?.value { snapshot.notice = notice }
  }
}
