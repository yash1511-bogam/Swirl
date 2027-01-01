import CloudStorage
import Foundation
import Observation

/// A folder on this device kept in step with a folder in cloud storage, in one direction. What happens is planned first
/// (`SyncPlanner`), and the plan can be looked at before it runs. Files are only replaced or deleted at the destination when
/// the person turned that on, never by default. What was in step the last time is kept, so only changes go.
struct SyncPair: Codable, Identifiable, Hashable {
  enum Direction: String, Codable, CaseIterable, Identifiable {
    /// From this device to the cloud.
    case upload
    /// From the cloud to this device.
    case download

    var id: String { rawValue }
    var title: String {
      switch self {
      case .upload: String(localized: "From this device to the cloud")
      case .download: String(localized: "From the cloud to this device")
      }
    }
  }

  enum Schedule: String, Codable, CaseIterable, Identifiable {
    case manual, hourly, everySixHours, daily

    var id: String { rawValue }
    var interval: TimeInterval? {
      switch self {
      case .manual: nil
      case .hourly: 3600
      case .everySixHours: 6 * 3600
      case .daily: 86_400
      }
    }
    var title: String {
      switch self {
      case .manual: String(localized: "Only by hand")
      case .hourly: String(localized: "Every hour")
      case .everySixHours: String(localized: "Every six hours")
      case .daily: String(localized: "Every day")
      }
    }
  }

  var id = UUID()
  /// The folder on this device, and what opens it again after the app was closed.
  var folder: URL
  var access: Data?
  var cloud: CloudLocation
  var direction: Direction
  var options = SyncOptions()
  var schedule = Schedule.manual
  var lastRun: Date?
  /// What the last run did, or why it couldn't.
  var lastResult: String?
  var lastFailed = false
  var state = SyncState()

  var name: String { folder.lastPathComponent }
}

/// How far a sync that's running got.
struct SyncProgress: Equatable, Sendable {
  var done = 0
  var total = 0
  var bytes: Int64 = 0
  var totalBytes: Int64 = 0
  var current: String?
  var fraction: Double { totalBytes > 0 ? min(Double(bytes) / Double(totalBytes), 1) : total > 0 ? Double(done) / Double(total) : 0 }
}

@Observable
@MainActor
final class CloudSync {
  private(set) var pairs: [SyncPair] = []
  /// The preview of each, from when it was asked for, until it runs or its settings change.
  private(set) var plans: [UUID: SyncPlan] = [:]
  private(set) var planning: Set<UUID> = []
  private(set) var progress: [UUID: SyncProgress] = [:]
  /// Why a preview couldn't be made.
  private(set) var problems: [UUID: String] = [:]
  /// Whether scheduled syncs may start now: the queue's conditions, such as mobile data, the battery and time plans, let
  /// transfers go.
  @ObservationIgnored var mayStart: @MainActor () -> Bool = { true }
  /// The paired server whose folders this copy shows, or nil for this device's own (ServerMirror+Lists.swift). Every change
  /// goes there; the folders are the server's, and nothing here reads or writes them.
  @ObservationIgnored weak var server: ServerMirrorLists?
  /// In a server's copy: which of its syncs run, and how many steps of each kind its plans have.
  private(set) var serverRunning: Set<UUID> = []
  private(set) var totals: [UUID: SyncPlanTotals] = [:]
  /// Which of this device's own syncs run now. Unlike the tasks it's observed, so that the screens and what keeps the device
  /// awake follow it (WorkMonitor.swift).
  private(set) var syncing: Set<UUID> = []

  @ObservationIgnored private var work: [UUID: Task<Void, Never>] = [:]
  @ObservationIgnored private var previewing: [UUID: Task<Void, Never>] = [:]
  @ObservationIgnored private var timer: Task<Void, Never>?
  @ObservationIgnored private var saving: Task<Void, Never>?
  @ObservationIgnored private let cloud: CloudStore
  @ObservationIgnored private let storageURL: URL

  init(cloud: CloudStore, storageURL: URL) {
    self.cloud = cloud
    self.storageURL = storageURL
  }

