import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The result of checking one part of the file against its hash.
struct PieceResult: Sendable {
  var index: Int
  var isGood: Bool
  /// Its bytes, where they'll be compared later: bad ones, to find out who sent them, and the good ones they're compared with.
  var data: Data?
  /// Which time the part was checked, so that a late answer about bytes that were loaded again since is left out.
  var version: Int
}

extension FileDownload {
  // MARK: Parts, while the file loads

  /// Queues the parts that `range` completed for their check.
  func queuePieceChecks(around range: Range<Int64>) {
    guard part != nil, let pieces = currentPieces, let size = saved.size, let touched = pieces.touched(by: range, size: size) else { return }
    for index in touched {
      let piece = pieces.range(index, size: size)
      guard saved.done.contains(piece), !saved.verified.contains(piece), !pendingPieces.contains(index) else { continue }
      pendingPieces.append(index)
    }
    startPieceChecks()
  }

  /// Checks waiting parts away from the actor, a few at a time.
  func startPieceChecks() {
    guard !isCheckingPieces, !pendingPieces.isEmpty, let part, let pieces = currentPieces, let size = saved.size else { return }
    isCheckingPieces = true
    let batch = Array(pendingPieces.prefix(16))
    pendingPieces.removeFirst(batch.count)
    let keep = Set(batch.filter { suspects[$0] != nil })
    let versions = batch.map { pieceVersions[$0, default: 0] }
    Task.detached { [self] in
      let results = Self.check(batch, versions: versions, of: part, pieces: pieces, size: size, keeping: keep)
      await self.piecesChecked(results)
    }
  }

  static func check(_ indices: [Int], versions: [Int], of part: PartFile, pieces: DownloadPieces, size: Int64, keeping: Set<Int>) -> [PieceResult] {
    zip(indices, versions).map { index, version in
      let range = pieces.range(index, size: size)
      let length = Int(range.upperBound - range.lowerBound)
      guard let data = try? part.read(length, at: range.lowerBound), data.count == length else {
        return PieceResult(index: index, isGood: false, data: nil, version: version)
      }
      let isGood = DigestHasher.hash(data, pieces.algorithm) == pieces.hashes[index]
      // Bad bytes are kept to compare with the good ones once they're there, if they're few.
      let kept = isGood ? keeping.contains(index) : length <= 4 << 20
      return PieceResult(index: index, isGood: isGood, data: kept ? data : nil, version: version)
    }
  }

  func piecesChecked(_ results: [PieceResult]) {
    isCheckingPieces = false
    if let pieces = currentPieces, let size = saved.size {
      for result in results where result.version == pieceVersions[result.index, default: 0] {
        let range = pieces.range(result.index, size: size)
        guard saved.done.contains(range) else { continue }
        if result.isGood { pieceGood(result.index, range: range, data: result.data) } else { pieceBad(result.index, range: range, data: result.data) }
      }
    }
    startPieceChecks()
    publish()
  }

  func pieceGood(_ index: Int, range: Range<Int64>, data: Data?) {
    saved.verified.insert(range)
    dirty = true
    guard let suspect = suspects.removeValue(forKey: index), let data else { return }
    // Whoever sent bytes that differ from the good ones sent the wrong ones.
    for (key, ranges) in suspect.contributors {
      for sent in ranges.overlap(with: range) {
        let lower = Int(sent.lowerBound - range.lowerBound), upper = Int(sent.upperBound - range.lowerBound)
        guard upper <= suspect.data.count, upper <= data.count, suspect.data[lower..<upper] != data[lower..<upper] else { continue }
        strike(key, hard: true)
        break
      }
    }
  }

  func pieceBad(_ index: Int, range: Range<Int64>, data: Data?) {
    saved.done.remove(range)
    saved.verified.remove(range)
    pieceVersions[index, default: 0] += 1
    pieceFailures[index, default: 0] += 1
    let contributors = saved.contributions.filter { !$0.value.overlap(with: range).isEmpty }
    for key in contributors.keys { saved.contributions[key]?.remove(range) }
    dirty = true
    guard pieceFailures[index, default: 0] <= 3 else {
      fatal = .damaged
      return
    }
    if contributors.count == 1, let key = contributors.keys.first {
      strike(key, hard: true)
    } else if contributors.count > 1, let data {
      suspects[index] = (data, contributors.mapValues { ByteRanges($0.overlap(with: range)) })
    }
  }

