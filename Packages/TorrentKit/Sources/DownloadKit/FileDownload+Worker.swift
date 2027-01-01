import Foundation
import Synchronization

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// The connections themselves. They run outside the download's actor, read from the network, write to the disk or the
// stream, and come back to it only to ask for work and to say what arrived.
extension FileDownload {
  /// One connection: it asks for work, loads it, and asks again, until there's nothing left for it.
  nonisolated func work(_ lane: Lane, epoch: Int) async {
    let connection = context.client.makeConnection()
    defer { connection.close() }
    while !Task.isCancelled {
      switch await nextJob(lane.id, epoch: epoch) {
      case .retire:
        return
      case .wait(let duration):
        do { try await Task.sleep(for: duration) } catch { return }
      case .load(let job):
        let result = await execute(job, lane: lane, on: connection)
        await jobEnded(lane.id, job, result)
      }
    }
  }

  nonisolated func execute(_ job: Job, lane: Lane, on connection: Connection) async -> JobResult {
    if let other = job.other { return await executeOther(job, other, lane: lane) }
    var request = WebClient.Request(url: job.url)
    request.allowsLocal = job.allowsLocal
    request.signIn = job.signIn
    request.signInOrigin = job.signInOrigin
    request.referrer = job.referrer
    if !job.wholeFile { request.headers["Range"] = job.end.map { "bytes=\(job.start)-\($0 - 1)" } ?? "bytes=\(job.start)-" }
    if let ifRange = job.ifRange { request.headers["If-Range"] = ifRange }
    // The first answer may as well say what the file adds up to (RFC 9530).
    if job.isFirst { request.headers["Want-Repr-Digest"] = DigestFields.wanted }
    let answer: WebClient.Answer
    do {
      answer = try await context.client.send(request, on: connection)
    } catch {
      return Self.result(of: error, host: job.host)
    }
    await laneStarted(lane.id, answer.exchange)
    let acceptance = await accept(answer.facts, at: answer.url, isPermanent: answer.isPermanent, job: job, lane: lane)
    guard case .read(let sink, let skip) = acceptance else {
      await answer.exchange.drain()
      return .stopped
    }
    return await read(answer, job: job, lane: lane, sink: sink, skip: skip)
  }

  /// Reads an answer's body into the lane, until the lane is full or the body ends.
  nonisolated func read(_ answer: WebClient.Answer, job: Job, lane: Lane, sink: Sink, skip: Int64) async -> JobResult {
    let exchange = answer.exchange
    var buffer = Data()
    buffer.reserveCapacity(Self.writeSize + (256 << 10))
    var skipped: Int64 = 0, received: Int64 = 0
    let begin = lane.position
    // A checksum the server sent for just this part shows whether the part arrived whole.
    let partDigest = answer.facts.partDigests.min { $0.algorithm.rank < $1.algorithm.rank }
    var partHasher = partDigest.map { DigestHasher($0.algorithm) }
    let bandwidth = bandwidth
    var written = ContinuousClock.now
    do {
      while let chunk = try await exchange.next() {
        var piece = chunk
        if skipped < skip {
          let drop = min(Int64(piece.count), skip - skipped)
          skipped += drop
          partHasher?.update(Data(piece.prefix(Int(drop))))
          piece = Data(piece.dropFirst(Int(drop)))
          if piece.isEmpty { continue }
        }
        partHasher?.update(piece)
        await bandwidth.take(piece.count)
        received += Int64(piece.count)
        buffer.append(piece)
        if buffer.count >= Self.writeSize || ContinuousClock.now - written >= Self.writeInterval {
          written = ContinuousClock.now
          let wantsMore = try await store(&buffer, lane: lane, job: job, sink: sink)
          // The stretch is full: another connection took over the rest of it.
          if !wantsMore {
            exchange.cancel()
            return await checkedPeer(answer, lane: lane, otherwise: .finished)
          }
        }
      }
      let wantsMore = try await store(&buffer, lane: lane, job: job, sink: sink)
      if let partDigest, let hasher = partHasher, hasher.finalize() != partDigest.value { return .damagedPart(begin..<lane.position) }
      return await checkedPeer(answer, lane: lane, otherwise: wantsMore ? .ended(received: received) : .finished)
    } catch {
      // What arrived before the connection broke is good, and stays.
      if !Self.isDiskTrouble(error) { _ = try? await store(&buffer, lane: lane, job: job, sink: sink) }
      return Self.result(of: error, host: job.host)
    }
  }