  /// Opens what was saved, and starts looking for scheduled syncs once a minute.
  func start() {
    // A pair that can't be read, such as one of a later version, leaves the file put aside, and the others still go.
    if pairs.isEmpty, let saved = SavedList.load([SyncPair].self, from: storageURL) {
      pairs = saved.map { pair in
        var pair = pair
        if let opened = pair.access.flatMap(FolderAccess.open) { pair.folder = opened }
        return pair
      }
    }
    guard timer == nil else { return }
    timer = Task { [weak self] in
      await self?.cloud.load()
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(60))
        self?.runScheduled()
      }
    }
  }

  func stop() {
    timer?.cancel()
    timer = nil
    for task in work.values { task.cancel() }
    for task in previewing.values { task.cancel() }
    write()
  }

  func isRunning(_ id: UUID) -> Bool { server == nil ? syncing.contains(id) : serverRunning.contains(id) }

  /// Whether any of this device's own folders are being synced now. A server's, in its copy, are the server's work.
  var isSyncing: Bool { server == nil && !syncing.isEmpty }

  /// What the paired server has, in the copy that shows it. This device's own store never gets it.
  func show(
    server pairs: [SyncPair], plans: [UUID: SyncPlan], totals: [UUID: SyncPlanTotals], planning: Set<UUID>, running: Set<UUID>,
    progress: [UUID: SyncProgress], problems: [UUID: String]
  ) {
    if pairs != self.pairs { self.pairs = pairs }
    if plans != self.plans { self.plans = plans }
    if totals != self.totals { self.totals = totals }
    if planning != self.planning { self.planning = planning }
    if running != serverRunning { serverRunning = running }
    if progress != self.progress { self.progress = progress }
    if problems != self.problems { self.problems = problems }
  }

  /// - Returns: Its identifier.
  @discardableResult
  func add(folder: URL, cloud location: CloudLocation, direction: SyncPair.Direction, options: SyncOptions, schedule: SyncPair.Schedule) -> UUID {
    // A folder on the server, which it names itself once it has it.
    if let server {
      server.addSync(folder: folder.path, cloud: location, direction: direction, options: options, schedule: schedule)
      return UUID()
    }
    let pair = SyncPair(folder: folder, access: FolderAccess.bookmark(for: folder), cloud: location, direction: direction, options: options, schedule: schedule)
    pairs.append(pair)
    save()
    return pair.id
  }

  /// Another choice makes another plan.
  func update(_ id: UUID, options: SyncOptions? = nil, schedule: SyncPair.Schedule? = nil) {
    if let server { return server.updateSync(id, options: options, schedule: schedule) }
    guard let index = pairs.firstIndex(where: { $0.id == id }) else { return }
    if let options { pairs[index].options = options }
    if let schedule { pairs[index].schedule = schedule }
    plans[id] = nil
    save()
  }

  /// Forgets it. Nothing is deleted on either side.
  func remove(_ id: UUID) {
    if let server { return server.removeSync(id) }
    cancel(id)
    pairs.removeAll { $0.id == id }
    plans[id] = nil
    problems[id] = nil
    save()
  }

  func cancel(_ id: UUID) {
    if let server { return server.cancelSync(id) }
    work[id]?.cancel()
    previewing[id]?.cancel()
  }

  /// Looks at both sides and works out what would happen, without changing anything.
  func preview(_ id: UUID) {
    if let server { return server.previewSync(id) }
    guard let pair = pairs.first(where: { $0.id == id }), previewing[id] == nil, work[id] == nil else { return }
    guard let drive = cloud.drive(pair.cloud.account) else {
      problems[id] = CloudError.connectionRemoved.localizedDescription
      return
    }
    planning.insert(id)
    problems[id] = nil
    previewing[id] = Task {
      // Stopping this stops the looking as well.
      let looking = Task.detached { try await Self.sides(of: pair, on: drive) }
      let result = await withTaskCancellationHandler { await looking.result } onCancel: { looking.cancel() }
      planning.remove(id)
      previewing[id] = nil
      switch result {
      case .success(let sides):
        plans[id] = SyncPlanner.plan(source: sides.source, destination: sides.destination, state: pair.state, options: pair.options)
      case .failure(let error):
        if !(error is CancellationError) { problems[id] = error.localizedDescription }
      }
    }
  }

  /// Runs it now. It plans again first, so that what changed since the preview counts too.
  /// - Parameter confirmed: The person said yes to replacing and deleting what the plan shows. Without that, only copies go.
  func run(_ id: UUID, confirmed: Bool) {
    if let server { return server.runSync(id, confirmed: confirmed) }
    guard let pair = pairs.first(where: { $0.id == id }), work[id] == nil else { return }
    guard let drive = cloud.drive(pair.cloud.account) else {
      finish(id, result: CloudError.connectionRemoved.localizedDescription, failed: true, state: nil)
      return
    }
    var options = pair.options
    if !confirmed {
      options.replacesChanged = false
      options.mirrorsDeletions = false
    }
    progress[id] = SyncProgress()
    problems[id] = nil
    let reported = Locked(Date.distantPast)
    let report: @Sendable (SyncProgress) -> Void = { [weak self] value in
      // Many small files would keep the window busy.
      let isDue = reported.withLock { last in
        guard value.done == value.total || last.timeIntervalSinceNow < -0.2 else { return false }
        last = .now
        return true
      }
      if isDue { Task { @MainActor in self?.progress[id] = value } }
    }
    // It counts as work from now until it's over, however it ends.
    syncing.insert(id)
    // What it sends shares the limit for everything this device sends to the cloud (CloudUploadLimit.swift).
    let limit = cloud.uploadLimit
    work[id] = Task {
      // `options` is a var, which a task that runs elsewhere may only take as a copy.
      let running = Task.detached { [options] in await Self.perform(pair, options: options, on: drive, limit: limit, report: report) }
      let outcome = await withTaskCancellationHandler { await running.value } onCancel: { running.cancel() }
      work[id] = nil
      syncing.remove(id)
      progress[id] = nil
      plans[id] = nil
      finish(id, result: outcome.summary, failed: outcome.failed > 0 || outcome.stopped != nil, state: outcome.state)
    }
  }

  private func finish(_ id: UUID, result: String, failed: Bool, state: SyncState?) {
    guard let index = pairs.firstIndex(where: { $0.id == id }) else { return }
    pairs[index].lastRun = .now
    pairs[index].lastResult = result
    pairs[index].lastFailed = failed
    if let state { pairs[index].state = state }
    save()
  }

  /// Starts those whose time has come, while the queue's conditions let transfers go. They replace and delete only what
  /// the person turned on for them.
  private func runScheduled() {
    guard mayStart() else { return }
    for pair in pairs {
      guard let interval = pair.schedule.interval, work[pair.id] == nil, previewing[pair.id] == nil else { continue }
      if let last = pair.lastRun, last.timeIntervalSinceNow > -interval { continue }
      run(pair.id, confirmed: true)
    }
  }

  // MARK: Saving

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
    SavedList.save(pairs.isEmpty ? nil : pairs, to: storageURL)
  }
}

