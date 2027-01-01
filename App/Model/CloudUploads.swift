import CloudStorage
import Foundation
import Observation

/// Files from this device on their way to the cloud, several at once where the service takes that (`filesAtOnce`). The list
/// is saved, so what's left goes on the next time the app opens, from where it got to if the service can do that. When the
/// network or the service is away, it's tried again by itself with growing breaks, for up to two days (`CloudRetry`). What
/// arrived stays in a list of its own, with how sure it is that it arrived whole, until it's cleared.
@Observable
@MainActor
final class CloudUploads {
  struct Item: Identifiable, Codable {
    var id = UUID()
    var file: URL
    var location: CloudLocation
    var size: Int64
    var sent: Int64 = 0
    var problem: String?
    /// A file in cloud storage that's copied through this device, instead of `file` (CloudUploads+Copy.swift).
    var source: CloudLocation?
    var name: String { CloudPath.name(location.path) }
    /// What opens the file again after the app was closed: which of the bookmarks, and where in it the file is.
    fileprivate var access: UUID?
    fileprivate var inside: String?
    /// How far it got. Some services put an address in it that lets anyone add to the upload, so it's encrypted.
    fileprivate var progress: Data?
    /// Whether the problem may pass by itself, and how often it came back.
    fileprivate var retries: Int?
    /// What kind of problem it is (`CloudProblem`), kept by its name so that a kind of a later version doesn't lose the list.
    fileprivate var problemName: String?
    /// When the service went away, and when it's tried again by itself.
    fileprivate var failingSince: Date?
    var nextTry: Date?
    var problemKind: CloudProblem? { problemName.flatMap(CloudProblem.init(rawValue:)) }
  }

  /// A file that arrived.
  struct Finished: Identifiable, Codable, Hashable {
    var id: UUID
    /// Where it is, which can be another name than the one it was meant to have, if that was taken by then.
    var location: CloudLocation
    var size: Int64
    var verification: CloudVerification
    var date: Date
    /// Of what was sent, for reading the file back to compare it, where the service states no checksum of its own.
    var sha256: Data?
    var name: String { CloudPath.name(location.path) }
    /// Whether reading it back can say more.
    var canCompare: Bool { verification != .checked && sha256 != nil }
  }

  /// Where a file goes and how far it got. It only counts for the file as it was then.
  private struct Progress: Codable, Sendable {
    var path: String
    var size: Int64
    var modified: Date?
    var checkpoint: CloudCheckpoint?
  }

  private struct Saved: Codable {
    var items: [Item]
    /// Bookmarks of what was picked. A folder can have thousands of files.
    var access: [UUID: Data]
    /// Lists of earlier versions don't have it.
    var done: [Finished]?
  }

  /// How much of a file is read at a time. It's counted in the app's memory before it's read.
  private nonisolated static let chunk = 1_048_576
  /// The most files on their way at once, of all connections together.
  private static let mostAtOnce = 4
  /// The most arrived files that are kept in the list.
  private static let kept = 100

