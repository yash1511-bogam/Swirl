import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

extension FileDownload {
  /// Memory one connection may keep: what waits in its answer and what it collects before writing.
  static let laneMemory = 3 << 20
  /// What a connection collects before it writes.
  static let writeSize = 1 << 20
  /// On a slow connection that much takes long. What came is written after this long then, so that people see it move.
  static let writeInterval: Duration = .milliseconds(500)
  /// Failed requests in a row, without a byte in between, before the download gives up.
  static let attempts = 10
  /// How far ahead of a stream destination connections may load, and how much one loads at once.
  static let streamWindow: Int64 = 32 << 20
  static let streamStretch: Int64 = 4 << 20

  enum Round { case complete, changed }
  enum Event: Sendable {
    case ended(Int)
    case tick
  }

  /// Loads the file until every byte is there. When the file changes on the server, it begins again, but not forever.
  func transfer() async throws {
    while true {
      try Task.checkCancellation()
      switch try await runLanes() {
      case .complete:
        return
      case .changed:
        saved.restarts += 1
        guard saved.restarts <= 5 else { throw restartReason }
        try await resetData(warning: pendingWarning)
      }
    }
  }

  /// Runs connections until the file is complete, it changed, or something can't go on.
  func runLanes() async throws -> Round {
    epoch += 1
    let epoch = epoch
    // Whatever way the round ends, its connections are over by then, and what they held goes back.
    defer { closeLanes() }
    pendingChange = false
    pendingWarning = nil
    restartReason = .changed
    fatal = nil
    failuresWithoutProgress = 0
    if isComplete { return .complete }
    let tick = context.timing.tick
    let first = makeLane(firstStretch(), hold: nil, counted: false)
    return try await withThrowingTaskGroup(of: Event.self) { group in
      group.addTask {
        await self.work(first, epoch: epoch)
        return .ended(first.id)
      }
      group.addTask {
        try await Task.sleep(for: tick)
        return .tick
      }
      while let event = try await group.next() {
        if case .ended(let id) = event { laneRetired(id) }
        if let fatal {
          group.cancelAll()
          throw fatal
        }
        if pendingChange {
          group.cancelAll()
          return .changed
        }
        if isComplete {
          group.cancelAll()
          return .complete
        }
        guard case .tick = event else { continue }
        for lane in supervise() {
          group.addTask {
            await self.work(lane, epoch: epoch)
            return .ended(lane.id)
          }
        }
        group.addTask {
          try await Task.sleep(for: tick)
          return .tick
        }
      }
      return .complete
    }
  }

  var isComplete: Bool {
    guard isSetUp || part != nil else { return false }
    guard let size = saved.size else { return reachedEnd }
    if isStream { return isSetUp && feeder != nil && feederPosition >= size }
    return saved.done.contains(0..<size)
  }

  /// Where the first connection begins: at the first byte that's missing. The very first request goes to the end, and its
  /// answer shows how far; after that, it's as far as the bytes are missing there.
  func firstStretch() -> Range<Int64> {
    let end = saved.size ?? DownloadLimits.largestFile
    guard let gap = taken.gaps(in: 0..<end).first else { return end..<end }
    // Beyond the gap, the system may be loading what was lent to it.
    return gap.lowerBound..<(isSetUp || !saved.lent.isEmpty ? gap.upperBound : end)
  }

  func makeLane(_ range: Range<Int64>, hold: (any DownloadMemoryHold)?, counted: Bool) -> Lane {
    nextLane += 1
    let lane = Lane(id: nextLane, range: range)
    lanes[lane.id] = LaneState(lane: lane, hold: hold, isCounted: counted)
    return lane
  }

  func laneRetired(_ id: Int) {
    guard let state = lanes.removeValue(forKey: id) else { return }
    state.hold?.release(.max)
    if state.isCounted { context.servers.giveConnection() }
  }

  func laneStarted(_ id: Int, _ exchange: Exchange?) { lanes[id]?.exchange = exchange }

  func laneTransport(_ id: Int, _ transport: String?) {
    guard let transport else { return }
    lanes[id]?.transport = transport
  }

  // MARK: Handing out work

  /// What a connection does next: load a stretch from one of the places, wait, or stop.
  func nextJob(_ laneID: Int, epoch: Int) -> NextJob {
    guard epoch == self.epoch, var state = lanes[laneID], fatal == nil, !pendingChange, !isComplete else { return .retire }
    let lane = state.lane
    let now = ContinuousClock.now
    if lane.remaining == 0 {
      guard isSetUp, !state.retiring else { return .retire }
      guard let range = plan(for: laneID) else { return lanes.count > 1 ? .retire : .wait(context.timing.tick) }
      lane.restart(range)
    }
    // Without a checksum, bytes from different places can't be joined, so only the one that gave the first answer is asked.
    let allowed: Set<Int>? = canMix ? nil : primary.map { [$0] }
    guard let index = SourceChoice.pick(sources.map(\.stats), now: now, allowed: allowed) else { return waitOrGiveUp(laneID, allowed: allowed, now: now) }
    state.source = index
    lanes[laneID] = state
    sources[index].stats.connections += 1
    let source = sources[index]
    let isFirst = !isSetUp
    let wholeFile = source.refusesRanges
    var ifRange: String?
    if !wholeFile, lane.position > 0 || !isFirst { ifRange = (source.validator ?? saved.validators[source.key])?.ifRange }
    let job = Job(
      source: index, key: source.key, url: source.url, host: source.host, start: lane.position,
      end: isFirst || saved.size == nil ? nil : lane.end, wholeFile: wholeFile, ifRange: ifRange, isFirst: isFirst,
      allowsLocal: source.isOriginal && request.allowsLocalAddresses, signIn: signIn, signInOrigin: signInOrigin, referrer: request.referrer,
      other: source.other, fingerprint: source.fingerprint, epoch: epoch)
    return .load(job)
  }

