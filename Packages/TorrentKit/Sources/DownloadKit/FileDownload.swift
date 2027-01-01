import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Everything a download gets from its engine.
struct DownloadContext: Sendable {
  var client: WebClient
  var memory: any DownloadMemory
  var bandwidth: (any DownloadBandwidth)?
  var signIns: (any DownloadSignIns)?
  var streams: (any DownloadStreams)?
  var sources: [String: any DownloadSource]
  var renewLink: DownloadLinkRenewal?
  var journal: Journal
  var timing: DownloadEngine.Timing
  var connectionsPerServer: Int
  var connectionsPerDownload: Int
  var servers: ServerNotes
  /// Hands a new status to the engine, with a number that grows, so that an older one arriving late is left out.
  var report: @Sendable (DownloadStatus, UInt64) -> Void
  /// The download stopped running, for whatever reason.
  var ended: @Sendable (DownloadID) -> Void
}

/// One of the places a download comes from, while it runs.
struct Source: Sendable {
  var mirror: DownloadMirror
  /// Where requests go: the mirror's address, or where it led for good.
  var url: URL
  var host: String
  /// The mirror's address as text, which the saved state goes by.
  var key: String
  var stats: SourceStats
  var other: (any DownloadSource)?
  /// The address the person gave: the only one that may be in the same network, and the one that's trusted most.
  var isOriginal: Bool
  var validator: DownloadValidator?
  var fingerprint: String?
  /// Its answers showed that it has a file of the right size.
  var isChecked = false
  var refusesRanges = false
  /// Its address was renewed, so its next answer has to show that it's still the same file.
  var mustProveSameFile = false
  /// Where it last answered, after the redirects that were checked on the way.
  var answeredAt: URL?
  var problem: DownloadError?
  var strikes = 0

  init(mirror: DownloadMirror, url: URL, host: String, stats: SourceStats, other: (any DownloadSource)?, isOriginal: Bool) {
    self.mirror = mirror
    self.url = url
    self.host = host
    key = mirror.url.absoluteString
    self.stats = stats
    self.other = other
    self.isOriginal = isOriginal
  }
}

/// A connection while it runs.
struct LaneState: Sendable {
  let lane: Lane
  var source: Int?
  var exchange: Exchange?
  var speed: Double = 0
  var lastData = ContinuousClock.now
  var sampled: (time: ContinuousClock.Instant, bytes: Int64) = (ContinuousClock.now, 0)
  var bytes: Int64 = 0
  var retiring = false
  var hold: (any DownloadMemoryHold)?
  /// Whether it counts against the connections of all downloads together.
  var isCounted = false
  var transport: String?

  init(lane: Lane, hold: (any DownloadMemoryHold)?, isCounted: Bool) {
    self.lane = lane
    self.hold = hold
    self.isCounted = isCounted
  }
}

/// One request for a stretch of the file.
struct Job: Sendable {
  var source: Int
  var key: String
  var url: URL
  var host: String
  var start: Int64
  /// Nil for "to the end", which the first request asks for.
  var end: Int64?
  /// Asked without `Range`, for a server that can't send parts.
  var wholeFile: Bool
  var ifRange: String?
  /// Its answer sets the download up: name, size and whether it can be split.
  var isFirst: Bool
  var allowsLocal: Bool
  var signIn: DownloadSignIn?
  var signInOrigin: WebOrigin?
  var referrer: URL?
  var other: (any DownloadSource)?
  var fingerprint: String?
  var epoch: Int
}

enum NextJob: Sendable {
  case load(Job)
  case wait(Duration)
  case retire
}

/// What to do with an answer.
enum Acceptance: Sendable {
  /// Read it into the lane. The first `skip` bytes of the answer are there already, from a server that can only send the whole file.
  case read(Sink, skip: Int64)
  /// Nothing is read. Whatever the answer meant has been taken care of.
  case stop
}