// MARK: Running

extension CloudSync {
  struct Outcome: Sendable {
    var copied = 0, replaced = 0, deleted = 0, failed = 0
    /// Why it stopped before the end, if it did.
    var stopped: String?
    var firstProblem: String?
    var state: SyncState?

    var summary: String {
      if let stopped { return stopped }
      var text = String(localized: "Copied: \(copied) · Replaced: \(replaced) · Deleted: \(deleted)")
      if failed > 0 { text += " · " + String(localized: "Not synced: \(failed)") + (firstProblem.map { ". " + $0 } ?? "") }
      return text
    }
  }

  /// Both sides as they are now, by their paths inside the two folders: the source first.
  nonisolated static func sides(of pair: SyncPair, on drive: any CloudDrive) async throws -> (source: [SyncEntry], destination: [SyncEntry]) {
    let local = try localEntries(pair.folder, includesHidden: pair.options.includesHidden)
    let remote = try await cloudEntries(pair.cloud.path, on: drive)
    return pair.direction == .upload ? (local, remote) : (remote, local)
  }

  /// The files in a folder on this device and the folders inside it, without links.
  nonisolated static func localEntries(_ root: URL, includesHidden: Bool) throws -> [SyncEntry] {
    let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
    guard FileManager.default.fileExists(atPath: root.path),
      let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: includesHidden ? [] : [.skipsHiddenFiles])
    else { throw CloudError.fileMissing(root.lastPathComponent) }
    let base = root.path.hasSuffix("/") ? root.path : root.path + "/"
    var entries: [SyncEntry] = []
    while let url = walker.nextObject() as? URL {
      let values = try? url.resourceValues(forKeys: Set(keys))
      guard values?.isRegularFile == true, values?.isSymbolicLink != true, url.path.hasPrefix(base) else { continue }
      let path = String(url.path.dropFirst(base.count))
      guard path.split(separator: "/").allSatisfy({ CloudPath.isValidName(String($0)) }) else { continue }
      entries.append(SyncEntry(path: path, size: Int64(values?.fileSize ?? 0), modified: values?.contentModificationDate))
      if entries.count > CloudWalk.most { throw CloudError.tooManyFiles(CloudWalk.most) }
    }
    return entries
  }

  /// The files in a cloud folder and the folders inside it. A folder that isn't there yet has none.
  nonisolated static func cloudEntries(_ folder: String, on drive: any CloudDrive) async throws -> [SyncEntry] {
    let all: [CloudItem]
    do { all = try await drive.everything(in: folder) } catch CloudError.notFound { return [] }
    let start = folder.isEmpty ? 0 : folder.count + 1
    return all.filter { !$0.isFolder && $0.path.count > start }.map { SyncEntry(path: String($0.path.dropFirst(start)), size: $0.size ?? 0, modified: $0.modified) }
  }

  /// Plans once more and does what the plan says, one file after another. A problem with one file doesn't stop the others,
  /// unless it's one that every file would have, such as the sign-in or a full storage.
  /// - Parameter limit: What the files it sends take their bytes from, the limit for everything this device sends to the cloud.
  nonisolated static func perform(
    _ pair: SyncPair, options: SyncOptions, on drive: any CloudDrive, limit: (any CloudBandwidth)? = nil,
    report: @escaping @Sendable (SyncProgress) -> Void
  ) async -> Outcome {
    var outcome = Outcome()
    var state = pair.state
    do {
      let both = try await sides(of: pair, on: drive)
      let plan = SyncPlanner.plan(source: both.source, destination: both.destination, state: state, options: options)
      let steps = plan.steps.filter { $0.action != .leave }
      for step in plan.steps where step.action == .leave { SyncPlanner.settle(step, arrived: nil, in: &state) }
      var progress = SyncProgress(total: steps.count, totalBytes: plan.bytes)
      report(progress)
      for step in steps {
        try Task.checkCancellation()
        progress.current = CloudPath.name(step.path)
        report(progress)
        do {
          let before = progress
          let arrived = try await perform(step, of: pair, on: drive, limit: limit) { sent in
            var now = before
            now.bytes += sent
            report(now)
          }
          SyncPlanner.settle(step, arrived: arrived, in: &state)
          switch step.action {
          case .copy: outcome.copied += 1
          case .replace: outcome.replaced += 1
          case .delete: outcome.deleted += 1
          case .leave: break
          }
        } catch is CancellationError {
          throw CancellationError()
        } catch {
          outcome.failed += 1
          if outcome.firstProblem == nil { outcome.firstProblem = error.localizedDescription }
          // Every other file would fail the same way.
          if CloudProblem(error) != .other { throw error }
        }
        progress.done += 1
        progress.bytes += step.bytes
        report(progress)
      }
      SyncPlanner.tidy(&state, source: both.source, destination: both.destination)
      // Services say when a file changed only once it's there. Noting that lets the next run see changes of the same size.
      if pair.direction == .upload, outcome.copied + outcome.replaced > 0, let after = try? await cloudEntries(pair.cloud.path, on: drive) {
        let listed = Dictionary(after.map { (SyncState.key($0.path), $0) }) { first, _ in first }
        for (key, record) in state.records where record.destination.modified == nil {
          if let found = listed[SyncState.key(record.destination.path)], found.size == record.destination.size { state.records[key]?.destination = found }
        }
      }
    } catch is CancellationError {
      outcome.stopped = String(localized: "Stopped. What was synced until then is kept.")
    } catch {
      outcome.stopped = error.localizedDescription
    }
    outcome.state = state
    return outcome
  }

  /// One step. Returns how the file is at the destination afterwards, for a copy or a replacement.
  private nonisolated static func perform(
    _ step: SyncStep, of pair: SyncPair, on drive: any CloudDrive, limit: (any CloudBandwidth)?, sent: @escaping @Sendable (Int64) -> Void
  ) async throws -> SyncEntry? {
    switch (pair.direction, step.action) {
    case (.upload, .copy):
      guard let source = step.source else { return nil }
      let target = CloudPath.join(pair.cloud.path, source.path)
      let receipt = try await drive.upload(pair.folder.appending(path: source.path), to: target, within: limit, progress: sent)
      // Where it really is: a service can give it another free name at the end, if something took this one meanwhile.
      let start = pair.cloud.path.isEmpty ? 0 : pair.cloud.path.count + 1
      return SyncEntry(path: receipt.map { String($0.path.dropFirst(start)) } ?? source.path, size: receipt?.size ?? source.size)
    case (.upload, .replace):
      guard let source = step.source, let old = step.destination else { return nil }
      return try await replace(old, with: pair.folder.appending(path: source.path), in: pair.cloud.path, on: drive, limit: limit, sent: sent)
    case (.upload, .delete):
      guard let old = step.destination, let now = try await cloudEntry(old.path, in: pair.cloud.path, on: drive) else { return nil }
      try check(old, against: now)
      try await drive.delete(CloudItem(path: CloudPath.join(pair.cloud.path, old.path), isFolder: false))
      return nil
    case (.download, .copy):
      guard let source = step.source else { return nil }
      return try await download(source, from: pair.cloud.path, on: drive, into: pair.folder, replacing: nil, sent: sent)
    case (.download, .replace):
      guard let source = step.source, let old = step.destination else { return nil }
      return try await download(source, from: pair.cloud.path, on: drive, into: pair.folder, replacing: old, sent: sent)
    case (.download, .delete):
      guard let old = step.destination, let now = localEntry(old.path, in: pair.folder) else { return nil }
      try check(old, against: now)
      try discard(pair.folder.appending(path: old.path))
      return nil
    case (_, .leave): return nil
    }
  }

  /// A file at the destination is only replaced or deleted as the plan saw it. One that changed since, such as on another
  /// device while a long run went on, is left alone, and the next run looks at it again.
  private nonisolated static func check(_ planned: SyncEntry, against now: SyncEntry?) throws {
    guard let now, now.size == planned.size else { throw CloudError.changedMeanwhile(planned.path) }
    // As in the plan: FAT and FTP keep times to two seconds.
    if let then = planned.modified, let modified = now.modified, abs(modified.timeIntervalSince(then)) > 2 { throw CloudError.changedMeanwhile(planned.path) }
  }

  /// A file in the cloud folder as it is now, by its path inside the folder. Nil if it isn't there.
  private nonisolated static func cloudEntry(_ path: String, in folder: String, on drive: any CloudDrive) async throws -> SyncEntry? {
    let target = CloudPath.join(folder, path)
    let items: [CloudItem]
    do { items = try await drive.list(CloudPath.parent(target)) } catch CloudError.notFound { return nil }
    return items.first { $0.path == target && !$0.isFolder }.map { SyncEntry(path: path, size: $0.size ?? 0, modified: $0.modified) }
  }

  /// A file in the folder on this device as it is now. Nil if it isn't there.
  private nonisolated static func localEntry(_ path: String, in root: URL) -> SyncEntry? {
    let values = try? root.appending(path: path).resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
    guard let values, values.isRegularFile == true else { return nil }
    return SyncEntry(path: path, size: Int64(values.fileSize ?? 0), modified: values.contentModificationDate)
  }

  /// Sends the new version next to the old one first. Only once it arrived whole, the old one is deleted, to the service's
  /// bin where it has one, and the new one gets its name. Nothing is lost if anything goes wrong on the way.
  private nonisolated static func replace(
    _ old: SyncEntry, with file: URL, in folder: String, on drive: any CloudDrive, limit: (any CloudBandwidth)?, sent: @escaping @Sendable (Int64) -> Void
  ) async throws -> SyncEntry {
    let target = CloudPath.join(folder, old.path)
    try check(old, against: try await cloudEntry(old.path, in: folder, on: drive))
    guard drive.capabilities.contains(.rename) else {
      try await drive.delete(CloudItem(path: target, isFolder: false))
      let receipt = try await drive.upload(file, to: target, within: limit, progress: sent)
      return SyncEntry(path: old.path, size: receipt?.size ?? old.size)
    }
    let beside = try await drive.freeName(like: target)
    let receipt = try await drive.upload(file, to: beside, within: limit, progress: sent)
    let arrived = CloudItem(path: receipt?.path ?? beside, isFolder: false, size: receipt?.size)
    try await drive.delete(CloudItem(path: target, isFolder: false))
    _ = try await drive.rename(arrived, to: CloudPath.name(target))
    return SyncEntry(path: old.path, size: receipt?.size ?? 0)
  }

  /// Reads a file into a hidden one next to where it goes, and gives it its name once all of it is there. A file that has
  /// the name is only moved to the Trash, or deleted where there's none, when it's the one being replaced.
  private nonisolated static func download(
    _ source: SyncEntry, from folder: String, on drive: any CloudDrive, into root: URL, replacing old: SyncEntry?,
    sent: @escaping @Sendable (Int64) -> Void
  ) async throws -> SyncEntry {
    let target = root.appending(path: old?.path ?? source.path)
    let parent = target.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    let part = parent.appending(path: ".\(target.lastPathComponent).\(UUID().uuidString.prefix(8)).part")
    guard FileManager.default.createFile(atPath: part.path, contents: nil), let output = try? FileHandle(forWritingTo: part) else {
      throw CloudError.fileMissing(target.lastPathComponent)
    }
    let item = CloudItem(path: CloudPath.join(folder, source.path), isFolder: false, size: source.size, modified: source.modified)
    let reader = CloudFileReader(item, on: drive, size: source.size)
    do {
      var count: Int64 = 0
      while true {
        try Task.checkCancellation()
        let chunk = try await reader.read(upTo: 1 << 20)
        if chunk.isEmpty { break }
        try output.write(contentsOf: chunk)
        count += Int64(chunk.count)
        sent(count)
      }
      try output.synchronize()
      try output.close()
      await reader.close()
      guard count == source.size else { throw CloudError.changedMeanwhile(source.path) }
      if let old, FileManager.default.fileExists(atPath: target.path) {
        try check(old, against: localEntry(old.path, in: root))
        try discard(target)
      }
      // Fails if something took the name meanwhile, which is then left alone.
      try FileManager.default.moveItem(at: part, to: target)
    } catch {
      try? output.close()
      await reader.close()
      try? FileManager.default.removeItem(at: part)
      throw error
    }
    let values = try? target.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
    return SyncEntry(path: old?.path ?? source.path, size: Int64(values?.fileSize ?? Int(source.size)), modified: values?.contentModificationDate)
  }

  /// To the Trash on the Mac. iPhones, iPads and Android have none for the files of an app, so it's deleted there.
  nonisolated static func discard(_ file: URL) throws {
    #if os(macOS)
    try FileManager.default.trashItem(at: file, resultingItemURL: nil)
    #else
    try FileManager.default.removeItem(at: file)
    #endif
  }

  /// Whether deleting a file on this device puts it in a Trash.
  nonisolated static var hasTrash: Bool {
    #if os(macOS)
    true
    #else
    false
    #endif
  }
}