  private func waitOrGiveUp(_ laneID: Int, allowed: Set<Int>?, now: ContinuousClock.Instant) -> NextJob {
    let candidates = sources.indices.filter { allowed?.contains($0) ?? true }
    let alive = candidates.filter { !sources[$0].stats.isDropped }
    guard !alive.isEmpty else {
      if !canMix, primary != nil, sources.contains(where: { !$0.stats.isDropped }) {
        // The one place the bytes came from is gone, and without a checksum others' bytes can't be joined to them.
        pendingChange = true
        pendingWarning = saved.done.isEmpty ? nil : .startedOver
        return .retire
      }
      fatal = fatal ?? bestProblem()
      return .retire
    }
    // Every place that's left is at its limit: this connection isn't needed.
    if lanes.count > 1, alive.allSatisfy({ sources[$0].stats.connections >= sources[$0].stats.limit }) { return .retire }
    let soonest = alive.compactMap { sources[$0].stats.waitUntil }.filter { $0 > now }.min()
    let wait = soonest.map { min($0 - now, context.timing.tick * 5) } ?? context.timing.tick
    return .wait(max(wait, .milliseconds(20)))
  }

  /// Why nothing can be loaded: what the address the person gave answered, or else what went wrong last.
  func bestProblem() -> DownloadError {
    sources.first(where: \.isOriginal)?.problem ?? lastError ?? sources.compactMap(\.problem).first ?? .notFound
  }

  /// The next stretch for a connection, or nil if there's nothing worth taking.
  func plan(for laneID: Int) -> Range<Int64>? {
    guard let size = saved.size, size > 0 else { return nil }
    let window = planningWindow(size)
    let gaps = taken.gaps(in: window)
    guard !gaps.isEmpty else { return nil }
    let views = lanes.values.filter { $0.lane.id != laneID && !$0.retiring }.map {
      StretchPlanner.LaneView(id: $0.lane.id, start: $0.lane.start, position: $0.lane.position, end: $0.lane.end, speed: $0.speed)
    }
    let mine = lanes[laneID]?.speed ?? 0
    let average = views.isEmpty ? 0 : views.map(\.speed).reduce(0, +) / Double(views.count)
    switch planner.next(gaps: gaps, lanes: views, newSpeed: mine > 0 ? mine : average, window: window, longest: isStream ? Self.streamStretch : nil) {
    case .fresh(let range): return range
    case .split(let victim, let point): return lanes[victim]?.lane.split(at: point)
    case nil: return nil
    }
  }

  /// Where connections may load: the whole file, or for a stream, a little ahead of what it took.
  func planningWindow(_ size: Int64) -> Range<Int64> {
    guard isStream else { return 0..<size }
    let start = min(feederPosition, size)
    return start..<min(size, start + Self.streamWindow)
  }

  var connectionLimit: Int {
    guard canSplit else { return 1 }
    let usable = sources.indices.filter { !sources[$0].stats.isDropped && (canMix || $0 == primary) }
    let total = usable.reduce(0) { $0 + sources[$1].stats.limit }
    return max(1, min(total, context.connectionsPerDownload))
  }

  /// Whether one more connection has enough to do.
  var worthMore: Bool {
    guard let size = saved.size else { return false }
    let missing = taken.gaps(in: planningWindow(size)).reduce(Int64(0)) { $0 + ($1.upperBound - $1.lowerBound) }
    return missing >= planner.minimum * Int64(lanes.count + 2)
  }

  // MARK: Watching

