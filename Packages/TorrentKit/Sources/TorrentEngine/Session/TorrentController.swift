import Foundation
import OSLog
import Synchronization

/// What a torrent needs from its session.
struct TorrentEnvironment: Sendable {
  var peerID: Data
  var globalDownload: RateLimiter
  var globalUpload: RateLimiter
  var connections: ConnectionBudget
  /// The session's listener, sockets and DHT as they are now, also after the port or a setting changed.
  var network: SessionNetwork
  /// The port others reach this device on for TCP or UDP over each kind of address: over IPv4 the router's while it forwards
  /// one, otherwise and over IPv6 the one Swirl listens on.
  var announcedPort: @Sendable (NetworkRequest.Transport, AddressFamily) -> UInt16
  var isNetworkAvailable: @Sendable () -> Bool
  var configuration: @Sendable () -> SessionConfiguration
  var emit: @Sendable (SessionEvent) -> Void
  var stateChanged: @Sendable () -> Void
  var persist: @Sendable (TorrentID, Data?, Data?, ResumeState) async throws -> Void
  /// Finds the place a torrent's files go to, if they aren't saved on this Mac.
  var destination: @Sendable (String) -> TorrentDestinationResult
  /// Which torrent uses which place on disk.
  var places = Places()
  /// The memory that everything on its way is counted in, which every transfer has an account in.
  var memory = MemoryBudget(limit: MemoryClass.automatic.ceiling)
  /// The cache for uploads and how fast checks may go, which the session's transfers share: see ReadCache.swift.
  var reading = DiskReading(memory: MemoryBudget(limit: 32 << 20))
  /// What every transfer's announcing shares, such as when it may start: see Trackers/TrackerScheduler.swift.
  var trackerScheduler = TrackerScheduler.standalone
  /// Files of the session's other transfers that a transfer could use instead of downloading them (BEP 38): see
  /// TorrentSession+SharedFiles.swift.
  var sharedFiles: @Sendable (SharedFileQuery) async -> [SharedFileSource] = { _ in [] }
  /// The limit for what all transfers send to the cloud together.
  var cloudUpload = RateLimiter()
  /// What was read from each account in the cloud this month, for seeding from there.
  var cloudReads = CloudReadLedger()
}

/// Keeps two torrents with the same name out of each other's files.
final class Places: Sendable {
  let owners = Mutex<[String: TorrentID]>([:])

  /// False if another torrent has it.
  func claim(_ url: URL, for id: TorrentID) -> Bool {
    // Most disks don't tell capital letters from small ones.
    let key = url.standardizedFileURL.path.lowercased()
    return owners.withLock { owners in
      if let owner = owners[key], owner != id { return false }
      owners = owners.filter { $0.value != id }
      owners[key] = id
      return true
    }
  }

  func release(_ id: TorrentID) { owners.withLock { owners in owners = owners.filter { $0.value != id } } }
}

/// Whether a torrent's destination can be used.
public enum TorrentDestinationResult: Sendable {
  case ready(any TorrentDestination, isTemporary: @Sendable (any Error) -> Bool)
  case unavailable(message: String)
}

