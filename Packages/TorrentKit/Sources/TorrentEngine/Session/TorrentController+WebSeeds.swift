import DownloadKit
import Foundation
import TorrentCore

/// What a transfer's web seeds do while it runs. What the person chose is kept in `resume.webSeeds`.
struct ControllerWebSeeds: Sendable {
  var running: [PeerKey: WebSeedRun] = [:]
  /// The picker's key of each web seed, by `WebSeedList.Entry.id`, the same for as long as the controller lives.
  var keys: [String: PeerKey] = [:]
  var nextKey = PiecePicker.firstStretchKey
  var loaders: WebSeedLoaders?
  /// The torrent's names as servers have them, and how many files each piece that has more than one touches.
  var names: WebSeedNames?
  var layout: StorageLayout?
  var requestsPerPiece: [Int: Int] = [:]
  var lastTuning = ContinuousClock.now
  var nextConnection = 0
}

/// One web seed while its transfer runs.
struct WebSeedRun: Sendable {
  let key: PeerKey
  let address: WebSeedAddress
  let origin: WebSeedOrigin
  /// Its connections, by a number that's never used twice.
  var connections: [Int: Task<Void, Never>] = [:]
  /// How many connections it should have: one at first, more while that makes it faster.
  var target = 1
  var rateBefore: Double = 0
  var grew = false
  var holdUntil: ContinuousClock.Instant?
  /// A connection found nothing to load since the number was last looked at.
  var hadNothing = false
  var meter = SpeedMeter()
  var downloaded: Int64 = 0
  var failures = 0
  var lies = 0
  var strikes = 0
  var retryAt: ContinuousClock.Instant?
  var notice: String?
  /// Files it doesn't have, or has in another form, and so the pieces it can send.
  var missingFiles: Set<Int> = []
  var has: Bitfield?
  /// What the server said about each file, so that its parts are only joined while it stays the same (RFC 9110).
  var validators: [Int: DownloadValidator] = [:]

  init(key: PeerKey, address: WebSeedAddress, origin: WebSeedOrigin) {
    self.key = key
    self.address = address
    self.origin = origin
  }

  /// Who it is for finding who sent wrong data: TorrentController+BadData.swift. No peer has such a name.
  var sender: BadDataLedger.Sender { BadDataLedger.Sender(key: key, host: "web seed " + address.url) }
}

/// Web seeds (BEP 19 and BEP 17): servers that have everything and are never sent anything. Each is a source of its own
/// with a key from the top of the picker's range, so that it never takes a place meant for peers. The picker gives it long
/// stretches that follow each other (PiecePicker+Stretches.swift), its connections load them (WebSeeds/WebSeedFetch.swift),
/// and every block is written and checked like a peer's.
extension TorrentController {
  /// Whether web seeds may load now.
  var webSeedsMayRun: Bool {
    guard isRunning, errorMessage == nil, info != nil, storage != nil, let picker, !picker.isFinished, hasPlace, !isLooking, checkProgress == nil,
      environment.isNetworkAvailable(), let list = resume.webSeeds, !list.isOff
    else { return false }
    return true
  }

  /// About once a second: starts the connections that are missing, stops those that aren't wanted, and every few seconds
  /// looks at how many each seed should have.
  func webSeedTick() {
    guard resume.webSeeds?.entries.isEmpty == false || !webSeeds.running.isEmpty else { return }
    guard webSeedsMayRun else { return pauseWebSeeds() }
    syncWebSeeds()
    let now = ContinuousClock.now
    if now - webSeeds.lastTuning >= webSeedLoaders.timing.tuning {
      webSeeds.lastTuning = now
      tuneWebSeeds()
    }
    var total = webSeeds.running.values.reduce(0) { $0 + $1.connections.count }
    for key in webSeeds.running.keys.sorted() {
      guard var run = webSeeds.running[key] else { continue }
      // Found out block by block, once a piece that it sent part of passed.
      if banned.contains(run.sender.host) {
        dropWebSeed(key, .wrongData)
        continue
      }
      if let retryAt = run.retryAt {
        guard retryAt <= now else { continue }
        run.retryAt = nil
        run.notice = nil
      }
      while run.connections.count < run.target, total < WebSeedRules.connectionsPerTransfer {
        let number = webSeeds.nextConnection
        webSeeds.nextConnection += 1
        run.connections[number] = startWebSeedConnection(key, number)
        total += 1
      }
      webSeeds.running[key] = run
    }
  }