  /// Runs once a tick: measures, breaks off what stalls, saves, and adds or removes connections. Returns the new ones.
  func supervise() -> [Lane] {
    let now = ContinuousClock.now
    measure(now)
    if let old = oldNetwork, now >= old.until { oldNetwork = nil }
    for state in lanes.values {
      guard let exchange = state.exchange else { continue }
      if exchange.idle > context.timing.stall {
        exchange.fail(DownloadError.timedOut)
      } else if saved.canContinue, let old = oldNetwork, old.connections.contains(where: { $0 === exchange }), exchange.idle > FileDownload.quietOnOldNetwork {
        // It had its last bytes just before the network changed, and nothing since: it went over the old one.
        exchange.fail(NetworkMoved())
      }
    }
    startPieceChecks()
    saveSoon()
    publish()
    // All that was missing was lent to the system when this run began. Once some of it is given back, the first request goes out.
    if !isSetUp, lanes.isEmpty, fatal == nil, !pendingChange, !isComplete, let size = saved.size, !taken.gaps(in: 0..<size).isEmpty {
      return [makeLane(firstStretch(), hold: nil, counted: false)]
    }
    guard isSetUp, fatal == nil, !pendingChange, !isComplete else { return [] }
    if lanes.isEmpty, let range = plan(for: -1) ?? (saved.size == nil ? firstStretch() : nil) { return [makeLane(range, hold: nil, counted: false)] }
    guard canSplit else { return [] }
    switch controller.advise(now: now, connections: lanes.count, limit: connectionLimit, speed: speed, worthMore: worthMore) {
    case .add:
      let hold = account?.holdNow(Self.laneMemory)
      guard account == nil || hold != nil else { return [] }
      guard context.servers.takeConnection() else {
        hold?.release(.max)
        return []
      }
      guard let range = plan(for: -1) else {
        hold?.release(.max)
        context.servers.giveConnection()
        return []
      }
      return [makeLane(range, hold: hold, counted: true)]
    case .remove:
      // The slowest stops, and what it hasn't loaded goes to the others.
      if lanes.count > 1, let slowest = lanes.values.filter({ !$0.retiring }).min(by: { $0.speed < $1.speed }) {
        lanes[slowest.lane.id]?.retiring = true
        _ = slowest.lane.cut()
        slowest.exchange?.cancel()
      }
      return []
    case .hold:
      return []
    }
  }

  func measure(_ now: ContinuousClock.Instant) {
    samples.removeAll { now - $0.time > .seconds(10) }
    if let reference = samples.first(where: { now - $0.time <= context.timing.settle }) ?? samples.first {
      let elapsed = (now - reference.time).inSeconds
      speed = elapsed > 0.2 ? Double(receivedThisRun - reference.bytes) / elapsed : speed
    }
    if let newest = samples.last, now - newest.time > .seconds(3) { speed = 0 }
    for index in sources.indices {
      sources[index].stats.speed = lanes.values.filter { $0.source == index && now - $0.lastData < .seconds(3) }.reduce(0) { $0 + $1.speed }
    }
  }

  /// The network came back or changed. Connections that went over the old one are probably dead, so they start again where
  /// they were, at once, instead of waiting for a timeout. One that had bytes a moment ago is watched for a few seconds:
  /// once it's quiet for a second, it starts again too.
  func networkChanged(isAvailable: Bool) {
    guard isAvailable else { return }
    let now = ContinuousClock.now
    for index in sources.indices where !sources[index].stats.isDropped && (sources[index].problem?.isConnectionTrouble ?? false) {
      sources[index].stats.waitUntil = nil
      sources[index].stats.failures = 0
    }
    if saved.canContinue {
      for state in lanes.values where (state.exchange?.idle ?? .zero) > Self.quietOnOldNetwork { state.exchange?.fail(NetworkMoved()) }
      let open = lanes.values.compactMap(\.exchange)
      oldNetwork = open.isEmpty ? nil : (connections: open, until: now + Self.oldNetworkWatch)
    }
    controller.reset(now: now)
    if !isRenewing { notice = nil }
    publish(force: true)
  }

  /// How long a connection may be quiet after the network changed before it counts as one over the old network, and how
  /// long those that were open then are watched for that.
  static let quietOnOldNetwork: Duration = .seconds(1)
  static let oldNetworkWatch: Duration = .seconds(5)

  // MARK: Answers

  /// Decides what an answer means, before any of its body is read.
  func accept(_ facts: ResponseFacts, at url: URL, isPermanent: Bool, job: Job, lane: Lane) async -> Acceptance {
    guard job.epoch == epoch, fatal == nil, !pendingChange, sources.indices.contains(job.source) else { return .stop }
    // A server that moved the file for good is asked at its new address from now on.
    if isPermanent, facts.isSuccess, url != sources[job.source].url { sources[job.source].url = url }
    if facts.isSuccess, job.url == sources[job.source].url { sources[job.source].answeredAt = url }
    guard facts.isSuccess else { return await refuse(facts, job: job, lane: lane) }
    if facts.encoding != nil, !(job.isFirst && job.start == 0 && facts.status == 200) {
      // Packed on the way, its bytes aren't the file's own: this server is only asked for the whole file from now on.
      sources[job.source].refusesRanges = true
      record(job.source, .wrongAnswer, retryAfter: nil)
      return .stop
    }
    if job.isFirst { return await acceptFirst(facts, at: url, job: job, lane: lane) }
    if job.wholeFile { return acceptWhole(facts, job: job, lane: lane) }
    return await acceptPart(facts, job: job, lane: lane)
  }