  /// A part didn't match its hash before it could leave for a stream destination. What was dropped is loaded again.
  func streamPartDamaged(_ dropped: Range<Int64>) {
    saved.done.remove(dropped)
    guard let pieces = currentPieces, let size = saved.size else { return }
    let index = Int(dropped.lowerBound / pieces.length)
    let bad = pieces.range(index, size: size)
    let contributors = saved.contributions.filter { !$0.value.overlap(with: bad).isEmpty }.map(\.key)
    for key in Array(saved.contributions.keys) { saved.contributions[key]?.remove(dropped) }
    pieceFailures[index, default: 0] += 1
    guard pieceFailures[index, default: 0] <= 3 else {
      fatal = .damaged
      return
    }
    if contributors.count == 1, let key = contributors.first {
      strike(key, hard: true)
    } else {
      for key in contributors { strike(key, hard: false) }
    }
  }

  /// A place sent bytes that were wrong. Twice, or once for sure, and it isn't used any more, unless it's the last one.
  func strike(_ key: String, hard: Bool) {
    guard let index = sources.firstIndex(where: { $0.key == key }) else { return }
    sources[index].strikes += hard ? 2 : 1
    if sources[index].strikes >= 2 { drop(index, problem: .damaged, warn: true) }
  }

  // MARK: The whole file

  /// Checks the file once every byte is there. False if parts were damaged and have to be loaded again.
  func verify() async throws -> Bool {
    setState(.checking)
    if let feeder { try await feeder.flush() }
    await collectSearches()
    let pieces = currentPieces
    if let pieces, let size = saved.size, let part {
      let missing = (0..<pieces.hashes.count).filter { !saved.verified.contains(pieces.range($0, size: size)) }
      if !missing.isEmpty {
        var allGood = true
        for result in try await checkAll(missing, part: part, pieces: pieces, size: size) {
          let range = pieces.range(result.index, size: size)
          if result.isGood {
            pieceGood(result.index, range: range, data: result.data)
          } else {
            pieceBad(result.index, range: range, data: result.data)
            allGood = false
          }
        }
        if let fatal { throw fatal }
        if !allGood {
          checked = nil
          return false
        }
      }
    }
    let streamCheckedParts = await feeder?.checksParts ?? false
    let partsChecked = pieces != nil && (part != nil || streamCheckedParts && !saved.sentUnchecked)
    func byParts() -> DownloadCheck {
      guard let pieces, partsChecked else { return DownloadCheck(.nothingToCheck) }
      if pieces.algorithm.isWeak, !saved.warnings.contains(.weakCheck(pieces.algorithm)) { saved.warnings.append(.weakCheck(pieces.algorithm)) }
      return DownloadCheck(.matched, algorithm: pieces.algorithm, origin: .metalink)
    }
    let expected = ExpectedDigests.best(allDigests)
    var hashes: [DownloadDigest.Algorithm: Data] = [:]
    var chosen: DownloadDigest?
    if let part, let size = saved.size, let first = expected.first {
      chosen = first
      hashes = try await hashFile(part, size: size, algorithms: [first.algorithm])
    } else if let feeder, await feeder.hashesWholeFile {
      hashes = await feeder.digests()
      chosen = expected.first { hashes[$0.algorithm] != nil }
    }
    checked = nil
    guard let digest = chosen else {
      // What left for the destination before an interruption wasn't seen, so the file couldn't be checked as a whole.
      if !expected.isEmpty || saved.sentUnchecked, isStream, !partsChecked, !saved.warnings.contains(.notChecked) { saved.warnings.append(.notChecked) }
      saved.check = byParts()
      return true
    }
    if hashes[digest.algorithm] != digest.value {
      guard part != nil, try await settle(digest) else { throw DownloadError.checksum(digest.algorithm) }
    }
    saved.check = DownloadCheck(.matched, algorithm: digest.algorithm, origin: digest.origin)
    if digest.algorithm.isWeak, !saved.warnings.contains(.weakCheck(digest.algorithm)) { saved.warnings.append(.weakCheck(digest.algorithm)) }
    return true
  }

  private func checkAll(_ indices: [Int], part: PartFile, pieces: DownloadPieces, size: Int64) async throws -> [PieceResult] {
    var results: [PieceResult] = []
    let keep = Set(indices.filter { suspects[$0] != nil })
    checked = 0
    for start in stride(from: 0, to: indices.count, by: 32) {
      try Task.checkCancellation()
      let batch = Array(indices[start..<min(start + 32, indices.count)])
      let versions = batch.map { pieceVersions[$0, default: 0] }
      results += try await offActor { Self.check(batch, versions: versions, of: part, pieces: pieces, size: size, keeping: keep) }
      checked = Double(min(start + 32, indices.count)) / Double(indices.count)
      publish()
    }
    return results
  }