  private(set) var items: [Item] = []
  /// Files that arrived, the newest first.
  private(set) var done: [Finished] = []
  /// Those that are being read back to compare them now, and why that went wrong for others.
  private(set) var comparing: Set<UUID> = []
  private(set) var comparisonProblems: [UUID: String] = [:]
  /// Those of the paired server's that it can read back and compare (ServerMirror.swift), since its copy has no checksums.
  private(set) var comparableThere: Set<UUID> = []
  /// Goes up with every finished file, so the browser knows to look again.
  private(set) var finished = 0
  /// Called for each file that isn't needed for uploading anymore.
  @ObservationIgnored var onDone: ((URL) -> Void)?
  /// Called once nothing is left to send, with how many files arrived since the last time and the name of the last one, for a
  /// notification at the end.
  @ObservationIgnored var onFinished: ((_ count: Int, _ name: String) -> Void)?
  /// Whether the conditions hold back every transfer now, uploads too (Wi-Fi only, charging…). They keep what they sent.
  private(set) var isHeld = false
  @ObservationIgnored private var arrivedSince = (count: 0, name: "")
  @ObservationIgnored private var isShutDown = false
  @ObservationIgnored private var access: [UUID: Data] = [:]
  @ObservationIgnored private var saving: Task<Void, Never>?
  /// Waits for the saved connections once, before anything goes.
  @ObservationIgnored private var loading: Task<Void, Never>?
  @ObservationIgnored private var isReady = false
  /// The files on their way now, each with the work that sends it.
  @ObservationIgnored private var running: [UUID: Task<CloudReceipt?, any Error>] = [:]
  /// When each of them last moved bytes, to tell those that went over a network that's gone (`networkMoved`).
  @ObservationIgnored private var lastSent: [UUID: ContinuousClock.Instant] = [:]
  /// Whether each of them waits for its turn within the upload limit, or when it last got one. Nothing is sent meanwhile,
  /// however long that takes, and that's no stall.
  @ObservationIgnored private let turns = Locked<[UUID: LimitTurn]>([:])
  /// Set when the app closes: then what was sent stays, to be continued.
  @ObservationIgnored private let isClosing = Locked(false)
  @ObservationIgnored private let cloud: CloudStore
  @ObservationIgnored private let storageURL: URL
  /// The paired server whose uploads this copy shows, or nil for this device's own (ServerMirror.swift).
  @ObservationIgnored weak var server: ServerMirror?

  init(cloud: CloudStore, storageURL: URL) {
    self.cloud = cloud
    self.storageURL = storageURL
  }