  private func refuse(_ facts: ResponseFacts, job: Job, lane: Lane) async -> Acceptance {
    // An answer from an address that was renewed or moved meanwhile says nothing about the new one.
    guard job.url == sources[job.source].url else { return .stop }
    if facts.status == 416, let total = facts.range?.size {
      if job.isFirst, total == job.start, saved.size == nil || saved.size == total {
        // Nothing is missing: the file ends where what's there ends, or it's empty.
        saved.size = total
        do {
          try await setUpDestination(facts: facts, url: job.url)
        } catch {
          fatal = DownloadError.known(error)
          return .stop
        }
        isSetUp = true
        primary = job.source
        _ = lane.cut()
        return .stop
      }
      if let size = saved.size, total != size { return changed(warning: .startedOver) }
    }
    let signedIn = signIn != nil && WebOrigin(job.url) == signInOrigin
    record(job.source, DownloadError.answer(facts.status, host: job.host, signedIn: signedIn), retryAfter: facts.retryAfter)
    return .stop
  }

  /// The first answer: what the file is called, how large it is, whether it can be split, and whether it's still the one
  /// that's partly here.
  private func acceptFirst(_ facts: ResponseFacts, at url: URL, job: Job, lane: Lane) async -> Acceptance {
    let index = job.source
    let validator = facts.validator
    let isRanged = facts.status == 206
    var start = job.start
    var total: Int64?
    if isRanged {
      guard let content = facts.range, let got = content.range, got.lowerBound == job.start else {
        // Parts that don't fit what was asked for: this server's ranges can't be trusted, so it's asked for the whole file.
        sources[index].refusesRanges = true
        record(index, .wrongAnswer, retryAfter: nil)
        return .stop
      }
      total = content.size
    } else {
      total = facts.encoding == nil ? facts.length : nil
    }
    let previous = sources[index].validator ?? saved.validators[sources[index].key]
    let known = saved.size ?? request.size
    var skip: Int64 = 0
    if start > 0 {
      let sameSize = known == nil || total == nil || known == total
      if isRanged {
        let proven = previous.map { $0.isSame(as: validator) } ?? hasStrongCheck
        // Another file by now, or nothing shows that it isn't: it begins again.
        guard sameSize, proven else { return changed(warning: previous == nil ? .cannotContinue : .startedOver) }
      } else if sameSize, let previous, previous.isSame(as: validator) {
        // The same file, from a server that can only send all of it: what's here stays, and the rest comes after it.
        skip = start
      } else {
        do {
          try await resetData(warning: .startedOver)
        } catch {
          fatal = DownloadError.known(error)
          return .stop
        }
        start = 0
      }
    }
    // Checksums of a packed answer are of what was packed, not of the file.
    let theirs = facts.encoding == nil ? facts.digests : []
    if let wanted = request.size, let total, wanted != total { return dropped(index, .wrongAnswer) }
    if ExpectedDigests.conflict(request.digests, with: theirs) { return dropped(index, .wrongAnswer) }
    for digest in theirs where !saved.found.contains(where: { $0.algorithm == digest.algorithm }) { saved.found.append(digest) }
    saved.size = total
    if let type = facts.type { saved.type = type }
    if let validator {
      sources[index].validator = validator
      saved.validators[sources[index].key] = validator
    }
    sources[index].isChecked = true
    sources[index].refusesRanges = !isRanged
    primary = index
    canMix = hasStrongCheck
    let canJoin = validator != nil || hasStrongCheck
    canSplit = isRanged && canJoin && total != nil
    saved.canContinue = isRanged && canJoin
    if !saved.canContinue, !saved.warnings.contains(.cannotContinue) { saved.warnings.append(.cannotContinue) }
    addMirrors(facts.duplicates)
    if !hasStrongCheck {
      startMetalinkSearch(facts.metalinks, size: total)
      startChecksumSearch(serverName: facts.fileName)
    }
    do {
      try await setUpDestination(facts: facts, url: url)
    } catch {
      fatal = DownloadError.known(error)
      return .stop
    }
    isSetUp = true
    notice = nil
    setState(.downloading)
    var begin = start
    if isStream {
      if isRanged, feederPosition != start {
        // The destination has more, or less, than was asked for: the next request goes from where it is.
        let end = total ?? DownloadLimits.largestFile
        let from = min(feederPosition, end)
        lane.restart(from..<(canSplit ? min(end, from + Self.streamWindow) : end))
        return .stop
      }
      begin = feederPosition
      if !isRanged { skip = begin }
    }
    // A whole answer is read to its end. A part goes as far as the bytes that are missing there, and for a stream no further
    // than connections may load ahead of it, so that the others get stretches it can take soon.
    var end = total ?? DownloadLimits.largestFile
    if isRanged, let total { end = taken.gaps(in: begin..<max(begin, total)).first?.upperBound ?? total }
    if isStream, canSplit { end = min(end, begin + Self.streamWindow) }
    lane.restart(begin..<max(begin, end))
    guard let sink = currentSink else { return .stop }
    return .read(sink, skip: skip)
  }