  /// Where the connection went, as the system says once the answer is over, which may differ from where the name led
  /// a moment before: bytes from this device or the same network, where the address may not lead, are given up.
  nonisolated func checkedPeer(_ answer: WebClient.Answer, lane: Lane, otherwise result: JobResult) async -> JobResult {
    let exchange = answer.exchange
    await exchange.waitForDetails()
    let details = exchange.details
    await laneTransport(lane.id, details.transport)
    do {
      try context.client.addresses.checkPeer(details.peer, of: answer.host, allowsLocal: answer.isLocal)
    } catch {
      return .failed(.localAddress(host: answer.host), retryAfter: nil)
    }
    return result
  }

  /// Writes what was collected where it belongs. False once the stretch is full.
  nonisolated func store(_ buffer: inout Data, lane: Lane, job: Job, sink: Sink) async throws -> Bool {
    guard !buffer.isEmpty else { return lane.remaining > 0 }
    let (offset, count) = lane.claim(buffer.count)
    let wantedAll = count == buffer.count
    if count > 0 {
      let bytes = wantedAll ? buffer : Data(buffer.prefix(count))
      var position: Int64?
      var damaged: [Range<Int64>] = []
      switch sink {
      case .disk(let file):
        try file.write(bytes, at: offset)
      case .stream(let feeder, let account):
        var hold: (any DownloadMemoryHold)?
        if let account, offset > (await feeder.position) {
          // Bytes ahead of their turn wait in counted memory. The connection with the next bytes never needs any.
          guard let held = await account.hold(count) else {
            if Task.isCancelled { throw CancellationError() }
            throw DownloadError.cannotKeepUp
          }
          hold = held
        }
        damaged = try await feeder.put(bytes, at: offset, hold: hold)
        position = await feeder.position
      }
      await wrote(lane.id, offset..<offset + Int64(count), job: job, position: position, damaged: damaged)
    }
    buffer.removeAll(keepingCapacity: true)
    return wantedAll && lane.remaining > 0
  }

  static func isDiskTrouble(_ error: any Error) -> Bool {
    switch error as? DownloadError {
    case .diskFull, .file, .noSpace, .destination, .cannotKeepUp: true
    default: false
    }
  }

  static func result(of error: any Error, host: String) -> JobResult {
    if error is CancellationError || error is NetworkMoved { return .stopped }
    if let redirect = error as? RedirectedElsewhere { return .failed(.unsupported(scheme: redirect.url.scheme ?? ""), retryAfter: nil) }
    switch DownloadError.from(error, host: host) {
    case is CancellationError: return .stopped
    case let known as DownloadError: return .failed(known, retryAfter: nil)
    case let other: return .failed(.network(reason: other.localizedDescription), retryAfter: nil)
    }
  }

  // MARK: Servers that aren't web servers

