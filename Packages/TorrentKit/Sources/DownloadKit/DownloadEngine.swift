import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Ordinary web downloads: their list, their queue and what they share.
///
/// Each download finds out what its file is, loads it over several connections, from several places at once where that's
/// faster, and goes on after pauses, crashes, network changes and expired links. It checks the file against every checksum
/// there is, gives it a safe name that replaces nothing, and on a Mac marks it as downloaded from the internet. Files can go
/// to a folder on this device, or straight to a stream destination such as cloud storage without touching the disk.
///
/// The app hands over what DownloadKit doesn't know itself: its network route, the engine's memory budget and speed limits,
/// where sign-ins are kept, its destinations that aren't this device, servers that aren't web servers, and a way to get a
/// new link when one expired. Call `restore()` when the app starts, `networkChanged(isAvailable:)` when the network changes,
/// and `shutdown()` before it quits.
public actor DownloadEngine {
  /// How long things take. Tests make them short.
  public struct Timing: Sendable {
    /// How often a running download looks around: measures, adds or removes connections, notices stalls, saves.
    public var tick: Duration = .seconds(1)
    /// How long a connection may receive nothing before it's started again.
    public var stall: Duration = .seconds(20)
    /// The first and the longest wait before a place is asked again after a problem. The waits grow in between.
    public var firstRetry: Duration = .seconds(1)
    public var longestRetry: Duration = .seconds(60)
    /// The longest a busy server is waited for when it asks to come back later. One that asks for longer is left.
    public var longestServerWait: Duration = .seconds(600)
    /// How often to try again while the network is missing, besides when `networkChanged` says it's back.
    public var offlineWait: Duration = .seconds(15)
    /// How long to measure after the number of connections changed.
    public var settle: Duration = .seconds(3)
    /// How often progress is saved while bytes arrive.
    public var save: Duration = .seconds(3)

    public init() {}
  }

  public struct Configuration: Sendable {
    /// Where the engine keeps its list and what each download needs to go on, such as a folder in Application Support.
    public var folder: URL
    public var network: any DownloadNetwork = RoutedDownloadNetwork()
    /// The app's memory budget. Without one, downloads have 64 MB of their own.
    public var memory: (any DownloadMemory)?
    /// The limits for everything, which every download's bytes count against too.
    public var bandwidth: (any DownloadBandwidth)?
    public var signIns: (any DownloadSignIns)?
    public var streams: (any DownloadStreams)?
    /// Servers that aren't web servers, by the start of their addresses, such as "sftp" and "ftp".
    public var sources: [String: any DownloadSource] = [:]
    public var renewLink: DownloadLinkRenewal?
    /// The most connections one server gets, as the standard. A download can ask for fewer, and a server that objects gets one.
    public var connectionsPerServer = 8
    public var connectionsPerDownload = 16
    /// For all downloads together.
    public var connectionsInAll = 48
    /// How many run at once. The others wait in the queue.
    public var activeDownloads = 3
    public var userAgent = "Swirl/1.0"
    public var timing = Timing()

    public init(folder: URL) { self.folder = folder }
  }

  // Internal for the engine's extensions in other files, such as HandOff.swift.
  var configuration: Configuration
  private let journal: Journal
  private let servers: ServerNotes
  private let memory: any DownloadMemory
  var downloads: [DownloadID: FileDownload] = [:]
  private var order: [DownloadID] = []
  private var statuses: [DownloadID: DownloadStatus] = [:]
  private var revisions: [DownloadID: UInt64] = [:]
  var active: Set<DownloadID> = []
  private var subscribers: [UUID: AsyncStream<DownloadEvent>.Continuation] = [:]
  private var isRestored = false
  private var isShutDown = false

  public init(configuration: Configuration) {
    self.configuration = configuration
    journal = Journal(folder: configuration.folder)
    servers = ServerNotes(total: configuration.connectionsInAll)
    memory = configuration.memory ?? DownloadMemoryLimit()
  }

  // MARK: The list

  /// Every download, in the order of the queue.
  public var all: [DownloadStatus] { order.compactMap { statuses[$0] } }

  public func status(of id: DownloadID) -> DownloadStatus? { statuses[id] }

  /// What changes, from now on. It begins with every download as it is.
  public func updates() -> AsyncStream<DownloadEvent> {
    let (stream, continuation) = AsyncStream<DownloadEvent>.makeStream(bufferingPolicy: .bufferingNewest(1_000))
    let key = UUID()
    subscribers[key] = continuation
    continuation.onTermination = { [weak self] _ in
      guard let self else { return }
      Task { await self.unsubscribe(key) }
    }
    for id in order {
      if let status = statuses[id] { continuation.yield(.changed(status)) }
    }
    return stream
  }

  private func unsubscribe(_ key: UUID) { subscribers[key] = nil }

  private func emit(_ event: DownloadEvent) {
    for continuation in subscribers.values { continuation.yield(event) }
  }

  /// Opens the list that was saved, once. Downloads that were running when the app ended, also by a crash or by the system,
  /// go on. One that can't be read is left where it is, untouched.
  public func restore() async {
    guard !isRestored else { return }
    isRestored = true
    let journal = journal
    let saved = await offActorQuietly { journal.load() } ?? []
    for var download in saved where downloads[download.request.id] == nil {
      if download.state.isRunning { download.state = .queued }
      let item = FileDownload(saved: download, context: context())
      downloads[download.request.id] = item
      order.append(download.request.id)
      statuses[download.request.id] = await item.status
    }
    await renumber()
    for id in order {
      if let status = statuses[id] { emit(.changed(status)) }
    }
    await schedule()
  }

  /// Adds a download. It starts when it's its turn, or waits paused with `start` false.
  @discardableResult
  public func add(_ request: DownloadRequest, start: Bool = true) async throws -> DownloadStatus {
    await restore()
    if let existing = statuses[request.id] { return existing }
    guard let url = request.url else { throw DownloadError.notWebAddress }
    let scheme = url.scheme?.lowercased() ?? ""
    guard scheme == "http" || scheme == "https" || configuration.sources[scheme] != nil else {
      throw scheme.isEmpty ? DownloadError.notWebAddress : DownloadError.unsupported(scheme: scheme)
    }
    if case .stream = request.destination, configuration.streams == nil {
      throw DownloadError.destination(reason: String(localized: "This destination isn’t available on this device."))
    }
    var request = request
    request.mirrors = Array(request.mirrors.prefix(DownloadLimits.mirrors))
    if let size = request.size, size < 0 || size > DownloadLimits.largestFile { request.size = nil }
    var saved = SavedDownload(request: request, position: order.count)
    saved.size = request.size
    if !start { saved.state = .paused }
    let download = FileDownload(saved: saved, context: context())
    downloads[request.id] = download
    order.append(request.id)
    await download.saveNow()
    let status = await download.status
    statuses[request.id] = status
    emit(.changed(status))
    await schedule()
    return statuses[request.id] ?? status
  }

  public func pause(_ id: DownloadID) async {
    guard let download = downloads[id] else { return }
    active.remove(id)
    await download.stop(becoming: .paused)
    await schedule()
  }

  /// Lets a paused or failed download go on where it can, when it's its turn.
  public func resume(_ id: DownloadID) async {
    guard let download = downloads[id] else { return }
    await download.queue()
    await schedule()
  }

  /// Throws away what a download has, and begins it again.
  public func startOver(_ id: DownloadID) async {
    guard let download = downloads[id] else { return }
    active.remove(id)
    await download.startOver()
    await schedule()
  }

  /// Removes a download. With `deletingFile`, its file goes too, finished or not. An unfinished file always goes.
  public func remove(_ id: DownloadID, deletingFile: Bool = false) async {
    guard let download = downloads.removeValue(forKey: id) else { return }
    order.removeAll { $0 == id }
    statuses[id] = nil
    revisions[id] = nil
    active.remove(id)
    await download.remove(deletingFile: deletingFile)
    emit(.removed(id))
    await renumber()
    await schedule()
  }

  /// Moves a download to another place in the queue.
  public func move(_ id: DownloadID, to position: Int) async {
    guard let from = order.firstIndex(of: id) else { return }
    order.remove(at: from)
    order.insert(id, at: min(max(position, 0), order.count))
    await renumber()
    await schedule()
  }

  /// A speed limit of its own for one download, besides the one for everything. Nil for none.
  public func setSpeedLimit(_ bytesPerSecond: Int?, for id: DownloadID) async {
    await downloads[id]?.setSpeedLimit(bytesPerSecond.flatMap { $0 > 0 ? $0 : nil })
  }

  /// A checksum the person entered. A finished file is checked against it right away.
  public func addDigest(_ digest: DownloadDigest, to id: DownloadID) async {
    await downloads[id]?.addDigest(digest)
  }

  public func setActiveDownloads(_ count: Int) async {
    configuration.activeDownloads = max(count, 1)
    await schedule()
  }

  /// The network changed, or came back: connections start again at once, instead of waiting for theirs to time out.
  public func networkChanged(isAvailable: Bool) async {
    for id in active { await downloads[id]?.networkChanged(isAvailable: isAvailable) }
  }

  /// Stops everything for the app to quit. What runs saves how far it got, and goes on after the next `restore()`.
  public func shutdown() async {
    // Nothing that waits starts while the others stop.
    isShutDown = true
    for id in active { await downloads[id]?.stop(becoming: nil) }
    active = []
  }

  // MARK: Running

  private func context() -> DownloadContext {
    DownloadContext(
      client: WebClient(network: configuration.network, userAgent: configuration.userAgent, timeout: 30), memory: memory,
      bandwidth: configuration.bandwidth, signIns: configuration.signIns, streams: configuration.streams, sources: configuration.sources,
      renewLink: configuration.renewLink, journal: journal, timing: configuration.timing, connectionsPerServer: max(configuration.connectionsPerServer, 1),
      connectionsPerDownload: max(configuration.connectionsPerDownload, 1), servers: servers,
      report: { [weak self] status, revision in
        guard let self else { return }
        Task { await self.received(status, revision: revision) }
      },
      ended: { [weak self] id in
        guard let self else { return }
        Task { await self.ended(id) }
      })
  }

  private func received(_ status: DownloadStatus, revision: UInt64) {
    guard downloads[status.id] != nil, revision > (revisions[status.id] ?? 0) else { return }
    revisions[status.id] = revision
    var status = status
    status.queuePosition = order.firstIndex(of: status.id) ?? status.queuePosition
    statuses[status.id] = status
    emit(.changed(status))
  }

  private func ended(_ id: DownloadID) async {
    // It may have started again meanwhile.
    if await downloads[id]?.isRunning != true { active.remove(id) }
    await schedule()
  }

  /// Starts what's next in the queue, as many as may run at once.
  func schedule() async {
    guard !isShutDown else { return }
    for id in order {
      guard active.count < configuration.activeDownloads else { return }
      guard !active.contains(id), let download = downloads[id], await download.isQueued else { continue }
      // Another turn may have started it, or filled the queue, while this one waited.
      guard !active.contains(id), active.count < configuration.activeDownloads else { continue }
      active.insert(id)
      await download.start()
    }
  }

  private func renumber() async {
    for (position, id) in order.enumerated() { await downloads[id]?.setPosition(position) }
  }
}