  /// Makes the running seeds match the list: those that were turned off or removed stop, new ones start.
  func syncWebSeeds() {
    guard let list = resume.webSeeds else { return }
    var wanted: [PeerKey: WebSeedList.Entry] = [:]
    var needsVersion1: [String] = []
    for entry in list.entries where entry.isEnabled && entry.problem == nil {
      // A private torrent only uses the web seeds it came with (BEP 27).
      if isPrivate, entry.origin == .person { continue }
      if entry.address.kind == .script, infoHashes.v1 == nil {
        needsVersion1.append(entry.id)
        continue
      }
      wanted[webSeedKey(entry.id)] = entry
    }
    for id in needsVersion1 { setWebSeedProblem(id, .needsVersion1) }
    for key in webSeeds.running.keys where wanted[key] == nil { endWebSeed(key) }
    for (key, entry) in wanted where webSeeds.running[key] == nil {
      var run = WebSeedRun(key: key, address: entry.address, origin: entry.origin)
      run.has = webSeedPieces(without: [])
      webSeeds.running[key] = run
    }
  }

  func webSeedKey(_ id: String) -> PeerKey {
    if let key = webSeeds.keys[id] { return key }
    let key = webSeeds.nextKey
    webSeeds.nextKey += 1
    webSeeds.keys[id] = key
    return key
  }

  /// The loader for this transfer's web seeds, which follows the route, with the transfer's limits and the global ones.
  var webSeedLoaders: WebSeedLoaders {
    if let loaders = webSeeds.loaders { return loaders }
    let limits = LimiterChain(limiters: [torrentDownload, shareDownload, environment.globalDownload])
    let loaders = WebSeedLoaders(network: environment.network, bandwidth: WebSeedBandwidth(limits: limits)) { [weak self] in
      Task { await self?.webSeedRouteChanged() }
    }
    webSeeds.loaders = loaders
    return loaders
  }

  func startWebSeedConnection(_ key: PeerKey, _ number: Int) -> Task<Void, Never> {
    let loaders = webSeedLoaders
    return Task.detached(priority: .utility) { [weak self] in
      guard let self else { return }
      await WebSeedFetch.run(self, key: key, connection: number, loaders: loaders)
    }
  }

  /// The way web seeds went isn't the way anymore: everything on its way ends, and starts again the new way.
  func webSeedRouteChanged() {
    for key in webSeeds.running.keys { cancelWebSeedConnections(key) }
  }

  // MARK: What connections ask

  /// The next stretch for a connection, a pause when there's nothing, or nil when it should end.
  func webSeedJob(_ key: PeerKey, connection: Int) -> WebSeedJob? {
    guard webSeedsMayRun, let run = webSeeds.running[key], run.connections[connection] != nil, run.retryAt == nil, let info, picker != nil else {
      return nil
    }
    // One too many after the number went down.
    guard let place = run.connections.keys.sorted().firstIndex(of: connection), place < run.target else { return nil }
    let timing = webSeedLoaders.timing
    guard let names = webSeedNames(info), let layout = webSeeds.layout else { return nil }
    let requests = run.address.kind == .script ? [:] : webSeeds.requestsPerPiece
    let blocks = picker!.nextStretch(for: key, has: run.has, limit: webSeedStretch(run), peers: peers.count) { requests[$0] ?? 1 }
    guard !blocks.isEmpty else {
      webSeeds.running[key]?.hadNothing = true
      return .pause(timing.idle)
    }
    switch Self.webSeedParts(blocks, address: run.address, info: info, layout: layout, names: names, validators: run.validators) {
    case .success(let parts):
      return .fetch(WebSeedPlan(key: key, blocks: blocks, parts: parts, allowsLocal: run.origin == .person, memory: transferMemory))
    case .failure(let problem):
      for block in blocks { picker?.cancel(block, peer: key) }
      switch problem {
      case .file(let index):
        // A name no address can carry: that file comes from peers.
        webSeedLacks(key, file: index)
      case .needsVersion1:
        dropWebSeed(key, .needsVersion1)
      }
      return .pause(.zero)
    }
  }