  /// Reads the file from the disk and works out its checksums, saying how far it got.
  func hashFile(_ part: PartFile, size: Int64, algorithms: [DownloadDigest.Algorithm]) async throws -> [DownloadDigest.Algorithm: Data] {
    checked = 0
    publish(force: true)
    return try await offActorAsync { [self] in
      var hashers = algorithms.map { DigestHasher($0) }
      var offset: Int64 = 0
      var reported = ContinuousClock.now
      while offset < size {
        try Task.checkCancellation()
        let chunk = try part.read(Int(min(4 << 20, size - offset)), at: offset)
        guard !chunk.isEmpty else { throw DownloadError.file(reason: String(localized: "Part of the file is missing.")) }
        for index in hashers.indices { hashers[index].update(chunk) }
        offset += Int64(chunk.count)
        if ContinuousClock.now - reported > .milliseconds(250) {
          reported = ContinuousClock.now
          await self.setChecked(Double(offset) / Double(size))
        }
      }
      return Dictionary(hashers.map { ($0.algorithm, $0.finalize()) }, uniquingKeysWith: { first, _ in first })
    }
  }

  func setChecked(_ fraction: Double) {
    checked = fraction
    publish()
  }

  /// The whole file doesn't match, and its bytes came from several places. The parts that didn't come from the most
  /// trusted one are loaded from it again and compared: whoever sent other bytes sent the wrong ones.
  private func settle(_ digest: DownloadDigest) async throws -> Bool {
    guard canSplit, let part, let size = saved.size, let trusted = trustedSource() else { return false }
    let trustedKey = sources[trusted].key
    let contributors = saved.contributions.filter { !$0.value.isEmpty }
    // Only bytes that came from somewhere else can be compared.
    guard contributors.keys.contains(where: { $0 != trustedKey }) else { return false }
    var liars: [String] = []
    for (key, ranges) in contributors where key != trustedKey {
      var differs = false
      for range in ranges.ranges {
        if try await refetch(range, from: trusted, into: part) { differs = true }
      }
      if differs { liars.append(key) }
    }
    guard !liars.isEmpty else { return false }
    for key in liars {
      if let index = sources.firstIndex(where: { $0.key == key }) { drop(index, problem: .damaged, warn: true) }
      if let ranges = saved.contributions.removeValue(forKey: key) { saved.contributions[trustedKey, default: ByteRanges()].insert(ranges) }
    }
    let hashes = try await hashFile(part, size: size, algorithms: [digest.algorithm])
    checked = nil
    return hashes[digest.algorithm] == digest.value
  }

  /// The address the person gave if it can still be asked, or else the place that sent most.
  private func trustedSource() -> Int? {
    let usable = sources.indices.filter { !sources[$0].stats.isDropped && sources[$0].other == nil && !sources[$0].refusesRanges }
    if let original = usable.first(where: { sources[$0].isOriginal }) { return original }
    return usable.max { (saved.contributions[sources[$0].key]?.count ?? 0) < (saved.contributions[sources[$1].key]?.count ?? 0) }
  }

  /// Loads `range` from a place again and compares it with what's on the disk, writing its bytes where they differ.
  private func refetch(_ range: Range<Int64>, from index: Int, into part: PartFile) async throws -> Bool {
    let source = sources[index]
    var asking = WebClient.Request(url: source.url)
    asking.headers["Range"] = "bytes=\(range.lowerBound)-\(range.upperBound - 1)"
    if let ifRange = source.validator?.ifRange { asking.headers["If-Range"] = ifRange }
    asking.allowsLocal = source.isOriginal && request.allowsLocalAddresses
    asking.signIn = signIn
    asking.signInOrigin = signInOrigin
    asking.referrer = request.referrer
    let client = context.client, sent = asking
    return try await offActorAsync { () async throws -> Bool in
      let connection = client.makeConnection()
      defer { connection.close() }
      let answer = try await client.send(sent, on: connection)
      // The part asked for, of the same file: a server that ignores `If-Range` can still say it's another one.
      guard answer.facts.status == 206, answer.facts.range?.range == range, source.validator.map({ $0.isSame(as: answer.facts.validator) }) ?? true else {
        answer.exchange.cancel()
        throw DownloadError.wrongAnswer
      }
      var offset = range.lowerBound, differs = false
      while let chunk = try await answer.exchange.next() {
        guard offset + Int64(chunk.count) <= range.upperBound else {
          answer.exchange.cancel()
          throw DownloadError.tooMuch
        }
        if try part.read(chunk.count, at: offset) != chunk {
          differs = true
          try part.write(chunk, at: offset)
        }
        offset += Int64(chunk.count)
      }
      guard offset == range.upperBound else { throw DownloadError.cutOff }
      return differs
    }
  }

