import CloudStorage
import Foundation
import Observation

/// Files from this device on their way to the cloud, one after another. The list is saved, so what's left goes on the next
/// time the app opens, from where it got to if the service can do that.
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
    var name: String { CloudPath.name(location.path) }
    /// What opens the file again after the app was closed: which of the bookmarks, and where in it the file is.
    fileprivate var access: UUID?
    fileprivate var inside: String?
    /// How far it got. Some services put an address in it that lets anyone add to the upload, so it's encrypted.
    fileprivate var progress: Data?
    /// Whether the problem may pass by itself, and how often it came back.
    fileprivate var retries: Int?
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
  }

  private(set) var items: [Item] = []
  /// Goes up with every finished file, so the browser knows to look again.
  private(set) var finished = 0
  /// Called for each file that isn't needed for uploading anymore.
  @ObservationIgnored var onDone: ((URL) -> Void)?
  @ObservationIgnored private var access: [UUID: Data] = [:]
  @ObservationIgnored private var saving: Task<Void, Never>?
  @ObservationIgnored private var task: Task<Void, Never>?
  @ObservationIgnored private var current: (id: UUID, task: Task<Void, any Error>)?
  /// Set when the app closes: then what was sent stays, to be continued.
  @ObservationIgnored private let isClosing = Locked(false)
  @ObservationIgnored private let cloud: CloudStore
  @ObservationIgnored private let storageURL: URL

  init(cloud: CloudStore, storageURL: URL) {
    self.cloud = cloud
    self.storageURL = storageURL
  }

  /// Goes on with what was left the last time.
  func start() {
    guard items.isEmpty, let data = try? Data(contentsOf: storageURL), let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return }
    access = saved.access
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
    isClosing.withLock { $0 = true }
    let running = current?.task
    task?.cancel()
    running?.cancel()
    _ = await running?.result
    write()
  }

  func items(in account: UUID) -> [Item] { items.filter { $0.location.account == account } }

  /// Adds files, and folders with everything in them.
  func add(_ urls: [URL], to folder: CloudLocation) {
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

  func retry(_ id: UUID) {
    update(id) {
      $0.problem = nil
      $0.retries = nil
    }
    save()
    run()
  }

  /// Nothing that lost its connection has to wait any longer.
  func networkRestored() {
    for item in items where item.problem != nil && item.retries != nil { update(item.id) { $0.problem = nil } }
    run()
  }

  func remove(_ id: UUID) {
    if current?.id == id { current?.task.cancel() }
    guard let item = items.first(where: { $0.id == id }) else { return }
    items.removeAll { $0.id == id }
    onDone?(item.file)
    save()
    if current?.id != id { discard(item) }
  }

  func removeAll(in account: UUID) { for item in items(in: account) { remove(item.id) } }

  /// Parts that were already sent would stay, and be charged for, without being seen.
  private func discard(_ item: Item) {
    guard let progress = Self.open(item.progress), let checkpoint = progress.checkpoint, let drive = cloud.drive(item.location.account) else { return }
    Task.detached { await (try? drive.write(to: progress.path, size: progress.size, resuming: checkpoint) { _ in })?.cancel() }
  }

  private func run() {
    guard task == nil, !isClosing.withLock({ $0 }) else { return }
    task = Task {
      await cloud.load()
      while !Task.isCancelled, let item = items.first(where: { $0.problem == nil }) { await upload(item) }
      task = nil
    }
  }

  private func upload(_ item: Item) async {
    guard let drive = cloud.drive(item.location.account) else {
      // Its connection was removed, unless none of them could be opened.
      guard let problem = cloud.vaultProblem else { return remove(item.id) }
      return update(item.id) { $0.problem = problem.localizedDescription }
    }
    let id = item.id, isClosing = isClosing, reported = Locked(Date.distantPast)
    let report: @Sendable (Int64) -> Void = { [weak self] sent in
      // Many small steps would keep the window busy.
      guard reported.withLock({ if $0.timeIntervalSinceNow < -0.15 { $0 = .now; return true } else { return false } }) else { return }
      Task { @MainActor in self?.update(id) { $0.sent = sent } }
    }
    let note: @Sendable (Progress) async -> Void = { [weak self] progress in await self?.note(progress, for: id) }
    let work = Task.detached { try await Self.send(item, to: drive, isClosing: isClosing, sent: report, note: note) }
    current = (id, work)
    do {
      try await work.value
      items.removeAll { $0.id == id }
      onDone?(item.file)
      finished += 1
    } catch {
      if !isClosing.withLock({ $0 }) { failed(id, error) }
    }
    current = nil
    save()
  }

  private func failed(_ id: UUID, _ error: any Error) {
    guard let item = items.first(where: { $0.id == id }) else { return }
    let isTemporary = (error as? CloudError)?.isTemporary == true, retries = (item.retries ?? 0) + 1
    update(id) {
      $0.problem = error.localizedDescription
      $0.retries = isTemporary ? retries : nil
    }
    guard isTemporary else { return }
    // Usually the network. It's tried again by itself, a little later each time.
    Task { [weak self] in
      try? await Task.sleep(for: .seconds(min(5 << min(retries, 6), 300)))
      guard let self, self.items.contains(where: { $0.id == id && $0.problem != nil && $0.retries == retries }) else { return }
      self.update(id) { $0.problem = nil }
      self.run()
    }
  }

  private func note(_ progress: Progress, for id: UUID) {
    update(id) { $0.progress = (try? JSONEncoder().encode(progress)).flatMap { try? SecretData.seal($0) } }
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
    if items.isEmpty { try? FileManager.default.removeItem(at: storageURL) } else if let data = try? JSONEncoder().encode(Saved(items: items, access: access)) {
      try? data.write(to: storageURL, options: .atomic)
    }
  }

  private nonisolated static func open(_ data: Data?) -> Progress? {
    data.flatMap { try? SecretData.open($0) }.flatMap { try? JSONDecoder().decode(Progress.self, from: $0) }
  }

  // MARK: Sending

  private nonisolated static func send(
    _ item: Item, to drive: any CloudDrive, isClosing: Locked<Bool>, sent: @escaping @Sendable (Int64) -> Void,
    note: @escaping @Sendable (Progress) async -> Void
  ) async throws {
    guard let handle = try? FileHandle(forReadingFrom: item.file), let end = try? handle.seekToEnd() else { throw CloudError.fileMissing(item.name) }
    defer { try? handle.close() }
    let size = Int64(end), modified = (try? FileManager.default.attributesOfItem(atPath: item.file.path))?[.modificationDate] as? Date
    var progress = open(item.progress)
    // Someone worked on it since. The beginning that was sent doesn't belong to the rest anymore.
    let isSame = progress?.size == size && progress?.modified == modified
    if !isSame { progress?.checkpoint = nil }

    let parent = CloudPath.parent(item.location.path)
    let there: [CloudItem]
    do { there = try await drive.list(parent) } catch CloudError.notFound { there = [] }
    // All of it had arrived when the app was closed, just before that could be noted.
    if isSame, let progress, there.contains(where: { $0.path == progress.path && !$0.isFolder && $0.size == size }) { return }
    var place = progress ?? Progress(path: "", size: size)
    if place.checkpoint == nil {
      let path = CloudPath.join(parent, CloudPath.available(item.name, among: there.map(\.name)))
      place = Progress(path: path, size: size, modified: modified)
      await note(place)
    }

    let isContinued = place.checkpoint != nil
    let writer = try await drive.write(to: place.path, size: size, resuming: place.checkpoint, progress: sent)
    do {
      var noted = await writer.start
      try handle.seek(toOffset: UInt64(min(max(noted, 0), size)))
      while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty {
        try Task.checkCancellation()
        try await writer.write(chunk)
        guard let checkpoint = await writer.checkpoint(), checkpoint.offset > noted else { continue }
        noted = checkpoint.offset
        place.checkpoint = checkpoint
        await note(place)
      }
      try await writer.finish()
    } catch {
      let checkpoint = await writer.checkpoint()
      if isContinued, case CloudError.notFound = error {
        // The service only keeps unfinished files for a while, so it starts again.
        place.checkpoint = nil
        await note(place)
        throw CloudError.busy
      }
      if let checkpoint, isClosing.withLock({ $0 }) || (error as? CloudError)?.isTemporary == true {
        place.checkpoint = checkpoint
        await note(place)
      } else {
        place.checkpoint = nil
        await note(place)
        await Task.detached { await writer.cancel() }.value
      }
      throw error
    }
  }
}