  /// How much one stretch asks for: what a connection loads in a few seconds at its speed.
  func webSeedStretch(_ run: WebSeedRun) -> Int {
    var meter = run.meter
    let perConnection = meter.rate() / Double(max(run.connections.count, 1))
    let wanted = run.downloaded == 0 ? WebSeedRules.firstStretch : Int(perConnection * WebSeedRules.stretchSeconds)
    return min(max(wanted, WebSeedRules.shortestStretch), WebSeedRules.longestStretch)
  }

  enum WebSeedPartProblem: Error {
    case file(Int)
    case needsVersion1
  }

  /// The requests that bring a stretch's bytes: for a server with the files, the part of each file it touches and zeros for
  /// padding; for a script, each piece or part of one.
  static func webSeedParts(
    _ blocks: [BlockRequest], address: WebSeedAddress, info: TorrentInfo, layout: StorageLayout, names: WebSeedNames,
    validators: [Int: DownloadValidator]
  ) -> Result<[WebSeedPlan.Part], WebSeedPartProblem> {
    guard let first = blocks.first else { return .success([]) }
    var parts: [WebSeedPlan.Part] = []
    switch address.kind {
    case .files:
      let start = Int64(first.piece) * Int64(info.pieceLength) + Int64(first.offset)
      let length = blocks.reduce(Int64(0)) { $0 + Int64($1.length) }
      for slice in layout.slices(spanOffset: start, length: length) {
        if slice.isPadding {
          parts.append(.zeros(slice.length))
          continue
        }
        let file = info.files[slice.fileIndex]
        guard let url = address.fileURL(name: names.name, path: names.paths[slice.fileIndex], isMultiFile: info.isMultiFile) else {
          return .failure(.file(slice.fileIndex))
        }
        let range = slice.fileOffset..<(slice.fileOffset + Int64(slice.length))
        parts.append(.file(index: slice.fileIndex, url: url, range: range, size: file.length, validator: validators[slice.fileIndex]))
      }
    case .script:
      guard let hash = info.infoHashes.v1 else { return .failure(.needsVersion1) }
      var index = 0
      while index < blocks.count {
        let piece = blocks[index].piece
        var end = index
        while end + 1 < blocks.count, blocks[end + 1].piece == piece { end += 1 }
        let from = blocks[index].offset, to = blocks[end].offset + blocks[end].length
        let isWhole = from == 0 && to == info.pieceSize(piece)
        guard let url = address.pieceURL(infoHash: hash, piece: piece, ranges: isWhole ? [] : [from...(to - 1)]) else {
          return .failure(.needsVersion1)
        }
        parts.append(.script(url: url, length: to - from))
        index = end + 1
      }
    }
    return .success(parts)
  }

  /// The torrent's names as servers have them, and how many requests each piece takes, worked out once.
  func webSeedNames(_ info: TorrentInfo) -> WebSeedNames? {
    if let names = webSeeds.names { return names }
    let layout = StorageLayout(info: info)
    var requests: [Int: Int] = [:]
    // Only a file's first and last piece can be shared with other files: those inside it are its alone.
    for file in info.files where !file.isPadding && file.length > 0 {
      guard let range = layout.pieceRange(ofFile: file.index) else { continue }
      requests[range.lowerBound, default: 0] += 1
      if range.upperBound != range.lowerBound { requests[range.upperBound, default: 0] += 1 }
    }
    webSeeds.requestsPerPiece = requests.filter { $0.value > 1 }
    webSeeds.layout = layout
    let names = WebSeedNames(info)
    webSeeds.names = names
    return names
  }

  /// The pieces a seed can send when it lacks these files, or nil for all of them.
  func webSeedPieces(without missing: Set<Int>) -> Bitfield? {
    guard !missing.isEmpty, let info else { return nil }
    let layout = webSeeds.layout ?? StorageLayout(info: info)
    var has = Bitfield(count: info.pieceCount, allSet: true)
    for file in missing {
      guard let range = layout.pieceRange(ofFile: file) else { continue }
      for piece in range { has[piece] = false }
    }
    return has
  }

  /// A file isn't at a seed, or isn't the torrent's there. Without any of the files that are to be downloaded, it isn't used
  /// anymore. One whose other files are all here already did its part, and just has nothing to do.
  func webSeedLacks(_ key: PeerKey, file: Int) {
    guard var run = webSeeds.running[key] else { return }
    run.missingFiles.insert(file)
    run.validators[file] = nil
    run.has = webSeedPieces(without: run.missingFiles)
    webSeeds.running[key] = run
    guard let info else { return }
    let hasAny = info.files.indices.contains { index in
      !info.files[index].isPadding && info.files[index].length > 0 && !run.missingFiles.contains(index)
        && (!filePriorities.indices.contains(index) || filePriorities[index] != .skip)
    }
    if !hasAny { dropWebSeed(key, .noFiles) }
  }