/// Words that the sync's screens share on the Mac and the iPhone.
enum SyncWords {
  static func total(_ plan: SyncPlan) -> String {
    String(localized: "To copy: \(ByteCountFormatter.string(fromByteCount: plan.bytes, countStyle: .file))")
  }

  /// Whether deleting at the destination puts files in a bin there. Nil when nothing would be deleted.
  @MainActor
  static func deletesToTrash(_ pair: SyncPair?, cloud: CloudStore) -> Bool {
    guard let pair else { return false }
    return pair.direction == .upload ? cloud.drive(pair.cloud.account)?.capabilities.contains(.trash) == true : CloudSync.hasTrash
  }

  static func confirmation(_ plan: SyncPlan, deletesToTrash: Bool) -> String {
    var parts: [String] = []
    if !plan.replacements.isEmpty { parts.append(String(localized: "Files replaced: \(plan.replacements.count).")) }
    if !plan.deletions.isEmpty {
      parts.append(
        deletesToTrash
          ? String(localized: "Files moved to the Trash: \(plan.deletions.count).") : String(localized: "Files deleted for good: \(plan.deletions.count)."))
    }
    return parts.joined(separator: " ")
  }

  static func optionsFooter(direction: SyncPair.Direction, deletesToTrash: Bool?) -> String {
    var text = String(localized: "Both are off unless you turn them on. A file that changed at the destination is never replaced, and what Swirl didn’t put there is never deleted.")
    if deletesToTrash == false { text += " " + String(localized: "This device has no Trash for these files, so deleted ones are gone for good.") }
    return text
  }
}