  // MARK: Checksums from elsewhere

  /// The names the file goes by, which a checksum file or a Metalink file may use.
  private func fileNames(serverName: String?) -> [String] {
    var names: [String] = []
    for name in [serverName, request.url.flatMap { DownloadNames.lastPart($0) }, saved.name.flatMap { $0.split(separator: "/").last.map(String.init) }] {
      if let name, !names.contains(name) { names.append(name) }
    }
    return names
  }

  /// Looks for a checksum file next to the file, while it loads.
  func startChecksumSearch(serverName: String?) {
    guard checksumSearch == nil, request.looksForChecksumFile, let original = request.url, ["http", "https"].contains(original.scheme?.lowercased() ?? "") else {
      return
    }
    let names = fileNames(serverName: serverName)
    let candidates = ChecksumFile.candidates(for: original)
    let client = context.client, signIn = signIn, origin = signInOrigin, allowsLocal = request.allowsLocalAddresses
    checksumSearch = Task.detached {
      for candidate in candidates {
        if Task.isCancelled { return nil }
        var asking = WebClient.Request(url: candidate.url)
        asking.allowsLocal = allowsLocal
        asking.signIn = signIn
        asking.signInOrigin = origin
        asking.redirectLimit = 3
        guard let loaded = try? await client.load(asking, limit: ChecksumFile.limit, timeout: .seconds(15)), loaded.answer.facts.isSuccess,
          !(loaded.answer.facts.type ?? "").contains("html")
        else { continue }
        for name in names {
          if let digest = ChecksumFile.digest(for: name, in: loaded.data, hint: candidate.hint, namedAfterFile: candidate.namedAfterFile) { return digest }
        }
      }
      return nil
    }
  }

  /// Reads a Metalink file the server pointed to (RFC 6249), for checksums and hashes of parts.
  func startMetalinkSearch(_ urls: [URL], size: Int64?) {
    guard metalinkSearch == nil, let url = urls.first else { return }
    let client = context.client, names = fileNames(serverName: nil)
    metalinkSearch = Task.detached {
      var asking = WebClient.Request(url: url)
      asking.redirectLimit = 3
      guard let loaded = try? await client.load(asking, limit: 4 << 20, timeout: .seconds(20)), loaded.answer.facts.isSuccess,
        let metalink = try? Metalink(loaded.data, base: loaded.answer.url)
      else { return nil }
      let matching = metalink.files.first { file in names.contains(file.name.split(separator: "/").last.map(String.init) ?? file.name) }
      let file = matching ?? (metalink.files.count == 1 ? metalink.files.first : nil)
      guard let file, size == nil || file.size == nil || file.size == size else { return nil }
      return file
    }
  }

  /// Waits a little for what's still being looked for.
  func collectSearches() async {
    if let search = metalinkSearch {
      metalinkSearch = nil
      if let file = await waitBriefly(search), file.size == nil || file.size == saved.size {
        for digest in file.digests where !saved.found.contains(digest) { saved.found.append(digest) }
        if let pieces = file.pieces, let size = saved.size, pieces.fits(size: size) { saved.foundPieces = pieces }
      }
    }
    if let search = checksumSearch {
      checksumSearch = nil
      if !hasStrongCheck, let digest = await waitBriefly(search), !saved.found.contains(digest) { saved.found.append(digest) }
      if hasStrongCheck { search.cancel() }
    }
  }

  private func waitBriefly<T: Sendable>(_ task: Task<T?, Never>, for limit: Duration = .seconds(20)) async -> T? {
    let answer = Once<T?>()
    let waiter = Task.detached { answer.finish(.success(await task.value)) }
    let timer = Task.detached {
      try? await Task.sleep(for: limit)
      answer.finish(.success(nil))
    }
    let result = (try? await answer.wait()) ?? nil
    waiter.cancel()
    timer.cancel()
    if result == nil { task.cancel() }
    return result
  }

  // MARK: Finishing