  /// A server that can only send the whole file, asked again.
  private func acceptWhole(_ facts: ResponseFacts, job: Job, lane: Lane) -> Acceptance {
    let index = job.source
    guard facts.status == 200 || facts.status == 206 && facts.range?.range?.lowerBound == 0 else {
      record(index, .wrongAnswer, retryAfter: nil)
      return .stop
    }
    // Another file: where everything comes from, the download starts over; any other place is left.
    func anotherFile() -> Acceptance { index == primary && !canMix ? changed(warning: .startedOver) : dropped(index, .changed) }
    if let size = saved.size, let total = facts.size, total != size { return anotherFile() }
    let validator = facts.validator
    if let previous = sources[index].validator {
      guard previous.isSame(as: validator) else { return anotherFile() }
    } else if lane.position > 0, !hasStrongCheck {
      // Nothing shows that the bytes before belong to this file.
      return changed(warning: .startedOver)
    }
    guard let sink = currentSink else { return .stop }
    return .read(sink, skip: lane.position)
  }

  /// An answer with a part of the file: it has to be the part that was asked for, of the same file.
  private func acceptPart(_ facts: ResponseFacts, job: Job, lane: Lane) async -> Acceptance {
    let index = job.source
    let validator = facts.validator
    guard facts.status == 206 else {
      // A whole answer to a request for a part: the file changed, or the server can't send parts after all.
      if let previous = sources[index].validator, !previous.isSame(as: validator) {
        return index == primary && !canMix ? changed(warning: .startedOver) : dropped(index, .changed)
      }
      objected(index)
      sources[index].refusesRanges = true
      record(index, .ignoresRanges, retryAfter: nil)
      return .stop
    }
    // More than was asked for is all right: reading stops where the stretch ends.
    guard let content = facts.range, let got = content.range, got.lowerBound == job.start, content.size == saved.size else {
      // Parts that don't fit what was asked for: one connection, and then only whole answers, before this place is given up.
      sources[index].strikes += 1
      if sources[index].strikes >= 2 { sources[index].refusesRanges = true }
      if sources[index].strikes >= 4 { return dropped(index, .wrongAnswer) }
      record(index, .wrongAnswer, retryAfter: nil)
      return .stop
    }
    if sources[index].mustProveSameFile {
      guard await provesSameFile(index, facts) else { return changed(warning: .startedOver) }
      sources[index].mustProveSameFile = false
    }
    if let previous = sources[index].validator {
      guard previous.isSame(as: validator) else { return index == primary && !canMix ? changed(warning: .startedOver) : dropped(index, .changed) }
    } else if let validator {
      sources[index].validator = validator
      saved.validators[sources[index].key] = validator
    } else if !canMix, !saved.done.isEmpty || job.start > 0 {
      // Nothing proves that these bytes belong with the others.
      objected(index)
      record(index, .wrongAnswer, retryAfter: nil)
      return .stop
    }
    if !sources[index].isChecked {
      if ExpectedDigests.conflict(allDigests, with: facts.digests) { return dropped(index, .wrongAnswer) }
      sources[index].isChecked = true
    }
    guard let sink = currentSink else { return .stop }
    return .read(sink, skip: 0)
  }

  /// Whether a renewed address leads to the same file: the same size, and the same validator, a checksum that will tell, or
  /// the same bytes where some are here already.
  private func provesSameFile(_ index: Int, _ facts: ResponseFacts) async -> Bool {
    if let size = saved.size, facts.size != size { return false }
    let previous = saved.validators[sources[index].key] ?? sources[index].validator
    if let previous, let theirs = facts.validator, previous.isSame(as: theirs) { return true }
    func adopt() {
      sources[index].validator = facts.validator
      saved.validators[sources[index].key] = facts.validator
    }
    if hasStrongCheck {
      adopt()
      return true
    }
    guard let part, let first = saved.done.ranges.first else { return false }
    let sample = first.lowerBound..<min(first.upperBound, first.lowerBound + (64 << 10))
    var asking = WebClient.Request(url: sources[index].url)
    asking.headers["Range"] = "bytes=\(sample.lowerBound)-\(sample.upperBound - 1)"
    asking.allowsLocal = sources[index].isOriginal && request.allowsLocalAddresses
    asking.signIn = signIn
    asking.signInOrigin = signInOrigin
    let length = Int(sample.upperBound - sample.lowerBound)
    guard let loaded = try? await context.client.load(asking, limit: length, timeout: .seconds(30)), loaded.answer.facts.status == 206,
      loaded.answer.facts.range?.range == sample
    else { return false }
    let file = part
    guard let there = try? await offActor({ try file.read(length, at: sample.lowerBound) }), there == loaded.data else { return false }
    adopt()
    return true
  }

  var currentSink: Sink? {
    if let part { return .disk(part) }
    if let feeder { return .stream(feeder, account) }
    return nil
  }