  // MARK: What arrives

  /// A block from a web seed. It's written and checked like a peer's.
  func receiveWebSeedBlock(_ key: PeerKey, _ request: BlockRequest, _ data: Data) async -> WebSeedReceipt {
    guard isRunning, webSeeds.running[key] != nil, let storage, picker != nil, data.count == request.length else { return .stop }
    webSeeds.running[key]!.meter.record(data.count)
    webSeeds.running[key]!.downloaded += Int64(data.count)
    downloadMeter.record(data.count)
    resume.downloadedTotal += Int64(data.count)
    guard picker!.isAwaited(request, from: key) else {
      wastedBytes += Int64(data.count)
      return .unwanted
    }
    do {
      try await storage.write(piece: request.piece, offset: request.offset, data: data)
    } catch is WrongBlock {
      // Its proof says it's wrong (BEP 52), which only the seed can have sent.
      wastedBytes += Int64(data.count)
      hashFailures += 1
      picker?.cancel(request, peer: key)
      dropWebSeed(key, .wrongData)
      return .stop
    } catch is BlockNotKept {
      wastedBytes += Int64(data.count)
      picker?.cancel(request, peer: key)
      return .unwanted
    } catch let failure as DiskWriteFailure {
      picker?.cancel(request, peer: key)
      await diskWriteFailed(failure)
      return .stop
    } catch {
      fail(error.localizedDescription)
      return .stop
    }
    // One that was dropped meanwhile, such as for wrong data, adds nothing to any piece anymore.
    guard let run = webSeeds.running[key] else {
      wastedBytes += Int64(data.count)
      return .stop
    }
    noteWriter(request, run.sender)
    guard let result = picker?.received(request, from: key) else { return .stop }
    if result.isDuplicate { wastedBytes += Int64(data.count) }
    for other in result.cancelFrom {
      if let peer = peers[other], peer.outstanding.removeValue(forKey: request) != nil { peer.send(.cancel(request)) }
    }
    if result.pieceComplete { await verify(piece: request.piece) }
    return webSeeds.running[key] == nil ? .stop : .used
  }

  /// A stretch ended. What didn't arrive goes back, so that others can take it, and a problem decides when it's tried again.
  func webSeedFetched(_ key: PeerKey, connection: Int, plan: WebSeedPlan, result: WebSeedResult) {
    if picker != nil { for block in plan.blocks where picker!.isAwaited(block, from: key) { picker!.cancel(block, peer: key) } }
    guard webSeeds.running[key] != nil else { return }
    for (file, validator) in result.validators { webSeeds.running[key]!.validators[file] = validator }
    switch result.outcome {
    case .done:
      webSeeds.running[key]!.failures = 0
    case .stopped:
      break
    case .unreachable(let message):
      webSeeds.running[key]!.retryAt = ContinuousClock.now + webSeedLoaders.timing.routeWait
      webSeeds.running[key]!.notice = message
    case .failed(let failure, let file):
      webSeedFailed(key, failure, file: file)
    }
  }

  func webSeedConnectionEnded(_ key: PeerKey, connection: Int) {
    webSeeds.running[key]?.connections[connection] = nil
  }