extension FileDownload {
  var isQueued: Bool { runner == nil && saved.state == .queued }

  /// Waits for its turn again, after a pause or a failure.
  func queue() async {
    guard runner == nil, saved.state != .done, saved.state != .queued else { return }
    saved.state = .queued
    saved.error = nil
    await saveNow()
    publish(force: true)
  }

  /// A checksum the person entered.
  func addDigest(_ digest: DownloadDigest) async {
    var digest = digest
    digest.origin = .byHand
    guard !saved.request.digests.contains(digest) else { return }
    saved.request.digests.append(digest)
    if runner != nil { canMix = hasStrongCheck }
    guard saved.state == .done, case .folder = request.destination, let file = saved.file else {
      await saveNow()
      publish(force: true)
      return
    }
    // A finished file is checked again right away.
    saved.state = .checking
    checked = 0
    publish(force: true)
    let algorithm = digest.algorithm
    let value = try? await offActorAsync { [self] in
      guard let handle = try? FileHandle(forReadingFrom: file) else { throw DownloadError.file(reason: String(localized: "Part of the file is missing.")) }
      defer { try? handle.close() }
      let size = (try? handle.seekToEnd()) ?? 0
      try handle.seek(toOffset: 0)
      var hasher = DigestHasher(algorithm)
      var offset: UInt64 = 0
      var reported = ContinuousClock.now
      while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
        try Task.checkCancellation()
        hasher.update(chunk)
        offset += UInt64(chunk.count)
        if size > 0, ContinuousClock.now - reported > .milliseconds(250) {
          reported = ContinuousClock.now
          await self.setChecked(Double(offset) / Double(size))
        }
      }
      return hasher.finalize()
    }
    checked = nil
    if value == digest.value {
      saved.state = .done
      saved.check = DownloadCheck(.matched, algorithm: algorithm, origin: .byHand)
      saved.error = nil
    } else {
      saved.state = .failed
      saved.error = value == nil ? .file(reason: String(localized: "Part of the file is missing.")) : .checksum(algorithm)
    }
    await saveNow()
    publish(force: true)
  }
}