  /// Makes the file at its destination, once its name and size are known.
  func setUpDestination(facts: ResponseFacts, url: URL) async throws {
    let path: [String]
    if let name = saved.name, let existing = DownloadNames.cleanPath(name) {
      path = existing
    } else {
      let wanted = request.name.flatMap { DownloadNames.cleanPath($0) }
      let leaf = DownloadNames.choose(person: wanted?.last, server: facts.fileName, url: url, original: request.url, type: facts.type ?? saved.type)
      path = Array((wanted ?? []).dropLast()) + [leaf]
    }
    switch request.destination {
    case .folder(let folder):
      guard part == nil else { return }
      if let size = saved.size {
        let needed = size - saved.done.count
        if let free = try await offActor({ PartFile.freeSpace(in: folder) }), needed > free { throw DownloadError.noSpace(needed: needed, free: free) }
      }
      let (file, final) = try await offActor { try PartFile.create(in: folder, for: path) }
      part = file
      saved.partPath = file.relativePath
      saved.name = (path.dropLast() + [final]).joined(separator: "/")
    case .stream(let place):
      guard feeder == nil else { return }
      try await openStream(place: place, name: path.joined(separator: "/"), resuming: nil)
    }
    dirty = true
  }

  /// Opens the stream destination, continuing what it has where it can.
  func openStream(place: String, name: String, resuming: Data?) async throws {
    guard let streams = context.streams else {
      throw DownloadError.destination(reason: String(localized: "This destination isn’t available on this device."))
    }
    var stream = try await streams.open(place, name: name, size: saved.size, type: saved.type, resuming: resuming)
    var begin = await stream.start
    if begin > 0, resuming == nil || !saved.canContinue || begin > (saved.size ?? DownloadLimits.largestFile) {
      await stream.cancel()
      stream = try await streams.open(place, name: name, size: saved.size, type: saved.type, resuming: nil)
      begin = await stream.start
      guard begin == 0 else { throw DownloadError.destination(reason: String(localized: "The destination lost part of the file. Start the download over.")) }
    }
    var algorithms = Set(ExpectedDigests.best(allDigests).map(\.algorithm))
    // A checksum file may still turn up, and these are the kinds they have.
    if request.looksForChecksumFile, !hasStrongCheck { algorithms.formUnion([.sha256, .sha512]) }
    feeder = StreamFeeder(stream: stream, begin: begin, algorithms: Array(algorithms), pieces: currentPieces, size: saved.size)
    feederPosition = begin
    saved.done = begin > 0 ? ByteRanges([0..<begin]) : ByteRanges()
    if begin > 0 { saved.sentUnchecked = true }
    saved.name = name
    saved.place = streams.describe(place)
  }