  /// Gives the file its name, marks it as downloaded from the internet, and looks whether its start fits its name.
  func complete() async throws {
    let name = (saved.name ?? "").split(separator: "/").last.map(String.init) ?? String(localized: "Download")
    switch request.destination {
    case .folder:
      guard let part else { throw DownloadError.file(reason: String(localized: "Part of the file is missing.")) }
      let file = part
      let finished = try await offActor { try file.finish(as: name) }
      let source = request.url, page = request.referrer
      let start =
        await offActorQuietly { () -> Data in
          Quarantine.mark(finished, from: source, page: page)
          guard let handle = try? FileHandle(forReadingFrom: finished) else { return Data() }
          defer { try? handle.close() }
          return (try? handle.read(upToCount: ContentSniffer.window)) ?? Data()
        } ?? Data()
      if let kind = ContentSniffer.mismatch(name: name, start: start) { saved.warnings.append(.contentDoesNotFit(kind)) }
      saved.file = finished
      saved.partPath = nil
      let folders = saved.name.map { $0.split(separator: "/").dropLast().map(String.init) } ?? []
      saved.name = (folders + [finished.lastPathComponent]).joined(separator: "/")
      self.part = nil
    case .stream:
      guard let feeder else { throw DownloadError.destination(reason: String(localized: "Part of the file is missing.")) }
      if let kind = ContentSniffer.mismatch(name: name, start: await feeder.start) { saved.warnings.append(.contentDoesNotFit(kind)) }
      try await feeder.commit()
      self.feeder = nil
      saved.checkpoint = nil
    }
    saved.state = .done
    saved.finished = Date()
    saved.error = nil
    notice = nil
    checked = nil
    speed = 0
    await saveNow()
    publish(force: true)
  }

  // MARK: Destinations that load files themselves

  /// Hands a destination that can load files from an address the address, so the bytes never pass through this device.
  /// Only an address that anyone on the internet could load is handed over: no sign-in, nothing in the same network.
  func fetchByDestination() async throws -> Bool {
    guard request.letsDestinationFetch, case .stream(let place) = request.destination, let fetcher = context.streams?.fetcher(for: place), signIn == nil,
      let source = sources.first(where: { $0.other == nil })
    else { return false }
    var asking = WebClient.Request(url: source.url)
    asking.headers["Range"] = "bytes=0-0"
    asking.referrer = request.referrer
    guard let loaded = try? await context.client.load(asking, limit: 1 << 16, cutsOff: true, timeout: .seconds(30)), loaded.answer.facts.isSuccess else {
      return false
    }
    let facts = loaded.answer.facts, url = loaded.answer.url
    guard fetcher.canFetch(size: facts.size) else { return false }
    let wanted = request.name.flatMap { DownloadNames.cleanPath($0) }
    let leaf = DownloadNames.choose(person: wanted?.last, server: facts.fileName, url: url, original: request.url, type: facts.type)
    let name = (Array((wanted ?? []).dropLast()) + [leaf]).joined(separator: "/")
    saved.size = facts.size
    saved.type = facts.type
    saved.name = name
    saved.place = context.streams?.describe(place)
    saved.canContinue = false
    setState(.downloading)
    notice = String(localized: "The destination is downloading this file itself.")
    publish(force: true)
    let result: DownloadFetched
    do {
      result = try await fetcher.fetch(url, name: name, size: facts.size, into: place) { bytes in
        Task.detached { await self.fetchProgress(bytes) }
      }
    } catch is CancellationError {
      throw CancellationError()
    } catch let error as DownloadError {
      throw error
    } catch {
      throw DownloadError.destination(reason: error.localizedDescription)
    }
    fetched = nil
    // What the service worked out itself is compared, where it worked out a kind that's expected.
    let expected = ExpectedDigests.best(allDigests + facts.digests)
    if let digest = expected.first(where: { mine in result.digests.contains { $0.algorithm == mine.algorithm } }) {
      guard result.digests.contains(where: { $0.algorithm == digest.algorithm && $0.value == digest.value }) else {
        // The wrong file doesn't stay at the destination, where it would pass for the right one.
        await fetcher.remove(result, from: place)
        throw DownloadError.checksum(digest.algorithm)
      }
      saved.check = DownloadCheck(.matched, algorithm: digest.algorithm, origin: digest.origin)
    } else {
      saved.check = DownloadCheck(.fetchedByDestination)
    }
    if let place = result.place { saved.place = place }
    if let size = result.size { saved.size = size }
    saved.state = .done
    saved.finished = Date()
    notice = nil
    await saveNow()
    publish(force: true)
    return true
  }

  func fetchProgress(_ bytes: Int64) {
    fetched = max(fetched ?? 0, bytes)
    publish()
  }
}