  /// Goes on with what was left the last time.
  func start() {
    guard items.isEmpty, done.isEmpty, let data = try? Data(contentsOf: storageURL) else { return }
    // A list that can't be read, such as one of a later version, is put aside before a new one is written over it.
    guard let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return SavedList.setAside(storageURL) }
    access = saved.access
    done = saved.done ?? []
    let roots = access.compactMapValues(FolderAccess.open)
    items = saved.items.map { item in
      var item = item
      if let root = item.access.flatMap({ roots[$0] }) { item.file = item.inside.map { root.appending(path: $0) } ?? root }
      if item.retries != nil { item.problem = nil }
      return item
    }
    run()
  }

  /// Notes everything and stops.
  func shutdown() async {
    isShutDown = true
    isClosing.withLock { $0 = true }
    loading?.cancel()
    let all = Array(running.values)
    for work in all { work.cancel() }
    for work in all { _ = await work.result }
    write()
  }

  /// Whether files are on their way in this process now.
  var isSending: Bool { !running.isEmpty }

  func items(in account: UUID) -> [Item] { items.filter { $0.location.account == account } }
  func done(in account: UUID) -> [Finished] { done.filter { $0.location.account == account } }

  /// What the paired server has, in the copy that shows it (ServerMirror.swift). This device's own store never gets it.
  func show(
    server items: [Item], done: [Finished], finished: Int, isHeld: Bool, comparing: Set<UUID>, comparable: Set<UUID>, problems: [UUID: String]
  ) {
    self.items = items
    self.done = done
    self.finished = finished
    self.isHeld = isHeld
    self.comparing = comparing
    comparableThere = comparable
    comparisonProblems = problems
  }

  /// Whether reading a file that arrived back can say more: by its checksum here, or as the server that has it says.
  func canCompare(_ item: Finished) -> Bool { server == nil ? item.canCompare : comparableThere.contains(item.id) }

  /// Adds files, and folders with everything in them.
  func add(_ urls: [URL], to folder: CloudLocation) {
    if let server { return server.notHere(.uploadHere) }
    for url in urls {
      // Kept open until the app quits: an upload can take a while and be tried again.
      _ = url.startAccessingSecurityScopedResource()
      let root = UUID()
      access[root] = FolderAccess.bookmark(for: url)
      var isFolder: ObjCBool = false
      guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) else { continue }
      let names: [String?] = isFolder.boolValue ? Self.files(in: url) : [nil]
      items += names.compactMap { inside in
        let file = inside.map { url.appending(path: $0) } ?? url
        guard let details = try? FileManager.default.attributesOfItem(atPath: file.path), details[.type] as? FileAttributeType == .typeRegular else { return nil }
        let name = inside.map { CloudPath.join(url.lastPathComponent, $0) } ?? url.lastPathComponent
        return Item(
          file: file, location: CloudLocation(account: folder.account, path: CloudPath.join(folder.path, name)),
          size: (details[.size] as? NSNumber)?.int64Value ?? 0, access: root, inside: inside)
      }
    }
    save()
    run()
  }

  /// Everything in a folder but what's hidden.
  private static func files(in folder: URL) -> [String] {
    let all = FileManager.default.enumerator(atPath: folder.path)?.allObjects as? [String] ?? []
    return all.filter { !$0.split(separator: "/").contains { $0.hasPrefix(".") } }.sorted()
  }

  /// Adds files in cloud storage that go to another place through this device, each to its own (CloudUploads+Copy.swift).
  func add(copies: [(source: CloudLocation, size: Int64, place: CloudLocation)]) {
    if let server { return server.notHere(.notFromAfar) }
    items += copies.map { Item(file: UploadSource.noFile, location: $0.place, size: $0.size, source: $0.source) }
    save()
    run()
  }

  func retry(_ id: UUID) {
    if let server { return server.uploadCall("cloud.retryUpload", id) }
    update(id) {
      $0.problem = nil
      $0.retries = nil
      $0.problemName = nil
      $0.failingSince = nil
      $0.nextTry = nil
    }
    save()
    run()
  }

  /// Nothing that lost its connection has to wait any longer.
  func networkRestored() {
    for item in items where item.problem != nil && item.retries != nil {
      update(item.id) {
        $0.problem = nil
        $0.nextTry = nil
      }
    }
    run()
  }

  /// The device went straight to another network. Besides what waits, the files whose bytes stopped moving went over the
  /// old one and would hang until a timeout: they stop where they are, as when they're held, keeping what arrived, and go
  /// again at once. Those that still move go on, and so do those that wait for their turn within the upload limit.
  func networkMoved() {
    networkRestored()
    guard server == nil, !isHeld, !isShutDown, !isClosing.withLock({ $0 }) else { return }
    let now = ContinuousClock.now
    let turns = turns.withLock { $0 }
    let quiet = running.filter { now - (lastSent[$0.key] ?? now) > .seconds(1) && turns[$0.key]?.isRecent(at: now) != true }.map(\.value)
    guard !quiet.isEmpty else { return }
    isClosing.withLock { $0 = true }
    for work in quiet { work.cancel() }
    Task {
      for work in quiet { _ = await work.result }
      guard !isHeld, !isShutDown else { return }
      isClosing.withLock { $0 = false }
      run()
    }
  }

  /// A connection's credentials were changed, so what they stopped goes on.
  func connectionChanged(_ account: UUID) {
    for item in items(in: account) where item.problemKind?.needsConnectionChange == true {
      update(item.id) {
        $0.problem = nil
        $0.problemName = nil
      }
    }
    run()
  }

  func remove(_ id: UUID) {
    if let server { return server.uploadCall("cloud.cancelUpload", id) }
    let work = running[id]
    work?.cancel()
    guard let item = items.first(where: { $0.id == id }) else { return }
    items.removeAll { $0.id == id }
    onDone?(item.file)
    save()
    if work == nil { discard(item) }
  }

  func removeAll(in account: UUID) {
    for item in items(in: account) { remove(item.id) }
    clearFinished(in: account)
  }

  /// Forgets the files that arrived there. They stay where they are.
  func clearFinished(in account: UUID) {
    // The server keeps its list of what arrived, and clears it there.
    if let server { return server.clearUploads(in: account) }
    let ids = Set(done(in: account).filter { !comparing.contains($0.id) }.map(\.id))
    guard !ids.isEmpty else { return }
    done.removeAll { ids.contains($0.id) }
    for id in ids { comparisonProblems[id] = nil }
    save()
  }

  /// Reads a file that arrived back from the service, and compares it with what was sent.
  func compare(_ id: UUID) {
    // The server reads its own files back, with what it kept of them.
    if let server {
      guard comparableThere.contains(id), !comparing.contains(id) else { return }
      return server.compareUpload(id)
    }
    guard let item = done.first(where: { $0.id == id }), let sha256 = item.sha256, !comparing.contains(id) else { return }
    guard let drive = cloud.drive(item.location.account) else {
      comparisonProblems[id] = CloudError.connectionRemoved.localizedDescription
      return
    }
    comparing.insert(id)
    comparisonProblems[id] = nil
    Task {
      let path = item.location.path, size = item.size
      let result = await Task.detached { try await drive.readBack(path, size: size, sha256: sha256) }.result
      comparing.remove(id)
      switch result {
      case .success(true):
        guard let index = done.firstIndex(where: { $0.id == id }) else { return }
        done[index].verification = .checked
        save()
      case .success(false): comparisonProblems[id] = CloudError.damaged(item.name).localizedDescription
      case .failure(let error): if !(error is CancellationError) { comparisonProblems[id] = error.localizedDescription }
      }
    }
  }

  /// Parts that were already sent would stay, and be charged for, without being seen.
  private func discard(_ item: Item) {
    guard let progress = Self.open(item.progress), let checkpoint = progress.checkpoint, let drive = cloud.drive(item.location.account) else { return }
    Task.detached { await (try? drive.write(to: progress.path, size: progress.size, resuming: checkpoint) { _ in })?.cancel() }
  }

  /// Starts what may go now: in the list's order, as many of each connection as it takes at once, and `mostAtOnce` in all.
  private func run() {
    guard !isClosing.withLock({ $0 }) else { return }
    guard isReady else {
      guard loading == nil else { return }
      loading = Task {
        await cloud.load()
        loading = nil
        guard !Task.isCancelled else { return }
        isReady = true
        run()
      }
      return
    }
    var busy: [UUID: Int] = [:]
    for id in running.keys { if let account = items.first(where: { $0.id == id })?.location.account { busy[account, default: 0] += 1 } }
    for item in items where item.problem == nil && running[item.id] == nil {
      guard running.count < Self.mostAtOnce else { return }
      let account = item.location.account
      guard busy[account, default: 0] < (cloud.drive(account)?.filesAtOnce ?? 1) else { continue }
      busy[account, default: 0] += 1
      upload(item)
    }
  }

  private func upload(_ item: Item) {
    guard let drive = cloud.drive(item.location.account) else {
      // Its connection was removed, unless none of them could be opened.
      guard let problem = cloud.vaultProblem else { return remove(item.id) }
      return update(item.id) { $0.problem = problem.localizedDescription }
    }
    let id = item.id, isClosing = isClosing, reported = Locked(Date.distantPast)
    let report: @Sendable (Int64) -> Void = { [weak self] sent in
      // Many small steps would keep the window busy.
      guard reported.withLock({ if $0.timeIntervalSinceNow < -0.15 { $0 = .now; return true } else { return false } }) else { return }
      Task { @MainActor in
        self?.update(id) { $0.sent = sent }
        self?.lastSent[id] = .now
      }
    }
    let note: @Sendable (Progress) async -> Void = { [weak self] progress in await self?.note(progress, for: id) }
    // A copy reads from its own connection, which has to be there too.
    let origin = item.source.flatMap { cloud.drive($0.account) }
    if item.source != nil, origin == nil { return update(id) { $0.problem = CloudError.connectionRemoved.localizedDescription } }
    // A file on this device can go to the system, which sends it on while Swirl isn't running, where there's one.
    let source: CloudHandOver.Source = item.source == nil ? .file : .stream
    // Within the limit that everything this device sends to the cloud shares (CloudUploadLimit.swift), noting its turns there.
    let limit: (any CloudBandwidth)? = cloud.uploadLimit.map { LimitTurns(limit: $0, id: id, turns: turns) }
    let work = Task.detached {
      try await CloudHandOver.$source.withValue(source) {
        try await Self.send(item, from: origin, to: drive, limit: limit, isClosing: isClosing, sent: report, note: note)
      }
    }
    running[id] = work
    lastSent[id] = .now
    Task {
      do {
        let receipt = try await work.value
        if items.contains(where: { $0.id == id }) {
          items.removeAll { $0.id == id }
          if let receipt { arrived(item, receipt) }
          onDone?(item.file)
        }
        finished += 1
      } catch {
        if !isClosing.withLock({ $0 }) { failed(id, error) }
      }
      running[id] = nil
      lastSent[id] = nil
      turns.withLock { $0[id] = nil }
      save()
      run()
      tellIfFinished()
    }
  }

  /// While the conditions hold back every transfer, uploads stop where they are and keep what they sent, and they go on
  /// once nothing holds them back anymore.
  func hold(_ isHeld: Bool) {
    guard isHeld != self.isHeld, !isShutDown else { return }
    self.isHeld = isHeld
    let held = Array(running.values)
    guard isHeld else {
      // Only once what was stopped noted how far it got, so that it isn't taken for a failure.
      Task {
        for work in held { _ = await work.result }
        guard !self.isHeld, !isShutDown else { return }
        isClosing.withLock { $0 = false }
        run()
      }
      return
    }
    isClosing.withLock { $0 = true }
    for work in held { work.cancel() }
  }

  /// Once nothing is left on its way, or waiting to go again by itself, says how many arrived.
  private func tellIfFinished() {
    guard running.isEmpty, !isHeld, arrivedSince.count > 0, !items.contains(where: { $0.problem == nil || $0.retries != nil }) else { return }
    let (count, name) = arrivedSince
    arrivedSince = (0, "")
    onFinished?(count, name)
  }

  private func arrived(_ item: Item, _ receipt: CloudReceipt) {
    arrivedSince = (arrivedSince.count + 1, item.name)
    let finished = Finished(
      id: item.id, location: CloudLocation(account: item.location.account, path: receipt.path), size: receipt.size,
      verification: receipt.verification, date: .now, sha256: receipt.sha256)
    done.insert(finished, at: 0)
    if done.count > Self.kept { done.removeLast(done.count - Self.kept) }
  }

  /// Notes what went wrong, in words that say what can be done about it. When the network or the service is away, it's
  /// tried again by itself, a little later each time, until it has been away for two days.
  private func failed(_ id: UUID, _ error: any Error) {
    guard let item = items.first(where: { $0.id == id }) else { return }
    let kind = CloudProblem(error), retries = (item.retries ?? 0) + 1, since = item.failingSince ?? .now
    let waits = kind.passesByItself && CloudRetry.isWorthWaiting(since: since, attempt: retries)
    let delay = CloudRetry.delay(after: retries)
    update(id) {
      $0.problem = Self.explanation(of: error, kind, waits: waits)
      $0.problemName = kind.rawValue
      $0.retries = waits ? retries : nil
      $0.failingSince = kind.passesByItself ? since : nil
      $0.nextTry = waits ? .now + delay : nil
    }
    guard waits else { return }
    Task { [weak self] in
      try? await Task.sleep(for: .seconds(delay))
      guard let self, self.items.contains(where: { $0.id == id && $0.problem != nil && $0.retries == retries }) else { return }
      self.update(id) {
        $0.problem = nil
        $0.nextTry = nil
      }
      self.run()
    }
  }

  private static func explanation(of error: any Error, _ kind: CloudProblem, waits: Bool) -> String {
    let reason = error.localizedDescription
    return switch kind {
    case .signIn: reason + " " + String(localized: "Once the connection is edited, the upload goes on.")
    case .permission: reason + " " + String(localized: "Then try again.")
    case .storageFull: reason + " " + String(localized: "Make room there, then try again.")
    case .waiting where waits: reason + " " + String(localized: "Swirl tries again by itself, a little later each time.")
    case .waiting: reason + " " + String(localized: "Swirl tried for two days. Try again once the service works again.")
    case .other: reason
    }
  }

  private func note(_ progress: Progress, for id: UUID) {
    update(id) {
      $0.progress = (try? JSONEncoder().encode(progress)).flatMap { try? SecretData.seal($0) }
      // It moves, so the service is back.
      $0.failingSince = nil
    }
    save()
  }

  private func update(_ id: UUID, _ change: (inout Item) -> Void) {
    if let index = items.firstIndex(where: { $0.id == id }) { change(&items[index]) }
  }

  /// Many small files can finish within a moment.
  private func save() {
    guard saving == nil else { return }
    saving = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(500))
      self?.write()
    }
  }

  private func write() {
    saving?.cancel()
    saving = nil
    let used = Set(items.compactMap(\.access))
    access = access.filter { used.contains($0.key) }
    SavedList.save(items.isEmpty && done.isEmpty ? nil : Saved(items: items, access: access, done: done), to: storageURL)
  }

  private nonisolated static func open(_ data: Data?) -> Progress? {
    data.flatMap { try? SecretData.open($0) }.flatMap { try? JSONDecoder().decode(Progress.self, from: $0) }
  }

  // MARK: Sending

  /// Sends one file, and says where it arrived and how sure it is of that. Nil if it had arrived already before.
  private nonisolated static func send(
    _ item: Item, from origin: (any CloudDrive)?, to drive: any CloudDrive, limit: (any CloudBandwidth)?, isClosing: Locked<Bool>,
    sent: @escaping @Sendable (Int64) -> Void, note: @escaping @Sendable (Progress) async -> Void
  ) async throws -> CloudReceipt? {
    let handle = try await UploadSource.open(item.file, copying: item.source, from: origin, name: item.name)
    defer { handle.close() }
    let size = handle.size, modified = handle.modified
    var progress = open(item.progress)
    // Someone worked on it since. The beginning that was sent doesn't belong to the rest anymore.
    let isSame = progress?.size == size && progress?.modified == modified
    if !isSame { progress?.checkpoint = nil }

    let parent = CloudPath.parent(item.location.path)
    let there: [CloudItem]
    do { there = try await drive.list(parent) } catch CloudError.notFound { there = [] }
    // All of it had arrived when the app was closed, just before that could be noted.
    if isSame, let progress, there.contains(where: { $0.path == progress.path && !$0.isFolder && $0.size == size }) {
      return CloudReceipt(path: progress.path, size: size, verification: .sizeMatches)
    }
    var place = progress ?? Progress(path: "", size: size)
    if place.checkpoint == nil {
      // Never the name of something that's there, or of something else that's on its way.
      let path = CloudPath.join(parent, CloudPath.available(item.name, among: CloudPath.taken(there)))
      place = Progress(path: path, size: size, modified: modified)
      await note(place)
    }
    // What's read is counted in the app's memory before it's read, and the writer gives it back once it has sent it.
    let reading = try await CloudMemoryScope.shared?.open(need: chunk)
    defer { reading?.close() }
    var tries = 0
    while true {
      do {
        return try await send(handle, size: size, from: place, to: drive, limit: limit, reading: reading, isClosing: isClosing, sent: sent, note: note) {
          place = $0
        }
      } catch CloudError.alreadyExists where tries < 3 {
        // Something took the name while the file was on its way. It goes again under another one.
        tries += 1
        let path = try await drive.freeName(like: place.path)
        place = Progress(path: path, size: size, modified: modified)
        await note(place)
      } catch CloudError.damaged where tries < 3 {
        // What arrived was removed again, so it can simply be sent once more.
        tries += 1
        place.checkpoint = nil
        await note(place)
      }
    }
  }

  private nonisolated static func send(
    _ handle: UploadSource, size: Int64, from start: Progress, to drive: any CloudDrive, limit: (any CloudBandwidth)?, reading: (any CloudMemoryAccount)?,
    isClosing: Locked<Bool>, sent: @escaping @Sendable (Int64) -> Void, note: @escaping @Sendable (Progress) async -> Void, moved: (Progress) -> Void
  ) async throws -> CloudReceipt? {
    var place = start
    let isContinued = place.checkpoint != nil
    let writer = try await drive.write(to: place.path, size: size, resuming: place.checkpoint, progress: sent).limited(by: limit)
    do {
      var noted = await writer.start
      try await handle.seek(to: min(max(noted, 0), size))
      while true {
        try Task.checkCancellation()
        // Counted as a whole, also if less is read: that goes back once the writer lets go of the hold.
        let hold = try await room(in: reading)
        guard let chunk = try await handle.read(upToCount: Self.chunk), !chunk.isEmpty else {
          hold?.release(.max)
          break
        }
        if let hold { try await writer.write(chunk, counted: hold) } else { try await writer.write(chunk) }
        guard let checkpoint = await writer.checkpoint(), checkpoint.offset > noted else { continue }
        noted = checkpoint.offset
        place.checkpoint = checkpoint
        moved(place)
        await note(place)
      }
      try await writer.finish()
      return await writer.receipt
    } catch {
      let checkpoint = await writer.checkpoint()
      if isContinued, case CloudError.notFound = error {
        // The service only keeps unfinished files for a while, so it starts again.
        place.checkpoint = nil
        moved(place)
        await note(place)
        throw CloudError.busy
      }
      if let checkpoint, isClosing.withLock({ $0 }) || (error as? CloudError)?.isTemporary == true {
        place.checkpoint = checkpoint
        moved(place)
        await note(place)
      } else {
        place.checkpoint = nil
        moved(place)
        await note(place)
        await Task.detached { await writer.cancel() }.value
      }
      throw error
    }
  }

  /// Counts the next chunk before it's read, if the app counts memory at all.
  private nonisolated static func room(in reading: (any CloudMemoryAccount)?) async throws -> (any CloudMemoryHold)? {
    guard let reading else { return nil }
    if let hold = await reading.hold(chunk) { return hold }
    try Task.checkCancellation()
    throw CloudError.notEnoughMemory(Int64(chunk))
  }
}

/// Where a file is with the upload limit: waiting for its turn, or it got its last one then.
private enum LimitTurn: Sendable {
  case waiting
  case got(ContinuousClock.Instant)

  /// Whether it waits now, or got its turn less than a second before `now`: either way it hasn't stalled.
  func isRecent(at now: ContinuousClock.Instant) -> Bool {
    switch self {
    case .waiting: true
    case .got(let instant): now - instant <= .seconds(1)
    }
  }
}

/// The upload limit as one file takes its turns in it, noting while it waits for one (`CloudUploads.networkMoved`).
private struct LimitTurns: CloudBandwidth {
  let limit: any CloudBandwidth
  let id: UUID
  let turns: Locked<[UUID: LimitTurn]>

  func take(_ bytes: Int) async {
    turns.withLock { $0[id] = .waiting }
    await limit.take(bytes)
    turns.withLock { $0[id] = .got(.now) }
  }
}