  /// Mirrors that a server names for its file (RFC 6249). They're strangers' addresses, so none may be in the same network.
  func addMirrors(_ mirrors: [DownloadMirror]) {
    for mirror in mirrors where sources.count < DownloadLimits.mirrors {
      let url = DownloadSignIn.split(mirror.url).url
      guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), !sources.contains(where: { $0.url == url || $0.mirror.url == url }) else { continue }
      let host = AddressRules.host(of: url) ?? ""
      let limit = max(1, context.servers.limit(for: host, standard: request.connections ?? context.connectionsPerServer))
      sources.append(Source(mirror: mirror, url: url, host: host, stats: SourceStats(priority: mirror.priority, limit: limit), other: nil, isOriginal: false))
      if !saved.foundMirrors.contains(mirror) { saved.foundMirrors.append(mirror) }
    }
  }

  // MARK: What happened

  func changed(warning: DownloadWarning?) -> Acceptance {
    pendingChange = true
    pendingWarning = warning
    restartReason = .changed
    return .stop
  }

  func dropped(_ index: Int, _ problem: DownloadError) -> Acceptance {
    if !drop(index, problem: problem, warn: true) { fatal = problem }
    return .stop
  }

  /// Stops using a place for this download. False if it's the last one, which then stays.
  @discardableResult
  func drop(_ index: Int, problem: DownloadError, warn: Bool) -> Bool {
    guard sources.indices.contains(index) else { return false }
    sources[index].problem = problem
    guard sources.indices.contains(where: { $0 != index && !sources[$0].stats.isDropped }) else { return false }
    sources[index].stats.isDropped = true
    let warning = DownloadWarning.sourceDropped(host: sources[index].host)
    if warn, !saved.warnings.contains(warning) { saved.warnings.append(warning) }
    for state in lanes.values where state.source == index { state.exchange?.cancel() }
    if primary == index, !canMix {
      // The bytes that are here came from it alone, and nothing shows that another place's would fit them.
      pendingChange = true
      pendingWarning = saved.done.isEmpty ? nil : .startedOver
    }
    dirty = true
    return true
  }

  /// A server objected to several connections: from now on, and for later downloads from it, it gets one.
  func objected(_ index: Int) {
    guard sources.indices.contains(index), sources[index].stats.limit > 1 else { return }
    sources[index].stats.limit = 1
    context.servers.objected(sources[index].host)
    controller.reset(now: ContinuousClock.now)
    var extra = sources[index].stats.connections - 1
    for (id, state) in lanes where state.source == index && extra > 0 {
      lanes[id]?.retiring = true
      // It stops at its next write, and what it hasn't loaded goes to the one that's left, so nothing is loaded twice.
      _ = state.lane.cut()
      extra -= 1
    }
  }

  /// What a failed request means for its place, and for the download.
  func record(_ index: Int, _ error: DownloadError, retryAfter: TimeInterval?) {
    guard sources.indices.contains(index) else { return }
    lastError = error
    let now = ContinuousClock.now
    let timing = context.timing
    sources[index].problem = error
    sources[index].stats.errors += 1
    func waitAndCount() {
      sources[index].stats.failures += 1
      failuresWithoutProgress += 1
      sources[index].stats.waitUntil = now + SourceChoice.backoff(sources[index].stats.failures, first: timing.firstRetry, longest: timing.longestRetry)
    }
    switch error {
    case .offline, .waitingForRoute:
      // Worth waiting for however long it takes, so it doesn't count. The route says itself what it waits for, such as the
      // VPN that downloads have to take.
      sources[index].stats.waitUntil = now + timing.offlineWait
      if case .waitingForRoute(let reason) = error { notice = reason } else { notice = String(localized: "Waiting for the internet connection.") }
    case .busy:
      objected(index)
      sources[index].stats.failures += 1
      failuresWithoutProgress += 1
      let asked = retryAfter.map { Duration.milliseconds(Int(min(max($0, 0), 86_400) * 1_000)) }
      if let asked, asked > timing.longestServerWait {
        if !drop(index, problem: .busy, warn: false) { fatal = .busy }
      } else {
        sources[index].stats.waitUntil = now + (asked ?? SourceChoice.backoff(sources[index].stats.failures, first: timing.firstRetry, longest: timing.longestRetry))
        notice = String(localized: "The server is busy. The download goes on when it’s ready.")
      }
    case .network, .refused:
      // A server that breaks off one connection while others to it work doesn't want so many.
      if sources[index].stats.connections > 0 { objected(index) }
      waitAndCount()
    case .timedOut, .hostNotFound, .cutOff, .tooMuch:
      waitAndCount()
    case .server(let status) where status >= 500:
      waitAndCount()
    case .wrongAnswer, .ignoresRanges:
      objected(index)
      waitAndCount()
    case .notFound, .forbidden, .needsSignIn, .signInRefused, .expired, .server:
      if sources[index].isOriginal, context.renewLink != nil, isSetUp || !saved.done.isEmpty {
        // One request for a new address at a time: the other connections wait for it too, also one that was asked for
        // before a pause and hasn't come yet.
        if isRenewing { sources[index].stats.waitUntil = now + .seconds(86_400) } else { renew(index) }
      } else if !drop(index, problem: error, warn: false) {
        fatal = error
      }
    case .changed:
      pendingChange = true
      pendingWarning = .startedOver
    case .localAddress:
      untrust(index)
      if !drop(index, problem: error, warn: false) { fatal = error }
    case .blockedPort, .unsupported, .notWebAddress, .untrustedCertificate, .tooManyRedirects:
      if !drop(index, problem: error, warn: false) { fatal = error }
    case .damaged:
      waitAndCount()
    default:
      fatal = error
    }
    if failuresWithoutProgress >= Self.attempts { fatal = fatal ?? lastError }
    dirty = true
    publish()
  }

  /// A place turned out to be somewhere it may not be: whatever it sent is thrown away and loaded again from elsewhere.
  func untrust(_ index: Int) {
    guard let ranges = saved.contributions.removeValue(forKey: sources[index].key) else { return }
    if isStream {
      fatal = .localAddress(host: sources[index].host)
      return
    }
    for range in ranges.ranges {
      saved.done.remove(range)
      saved.verified.remove(range)
    }
  }

  /// Asks the app for a new address when a link has expired.
  func renew(_ index: Int) {
    guard let renewLink = context.renewLink else { return }
    isRenewing = true
    sources[index].stats.waitUntil = ContinuousClock.now + .seconds(86_400)
    notice = String(localized: "This link has expired. Waiting for a new one.")
    let old = sources[index].mirror.url, id = id
    Task.detached { [self] in
      let new = await renewLink(id, old)
      await self.renewed(index, from: old, to: new)
    }
    publish(force: true)
  }

  func renewed(_ index: Int, from old: URL, to new: URL?) {
    isRenewing = false
    notice = nil
    // The person may have given it another address meanwhile (`replaceLink`): this answer is about the one that's gone.
    guard sources.indices.contains(index), sources[index].mirror.url == old else { return }
    guard let new, ["http", "https"].contains(new.scheme?.lowercased() ?? ""), new != sources[index].url else {
      if !drop(index, problem: .expired, warn: false) { fatal = fatal ?? .expired }
      return
    }
    let clean = DownloadSignIn.split(new).url
    if let position = saved.request.mirrors.firstIndex(where: { $0.url == sources[index].mirror.url }) { saved.request.mirrors[position].url = clean }
    // What proved the file, and what came from where, go with the address, so that it still goes on after a pause.
    let key = clean.absoluteString
    if sources[index].key != key {
      if let validator = saved.validators.removeValue(forKey: sources[index].key) { saved.validators[key] = validator }
      if let sent = saved.contributions.removeValue(forKey: sources[index].key) { saved.contributions[key, default: ByteRanges()].insert(sent) }
      sources[index].key = key
    }
    sources[index].url = clean
    sources[index].mirror.url = clean
    sources[index].host = AddressRules.host(of: clean) ?? sources[index].host
    sources[index].stats.waitUntil = nil
    sources[index].stats.failures = 0
    sources[index].stats.isDropped = false
    sources[index].mustProveSameFile = isSetUp || !saved.done.isEmpty
    dirty = true
    publish(force: true)
  }

  /// Bytes reached the file or the stream.
  func wrote(_ laneID: Int, _ range: Range<Int64>, job: Job, position: Int64?, damaged: [Range<Int64>]) {
    guard job.epoch == epoch, !range.isEmpty else { return }
    // On the disk, what a place sent after it was given up isn't used, since it may be why it was. A stream has passed it on.
    if !isStream, sources.indices.contains(job.source), sources[job.source].stats.isDropped { return }
    let count = range.upperBound - range.lowerBound
    let now = ContinuousClock.now
    saved.done.insert(range)
    saved.contributions[job.key, default: ByteRanges()].insert(range)
    if let position { feederPosition = position }
    if sources.indices.contains(job.source) {
      sources[job.source].stats.received += count
      sources[job.source].stats.failures = 0
      sources[job.source].problem = nil
    }
    failuresWithoutProgress = 0
    receivedThisRun += count
    if var state = lanes[laneID] {
      state.bytes += count
      state.lastData = now
      let elapsed = (now - state.sampled.time).inSeconds
      if elapsed >= 0.25 {
        let instant = Double(state.bytes - state.sampled.bytes) / elapsed
        state.speed = state.speed == 0 ? instant : state.speed * 0.7 + instant * 0.3
        state.sampled = (now, state.bytes)
      }
      lanes[laneID] = state
    }
    if samples.last.map({ now - $0.time >= .milliseconds(100) }) ?? true { samples.append((now, receivedThisRun)) }
    for lost in damaged { streamPartDamaged(lost) }
    // Bytes written again where a part was checked already, such as by two connections at once, are checked again.
    if !isStream {
      saved.verified.remove(range)
      queuePieceChecks(around: range)
    }
    if notice != nil, !isRenewing { notice = nil }
    dirty = true
    if saved.state != .downloading {
      saved.state = .downloading
      publish(force: true)
    } else {
      publish()
    }
    saveSoon()
  }

  /// A request is over, one way or another.
  func jobEnded(_ laneID: Int, _ job: Job, _ result: JobResult) {
    if sources.indices.contains(job.source) { sources[job.source].stats.connections = max(sources[job.source].stats.connections - 1, 0) }
    lanes[laneID]?.exchange = nil
    // Whatever went wrong while everything stops says nothing about the places.
    guard job.epoch == epoch, !Task.isCancelled else { return }
    switch result {
    case .finished, .stopped:
      break
    case .ended(let received):
      if saved.size == nil {
        // A file whose size nobody said ends where its answer does.
        reachedEnd = true
        saved.size = saved.done.end(from: 0)
      } else if received == 0 {
        record(job.source, .wrongAnswer, retryAfter: nil)
      }
    case .failed(let error, let retryAfter):
      if case .localAddress = error {
        record(job.source, error, retryAfter: retryAfter)
      } else if sources.indices.contains(job.source), job.url != sources[job.source].url {
        // A failure at an address that was renewed or moved meanwhile says nothing about the new one.
      } else if !saved.canContinue, isSetUp, !saved.done.isEmpty, error.isConnectionTrouble || error == .cutOff {
        startAgain(job.source, after: error)
      } else {
        record(job.source, error, retryAfter: retryAfter)
      }
    case .damagedPart(let range):
      if sources.indices.contains(job.source) {
        sources[job.source].strikes += 1
        if sources[job.source].strikes >= 2 { drop(job.source, problem: .damaged, warn: true) }
      }
      if isStream {
        // The part has left for the destination already, and can't be taken back there: the destination begins again.
        record(job.source, .damaged, retryAfter: nil)
        pendingChange = true
        pendingWarning = nil
        restartReason = .damaged
        break
      }
      saved.done.remove(range)
      saved.verified.remove(range)
      saved.contributions[job.key]?.remove(range)
      record(job.source, .damaged, retryAfter: nil)
    }
    publish()
  }

  /// A server that can't continue broke off: the file is loaded again from its start.
  private func startAgain(_ index: Int, after error: DownloadError) {
    record(index, error, retryAfter: nil)
    if isStream {
      // What left for the destination can't be taken back, so the destination begins again too. The round that ends
      // counts it, as for a file that changed.
      pendingChange = true
      pendingWarning = nil
      restartReason = .cutOff
      return
    }
    saved.restarts += 1
    guard saved.restarts <= 5 else {
      fatal = .cutOff
      return
    }
    // On this device, the bytes are written again from the start.
    saved.done = ByteRanges()
    saved.verified = ByteRanges()
    saved.contributions = [:]
    for state in lanes.values { state.lane.restart(0..<(saved.size ?? DownloadLimits.largestFile)) }
  }
}