  /// What a problem means: some pass by themselves and are waited out, a file that isn't there comes from peers, and a
  /// server that sends more than it says, answers wrongly twice, can't send parts, or leads somewhere it may not go isn't
  /// used anymore.
  func webSeedFailed(_ key: PeerKey, _ failure: WebRangeLoader.Failure, file: Int?) {
    guard var run = webSeeds.running[key] else { return }
    let error = failure.error
    switch error {
    case .notFound, .changed:
      if let file {
        webSeeds.running[key] = run
        return webSeedLacks(key, file: file)
      }
      return dropWebSeed(key, .server(error))
    // More than a part says it has breaks HTTP itself, and nothing that's sent needs a sign-in.
    case .ignoresRanges, .tooMuch, .localAddress, .blockedPort, .notWebAddress, .unsupported, .untrustedCertificate, .forbidden, .needsSignIn,
      .signInRefused, .tooManyRedirects:
      return dropWebSeed(key, .server(error))
    case .wrongAnswer:
      run.lies += 1
      if run.lies >= WebSeedRules.liesForDrop {
        webSeeds.running[key] = run
        return dropWebSeed(key, .server(error))
      }
      run.failures += 1
    default:
      // A busy server isn't given up on (BEP 19), and waited for as long as it asks.
      run.failures += 1
    }
    let timing = webSeedLoaders.timing
    var wait = timing.firstRetry * (1 << max(min(run.failures - 3, 7), 0))
    if let asked = failure.retryAfter { wait = .milliseconds(Int(min(max(asked, 0.001), 86_400) * 1_000)) }
    wait = min(max(wait, .milliseconds(1)), timing.longestRetry)
    run.retryAt = ContinuousClock.now + wait
    run.notice = error.localizedDescription
    webSeeds.running[key] = run
    log(.warning, String(localized: "Web seed \(run.address.host): \(error.localizedDescription)"))
  }

  /// A piece failed its check (`verify`), before it's reset. A web seed that sent all of it isn't used anymore (BEP 19).
  /// One that sent part of it is found out once the piece passes, block by block (TorrentController+BadData.swift). Where
  /// blocks can't be read back to compare, as in the cloud, it's counted instead, and goes after a few such pieces.
  func webSeedsPieceFailed(_ piece: Int) {
    guard !webSeeds.running.isEmpty, let picker else { return }
    let contributors = picker.contributors(of: piece)
    let seeds = contributors.filter { webSeeds.running[$0] != nil }
    guard let only = seeds.first else { return }
    if contributors.count == 1 { return dropWebSeed(only, .wrongData) }
    guard !(storage is DiskStorage) else { return }
    for key in seeds {
      webSeeds.running[key]!.strikes += 1
      if webSeeds.running[key]!.strikes >= WebSeedRules.strikesForDrop { dropWebSeed(key, .wrongData) }
    }
  }

  // MARK: Ending

  /// A seed isn't used for this transfer anymore. That's kept, with the reason.
  func dropWebSeed(_ key: PeerKey, _ problem: WebSeedProblem) {
    guard let run = webSeeds.running[key] else { return }
    if problem == .wrongData, let started = picker?.piecesInProgress {
      // Nothing else it sent can be trusted either: the pieces it had a part in start again, so no one else is blamed.
      for piece in started where picker?.contributors(of: piece).contains(key) == true {
        if picker?.forget(piece) == true { parts.writers[piece] = nil }
      }
    }
    endWebSeed(key)
    if let id = webSeeds.keys.first(where: { $0.value == key })?.key { setWebSeedProblem(id, problem) }
    log(.warning, String(localized: "Web seed \(run.address.host) isn’t used anymore: \(problem.message)"))
  }

  func setWebSeedProblem(_ id: String, _ problem: WebSeedProblem) {
    guard let index = resume.webSeeds?.entries.firstIndex(where: { $0.id == id }), resume.webSeeds?.entries[index].problem != problem else { return }
    resume.webSeeds?.entries[index].problem = problem
    resumeDirty = true
    environment.stateChanged()
  }

  func endWebSeed(_ key: PeerKey) {
    cancelWebSeedConnections(key)
    webSeeds.running[key] = nil
  }

  func cancelWebSeedConnections(_ key: PeerKey) {
    guard let run = webSeeds.running[key] else { return }
    for task in run.connections.values { task.cancel() }
    webSeeds.running[key]?.connections = [:]
    picker?.release(peer: key)
  }

  /// Nothing to load for now, such as while the transfer checks its files: the connections end, and the seeds stay.
  func pauseWebSeeds() {
    for key in webSeeds.running.keys where !(webSeeds.running[key]?.connections.isEmpty ?? true) { cancelWebSeedConnections(key) }
  }

  /// The transfer stopped.
  func stopWebSeeds() {
    for key in Array(webSeeds.running.keys) { endWebSeed(key) }
    webSeeds.loaders?.close()
    webSeeds.loaders = nil
  }

  // MARK: How many connections