  nonisolated func executeOther(_ job: Job, _ source: any DownloadSource, lane: Lane) async -> JobResult {
    do {
      // An SFTP or FTP mirror from a Metalink file is a stranger's address too: only the one the person typed may be on this
      // device or in the same network. Its name is looked up again before every request, as a web server's is.
      _ = try await context.client.addresses.checkServer(of: job.url, allowsLocal: job.allowsLocal)
      var fingerprint = job.fingerprint
      if job.isFirst || fingerprint == nil {
        let file = try await source.describe(job.url)
        guard case .read = await acceptOther(file, job: job, lane: lane) else { return .stopped }
        fingerprint = file.fingerprint
      }
      guard let sink = await currentSink else { return .stopped }
      let counter = ByteCounter()
      try await source.read(job.url, from: lane.position, count: lane.end >= DownloadLimits.largestFile ? nil : lane.remaining, fingerprint: fingerprint) {
        [self] chunk in
        await self.bandwidth.take(chunk.count)
        var buffer = chunk
        counter.add(chunk.count)
        return try await self.store(&buffer, lane: lane, job: job, sink: sink)
      }
      return lane.remaining == 0 ? .finished : .ended(received: counter.value)
    } catch {
      return Self.result(of: error, host: job.host)
    }
  }

  /// What a server that isn't a web server says about its file: the same as the first answer of a web server.
  func acceptOther(_ file: DownloadSourceFile, job: Job, lane: Lane) async -> Acceptance {
    guard job.epoch == epoch, fatal == nil, !pendingChange, sources.indices.contains(job.source) else { return .stop }
    let index = job.source
    if !job.isFirst {
      guard file.size == saved.size else { return dropped(index, .wrongAnswer) }
      if let previous = sources[index].fingerprint, previous != file.fingerprint { return dropped(index, .changed) }
      guard file.readsFromAnywhere || lane.position == 0 else {
        objected(index)
        record(index, .ignoresRanges, retryAfter: nil)
        return .stop
      }
      sources[index].fingerprint = file.fingerprint
      sources[index].isChecked = true
      return currentSink.map { .read($0, skip: 0) } ?? .stop
    }
    if lane.position > 0 {
      let previous = sources[index].fingerprint ?? saved.validators[sources[index].key]?.etag
      let same = saved.size == file.size && (file.fingerprint != nil && previous == file.fingerprint || hasStrongCheck)
      guard same, file.readsFromAnywhere else { return changed(warning: .startedOver) }
    }
    if let wanted = request.size, file.size != wanted { return dropped(index, .wrongAnswer) }
    saved.size = file.size
    if let type = file.type { saved.type = type }
    sources[index].fingerprint = file.fingerprint
    // Its fingerprint is kept where web servers' validators are.
    if let fingerprint = file.fingerprint { saved.validators[sources[index].key] = DownloadValidator(etag: fingerprint) }
    sources[index].isChecked = true
    sources[index].refusesRanges = !file.readsFromAnywhere
    primary = index
    canMix = hasStrongCheck
    let canJoin = file.fingerprint != nil || hasStrongCheck
    canSplit = file.readsFromAnywhere && canJoin && file.size != nil
    saved.canContinue = file.readsFromAnywhere && canJoin
    if !saved.canContinue, !saved.warnings.contains(.cannotContinue) { saved.warnings.append(.cannotContinue) }
    var facts = ResponseFacts(status: 200)
    facts.fileName = file.name
    facts.type = file.type
    do {
      try await setUpDestination(facts: facts, url: job.url)
    } catch {
      fatal = DownloadError.known(error)
      return .stop
    }
    isSetUp = true
    setState(.downloading)
    let begin = isStream ? feederPosition : lane.position
    var end = file.size ?? DownloadLimits.largestFile
    if let size = file.size { end = taken.gaps(in: begin..<max(begin, size)).first?.upperBound ?? size }
    if isStream, canSplit { end = min(end, begin + Self.streamWindow) }
    lane.restart(begin..<max(begin, end))
    return currentSink.map { .read($0, skip: 0) } ?? .stop
  }
}

/// Bytes counted from where a closure can't keep a variable of its own.
final class ByteCounter: Sendable {
  private let total = Mutex<Int64>(0)
  func add(_ count: Int) { total.withLock { $0 += Int64(count) } }
  var value: Int64 { total.withLock { $0 } }
}