/// Drives one torrent: peers, piece selection, verification, uploads and announces.
///
/// Every piece of mutable state lives on this actor. Network reads and disk I/O happen off
/// the actor and hop back in with results, so one slow peer or disk never blocks the others.
actor TorrentController {
  let id: TorrentID
  let infoHashes: InfoHashes
  var info: TorrentInfo?
  var metainfoData: Data?
  var trackersFromMetainfo: Metainfo?
  var resume: ResumeState
  let environment: TorrentEnvironment
  let logger: Logger

  var storage: (any TorrentStorage)?
  /// The same as `storage` for a torrent whose files go straight to a destination.
  var stream: StreamingStorage?
  var streamRetry: Task<Void, Never>?
  var streamFailures = 0
  var streamNotice: String?
  /// Counts the pieces handed to `stream`, to notice when an answer from it is out of date.
  var acceptedPieces = 0
  var picker: PiecePicker?
  var filePriorities: [FilePriority] = []
  var priorityMask: Bitfield?
  var wantedPieceBytes: Int64 = 0
  var haveWantedBytes: Int64 = 0
  var wantedFileBytes: Int64 = 0

  var peers: [PeerKey: PeerSession] = [:]
  var candidates: [PeerAddress: Candidate] = [:]
  var connecting: Set<PeerAddress> = []
  var banned: Set<String> = []
  /// What peers did lately, for the rules for clients that only take: see TorrentController+Bans.swift.
  var conduct: [PeerKey: PeerConduct] = [:]
  var nextKey: PeerKey = 1
  let trackers: TrackerAnnouncer
  var isAnnouncing = false
  var swarm: (seeders: Int?, leechers: Int?) = (nil, nil)
  /// The DHT's estimate of the swarm, and whether the torrent's own nodes went to the DHT: TorrentController+DHT.swift.
  var dhtUse = TransferDHT()
  /// Whether trackers know that everything is here, and trackers that wait for a link's metadata: TorrentController+Trackers.swift.
  var trackerUse = TransferTrackers()

  var isRunning = false
  var tickTask: Task<Void, Never>?
  var checkProgress: Double?
  var checkTask: Task<Void, Never>?
  /// Whether it's clear that what's on disk under this torrent's name is its own. Until then nothing is written or deleted.
  var hasPlace: Bool { resume.needsPlace != true }
  /// Whether it's still being looked if the files from earlier are there.
  var isLooking = false
  var errorMessage: String?
  var downloadMeter = SpeedMeter()
  var uploadMeter = SpeedMeter()
  let torrentDownload = RateLimiter()
  let torrentUpload = RateLimiter()
  /// This transfer's share of a global limit, set by the session from its priority.
  let shareDownload = RateLimiter()
  let shareUpload = RateLimiter()
  var downloadShare: Int?
  var uploadShare: Int?
  var metadata: MetadataAssembler?
  /// Hashes that are still needed before some pieces can be checked, and so asked for.
  var layerRequests: PieceLayerRequests?
  var layerAnswers = PieceLayerAnswers()
  /// The hashes of single blocks of pieces that pass on to the cloud block by block. Its storage asks it about blocks.
  let blockProofs = BlockProofs()
  var pieceLayers: [Data: Data] = [:]
  var events: [ActivityEvent] = []
  var speedHistory: [SpeedSample] = []
  var wastedBytes: Int64 = 0
  var hashFailures = 0
  var tickCount = 0
  var lastDHT: ContinuousClock.Instant?
  var resumeDirty = false
  /// The pieces that are certainly on the disk, and not only on their way there.
  var safeHave: Data?
  /// How often storing data had failed when that was last dealt with.
  var knownSyncFailures = 0
  var selectedFiles: Set<Int>?
  var memoryState = ControllerMemory()
  /// What the queue told it about waiting: see TorrentController+Queue.swift.
  var queueState = ControllerQueue()
  /// Reserving space, writes that failed, and waiting for room on its drive: see TorrentController+Disk.swift.
  var diskState = ControllerDisk()
  /// Checks of its files, their pauses and regular checks: see TorrentController+Checking.swift.
  var checking = ControllerChecking()
  /// Pacing the download to the upload, retrying its destination, and copies to other places: see TorrentController+Cloud.swift.
  var cloud = ControllerCloud()
  /// Withdrawn pieces, who sent which block, files shared with other transfers and links to part of it: see
  /// TorrentController+Fast.swift.
  var parts = ProtocolParts()
  /// Web seeds while it runs: see TorrentController+WebSeeds.swift.
  var webSeeds = ControllerWebSeeds()
  /// Who gets uploads, super seeding, partial seeds and BEP 40's priorities: see TorrentController+Seeding.swift.
  var seeding = ControllerSeeding()
  /// What a transfer to the cloud offers peers, seeding and playing from there, and checking what's there: see
  /// TorrentController+CloudSeeding.swift.
  var cloudSeed = ControllerCloudSeed()
  /// Who could introduce it to whom, its rendezvous and how often peers may ask: see TorrentController+Holepunch.swift.
  var holepunch = ControllerHolepunch()

  /// How many addresses to try at once. Most of those a swarm hands out no longer answer, so a low
  /// number would spend minutes waiting for them.
  static let maxConnecting = 40

  struct Candidate {
    var source: PeerSource
    var failures = 0
    var retryAfter = ContinuousClock.now
  }

  struct MetadataAssembler {
    let size: Int
    var pieces: [Data?]
    init(size: Int) {
      self.size = size
      pieces = Array(repeating: nil, count: (size + MetadataMessage.pieceSize - 1) / MetadataMessage.pieceSize)
    }
    var isComplete: Bool { pieces.allSatisfy { $0 != nil } }
  }

  // MARK: Lifecycle

  init(
    infoHashes: InfoHashes, metainfo: Metainfo?, rawInfo: TorrentInfo?, resume: ResumeState, magnet: MagnetLink?,
    environment: TorrentEnvironment
  ) {
    id = infoHashes.id
    self.infoHashes = infoHashes
    self.resume = resume
    safeHave = resume.have
    self.environment = environment
    logger = Logger(subsystem: "Swirl", category: "Torrent")
    var tiers = resume.trackers
    if tiers.isEmpty {
      tiers = metainfo?.trackerTiers ?? magnet.map { $0.trackers.map { [$0] } } ?? []
      self.resume.trackers = tiers
    }
    // Web seeds of the torrent and its link, once: from then on the list is what the person chose (+WebSeeds.swift).
    if resume.webSeeds == nil { self.resume.webSeeds = WebSeedList(metainfo: metainfo, magnet: magnet) }
    trackers = TrackerAnnouncer(
      tiers: tiers, network: environment.network, scheduler: environment.trackerScheduler, internetOnly: Set(resume.internetOnlyTrackers ?? []))
    trackersFromMetainfo = metainfo
    metainfoData = metainfo?.encoded()
    selectedFiles = magnet?.selectedFiles
    for peer in magnet?.peers ?? [] {
      let parts = peer.split(separator: ":")
      if parts.count >= 2, let port = UInt16(parts.last!) {
        candidates[PeerAddress(host: parts.dropLast().joined(separator: ":"), port: port)] = Candidate(source: .manual)
      }
    }
    for address in resume.peers { candidates[address] = Candidate(source: .resume) }
    if let limit = resume.downloadLimit { torrentDownload.setRate(limit) }
    if let limit = resume.uploadLimit { torrentUpload.setRate(limit) }
    if let info = metainfo?.info ?? rawInfo {
      // Actor isolation: configure synchronously during init.
      let (storage, picker, priorities) = Self.prepare(info: info, resume: resume, selected: magnet?.selectedFiles)
      self.info = info
      self.storage = storage
      self.picker = picker
      filePriorities = priorities
      if metainfoData == nil { metainfoData = Metainfo(info: info, trackerTiers: tiers).encoded() }
      pieceLayers = metainfo?.pieceLayers ?? [:]
      layerRequests = PieceLayerRequests(info)
      self.picker = Self.holdingBack(picker, info)
    }
    events = [ActivityEvent(date: Date(), kind: .info, message: String(localized: "Added"))]
  }

  /// Derives piece priorities and byte counts the first time they are needed.
  func ensurePrepared() {
    guard info != nil, priorityMask == nil else { return }
    applyPiecePriorities()
    recomputeWanted()
  }

  static func prepare(
    info: TorrentInfo, resume: ResumeState, selected: Set<Int>?
  ) -> ((any TorrentStorage)?, PiecePicker, [FilePriority]) {
    // A destination is only opened when the torrent starts.
    let storage = resume.destination == nil
      ? DiskStorage(
        info: info, saveDirectory: URL(filePath: resume.savePath), folder: folder(info, resume), renames: renames(info, resume), ending: resume.partEnding)
      : nil
    var have: Bitfield?
    if let data = resume.have, resume.pieceCount == info.pieceCount {
      have = Bitfield(bytes: data, count: info.pieceCount)
    }
    var picker = PiecePicker(
      pieceCount: info.pieceCount, pieceLength: info.pieceLength,
      lastPieceLength: info.pieceCount > 0 ? info.pieceSize(info.pieceCount - 1) : 0, have: have)
    picker.mode = resume.sequential ? .sequential : .rarestFirst
    var priorities = Array(repeating: FilePriority.normal, count: info.files.count)
    if let saved = resume.filePriorities, saved.count == info.files.count {
      priorities = saved.map { FilePriority(rawValue: $0) ?? .normal }
    } else if let selected, info.files.contains(where: { !$0.isPadding && selected.contains($0.index) }) {
      // BEP 53 counts files as the torrent lists them, padding included, as libtorrent does. A link that names none of
      // them selects nothing, and everything is downloaded.
      for file in info.files where !file.isPadding && !selected.contains(file.index) { priorities[file.index] = .skip }
    }
    for i in info.files.indices where info.files[i].isPadding { priorities[i] = .skip }
    return (storage, picker, priorities)
  }

  static func folder(_ info: TorrentInfo, _ resume: ResumeState) -> String? { resume.folder ?? (info.isMultiFile ? forgottenName(info, resume) : nil) }

  static func renames(_ info: TorrentInfo, _ resume: ResumeState) -> [Int: [String]] {
    guard !info.isMultiFile, resume.renames.isEmpty, let name = forgottenName(info, resume) else { return resume.renames }
    return [0: [name]]
  }

  /// Renaming used to be forgotten when the app was closed. The files still have the new name.
  static func forgottenName(_ info: TorrentInfo, _ resume: ResumeState) -> String? {
    guard resume.name != info.name, let renamed = PathSanitizer.component(resume.name) else { return nil }
    let exists = { (name: String) in FileManager.default.fileExists(atPath: URL(filePath: resume.savePath).appending(path: name).path) }
    return exists(renamed) && !exists(info.name) ? renamed : nil
  }

  // MARK: Place on disk

  /// Notes the place of a torrent that was already there when the app was opened.
  func keepPlace() async {
    guard let storage = storage as? DiskStorage else { return }
    if !hasPlace { return await findPlace() }
    _ = environment.places.claim(await storage.placeURL, for: id)
  }

  /// Something with the same name may already be in the download folder. If it's an earlier download of this torrent, it's
  /// used, and otherwise it's left alone and this one gets another name.
  /// - Parameter isTrusted: The person said that it's the same.
  func findPlace(isTrusted: Bool = false) async {
    guard !hasPlace, let storage = storage as? DiskStorage else { return }
    let isFree = environment.places.claim(await storage.placeURL, for: id)
    if isFree, !isTrusted, await storage.hasContent { return recheck() }
    if !isFree { await moveAside(storage) }
    settled()
  }

  func placeDecided() async -> Bool {
    guard !hasPlace, let check = checkTask else { return true }
    await check.value
    return !check.isCancelled
  }

  func moveAside(_ storage: DiskStorage) async {
    let places = environment.places, id = self.id
    await storage.useAnotherName { (url: URL) in places.claim(url, for: id) }
    resume.folder = await storage.folder
    resume.renames = await storage.renames
    resume.name = await storage.placeURL.lastPathComponent
    log(.info, String(localized: "Something else has the same name, so this is saved as “\(resume.name)”"))
    saveResume()
  }

  func settled() {
    guard !hasPlace else { return begin() }
    resume.needsPlace = nil
    // The library knows whose place it is before anything is made there. After a crash in between, its own empty files would
    // look like something else with the same name, and it would be saved beside them.
    let noted = saveResume()
    Task {
      await noted.value
      self.begin()
    }
  }

  /// Its place is its own: files are made, and pieces asked for.
  private func begin() {
    if isRunning { createEmptyFiles() }
    for peer in peers.values { fillRequests(peer) }
    environment.stateChanged()
  }

  func createEmptyFiles() {
    guard let storage, hasPlace else { return }
    let wanted = Set(filePriorities.indices.filter { filePriorities[$0] != .skip })
    Task { await storage.materializeEmptyFiles(wanted: wanted) }
    prepareDisk(wanted)
    // Files that other transfers have already aren't downloaded again (BEP 38).
    lookForSharedFiles()
  }

  /// Leaves out pieces whose hashes aren't known, also ones that were taken for good without a check.
  static func holdingBack(_ picker: PiecePicker, _ info: TorrentInfo) -> PiecePicker {
    var picker = picker, uncheckable = Bitfield(count: info.pieceCount)
    for file in info.filesWithoutLayers {
      for piece in file.firstPiece..<file.firstPiece + file.pieceCount where info.pieceChecksV2[piece] == nil {
        uncheckable[piece] = true
        if picker.have[piece] { picker.setHave(piece, false) }
      }
    }
    picker.uncheckable = uncheckable.isEmpty ? nil : uncheckable
    return picker
  }

  // MARK: Hashes

  func requestHashes() {
    requestBlockHashes()
    guard layerRequests != nil else { return }
    for peer in peers.values where peer.handshake.supportsV2 {
      for request in layerRequests!.next(for: peer.key, except: peer.refusedHashes) { peer.send(.hashRequest(request)) }
    }
  }

  func receiveHashes(_ request: HashRequest, _ data: Data, peer: PeerSession) async {
    if receiveBlockHashes(request, data, peer: peer) { return }
    guard var requests = layerRequests, info != nil else { return }
    let answer = requests.receive(request, data)
    layerRequests = requests
    switch answer {
    case .ignored: return
    case .wrong: return blame(peer)
    case .hashes(let hashes, let part):
      var found: [Int] = []
      for file in info!.filesWithoutLayers where file.root == part.root {
        info!.setPieceHashes(hashes, from: file.firstPiece + part.index)
        found += file.firstPiece + part.index..<file.firstPiece + part.index + hashes.count
      }
      for piece in found { picker?.uncheckable?[piece] = false }
      if requests.missing.isEmpty { layerRequests = nil }
      let complete = requests.complete
      if complete.count > pieceLayers.count {
        pieceLayers.merge(complete) { $1 }
        var metainfo = Metainfo(info: info!, trackerTiers: resume.trackers)
        metainfo.pieceLayers = pieceLayers
        metainfoData = metainfo.encoded()
        saveResume(includeMetainfo: true)
      }
      await confirm(found.filter { picker?.have[$0] == false })
      // Not once the transfer has stopped: its next start makes a new stream.
      if isRunning, let stream { await stream.begin(wanted: wantedFiles) }
      for peer in peers.values { fillRequests(peer) }
      requestHashes()
    }
  }

  /// Checks pieces that may be there from a time when nothing was known about them.
  func confirm(_ pieces: [Int]) async {
    guard let info, let storage = storage as? DiskStorage, hasPlace, !pieces.isEmpty else { return }
    for piece in pieces where await storage.verify(piece: piece, info: info) { picker?.setHave(piece, true) }
    recomputeWanted()
    resumeDirty = true
    if picker?.isFinished == true, isRunning { finished() }
  }

  /// Counts something wrong that a peer sent, and has enough of it after a few times.
  func blame(_ peer: PeerSession) {
    peer.hashFailures += 1
    guard peer.hashFailures >= 3 else { return }
    banned.insert(peer.address.host)
    banLastingly(peer, for: .corruptData)
    log(.warning, String(localized: "Banned \(peer.address.host) for sending corrupt data"))
    disconnect(peer.key, reason: "banned")
  }

  // MARK: Running

  /// Starts transfers. Called by the session's queue manager.
  func start() {
    guard !isRunning, errorMessage == nil else { return }
    // Once everything has arrived at a destination, there's only something to share with seeding from the cloud, and
    // not while what's there is being checked.
    guard resume.destination == nil || (cloudSeed.checkTask == nil && (!isFinished || seedsFromCloud)) else { return }
    // Without the memory it needs, it waits in the queue.
    guard openMemory() else { return }
    isRunning = true
    applyPiecePriorities()
    recomputeWanted()
    log(.info, String(localized: "Started"))
    beginStream()
    let interrupted = resume.cleanlyStopped == false
    resume.cleanlyStopped = false
    if hasPlace, let storage = storage as? DiskStorage, let have = picker?.have, !have.isEmpty {
      isLooking = true
      Task { lookedForFiles(await storage.presence(of: have), interrupted) }
    } else {
      carryOn(interrupted)
    }
    tickTask = Task { [weak self] in
      await self?.announce(event: .started)
      while !Task.isCancelled {
        await self?.tick()
        try? await Task.sleep(for: .seconds(1))
      }
    }
    environment.stateChanged()
  }

  func carryOn(_ interrupted: Bool) {
    if interrupted, info != nil, picker?.isFinished == false, resume.destination == nil {
      recoverInterruptedProgress()
    } else {
      saveResume()
    }
    createEmptyFiles()
  }

  /// Files can be moved, deleted or on a disk that isn't connected. What's saved about them would then be wrong, and writing
  /// the rest would leave files with holes that count as complete.
  func lookedForFiles(_ presence: DiskStorage.Presence, _ interrupted: Bool) {
    isLooking = false
    guard isRunning else { return }
    switch presence {
    case .complete: carryOn(interrupted)
    case .incomplete where picker?.isFinished == false:
      // The person wants to have it, so what's missing is downloaded again.
      recheck()
    // It was complete once. Nobody asked for it again.
    case .incomplete, .noFolder: return fail(StorageError.missingData.localizedDescription)
    }
    for peer in peers.values { fillRequests(peer) }
  }

  /// Stops transfers, disconnecting every peer.
  /// Work that `stop` leaves running, for callers that need to know when it's done.
  struct Stopping: Sendable {
    var save: Task<Void, Never>
    /// Telling trackers. It can take as long as the slowest one.
    var announce: Task<Void, Never>?
  }

  @discardableResult
  func stop(announce: Bool = true) -> Stopping? {
    guard isRunning else { return nil }
    isRunning = false
    // Everything it had counted goes back at once, also what its sink and its peers still keep.
    closeMemory()
    blockProofs.reset()
    stopWebSeeds()
    stopCopies()
    endCloudSeeding()
    streamRetry?.cancel()
    streamRetry = nil
    streamNotice = nil
    tickTask?.cancel()
    tickTask = nil
    // A copy of another transfer's file that's under way stops, and what it made goes (BEP 38).
    parts.shared.task?.cancel()
    for key in Array(peers.keys) { disconnect(key, reason: nil) }
    connecting.removeAll()
    let announcement = announce ? stoppedAnnouncement() : nil
    log(.info, String(localized: "Stopped"))
    resume.cleanlyStopped = true
    let save = saveResume(thenClose: true)
    environment.stateChanged()
    return Stopping(save: save, announce: announcement)
  }

  func setUserState(_ state: ResumeState.UserState, force: Bool? = nil) {
    resume.userState = state
    if let force { resume.forceStart = force }
    if state != .active { resume.forceStart = false }
    if state == .active, errorMessage != nil { errorMessage = nil }
    resumeDirty = true
    saveResume()
    environment.stateChanged()
  }

  func setQueuePosition(_ position: Int) {
    guard resume.queuePosition != position else { return }
    resume.queuePosition = position
    resumeDirty = true
  }

  var userState: ResumeState.UserState { resume.userState }
  var isForceStarted: Bool { resume.forceStart }
  var isFinished: Bool {
    ensurePrepared()
    guard info != nil, picker?.isFinished == true else { return false }
    return resume.destination == nil || wantedFiles.isSubset(of: resume.stream?.finished ?? [])
  }

  var wantedFiles: Set<Int> {
    guard let info else { return [] }
    return Set(info.files.indices.filter { !info.files[$0].isPadding && filePriorities[$0] != .skip })
  }

  // MARK: Destinations

  /// Starts sending to the torrent's destination, once it's known what there is to send.
  func beginStream() {
    guard resume.destination != nil, isRunning, let info else { return }
    // Files that may be there already are checked before anything is sent.
    if resume.cloudSeed?.looksFirst == true { return lookInCloudFirst() }
    guard memoryAllowsStream() else { return }
    // Several places at once go as a group.
    switch resolveDestinations() {
    case .unavailable(let message): fail(message)
    case .ready(let target, let isTemporary):
      picker?.allowedPieces = []
      Task { await openStream(info, target, isTemporary) }
    }
  }

  /// The destination was removed, or can be reached in another way now.
  func destinationChanged() {
    // Copies of what's saved here that wait for their place try again at once.
    restartCopies()
    guard isRunning, resume.destination != nil else { return }
    if info == nil, let destination = resume.destination, case .unavailable(let message) = environment.destination(destination) {
      return fail(message)
    }
    retryStream()
  }

  func openStream(_ info: TorrentInfo, _ target: any TorrentDestination, _ isTemporary: @escaping @Sendable (any Error) -> Bool) async {
    // Only the latest start goes on: one that waited meanwhile leaves it to that, so that two streams never send at once.
    cloud.streamStarts += 1
    let attempt = cloud.streamStarts
    // While it runs, a retry goes on with the same one, with what waits in its buffer.
    let reuses = cloud.reusesStream
    cloud.reusesStream = false
    if reuses, let stream, await !stream.isClosed {
      await stream.reconnect(target, isTemporary: isTemporary)
      guard isRunning, streamRetry == nil, self.stream === stream, cloud.streamStarts == attempt else { return }
      return await stream.begin(wanted: wantedFiles)
    }
    // An earlier one knows best how far it got. The new one waits for what it still ends at the destination, sinks it gave
    // up and files it was opening, before it opens anything there.
    var earlier: Task<Void, Never>?
    if let stream {
      await stream.closeAll()
      resume.stream = await stream.progress
      earlier = await stream.stillEnding()
    }
    guard isRunning, streamRetry == nil, cloud.streamStarts == attempt else { return }
    let stream = StreamingStorage(
      info: info, destination: target, progress: resume.stream ?? StreamProgress(), renames: resume.renames, memory: transferMemory,
      proofs: blockProofs, buffer: streamBuffer(), sealing: KeySealing.current, limiter: cloudLimiter, after: earlier, isTemporary: isTemporary
    ) { [weak self] event in
      Task { await self?.streamChanged(event) }
    }
    self.stream = stream
    storage = stream
    await stream.begin(wanted: wantedFiles)
  }

  func streamChanged(_ event: StreamingStorage.Event) async {
    guard let stream, isRunning else { return }
    switch event {
    case .began:
      streamNotice = nil
      memoryState.notice = nil
      let have = await stream.have()
      picker?.resetHave(have)
      recomputeWanted()
      await updateWindow()
    case .advanced:
      streamFailures = 0
      streamGotOn()
      memoryState.notice = nil
      await updateWindow()
    case .waitingForMemory, .piecesTooLarge, .waitingForSpace:
      await memoryChanged(event)
    case .finished:
      resume.stream = await stream.progress
      let sent = await stream.sent()
      picker?.resetHave(sent)
      recomputeWanted()
      // An earlier event may already have ended it.
      guard isRunning, isFinished else { return }
      // With seeding from the cloud it goes on from there until its goals are reached: TorrentController+CloudSeeding.swift.
      if resume.completedDate == nil || !seedsFromCloud { finished() }
      if await !keepsSeedingFromCloud() {
        resume.userState = .stopped
        stop()
      }
    case .failed(let message, let isTemporary):
      resume.stream = await stream.progress
      picker?.allowedPieces = []
      guard isTemporary else { return fail(message) }
      // Usually the network. Everything that arrived is kept, so it continues from there, after growing breaks, for days.
      streamFailures += 1
      log(.warning, message)
      saveResume()
      streamFailed(message, problem: await stream.problem ?? .temporary)
    }
    environment.stateChanged()
  }

  func retryStream() {
    streamRetry?.cancel()
    streamRetry = nil
    cloud.retry.tryingNow()
    cloud.reusesStream = true
    beginStream()
  }

  /// Asks for the pieces the destination needs next.
  func updateWindow() async {
    guard let stream else { return }
    let before = acceptedPieces
    let (window, blocks) = await stream.plan()
    let earlier = resume.stream
    resume.stream = await stream.remember()
    // Noted at once, so that a file isn't sent twice if the app ends now.
    if earlier?.finished != resume.stream?.finished || earlier?.onTheirWay != resume.stream?.onTheirWay { saveResume() }
    guard picker != nil else { return }
    // Something else was handed over meanwhile, and will lead to another update.
    if before == acceptedPieces { for piece in window where picker!.have[piece] { picker!.setHave(piece, false) } }
    picker!.allowedPieces = window
    // Pieces too large for memory are asked for only as far as their blocks have room.
    picker!.blockWindows = blocks
    // Pieces that left this device aren't offered anymore.
    await refreshCloudOffer(announcing: false)
    guard picker != nil else { return }
    resumeDirty = true
    proveBlocks(in: window.filter { blocks[$0] != nil })
    for peer in peers.values {
      updateInterest(peer)
      fillRequests(peer)
    }
  }
  var hasError: Bool { errorMessage != nil }
  var ratio: Double {
    let denominator = max(Double(resume.downloadedTotal), Double(completedWantedBytes))
    return denominator > 0 ? Double(resume.uploadedTotal) / denominator : 0
  }
  var seedingMinutes: Int { Int(resume.seedingSeconds / 60) }
  var ratioLimit: Double? { resume.ratioLimit }
  var seedTimeLimitMinutes: Int? { resume.seedTimeLimitMinutes }
  var isPrivate: Bool { info?.isPrivate ?? false }

  var completedWantedBytes: Int64 { min(haveWantedBytes, wantedPieceBytes) }

  // MARK: Tick

  func tick() async {
    tickCount += 1
    let now = ContinuousClock.now
    var meterDown = downloadMeter
    var meterUp = uploadMeter
    let down = meterDown.rate()
    let up = meterUp.rate()
    downloadMeter = meterDown
    uploadMeter = meterUp
    speedHistory.append(SpeedSample(date: Date(), download: down, upload: up))
    if speedHistory.count > 300 { speedHistory.removeFirst(speedHistory.count - 300) }
    resume.activeSeconds += 1
    if isFinished { resume.seedingSeconds += 1 }

    for (key, peer) in peers {
      // Requests that never arrived go back to the pool; the peer is snubbed.
      let expired = peer.outstanding.filter { now - $0.value > .seconds(peer.snubbed ? 20 : 45) }
      if !expired.isEmpty {
        peer.snubbed = true
        for (request, _) in expired {
          peer.outstanding[request] = nil
          picker?.cancel(request, peer: key)
          // So that it isn't sent after all, when it comes late; an answer that comes anyway is only wasted.
          peer.send(.cancel(request))
        }
      }
      if now - peer.lastReceived > .seconds(180) {
        disconnect(key, reason: "inactive")
        continue
      }
      if now - peer.lastSent > .seconds(90) { peer.send(.keepAlive) }
    }

    if tickCount % 10 == 1 { rechoke() }
    // Super seeding, what peers hear about this device being upload only, and BEP 40: TorrentController+Seeding.swift.
    seedingTick()
    if tickCount % Self.conductInterval == 15 { judgeConduct() }
    for peer in peers.values { peer.hashesAsked = 0 }
    if info == nil { requestMetadata() } else {
      requestHashes()
      // Someone who didn't have them may have them later.
      if tickCount % 60 == 0 { for peer in peers.values { peer.refusedHashes = [] } }
      peers.values.forEach(fillRequests)
      await memoryTick()
      await cloudTick()
      if tickCount % 10 == 5 { await spaceTick() }
    }
    // Any of those may have stopped it meanwhile, and then nothing more goes out.
    guard isRunning else { return }
    connectPeers()
    // Servers that have everything: TorrentController+WebSeeds.swift.
    webSeedTick()

    if !isAnnouncing { announce(event: .none) }
    let peerCount = peers.count
    if let dht = environment.dht, !isPrivate, environment.configuration().dhtEnabled,
      lastDHT == nil || now - lastDHT! > .seconds(peerCount == 0 ? 60 : peerCount < 10 ? 300 : 900)
    {
      lastDHT = now
      // Both kinds of address at once, with the estimate of the swarm when trackers don't count it: TorrentController+DHT.swift.
      searchDHT(dht, announcing: dhtAnnouncePorts)
    }
    if tickCount % 60 == 30, !isPrivate, environment.configuration().pexEnabled { sendPEX() }
    // Progress is saved every few seconds while it changes, so an interruption costs little.
    if tickCount % 120 == 0 || (resumeDirty && tickCount % 5 == 0) { saveResume() }
  }

  // MARK: Peers

  func addCandidates(_ addresses: [PeerAddress], source: PeerSource) {
    // A search that began before a link's metadata said it's private still finds some (BEP 27).
    guard !isPrivate || !source.isPublicDiscovery else { return }
    // Those on a blocklist or banned for every transfer aren't even tried.
    for address in addresses where address.isValidPeer && !banned.contains(address.host) && !environment.network.addressFilter.blocks(address) {
      if candidates[address] == nil, candidates.count < 2000 {
        candidates[address] = Candidate(source: source)
      }
    }
    connectPeers()
  }

  var priority: TransferPriority { TransferPriority(rawValue: resume.priority ?? 2) ?? .normal }

  var maxPeers: Int {
    max(Int(Double(environment.configuration().maxConnectionsPerTorrent) * priority.connectionScale), 4)
  }

  func setPriority(_ priority: TransferPriority) {
    resume.priority = priority.rawValue
    resumeDirty = true
    saveResume()
    environment.stateChanged()
  }

  /// Sets this transfer's portion of the global limits (nil = unlimited).
  func setBandwidthShare(download: Int?, upload: Int?) {
    if download != downloadShare {
      downloadShare = download
      // A transfer to the cloud may be held to the pace of its upload too.
      shareDownload.setRate(Self.slower(download, cloud.paceRate))
    }
    if upload != uploadShare {
      uploadShare = upload
      shareUpload.setRate(upload)
    }
  }

  /// Current use of bandwidth, for dividing limits between transfers.
  var bandwidthUse: (download: Double, upload: Double, wantsDownload: Bool, wantsUpload: Bool) {
    var down = downloadMeter
    var up = uploadMeter
    let wantsDownload = isRunning && info != nil && !isFinished && (peers.values.contains { $0.amInterested } || webSeedsWantDownload)
    let wantsUpload = isRunning && peers.values.contains { $0.peerInterested }
    return (down.rate(), up.rate(), wantsDownload, wantsUpload)
  }

  func connectPeers() {
    guard isRunning, checkProgress == nil, environment.isNetworkAvailable() else { return }
    Trace.log("connectPeers candidates=\(candidates.count) connecting=\(connecting.count) peers=\(peers.count)")
    // Also where incoming peers can be reached, so that a peer that connected here isn't connected to again.
    let connectedAddresses = Set(peers.values.flatMap { peer -> [PeerAddress] in [peer.address] + (peer.connectableAddress.map { [$0] } ?? []) })
    let now = ContinuousClock.now
    var budget = min(maxPeers - peers.count, Self.maxConnecting) - connecting.count
    guard budget > 0 else { return }
    let ready = candidates.filter {
      $0.value.retryAfter <= now && !connecting.contains($0.key) && !connectedAddresses.contains($0.key)
    }
    // Fewer failures first, then BEP 40's priority: TorrentController+Seeding.swift.
    .sorted { comesFirst($0, $1) }
    for (address, candidate) in ready where budget > 0 {
      guard environment.connections.reserve() else { return }
      budget -= 1
      connecting.insert(address)
      connect(to: address, source: candidate.source)
    }
  }

  func connectionFailed(_ address: PeerAddress) {
    connecting.remove(address)
    guard var candidate = candidates[address] else { return }
    candidate.failures += 1
    if candidate.failures >= 5 {
      candidates[address] = nil
    } else {
      candidate.retryAfter = .now + .seconds(15 * (1 << (candidate.failures - 1)))
      candidates[address] = candidate
    }
  }

  /// A few computers can share an address, but one of them mustn't take all the places. This device's own are for trying things.
  func hasRoom(for host: String) -> Bool {
    PeerAddress(host: host, port: 1).isLoopback || peers.values.count { $0.address.host == host } < Self.peersPerHost
  }
  static let peersPerHost = 4

  /// Whether an incoming connection for this torrent should be accepted.
  var acceptsIncoming: Bool { isRunning && peers.count < maxPeers && checkProgress == nil }

  /// Attaches an established connection (outgoing or incoming) once handshakes are verified.
  func attach(transport: PeerTransport, handshake: Handshake, address: PeerAddress, incoming: Bool, source: PeerSource) {
    connecting.remove(address)
    // A peer connected both ways keeps one connection, the same one on both sides: TorrentController+Transports.swift.
    let pairing = self.twin(of: handshake, address: address, incoming: incoming, kind: transport.kind)
    // A connection that a search began before a link's metadata said it's private doesn't stay either (BEP 27).
    let isWelcome = isRunning && !banned.contains(address.host) && (!isPrivate || !source.isPublicDiscovery)
    // The one there is only goes if the new one stays: one that comes from another address (IPv6 next to IPv4) needs room there.
    if case .replace(let key) = pairing, isWelcome, peers[key]?.address.host == address.host || hasRoom(for: address.host) {
      disconnect(key, reason: "connected both ways")
    }
    guard isWelcome, peers.count < maxPeers, hasRoom(for: address.host), pairing != .keepExisting
    else {
      transport.close()
      environment.connections.release()
      return
    }
    candidates[address]?.failures = 0
    // Several peer IDs from one address say that many share it, which keeps its bans short.
    environment.network.addressFilter.saw(handshake.peerID, at: address.host)
    let key = nextKey
    nextKey += 1
    let peer = PeerSession(
      key: key, transport: transport, address: address, isIncoming: incoming, source: source, handshake: handshake)
    peers[key] = peer
    if incoming {
      // Incoming peers sent their handshake first; reply with ours before anything else.
      let ours = Handshake.ours(infoHash: handshake.infoHash, peerID: ourPeerID, supportsV2: infoHashes.v2 != nil)
      peer.outbox.sendRaw(ours.encoded())
    }
    greet(peer)
  }

  func greet(_ peer: PeerSession) {
    let config = environment.configuration()
    if peer.handshake.supportsExtensionProtocol {
      let ext = ExtensionHandshake.ours(
        metadataSize: info?.rawInfo.count, listenPort: advertisedPort(over: peer.address.family),
        pexEnabled: config.pexEnabled && !isPrivate, uploadOnly: advertisesUploadOnly, client: advertisedClient,
        holepunch: advertisesHolepunch)
      peer.send(.extended(id: 0, payload: ext.encoded()))
    }
    // With nothing kept on this Mac, there's nothing to offer. Pieces that were withdrawn aren't offered (BEP 54). While
    // super seeding, pieces are shown one at a time instead (TorrentController+Seeding.swift).
    if let offered = offeredPieces, !isSuperSeeding {
      if offered.isComplete, peer.supportsFast {
        peer.send(.haveAll)
      } else if offered.isEmpty {
        if peer.supportsFast { peer.send(.haveNone) }
      } else {
        peer.send(.bitfield(offered.bytes))
      }
      peer.wire.heardPieces = !offered.isEmpty
    } else if peer.supportsFast {
      peer.send(.haveNone)
    }
    greeted(peer)
    if peer.handshake.supportsDHT, config.dhtEnabled, !isPrivate, sharesDHTPort, environment.dht?.isReadOnly != true {
      // The DHT's port as peers of this kind of address reach it: over IPv4 the router's, which can be another than TCP's
      // when that one was taken there, and over IPv6 the local one.
      peer.send(.port(environment.announcedPort(.udp, peer.address.family)))
    }
    let key = peer.key
    let transport = peer.transport
    peer.readTask = Task.detached(priority: .utility) { [weak self] in
      do {
        while !Task.isCancelled {
          let header = try await transport.read(exactly: 4)
          let length = Int(header.uint32BE(at: 0))
          guard length <= PeerMessage.maximumLength else { throw ChannelError.protocolViolation("oversized message") }
          let body = try await transport.read(exactly: length)
          let message = try PeerMessage.decode(body)
          guard let self else { return }
          await self.handle(message, from: key, bytes: length + 4)
        }
      } catch {
        Trace.log("peer \(key) read loop ended: \(error)")
        await self?.disconnect(key, reason: String(describing: error))
      }
    }
  }

  func disconnect(_ key: PeerKey, reason: String?) {
    guard let peer = peers.removeValue(forKey: key) else { return }
    peer.close()
    environment.connections.release()
    picker?.release(peer: key)
    if let bitfield = peer.bitfield { picker?.peerLost(bitfield) }
    seedingPeerLost(peer)
    layerRequests?.lost(key)
    hashPeerLost(key)
    holepunch.lost(key)
    if let address = peer.connectableAddress, candidates[address] == nil, !banned.contains(address.host) {
      var candidate = Candidate(source: peer.source)
      candidate.retryAfter = .now + .seconds(120)
      candidates[address] = candidate
    }
  }

  // MARK: Message handling

  func handle(_ message: PeerMessage, from key: PeerKey, bytes: Int) async {
    guard let peer = peers[key] else { return }
    peer.lastReceived = .now
    switch message {
    case .keepAlive:
      break
    case .choke:
      peer.peerChoking = true
      if !peer.supportsFast {
        for request in peer.outstanding.keys { picker?.cancel(request, peer: key) }
        peer.outstanding.removeAll()
      }
    case .unchoke:
      peer.peerChoking = false
      fillRequests(peer)
    case .interested:
      peer.peerInterested = true
      // A free upload slot is used right away instead of at the next rechoke: TorrentController+Seeding.swift.
      becameInterested(peer)
    case .notInterested:
      peer.peerInterested = false
      lostInterest(peer)
    case .have(let index):
      receiveHave(index, peer: peer)
    case .bitfield(let data):
      // Said once, as the first message (BEP 3, BEP 6). Each one costs a pass over every piece, have all too with its five
      // bytes, and have none wouldn't take back what came before it.
      guard !toldAvailability(peer) else { return }
      receiveBitfield(data, peer: peer)
      availabilityKnown(peer)
    case .haveAll:
      guard allowsFastMessage(from: peer), !toldAvailability(peer) else { return }
      receiveHaveAll(peer)
      availabilityKnown(peer)
    case .haveNone:
      guard allowsFastMessage(from: peer), !toldAvailability(peer) else { return }
      if let info { peer.bitfield = Bitfield(count: info.pieceCount) } else { peer.pendingHaveAll = false }
      availabilityKnown(peer)
    case .request(let request):
      noteRequest(request, from: peer)
      receiveRequest(request, peer: peer)
    case .piece(let index, let begin, let block):
      await receiveBlock(BlockRequest(piece: index, offset: begin, length: block.count), data: block, from: key)
    case .cancel(let request):
      peer.uploadQueue.removeAll { $0 == request }
    case .reject(let request):
      receiveReject(request, peer: peer)
    case .port(let port):
      receivedDHTPort(port, from: peer.address)
    case .suggest(let piece):
      receiveSuggest(piece, peer: peer)
    case .allowedFast(let piece):
      receiveAllowedFast(piece, peer: peer)
    case .unknown:
      break
    case .extended(let extID, let payload):
      receiveExtended(extID, payload: payload, peer: peer)
    case .hashRequest(let request):
      answerHashRequest(request, from: peer)
    case .hashes(let request, let hashes):
      await receiveHashes(request, hashes, peer: peer)
    case .hashReject(let request):
      if let part = layerRequests?.refused(request, by: key) { peer.refusedHashes.insert(part) }
      blockHashesRefused(request, by: peer)
      requestHashes()
    }
  }

  func receiveHave(_ index: Int, peer: PeerSession) {
    guard let info else {
      if peer.pendingHaves.count < 100_000 { peer.pendingHaves.append(index) }
      return
    }
    guard index >= 0, index < info.pieceCount else { return disconnect(peer.key, reason: "bad have") }
    if peer.bitfield == nil { peer.bitfield = Bitfield(count: info.pieceCount) }
    guard peer.bitfield?[index] == false else { return }
    peer.bitfield?[index] = true
    picker?.peerHas(piece: index)
    updateInterest(peer)
    // What it passes on, and super seeding's pieces that spread: TorrentController+Seeding.swift.
    seedingHave(index, from: peer)
    if peer.isSeed, isFinished { disconnect(peer.key, reason: "both seeding") }
  }

  func receiveBitfield(_ data: Data, peer: PeerSession) {
    guard let info else {
      peer.pendingBitfield = data
      return
    }
    guard let bits = Bitfield(bytes: data, count: info.pieceCount) else { return disconnect(peer.key, reason: "bad bitfield") }
    if let old = peer.bitfield { picker?.peerLost(old) }
    peer.bitfield = bits
    picker?.peerHas(bits)
    updateInterest(peer)
    if bits.isComplete, isFinished { disconnect(peer.key, reason: "both seeding") }
  }

  func receiveHaveAll(_ peer: PeerSession) {
    guard let info else {
      peer.pendingHaveAll = true
      return
    }
    let bits = Bitfield(count: info.pieceCount, allSet: true)
    if let old = peer.bitfield { picker?.peerLost(old) }
    peer.bitfield = bits
    picker?.peerHas(bits)
    updateInterest(peer)
    if isFinished { disconnect(peer.key, reason: "both seeding") }
  }

  /// Applies bitfield information received before the metadata was known.
  func applyPendingAvailability(_ peer: PeerSession) {
    if peer.pendingHaveAll == true {
      receiveHaveAll(peer)
    } else if let data = peer.pendingBitfield {
      receiveBitfield(data, peer: peer)
    } else if peer.pendingHaveAll == false, let info {
      peer.bitfield = Bitfield(count: info.pieceCount)
    }
    for index in peer.pendingHaves where peers[peer.key] === peer { receiveHave(index, peer: peer) }
    peer.pendingBitfield = nil
    peer.pendingHaveAll = nil
    peer.pendingHaves = []
  }

  /// Whether a peer said already what it has: by a bitfield, have all or have none, or, once the metadata is there, by a have
  /// that came before them.
  func toldAvailability(_ peer: PeerSession) -> Bool {
    peer.bitfield != nil || peer.pendingBitfield != nil || peer.pendingHaveAll != nil
  }

  func updateInterest(_ peer: PeerSession) {
    guard let picker, let bits = peer.bitfield, let priorityMask else { return }
    let interesting = picker.have.lacksAny(of: bits, within: priorityMask)
    if interesting != peer.amInterested {
      peer.amInterested = interesting
      peer.send(interesting ? .interested : .notInterested)
    }
    if interesting { fillRequests(peer) }
  }

  /// How many and which blocks to ask of a peer now: see TorrentController+Requests.swift.
  func fillRequests(_ peer: PeerSession) {
    requestBlocks(from: peer)
  }

  func receiveBlock(_ request: BlockRequest, data: Data, from key: PeerKey) async {
    guard let peer = peers[key] else { return }
    // Something nobody asked for, or not anymore: TorrentController+Requests.swift.
    guard let sent = peer.outstanding.removeValue(forKey: request) else { return unaskedBlock(request, bytes: data.count, from: peer) }
    guard let storage else {
      wastedBytes += Int64(data.count)
      return
    }
    answered(peer, sent: sent)
    peer.downloadMeter.record(data.count)
    peer.downloaded += Int64(data.count)
    peer.snubbed = false
    peer.lastPiece = .now
    downloadMeter.record(data.count)
    resume.downloadedTotal += Int64(data.count)
    do {
      try await storage.write(piece: request.piece, offset: request.offset, data: data)
    } catch is WrongBlock {
      return rejectBlock(request, from: peer)
    } catch is BlockNotKept {
      // It's asked for again once there's room for it, or its proof.
      wastedBytes += Int64(data.count)
      picker?.cancel(request, peer: key)
      return
    } catch let failure as DiskWriteFailure {
      picker?.cancel(request, peer: key)
      return await diskWriteFailed(failure)
    } catch {
      fail(error.localizedDescription)
      return
    }
    // Who sent it, in case the piece fails: TorrentController+BadData.swift.
    noteWriter(request, peer)
    guard let result = picker?.received(request, from: key) else { return }
    if result.isDuplicate { wastedBytes += Int64(data.count) }
    for other in result.cancelFrom {
      if let otherPeer = peers[other], otherPeer.outstanding.removeValue(forKey: request) != nil {
        otherPeer.send(.cancel(request))
      }
    }
    if result.pieceComplete { await verify(piece: request.piece) }
    if let peer = peers[key] { fillRequests(peer) }
  }

  func verify(piece: Int) async {
    guard let info, let storage else { return }
    let passed = await storage.verify(piece: piece, info: info)
    if !passed, await wasDropped(piece) { return }
    if !passed, await diskDropped(piece) { return }
    if passed, let stream {
      acceptedPieces += 1
      await stream.accept(piece: piece)
    }
    guard picker != nil else { return }
    if passed {
      picker!.markVerified(piece)
      if (priorityMask?[piece] ?? false) { haveWantedBytes += Int64(info.pieceSize(piece)) }
      resumeDirty = true
      for peer in peers.values {
        if stream == nil {
          peer.send(.have(piece))
          peer.wire.heardPieces = true
        }
        if peer.amInterested, peer.bitfield?[piece] == true { updateInterest(peer) }
      }
      if picker!.isFinished, stream == nil { finished() }
      // Allowed-fast sets, withdrawn pieces and earlier failed copies of it: TorrentController+Fast.swift.
      await pieceVerified(piece)
    } else {
      // Who sent wrong data, block by block: TorrentController+BadData.swift. A web seed that sent all of it goes at once.
      webSeedsPieceFailed(piece)
      await pieceFailed(piece)
    }
  }

  func finished() {
    let firstCompletion = resume.completedDate == nil
    if firstCompletion { resume.completedDate = Date() }
    log(.info, String(localized: "Download complete"))
    saveResume()
    if firstCompletion {
      environment.emit(.completed(id, name: resume.name))
      planAfterwards()
    }
    // Trackers hear "completed" only once every piece is here, which may be later, when skipped files are wanted after all.
    // Until then it's a partial seed: TorrentController+Trackers.swift.
    announceIfComplete()
    // Seeds have nothing to offer each other.
    for (key, peer) in peers where peer.isSeed { disconnect(key, reason: "both seeding") }
    for peer in peers.values where peer.amInterested {
      peer.amInterested = false
      peer.send(.notInterested)
    }
    environment.stateChanged()
  }

  func fail(_ message: String) {
    guard errorMessage == nil else { return }
    errorMessage = message
    log(.error, message)
    environment.emit(.failed(id, name: resume.name, message: message))
    stop(announce: true)
  }

  // MARK: Uploading

  func receiveRequest(_ request: BlockRequest, peer: PeerSession) {
    guard picker != nil, let info, request.piece >= 0, request.piece < info.pieceCount,
      offers(request.piece), request.length > 0, request.length <= 32 * 1024,
      request.offset >= 0, request.offset + request.length <= info.pieceSize(request.piece),
      !peer.amChoking || mayHaveWhileChoked(request, peer), peer.uploadQueue.count < 500, seedingAllows(request.piece, for: peer)
    else {
      if peer.supportsFast { peer.send(.reject(request)) }
      return
    }
    // What a choked peer gets of its allowed-fast pieces is limited (BEP 6).
    if peer.amChoking { peer.wire.fastBytes += request.length }
    peer.uploadQueue.append(request)
    if !peer.isUploading {
      peer.isUploading = true
      let key = peer.key
      let limiter = LimiterChain(limiters: [torrentUpload, shareUpload, environment.globalUpload] + transportLimiters(for: peer))
      let memory = transferMemory
      // Blocks come through the session's cache, which reads ahead what the peer asked for next (ReadCache.swift).
      let reads = environment.reading.cache, torrent = id
      Task.detached(priority: .utility) { [weak self] in
        while let (request, storage, outbox, ahead) = await self?.nextUpload(key) {
          await limiter.acquire(request.length)
          // No faster than the peer takes them, and only with room in memory for the copy that's sent, or everything
          // would pile up there.
          guard let room = await outbox.room(for: request.length + PeerOutbox.blockOverhead, in: memory) else { break }
          guard let data = await reads.block(request, of: torrent, peer: key, ahead: ahead, from: storage) else { break }
          await self?.sendBlock(request, data: data, to: key, counted: room)
        }
        await self?.uploadStopped(key)
      }
    }
  }

  func nextUpload(_ key: PeerKey) -> (BlockRequest, any TorrentStorage, PeerOutbox, Int)? {
    // A transfer to the cloud reads from what's on this device, and with seeding from the cloud from there.
    guard isRunning, let peer = peers[key], let storage = uploadSource else { return nil }
    while let first = peer.uploadQueue.first {
      peer.uploadQueue.removeFirst()
      // A choked peer only gets its allowed-fast pieces (BEP 6), and nobody gets a piece that was withdrawn (BEP 54).
      if !peer.amChoking || peer.wire.offeredFast.contains(first.piece), !parts.withdrawn.contains(first.piece) {
        return (first, storage, peer.outbox, Self.queuedAhead(after: first, in: peer.uploadQueue))
      }
      if peer.supportsFast { peer.send(.reject(first)) }
    }
    return nil
  }

  func uploadStopped(_ key: PeerKey) {
    peers[key]?.isUploading = false
  }

  func sendBlock(_ request: BlockRequest, data: Data, to key: PeerKey, counted room: MemoryHold? = nil) {
    guard let peer = peers[key] else { return }
    peer.send(.piece(index: request.piece, begin: request.offset, block: data), counted: room)
    peer.uploadMeter.record(data.count)
    peer.uploaded += Int64(data.count)
    uploadMeter.record(data.count)
    resume.uploadedTotal += Int64(data.count)
    noteServed(request.piece, to: key)
  }

  /// Who gets uploads, every ten seconds: the slots follow the line, tit-for-tat while downloading, turns while seeding, and
  /// one optimistic slot that goes around (`chooseUploads`, TorrentController+Seeding.swift).
  func rechoke() {
    // A transfer to the cloud has what it can really send to share.
    guard offeredPieces != nil else { return }
    let unchoke = chooseUploads()
    for peer in peers.values {
      let shouldUnchoke = unchoke.contains(peer.key)
      if shouldUnchoke, peer.amChoking {
        peer.amChoking = false
        peer.send(.unchoke)
      } else if !shouldUnchoke, !peer.amChoking {
        peer.amChoking = true
        peer.send(.choke)
        // Allowed-fast requests stay, the rest is refused: TorrentController+Fast.swift.
        refuseRequestsOnChoke(peer)
      }
    }
    // Those it gives something now ask for what the cache has first (BEP 6). Not while super seeding: a suggestion says
    // that the piece is here.
    if !isSuperSeeding { suggestCachedPieces() }
  }

  // MARK: Extensions

  func receiveExtended(_ extID: UInt8, payload: Data, peer: PeerSession) {
    switch extID {
    case 0:
      guard let handshake = try? ExtensionHandshake(payload: payload) else { return }
      peer.extensions = handshake
      if let client = handshake.client, !client.isEmpty { peer.client = String(client.prefix(40)) }
      // Where it sees this device, for BEP 40: TorrentController+Seeding.swift.
      extensionHandshakeArrived(peer)
      // Whoever answered first may have the size wrong, so it only counts once some of it arrived.
      if info == nil, metadata?.pieces.contains(where: { $0 != nil }) != true, let size = handshake.metadataSize, size <= 16 * 1024 * 1024,
        size > 0, size != metadata?.size, handshake.messageIDs["ut_metadata"] != nil
      {
        metadata = MetadataAssembler(size: size)
      }
      if info == nil { requestMetadata() }
    case ExtensionHandshake.ourMetadataID:
      guard let message = try? MetadataMessage(payload: payload) else { return }
      receiveMetadata(message, peer: peer)
    case ExtensionHandshake.ourPEXID:
      // Only while it's on: the handshake offered it then alone.
      guard !isPrivate, environment.configuration().pexEnabled, let message = try? PEXMessage(payload: payload) else { return }
      learnTransports(from: message)
      // Who passed whom on, for a rendezvous later: TorrentController+Holepunch.swift.
      learnRelays(from: message, relay: peer)
      addCandidates(message.added, source: .pex)
    case ExtensionHandshake.ourDontHaveID:
      receiveDontHave(payload, peer: peer)
    case ExtensionHandshake.ourUploadOnlyID:
      receivedUploadOnly(payload, from: peer)
    case ExtensionHandshake.ourHolepunchID:
      receiveHolepunch(payload, from: peer)
    default:
      break
    }
  }

  /// Asks for the missing parts of the file list. It's small, and nothing can start without it, so each
  /// part is asked of up to three people and the fastest one counts.
  func requestMetadata() {
    guard info == nil, let assembler = metadata else { return }
    let now = ContinuousClock.now
    for peer in peers.values {
      guard let id = peer.extensions?.messageIDs["ut_metadata"], peer.extensions?.metadataSize == assembler.size else {
        continue
      }
      peer.metadataRequests = peer.metadataRequests.filter { now - $0.value < .seconds(10) }
      while peer.metadataRequests.count < 4 {
        let asked = peers.values.flatMap { $0.metadataRequests.keys }.reduce(into: [:]) { $0[$1, default: 0] += 1 }
        guard
          let piece = assembler.pieces.indices
            .filter({ assembler.pieces[$0] == nil && peer.metadataRequests[$0] == nil && asked[$0, default: 0] < 3 })
            .min(by: { (asked[$0, default: 0], $0) < (asked[$1, default: 0], $1) })
        else { break }
        peer.metadataRequests[piece] = now
        peer.send(.extended(id: id, payload: MetadataMessage.request(piece: piece).encoded()))
      }
    }
  }

  func receiveMetadata(_ message: MetadataMessage, peer: PeerSession) {
    switch message {
    case .request(let piece):
      guard let info, let id = peer.extensions?.messageIDs["ut_metadata"] else { return }
      // Compared before it's multiplied: the number can be as large as the peer likes.
      guard piece < (info.rawInfo.count + MetadataMessage.pieceSize - 1) / MetadataMessage.pieceSize else {
        peer.send(.extended(id: id, payload: MetadataMessage.reject(piece: piece).encoded()))
        return
      }
      let start = piece * MetadataMessage.pieceSize
      let chunk = info.rawInfo.subdata(in: start..<min(start + MetadataMessage.pieceSize, info.rawInfo.count))
      peer.send(.extended(id: id, payload: MetadataMessage.data(piece: piece, totalSize: info.rawInfo.count, payload: chunk).encoded()))
    case .data(let piece, let total, let payload):
      peer.metadataRequests[piece] = nil
      guard info == nil, var assembler = metadata, total == assembler.size, assembler.pieces.indices.contains(piece) else {
        return
      }
      let expected = min(MetadataMessage.pieceSize, assembler.size - piece * MetadataMessage.pieceSize)
      guard payload.count == expected else { return }
      assembler.pieces[piece] = payload
      metadata = assembler
      if assembler.isComplete {
        let raw = assembler.pieces.compactMap { $0 }.reduce(Data(), +)
        installMetadata(raw)
      } else {
        requestMetadata()
      }
    case .reject(let piece):
      peer.metadataRequests[piece] = nil
    }
  }

  func installMetadata(_ raw: Data) {
    let matches =
      (infoHashes.v1 != nil && Hashing.sha1(raw) == infoHashes.v1) || (infoHashes.v2 != nil && Hashing.sha256(raw) == infoHashes.v2)
    guard matches, let parsed = try? TorrentInfo.parse(rawInfo: raw) else {
      log(.warning, String(localized: "Received invalid metadata; retrying"))
      metadata = nil
      return
    }
    metadata = nil
    info = parsed
    resume.name = parsed.name
    categoryMetadataArrived(parsed)
    // Extra trackers for a magnet link that turned out to be public.
    trackersMetadataArrived(parsed)
    // One that turned out to be private only keeps the peers its trackers name: TorrentController+DHT.swift.
    if parsed.isPrivate { leavePublicSwarm() }
    if resume.destination == nil { resume.needsPlace = true }
    let (storage, picker, priorities) = Self.prepare(info: parsed, resume: resume, selected: selectedFiles)
    self.storage = storage
    self.picker = Self.holdingBack(picker, parsed)
    layerRequests = PieceLayerRequests(parsed)
    filePriorities = priorities
    metainfoData = Metainfo(info: parsed, trackerTiers: resume.trackers).encoded()
    applyPiecePriorities()
    recomputeWanted()
    log(.info, String(localized: "Metadata received: \(parsed.name)"))
    environment.emit(.metadataReceived(id, name: parsed.name))
    saveResume(includeMetainfo: true)
    if resume.destination == nil { Task { await findPlace() } }
    beginStream()
    for peer in peers.values {
      applyPendingAvailability(peer)
      offerAllowedFast(to: peer)
    }
    environment.stateChanged()
  }

  func sendPEX() {
    let current = Set(peers.values.compactMap(\.connectableAddress))
    let flags = pexFlags(for: Array(current))
    for peer in peers.values {
      guard let id = peer.extensions?.messageIDs["ut_pex"] else { continue }
      let added = Array(current.subtracting(peer.pexSent).subtracting([peer.address]))
      let dropped = Array(peer.pexSent.subtracting(current))
      guard !added.isEmpty || !dropped.isEmpty else { continue }
      peer.send(.extended(id: id, payload: PEXMessage(added: added, dropped: dropped, flags: flags).encoded()))
      peer.pexSent = current.subtracting([peer.address])
    }
  }

  // MARK: Trackers

  // Announcing, numbers, and changing trackers: TorrentController+Trackers.swift.

  /// Local Peer Discovery found a peer on the LAN.
  func discoveredLocalPeer(_ address: PeerAddress) {
    addCandidates([address], source: .lpd)
  }

  // MARK: Settings

  func setFilePriorities(_ changes: [Int: FilePriority]) {
    guard info != nil else { return }
    for (index, priority) in changes where filePriorities.indices.contains(index) && !(info!.files[index].isPadding) {
      filePriorities[index] = priority
    }
    applyPiecePriorities()
    recomputeWanted()
    if isRunning, let stream {
      let wanted = wantedFiles
      Task { await stream.change(wanted: wanted) }
    }
    peers.values.forEach(updateInterest)
    resumeDirty = true
    saveResume()
    environment.stateChanged()
    // Files that are wanted now may be in other transfers already (BEP 38).
    sharedFilesWanted(changes.keys)
  }

  func setSequential(_ sequential: Bool) {
    resume.sequential = sequential
    picker?.mode = sequential ? .sequential : .rarestFirst
    resumeDirty = true
  }

  func setLimits(download: Int?, upload: Int?) {
    resume.downloadLimit = download
    resume.uploadLimit = upload
    torrentDownload.setRate(download)
    torrentUpload.setRate(upload)
    resumeDirty = true
  }

  func setSeedingGoals(ratio: Double?, minutes: Int?) {
    resume.ratioLimit = ratio
    resume.seedTimeLimitMinutes = minutes
    resumeDirty = true
  }

  func setLabels(_ labels: [String]) {
    resume.labels = labels
    resumeDirty = true
    saveResume()
  }

  func addPeer(_ address: PeerAddress) {
    addCandidates([address], source: .manual)
  }

  func rename(to name: String) async throws {
    guard await placeDecided() else { return }
    if let storage = storage as? DiskStorage {
      try await takePlace(named: name, for: storage) { try await storage.renameTorrent(to: name) }
      resume.folder = await storage.folder
      resume.renames = await storage.renames
      await keepPlace()
    } else {
      try await storage?.renameTorrent(to: name)
    }
    resume.name = name
    resumeDirty = true
    saveResume()
  }

  func renameFile(_ index: Int, to name: String) async throws {
    guard await placeDecided(), let storage else { return }
    if let disk = storage as? DiskStorage, info?.isMultiFile == false {
      // The file is all there is, so its name is the torrent's place.
      try await takePlace(named: name, for: disk) { try await disk.renameFile(index, to: name) }
    } else {
      try await storage.renameFile(index, to: name)
    }
    resume.renames = await storage.renames
    resumeDirty = true
    saveResume()
  }

  /// Reserves the new name before files are renamed, because another torrent can have it without having any files yet. If
  /// renaming fails, the torrent keeps its old place.
  func takePlace(named name: String, for storage: DiskStorage, _ rename: () async throws -> Void) async throws {
    guard let safe = PathSanitizer.component(name) else { throw StorageError.outsideRoot(name) }
    try await takePlace(await storage.saveDirectory.appending(path: safe), for: storage, rename)
  }

  func takePlace(_ place: URL, for storage: DiskStorage, _ change: () async throws -> Void) async throws {
    guard environment.places.claim(place, for: id) else { throw StorageError.nameTaken(place) }
    do { try await change() } catch {
      _ = environment.places.claim(await storage.placeURL, for: id)
      throw error
    }
  }

  /// The network came back: retry every known peer now and announce again.
  func networkRestored() async {
    guard isRunning else { return }
    let now = ContinuousClock.now
    for address in Array(candidates.keys) {
      candidates[address]?.failures = 0
      candidates[address]?.retryAfter = now
    }
    for address in resume.peers where candidates[address] == nil { candidates[address] = Candidate(source: .resume) }
    lastDHT = nil
    if streamNotice != nil {
      streamFailures = 0
      retryStream()
    }
    await trackers.resetBackoff()
    log(.info, String(localized: "Network restored; reconnecting"))
    announce(event: .none)
  }

  /// After an interruption, recovers pieces that reached the disk after the last progress save,
  /// so nothing already downloaded is fetched again. Only files that changed since then are read.
  func recoverInterruptedProgress() {
    guard picker != nil else { return }
    beginCheck(.recovery)
  }

  func recoveryFinished(_ pieces: [Int]) {
    checkTask = nil
    checkProgress = nil
    for piece in pieces { picker?.setHave(piece, true) }
    recomputeWanted()
    log(.info, pieces.isEmpty ? String(localized: "No additional data to recover") : String(localized: "Recovered \(pieces.count) pieces downloaded before the interruption"))
    if picker?.isFinished == true, resume.completedDate == nil { resume.completedDate = Date() }
    saveResume()
    environment.stateChanged()
  }

  /// Re-verifies all data on disk, several pieces at once where the drive allows it (TorrentController+Checking.swift).
  func recheck() {
    // What's in the cloud is checked there.
    if resume.destination != nil { return checkCloud() }
    beginCheck(.full)
  }

  func decidePlace(_ have: Bitfield) async {
    if have.isEmpty, let storage = storage as? DiskStorage { await moveAside(storage) }
  }

  func updateCheckProgress(_ fraction: Double) {
    if checkProgress != nil { checkProgress = fraction }
  }

  func recheckFinished(_ have: Bitfield) {
    checkTask = nil
    checkProgress = nil
    picker?.resetHave(have)
    recomputeWanted()
    log(.info, String(localized: "Check complete: \(have.setCount) of \(have.count) pieces present"))
    saveResume()
    if picker?.isFinished == true, resume.completedDate == nil { resume.completedDate = Date() }
    settled()
  }

  /// Deletes the files, once it has stopped. Of what goes to a destination that's only the unfinished one.
  func deleteData() async {
    if resume.destination == nil {
      checkTask?.cancel()
      // Files that were there before are only deleted if they're really this torrent's.
      if !hasPlace, let info, let storage = storage as? DiskStorage, await !storage.holdsAny(of: info) { return }
      await storage?.deleteData()
    } else if let stream { await stream.deleteData() } else { await (try? sender())?.deleteData() }
    // Copies of what was saved here that hadn't arrived are removed at their places too.
    await cancelCopies()
  }

  /// Deletes the files that arrived at the destination. It's paused first, so that nothing more is sent.
  func deleteSentFiles() async throws {
    guard resume.destination != nil, info != nil else { return }
    if !isFinished { setUserState(.paused) }
    await stop()?.save.value
    if let stream { resume.stream = await stream.remember() }
    guard let sender = try sender() else { return }
    defer { saveResume() }
    do { try await sender.deleteFinished() } catch {
      resume.stream = await sender.progress
      throw error
    }
    resume.stream = await sender.progress
  }

  struct Unavailable: LocalizedError { var errorDescription: String? }

  /// Reaches the destination as it is now, without sending anything.
  func sender() throws -> StreamingStorage? {
    guard resume.destination != nil, let info, let progress = resume.stream else { return nil }
    switch resolveDestinations() {
    case .unavailable(let message): throw Unavailable(errorDescription: message)
    case .ready(let target, let isTemporary):
      return StreamingStorage(info: info, destination: target, progress: progress, renames: resume.renames, isTemporary: isTemporary) { _ in }
    }
  }

  // MARK: Streaming

  /// Prioritizes the bytes a media player is about to read.
  func focusStreaming(file index: Int, offset: Int64, windowBytes: Int64 = 24 * 1024 * 1024) {
    // A transfer to the cloud plays from this device and from there: TorrentController+CloudSeeding.swift.
    if resume.destination != nil {
      Task { await focusCloudPlayback(file: index, offset: offset) }
      return
    }
    // Offsets come from players and from devices that play from afar, so one outside the file is ignored.
    guard let info, var picker, info.files.indices.contains(index), offset >= 0, offset < info.files[index].length else { return }
    let layout = StorageLayout(info: info)
    let first = layout.piece(forFile: index, offset: offset)
    let last = layout.piece(forFile: index, offset: min(offset + windowBytes, info.files[index].length - 1))
    picker.deadlineWindow = first..<(last + 1)
    self.picker = picker
    if filePriorities[index] == .skip {
      filePriorities[index] = .high
      applyPiecePriorities()
      recomputeWanted()
    }
    for peer in peers.values {
      updateInterest(peer)
      fillRequests(peer)
    }
  }

  func clearStreamingFocus() {
    picker?.deadlineWindow = nil
  }

  /// Whether every piece covering a byte range of a file is verified.
  func isAvailable(file index: Int, offset: Int64, length: Int64) -> Bool {
    guard let info, let picker, info.files.indices.contains(index), length > 0, offset >= 0, length <= info.files[index].length - offset else {
      return false
    }
    let layout = StorageLayout(info: info)
    let first = layout.piece(forFile: index, offset: offset)
    let last = layout.piece(forFile: index, offset: offset + length - 1)
    return (first...last).allSatisfy { picker.have[$0] }
  }

  /// Bytes available contiguously from `offset` within a file.
  func contiguousBytes(file index: Int, from offset: Int64) -> Int64 {
    guard let info, let picker, info.files.indices.contains(index), offset >= 0, offset < info.files[index].length else { return 0 }
    let file = info.files[index]
    let layout = StorageLayout(info: info)
    var piece = layout.piece(forFile: index, offset: offset)
    let lastPiece = layout.piece(forFile: index, offset: file.length - 1)
    while piece <= lastPiece, picker.have[piece] { piece += 1 }
    let end = min(Int64(piece) * Int64(info.pieceLength) - file.offset, file.length)
    return max(end - offset, 0)
  }

  func readFileBytes(file index: Int, offset: Int64, length: Int) async -> Data? {
    if resume.destination != nil { return await cloudFileBytes(file: index, offset: offset, length: length) }
    guard let info, let storage, info.files.indices.contains(index) else { return nil }
    let span = info.files[index].offset + offset
    let piece = Int(span / Int64(info.pieceLength))
    let within = Int(span % Int64(info.pieceLength))
    let take = min(length, info.pieceSize(piece) - within)
    return try? await storage.read(piece: piece, offset: within, length: take)
  }

  func fileInfo(_ index: Int) -> TorrentFile? {
    guard let info, info.files.indices.contains(index) else { return nil }
    return info.files[index]
  }

  /// Nil for a transfer to the cloud, which has no files here.
  func fileURL(_ index: Int) async -> URL? { resume.destination == nil ? await storage?.fileURL(index) : nil }

  // MARK: Priorities and progress

  func applyPiecePriorities() {
    guard let info, picker != nil else { return }
    let layout = StorageLayout(info: info)
    var values = [UInt8](repeating: 0, count: info.pieceCount)
    for (index, file) in info.files.enumerated() where !file.isPadding {
      guard let range = layout.pieceRange(ofFile: index) else { continue }
      let priority = UInt8(filePriorities[index].rawValue)
      guard priority > 0 else { continue }
      for piece in range where values[piece] < priority { values[piece] = priority }
    }
    picker!.setPriorities(values)
    var mask = Bitfield(count: info.pieceCount)
    for piece in 0..<info.pieceCount where values[piece] > 0 { mask[piece] = true }
    priorityMask = mask
  }

  func recomputeWanted() {
    guard let info, let picker, let priorityMask else {
      wantedPieceBytes = 0
      haveWantedBytes = 0
      wantedFileBytes = 0
      return
    }
    var wanted: Int64 = 0
    var have: Int64 = 0
    for piece in 0..<info.pieceCount where priorityMask[piece] {
      let size = Int64(info.pieceSize(piece))
      wanted += size
      if picker.have[piece] { have += size }
    }
    wantedPieceBytes = wanted
    haveWantedBytes = have
    wantedFileBytes = info.files.indices.reduce(Int64(0)) {
      $0 + (filePriorities[$1] != .skip && !info.files[$1].isPadding ? info.files[$1].length : 0)
    }
    // Which files a link to this transfer names (BEP 53): TorrentController+Selection.swift.
    noteLinkSelection()
  }

  // MARK: Persistence

  @discardableResult
  func saveResume(includeMetainfo: Bool = false, thenClose: Bool = false) -> Task<Void, Never> {
    resumeDirty = false
    if let picker, let info {
      resume.have = picker.have.bytes
      resume.pieceCount = info.pieceCount
      resume.filePriorities = filePriorities.map(\.rawValue)
    }
    resume.peers = Array(peers.values.compactMap(\.connectableAddress).prefix(50))
    resume.magnetURI = currentMagnet
    resume.errorMessage = errorMessage
    let state = resume
    let known = knownSyncFailures
    let storage = self.storage
    let stream = self.stream
    return Task {
      await record(state, storage, stream, known)
      if thenClose { await storage?.closeAll() }
    }
  }

  /// Makes the verified data durable, and only then records it as downloaded.
  /// - Parameter known: `knownSyncFailures` from the moment `state` was made.
  func record(_ state: ResumeState, _ storage: (any TorrentStorage)?, _ stream: StreamingStorage?, _ known: Int) async {
    var state = state
    let since = Date()
    if let result = await storage?.flush(), result.failures > known {
      dataWasLost(result)
      state.have = safeHave
      state.errorMessage = errorMessage
    } else if stream == nil {
      safeHave = state.have
      // What the files look like now, for a quick check after a crash (TorrentController+Checking.swift).
      await stampSafePoint(&state, storage, since: since)
    }
    await diskRecorded(state.have, storage)
    // Between what reached the disk or the cloud and the record of it, and after that record (CrashPoints.swift).
    CrashPoints.reach(stream == nil ? .dataSynced : .uploadSent, at: state.savePath)
    do {
      try await environment.persist(id, metainfoData, nil, await Self.adding(stream, to: state))
      CrashPoints.reach(stream == nil ? .progressRecorded : .uploadRecorded, at: state.savePath)
    } catch {
      // The session tells people. It's tried again in a few seconds.
      resumeDirty = true
    }
  }

  /// The system couldn't put data on the disk. It may not even keep it in memory, so checking the files again proves nothing.
  /// Everything since the last time it worked is forgotten, and downloaded again once the person resumes the transfer.
  func dataWasLost(_ result: SyncResult) {
    if let problem = result.problem { ProblemLog.note(.disk, problem) }
    knownSyncFailures = max(knownSyncFailures, result.failures)
    if let info, picker != nil {
      let have = safeHave.flatMap { Bitfield(bytes: $0, count: info.pieceCount) } ?? Bitfield(count: info.pieceCount)
      picker?.resetHave(have)
      recomputeWanted()
    }
    fail((result.problem ?? StorageError.missingData).localizedDescription)
  }

  /// Records what safely arrived at a destination. Pieces waiting in memory don't count.
  static func adding(_ stream: StreamingStorage?, to resume: ResumeState) async -> ResumeState {
    guard let stream else { return resume }
    var resume = resume
    resume.stream = await stream.remember()
    resume.have = await stream.sent().bytes
    return resume
  }

  /// Flushes data and writes progress, returning once both are on disk (used at quit).
  func persistNow() async {
    if let picker, let info {
      resume.have = picker.have.bytes
      resume.pieceCount = info.pieceCount
      resume.filePriorities = filePriorities.map(\.rawValue)
    }
    resume.magnetURI = currentMagnet
    resume.errorMessage = errorMessage
    await record(resume, storage, stream, knownSyncFailures)
    await storage?.closeAll()
  }

  var currentMagnet: String {
    var link = (try? MagnetLink("magnet:?xt=urn:btih:\(String(repeating: "0", count: 40))"))!
    link.infoHashes = infoHashes
    link.displayName = resume.name
    link.trackers = sharedTrackers
    // BEP 53: a link copied from a transfer with files left out is for the wanted ones.
    link.selectedFiles = linkSelection
    return link.uri
  }

  // MARK: Snapshots

  func log(_ kind: ActivityEvent.Kind, _ message: String) {
    events.append(ActivityEvent(date: Date(), kind: kind, message: message))
    if events.count > 200 { events.removeFirst(events.count - 200) }
    switch kind {
    // What someone downloads isn't for a log that other apps and people can read.
    case .error: logger.error("\(self.resume.name, privacy: .private(mask: .hash)): \(message, privacy: .private)")
    default: logger.debug("\(self.resume.name, privacy: .private(mask: .hash)): \(message, privacy: .private)")
    }
  }

  var activity: TorrentActivity {
    if errorMessage != nil { return .error }
    if checkProgress != nil { return .checking }
    if !isRunning {
      switch resume.userState {
      case .paused: return .paused
      case .stopped: return .stopped
      case .active: return isFinished ? .queuedForSeeding : .queuedForDownload
      }
    }
    if info == nil { return .fetchingMetadata }
    return isFinished ? .seeding : .downloading
  }

  func snapshot() -> TorrentSnapshot {
    ensurePrepared()
    var down = downloadMeter
    var up = uploadMeter
    let downloadRate = isRunning ? down.rate() : 0
    let uploadRate = isRunning ? up.rate() : 0
    var progress = info == nil ? 0 : (wantedPieceBytes == 0 ? 1 : Double(haveWantedBytes) / Double(wantedPieceBytes))
    // It's done when the last file has arrived, not when it's been downloaded.
    if resume.destination != nil, !isFinished { progress = min(progress, 0.999) }
    let remaining = max(wantedPieceBytes - haveWantedBytes, 0)
    let eta: TimeInterval? = (activity == .downloading && downloadRate > 512) ? Double(remaining) / downloadRate : nil
    let seeds = peers.values.filter(\.isSeed).count
    let totalSize = info?.totalSize ?? 0
    var snapshot = TorrentSnapshot(
      id: id, name: resume.name, activity: activity, hasMetadata: info != nil, progress: min(progress, 1),
      checkProgress: checkProgress, wantedSize: wantedFileBytes, totalSize: totalSize,
      completedSize: min(Int64(progress * Double(wantedFileBytes)), wantedFileBytes),
      downloadRate: downloadRate, uploadRate: uploadRate, eta: eta, connectedSeeds: seeds,
      connectedPeers: peers.count - seeds, swarmSeeds: swarm.seeders, swarmLeechers: swarm.leechers,
      uploadedTotal: resume.uploadedTotal, downloadedTotal: resume.downloadedTotal, ratio: ratio,
      addedDate: resume.addedDate, completedDate: resume.completedDate, savePath: resume.savePath,
      errorMessage: errorMessage, isPrivate: isPrivate, labels: resume.labels,
      trackerHosts: resume.trackers.flatMap { $0 }.compactMap { URL(string: $0)?.host }.reduce(into: []) {
        if !$0.contains($1) { $0.append($1) }
      },
      isSequential: resume.sequential, isForceStarted: resume.forceStart, queuePosition: resume.queuePosition,
      availability: picker?.distributedCopies ?? 0, infoHashV1: infoHashes.v1?.hexString, infoHashV2: infoHashes.v2?.hexString,
      version: info?.version, downloadLimit: resume.downloadLimit, uploadLimit: resume.uploadLimit, magnetURI: currentMagnet,
      priority: priority, ratioLimit: ratioLimit)
    snapshot.destination = resume.destination
    snapshot.seedTimeLimitMinutes = seedTimeLimitMinutes
    snapshot.swarmEstimate = swarmEstimate
    snapshot.notice = streamNotice ?? memoryNotice ?? spaceNotice
    // Otherwise the queue says why it waits, if it does.
    if snapshot.notice == nil, let wait = queueWait {
      snapshot.notice = wait.notice
      snapshot.waitReason = wait.reason
    }
    snapshot.category = resume.category?.id
    snapshot.afterwards = afterwardsStatus
    snapshot.check = checkStatus
    applySending(to: &snapshot)
    applyCloudSeeding(to: &snapshot)
    // Super seeding and partial seeds: TorrentController+Seeding.swift.
    fillSeeding(&snapshot)
    return snapshot
  }

  func details() async -> TorrentDetails {
    let snapshot = snapshot()
    var files: [FileSnapshot] = []
    var pieces: PieceMapSnapshot?
    if let info, let picker {
      let layout = StorageLayout(info: info)
      for file in info.files where !file.isPadding {
        var done: Int64 = 0
        if let range = layout.pieceRange(ofFile: file.index) {
          for piece in range where picker.have[piece] {
            let start = max(Int64(piece) * Int64(info.pieceLength), file.offset)
            let end = min(Int64(piece) * Int64(info.pieceLength) + Int64(info.pieceSize(piece)), file.endOffset)
            done += max(end - start, 0)
          }
        }
        files.append(
          FileSnapshot(
            index: file.index, path: resume.renames[file.index] ?? file.path, length: file.length,
            progress: file.length == 0 ? 1 : Double(done) / Double(file.length), priority: filePriorities[file.index]))
        files[files.count - 1].check = resume.stream?.checks?[file.index]
      }
      var downloading: [Int: Double] = [:]
      for piece in picker.piecesInProgress { downloading[piece] = picker.progress(ofPiece: piece) }
      pieces = PieceMapSnapshot(
        pieceCount: info.pieceCount, pieceLength: info.pieceLength, have: picker.have, downloading: downloading,
        availability: picker.availability)
    }
    let peerSnapshots = peers.values.map { peer -> PeerSnapshot in
      var down = peer.downloadMeter
      var up = peer.uploadMeter
      return PeerSnapshot(
        address: peer.address, client: peer.client, progress: peer.bitfield?.fraction ?? (peer.pendingHaveAll == true ? 1 : 0),
        downloadRate: down.rate(), uploadRate: up.rate(), downloaded: peer.downloaded, uploaded: peer.uploaded,
        isEncrypted: peer.transport.isEncrypted, isIncoming: peer.isIncoming, source: peer.source,
        isChokingUs: peer.peerChoking, isInterestedInUs: peer.peerInterested, amChoking: peer.amChoking,
        amInterested: peer.amInterested, isSnubbed: peer.snubbed, isSeed: peer.isSeed, connectedSince: peer.connectedAt,
        transport: peer.transport.kind, isPartialSeed: peer.isPartialSeed)
    }
    var details = TorrentDetails(
      snapshot: snapshot, files: files, peers: peerSnapshots.sorted { $0.downloadRate + $0.uploadRate > $1.downloadRate + $1.uploadRate },
      trackers: await trackers.allStatuses, pieces: pieces, events: events.reversed(), speedHistory: speedHistory,
      comment: trackersFromMetainfo?.comment, createdBy: trackersFromMetainfo?.createdBy,
      creationDate: trackersFromMetainfo?.creationDate, pieceLength: info?.pieceLength,
      contentURL: resume.destination == nil ? await storage?.contentURL : nil, wastedBytes: wastedBytes, hashFailures: hashFailures)
    details.webSeeds = webSeedStatuses
    details.webSeedsAreOff = webSeedsAreOff
    return details
  }
}