/// Where a download's bytes go.
enum Sink: Sendable {
  case disk(PartFile)
  case stream(StreamFeeder, (any DownloadMemoryAccount)?)
}

enum JobResult: Sendable {
  /// The stretch is complete, or another connection took over the rest of it.
  case finished
  /// The answer ended before the stretch did: where the file ends, for one whose size wasn't known, or where a server that
  /// sends parts of a limited length stopped.
  case ended(received: Int64)
  case failed(DownloadError, retryAfter: TimeInterval?)
  case stopped
  /// The bytes didn't match the checksum the server sent for this part (`Content-Digest`).
  case damagedPart(Range<Int64>)
}

/// The network changed, so a connection starts again where it was.
struct NetworkMoved: Error {}

/// One download: it finds out what the file is, loads it over several connections from one or more places, checks it and
/// gives it its name. Everything that changes while it runs is in here; network reads and disk I/O run outside and come
/// back with what they found.
actor FileDownload {
  nonisolated let id: DownloadID
  nonisolated let context: DownloadContext
  var saved: SavedDownload
  var runner: Task<Void, Never>?
  var revision: UInt64 = 0
  var lastPublished = ContinuousClock.now - .seconds(60)

  // While it runs.
  var signIn: DownloadSignIn?
  var signInOrigin: WebOrigin?
  var account: (any DownloadMemoryAccount)?
  var part: PartFile?
  var feeder: StreamFeeder?
  var feederPosition: Int64 = 0
  var sources: [Source] = []
  var lanes: [Int: LaneState] = [:]
  var nextLane = 0
  var epoch = 0
  var isSetUp = false
  var canSplit = false
  /// Whether bytes from different places may be joined: only when a checksum will show whether they belong together.
  var canMix = false
  var primary: Int?
  var reachedEnd = false
  var pendingChange = false
  var pendingWarning: DownloadWarning?
  var fatal: DownloadError?
  var lastError: DownloadError?
  var failuresWithoutProgress = 0
  var samples: [(time: ContinuousClock.Instant, bytes: Int64)] = []
  var receivedThisRun: Int64 = 0
  var controller: ConnectionController
  var planner = StretchPlanner()
  var dirty = false
  var isSaving = false
  /// A save was asked for while one was on its way, which then goes again with what's there by then.
  var saveAgain = false
  /// It's being removed: nothing of it is written down any more.
  var isRemoved = false
  var lastSave = ContinuousClock.now
  var notice: String?
  var checked: Double?
  var speed: Double = 0
  var checksumSearch: Task<DownloadDigest?, Never>?
  var metalinkSearch: Task<Metalink.File?, Never>?
  nonisolated let ownLimit: DownloadSpeedLimit
  var isRenewing = false
  var pendingPieces: [Int] = []
  var isCheckingPieces = false
  var pieceFailures: [Int: Int] = [:]
  /// How often each part was loaded again, so that a check of its earlier bytes that ends late is left out.
  var pieceVersions: [Int: Int] = [:]
  /// Bytes of a part that failed its check, and who sent them, to compare with the good ones once they're there.
  var suspects: [Int: (data: Data, contributors: [String: ByteRanges])] = [:]
  var fetched: Int64?
  /// Why the download starts over, for when it does so too often.
  var restartReason = DownloadError.changed
  /// Right after the network changed: the connections that were open then, kept so that none is taken for another, and
  /// until when one of them that's quiet for a second counts as one over the old network (FileDownload+Transfer.swift).
  var oldNetwork: (connections: [Exchange], until: ContinuousClock.Instant)?

  init(saved: SavedDownload, context: DownloadContext) {
    id = saved.request.id
    self.saved = saved
    self.context = context
    controller = ConnectionController(settle: context.timing.settle)
    ownLimit = DownloadSpeedLimit(bytesPerSecond: saved.request.speedLimit)
  }

  var request: DownloadRequest { saved.request }
  var isStream: Bool {
    if case .stream = request.destination { return true }
    return false
  }

  /// The limits every received byte counts against.
  nonisolated var bandwidth: any DownloadBandwidth {
    var limits: [any DownloadBandwidth] = [ownLimit]
    if let shared = context.bandwidth { limits.append(shared) }
    return BandwidthChain(limits: limits)
  }

  /// All the checksums there are for the file.
  var allDigests: [DownloadDigest] { request.digests + saved.found }

  /// Hashes of the file's parts, once its size shows they fit.
  var currentPieces: DownloadPieces? {
    guard let size = saved.size else { return nil }
    if let pieces = request.pieces, pieces.fits(size: size) { return pieces }
    if let pieces = saved.foundPieces, pieces.fits(size: size) { return pieces }
    return nil
  }

  /// Whether something will show for sure whether the file is right, so that parts may be joined without the server's proof.
  var hasStrongCheck: Bool {
    if ExpectedDigests.best(allDigests).contains(where: { !$0.algorithm.isWeak }) { return true }
    return [request.pieces, saved.foundPieces].contains { $0.map { !$0.algorithm.isWeak } ?? false }
  }

  // MARK: Running and stopping

  /// Starts it, or lets it go on, unless it's running already or done.
  func start() {
    guard runner == nil, saved.state != .done else { return }
    saved.state = .connecting
    saved.error = nil
    notice = nil
    runner = Task { await self.perform() }
    publish(force: true)
  }

  /// Stops it. It becomes `state`, or with nil stays what it was, so that it goes on when the app starts again.
  func stop(becoming state: DownloadState?) async {
    if let runner {
      runner.cancel()
      await runner.value
    }
    runner = nil
    if let state, saved.state != .done { saved.state = state }
    await saveNow()
    publish(force: true)
  }

  var isRunning: Bool { runner != nil }

  func setPosition(_ position: Int) {
    guard saved.position != position else { return }
    saved.position = position
    dirty = true
    publish(force: true)
  }

  func setState(_ state: DownloadState) {
    guard saved.state != state else { return }
    saved.state = state
    publish(force: true)
  }

  func setSpeedLimit(_ bytesPerSecond: Int?) async {
    saved.request.speedLimit = bytesPerSecond
    ownLimit.set(bytesPerSecond)
    await saveNow()
    publish(force: true)
  }

  private func perform() async {
    do {
      try await prepare()
      if try await fetchByDestination() { return finishRun() }
      var rounds = 0
      while true {
        try await transfer()
        if try await verify() { break }
        rounds += 1
        guard rounds < 4 else { throw DownloadError.damaged }
      }
      try await complete()
    } catch is CancellationError {
      await pauseQuietly()
    } catch {
      await fail(DownloadError.known(error))
    }
    finishRun()
  }

  private func finishRun() {
    closeLanes()
    account?.close()
    account = nil
    checksumSearch?.cancel()
    metalinkSearch?.cancel()
    checksumSearch = nil
    metalinkSearch = nil
    runner = nil
    context.ended(id)
  }

  func closeLanes() {
    for state in lanes.values {
      state.exchange?.cancel()
      state.hold?.release(.max)
      if state.isCounted { context.servers.giveConnection() }
    }
    lanes = [:]
  }

  /// Paused or stopped: what's there is kept for later. A stream destination keeps what it got, and says where to go on. One
  /// that can't go on has no use for it, so it's removed there, and the file begins again next time.
  private func pauseQuietly() async {
    closeLanes()
    if let feeder {
      await feeder.dropEarly()
      saved.checkpoint = await feeder.checkpoint()
      if saved.checkpoint == nil {
        await feeder.cancel()
        saved.done = ByteRanges()
        feederPosition = 0
      } else {
        let sent = await feeder.sent
        saved.done = sent > 0 ? ByteRanges([0..<sent]) : ByteRanges()
        feederPosition = sent
      }
      self.feeder = nil
    }
    notice = nil
    checked = nil
    await saveNow()
  }

  func fail(_ error: DownloadError) async {
    closeLanes()
    if let feeder {
      // Bytes that were wrong or from where they may not come are removed. Otherwise what was sent waits for another try.
      switch error {
      case .checksum, .damaged, .localAddress, .changed, .wrongAnswer:
        await feeder.cancel()
        saved.checkpoint = nil
      default:
        await feeder.dropEarly()
        saved.checkpoint = await feeder.checkpoint()
        if saved.checkpoint == nil { await feeder.cancel() }
      }
      self.feeder = nil
    }
    saved.state = .failed
    saved.error = error
    notice = nil
    checked = nil
    await saveNow()
    publish(force: true)
  }

  /// Removes it, and with `deletingFile` its file too, finished or not.
  func remove(deletingFile: Bool) async {
    // From now on nothing of it is written down, also not by a save that's on its way or by the run as it stops.
    isRemoved = true
    if let runner {
      runner.cancel()
      await runner.value
    }
    runner = nil
    let journal = context.journal, id = id
    switch request.destination {
    case .folder(let folder):
      let existing = part, path = saved.partPath, file = saved.file
      // An unfinished file is no use to anyone. A finished one stays, unless the person wants it gone.
      await offActorQuietly {
        (existing ?? path.flatMap { PartFile.reopen(in: folder, path: $0) })?.remove()
        if deletingFile, let file { try? FileManager.default.removeItem(at: file) }
        journal.remove(id)
      }
    case .stream(let place):
      if saved.state != .done, let streams = context.streams, let checkpoint = saved.checkpoint, let name = saved.name {
        if let stream = try? await streams.open(place, name: name, size: saved.size, type: saved.type, resuming: checkpoint) { await stream.cancel() }
      }
      await offActorQuietly { journal.remove(id) }
    }
    self.part = nil
  }

  /// Throws everything away and begins again.
  func startOver() async {
    if let runner {
      runner.cancel()
      await runner.value
    }
    runner = nil
    if case .folder(let folder) = request.destination, part == nil, let path = saved.partPath {
      part = await offActorQuietly { PartFile.reopen(in: folder, path: path) } ?? nil
    }
    try? await resetData(warning: nil)
    if let part {
      let file = part
      await offActorQuietly { file.remove() }
      self.part = nil
      saved.partPath = nil
    }
    saved.name = nil
    saved.file = nil
    saved.restarts = 0
    saved.warnings = []
    saved.error = nil
    saved.check = DownloadCheck()
    saved.state = .queued
    await saveNow()
    publish(force: true)
  }

  // MARK: Getting ready

  private func prepare() async throws {
    let signIn = await context.signIns?.signIn(for: id)
    self.signIn = signIn?.isEmpty == false ? signIn : nil
    signInOrigin = request.url.flatMap { WebOrigin($0) }
    buildSources()
    guard !sources.isEmpty else {
      let scheme = request.url?.scheme?.lowercased() ?? ""
      throw scheme.isEmpty ? DownloadError.notWebAddress : DownloadError.unsupported(scheme: scheme)
    }
    account = await context.memory.open(id.rawValue, need: Self.laneMemory)
    isSetUp = false
    canSplit = false
    canMix = hasStrongCheck
    primary = nil
    reachedEnd = false
    pendingChange = false
    pendingWarning = nil
    fatal = nil
    lastError = nil
    failuresWithoutProgress = 0
    receivedThisRun = 0
    samples = []
    notice = nil
    switch request.destination {
    case .folder(let folder):
      guard let path = saved.partPath else {
        saved.done = ByteRanges()
        saved.verified = ByteRanges()
        saved.contributions = [:]
        saved.lent = ByteRanges()
        return
      }
      let reopened = try await offActor { PartFile.reopen(in: folder, path: path) }
      if let reopened {
        part = reopened
        // Whatever the saved state says beyond the file's end didn't reach the drive.
        let length = try await offActor { reopened.length }
        if length < DownloadLimits.largestFile { saved.done.remove(length..<DownloadLimits.largestFile) }
        saved.verified = ByteRanges(saved.verified.ranges.filter { saved.done.contains($0) })
      } else {
        // The unfinished file is gone, so it begins again.
        saved.partPath = nil
        saved.name = nil
        saved.done = ByteRanges()
        saved.lent = ByteRanges()
        saved.verified = ByteRanges()
        saved.contributions = [:]
      }
    case .stream(let place):
      // The destination says itself how far it got, and a file that was on its way goes on there if it can.
      saved.done = ByteRanges()
      if let name = saved.name, saved.checkpoint != nil, saved.canContinue {
        try await openStream(place: place, name: name, resuming: saved.checkpoint)
      }
    }
  }

  func buildSources() {
    var list: [Source] = []
    let extra = saved.foundMirrors.filter { found in !request.mirrors.contains { $0.url == found.url } }
    for (index, mirror) in (request.mirrors + extra).prefix(DownloadLimits.mirrors).enumerated() {
      let url = DownloadSignIn.split(mirror.url).url
      let scheme = url.scheme?.lowercased() ?? ""
      let isWeb = scheme == "http" || scheme == "https"
      let other = isWeb ? nil : context.sources[scheme]
      guard isWeb || other != nil else { continue }
      let host = AddressRules.host(of: url) ?? ""
      let standard = min(request.connections ?? context.connectionsPerServer, other?.connectionsPerServer ?? .max)
      let stats = SourceStats(priority: mirror.priority, limit: max(1, context.servers.limit(for: host, standard: max(standard, 1))))
      var source = Source(mirror: mirror, url: url, host: host, stats: stats, other: other, isOriginal: index == 0)
      source.validator = saved.validators[source.key]
      list.append(source)
    }
    sources = list
  }

  /// Forgets everything that's there, such as when the file changed on the server.
  func resetData(warning: DownloadWarning?) async throws {
    saved.done = ByteRanges()
    // What the system loads now is of the file that was, and can't be taken back any more.
    saved.lent = ByteRanges()
    saved.verified = ByteRanges()
    saved.contributions = [:]
    saved.validators = [:]
    saved.size = request.size
    saved.found = []
    saved.foundPieces = nil
    saved.check = DownloadCheck()
    saved.sentUnchecked = false
    if let part {
      let file = part
      try await offActor { try file.truncate(to: 0) }
    }
    if let feeder {
      await feeder.cancel()
      self.feeder = nil
      feederPosition = 0
    }
    saved.checkpoint = nil
    for index in sources.indices {
      sources[index].validator = nil
      sources[index].isChecked = false
      sources[index].mustProveSameFile = false
    }
    isSetUp = false
    canSplit = false
    primary = nil
    reachedEnd = false
    canMix = hasStrongCheck
    pieceFailures = [:]
    suspects = [:]
    pendingPieces = []
    if let warning, !saved.warnings.contains(warning) { saved.warnings.append(warning) }
    dirty = true
  }

  // MARK: What the apps see

  var status: DownloadStatus {
    let now = ContinuousClock.now
    let received = isStream ? max(feederPosition, saved.done.end(from: 0)) : saved.done.count
    var timeLeft: TimeInterval?
    if let size = saved.size, speed > 0, saved.state == .downloading { timeLeft = Double(max(size - received, 0)) / speed }
    let connections = lanes.values.sorted { $0.lane.id < $1.lane.id }.compactMap { state -> DownloadConnection? in
      guard let index = state.source, state.exchange != nil, sources.indices.contains(index) else { return nil }
      let end = state.lane.end
      return DownloadConnection(
        id: state.lane.id, host: sources[index].host, speed: now - state.lastData > .seconds(3) ? 0 : state.speed, position: state.lane.position,
        end: end >= DownloadLimits.largestFile ? nil : end, transport: state.transport)
    }
    func state(of source: Source) -> DownloadSourceStatus.State {
      if source.stats.isDropped { return .dropped }
      if source.stats.connections > 0 { return .inUse }
      return source.stats.waitUntil.map { $0 > now } == true ? .waiting : .unused
    }
    let shown = sources.map { source in
      // SFTP and FTP servers keep a fingerprint of their own in the same place, which says nothing to people.
      let isWeb = ["http", "https"].contains(source.url.scheme?.lowercased() ?? "")
      return DownloadSourceStatus(
        host: source.host, state: state(of: source), connections: source.stats.connections, speed: source.stats.speed, received: source.stats.received,
        errors: source.stats.errors, problem: source.problem, validator: isWeb ? source.validator : nil)
    }
    var place: String?
    if case .stream(let destination) = request.destination { place = saved.place ?? context.streams?.describe(destination) }
    var name = saved.name.flatMap { $0.split(separator: "/").last.map(String.init) }
    if name == nil, let wanted = request.name { name = DownloadNames.cleanPath(wanted)?.last }
    if name == nil, let url = request.url, let last = DownloadNames.lastPart(url) { name = DownloadNames.clean(last) }
    return DownloadStatus(
      id: id, url: request.url ?? URL(fileURLWithPath: "/"), name: name ?? String(localized: "Download"), state: saved.state, size: saved.size, received: fetched ?? received,
      speed: saved.state == .downloading ? speed : 0, timeLeft: timeLeft, connections: connections, sources: shown, checked: checked,
      canContinue: saved.canContinue, file: saved.file ?? part?.url, place: place, destination: request.destination, type: saved.type, check: saved.check,
      warnings: saved.warnings, error: saved.error, notice: notice, added: request.added, finished: saved.finished, queuePosition: saved.position,
      speedLimit: request.speedLimit)
  }

  func publish(force: Bool = false) {
    let now = ContinuousClock.now
    guard force || now - lastPublished >= .milliseconds(500) else { return }
    lastPublished = now
    revision += 1
    context.report(status, revision)
  }

  // MARK: Saving

  /// Hands the file's bytes to the drive, and then writes down how far it got, so that the record never claims more.
  func saveNow() async {
    guard !isRemoved else { return }
    guard !isSaving else {
      // The save on its way goes again once it's done, so that what changed since, such as a pause, isn't lost.
      dirty = true
      saveAgain = true
      return
    }
    isSaving = true
    defer { isSaving = false }
    repeat {
      saveAgain = false
      if let feeder { saved.checkpoint = await feeder.checkpoint() }
      let snapshot = saved, file = part, journal = context.journal, id = id
      dirty = false
      lastSave = ContinuousClock.now
      let stored = await offActorQuietly { () -> Bool in
        do {
          try file?.sync()
          try journal.save(snapshot)
          return true
        } catch {
          return false
        }
      }
      if stored != true { dirty = true }
      // Removed while this was on its way: what it wrote goes too.
      if isRemoved {
        await offActorQuietly { journal.remove(id) }
        return
      }
    } while saveAgain
  }

  /// Saves at most every few seconds while bytes arrive.
  func saveSoon() {
    guard dirty, !isSaving, ContinuousClock.now - lastSave >= context.timing.save else { return }
    // Counted from now, so that the bytes that arrive before the save begins don't ask for more of them.
    lastSave = ContinuousClock.now
    Task.detached { [self] in await self.saveNow() }
  }
}

/// Runs work away from every actor, such as disk I/O, and stops it when the task that waits for it is cancelled.
func offActor<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
  let task = Task.detached(priority: .utility) { try work() }
  return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
}

/// Like `offActor`, for work that waits for other things itself.
func offActorAsync<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
  let task = Task.detached(priority: .utility) { try await work() }
  return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
}

/// Like `offActor`, for work that has to finish even when the one who waits is cancelled, such as saving.
@discardableResult
func offActorQuietly<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T? {
  await Task.detached(priority: .utility) { work() }.value
}