  /// One connection at first, and one more while that made it faster, up to a few. When one more didn't help, it goes back
  /// to one less and stays there for a minute. Not while the speed limits are what holds the transfer back.
  func tuneWebSeeds() {
    let now = ContinuousClock.now
    var total = webSeeds.running.values.reduce(0) { $0 + $1.target }
    var meter = downloadMeter
    let lowest = [torrentDownload, shareDownload, environment.globalDownload].compactMap(\.rate).min()
    let isLimited = lowest.map { meter.rate() >= 0.9 * Double($0) } ?? false
    for key in webSeeds.running.keys.sorted() {
      guard var run = webSeeds.running[key] else { continue }
      var seedMeter = run.meter
      let rate = seedMeter.rate()
      if run.grew {
        run.grew = false
        if rate < run.rateBefore * 1.1 {
          run.target = max(run.target - 1, 1)
          total -= 1
          run.holdUntil = now + .seconds(60)
        }
      } else if !run.hadNothing, !isLimited, run.retryAt == nil, run.connections.count >= run.target, rate > 0,
        run.target < WebSeedRules.connectionsPerSeed, total < WebSeedRules.connectionsPerTransfer, (run.holdUntil ?? now) <= now
      {
        run.rateBefore = rate
        run.target += 1
        run.grew = true
        total += 1
      }
      run.hadNothing = false
      webSeeds.running[key] = run
    }
  }

  /// Whether web seeds load something now, for sharing the global limits between transfers.
  var webSeedsWantDownload: Bool { webSeeds.running.values.contains { !$0.connections.isEmpty } }

  // MARK: What the person does

  func addWebSeed(_ text: String, kind: WebSeedAddress.Kind) throws {
    guard let address = WebSeedAddress(text, kind: kind) else { throw WebSeedError.notAnAddress }
    if isPrivate { throw WebSeedError.privateTorrent }
    var list = resume.webSeeds ?? WebSeedList()
    guard list.add(address, origin: .person) else { throw WebSeedError.tooMany }
    resume.webSeeds = list
    webSeedListChanged()
  }

  func removeWebSeed(_ url: String) {
    guard resume.webSeeds?.entries.contains(where: { $0.address.url == url }) == true else { return }
    resume.webSeeds?.entries.removeAll { $0.address.url == url }
    webSeedListChanged()
  }

  /// Turns one on or off. Turning it on lets one that had a problem try again.
  func setWebSeedEnabled(_ url: String, _ enabled: Bool) {
    guard let index = resume.webSeeds?.entries.firstIndex(where: { $0.address.url == url }) else { return }
    resume.webSeeds?.entries[index].isEnabled = enabled
    if enabled { resume.webSeeds?.entries[index].problem = nil }
    webSeedListChanged()
  }

  func setWebSeedsEnabled(_ enabled: Bool) {
    var list = resume.webSeeds ?? WebSeedList()
    list.isOff = !enabled
    resume.webSeeds = list
    webSeedListChanged()
  }

  func webSeedListChanged() {
    resumeDirty = true
    saveResume()
    if webSeedsMayRun { syncWebSeeds() } else { pauseWebSeeds() }
    environment.stateChanged()
  }

  // MARK: What the apps show

  var webSeedsAreOff: Bool { resume.webSeeds?.isOff ?? false }

  var webSeedStatuses: [WebSeedStatus] {
    guard let list = resume.webSeeds else { return [] }
    let now = ContinuousClock.now
    return list.entries.map { entry in
      let run = webSeeds.keys[entry.id].flatMap { webSeeds.running[$0] }
      var meter = run?.meter ?? SpeedMeter()
      let rate = meter.rate()
      var status = WebSeedStatus(
        url: entry.address.url, kind: entry.address.kind, origin: entry.origin, isEnabled: entry.isEnabled, state: .idle, downloadRate: rate,
        downloaded: run?.downloaded ?? 0, connections: run?.connections.count ?? 0, message: nil, retryDate: nil)
      if !entry.isEnabled || list.isOff {
        status.state = .off
      } else if let problem = entry.problem {
        status.state = .failed
        status.message = problem.message
      } else if isPrivate, entry.origin == .person {
        status.state = .failed
        status.message = WebSeedError.privateTorrent.localizedDescription
      } else if let run, let retryAt = run.retryAt, retryAt > now {
        status.state = .waiting
        status.message = run.notice
        status.retryDate = Date().addingTimeInterval(Self.seconds(retryAt - now))
      } else if let run, !run.connections.isEmpty {
        status.state = rate > 0 || run.downloaded > 0 ? .downloading : .connecting
      }
      return status
    }
  }
}
