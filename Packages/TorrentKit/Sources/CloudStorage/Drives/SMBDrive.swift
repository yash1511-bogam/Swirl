import Foundation
import NetworkRoute

/// A shared folder on a computer or NAS, with Swirl's own SMB client (`SMB/`): SMB 2 and 3, signed in with NTLMv2, every
/// message signed, and encrypted where the server can. It's meant for the home network. From elsewhere, it goes through a VPN.
///
/// It goes the way the route says for SMB, and the connection closes by itself once that's no longer the way. Files
/// are written as ".part" until they're complete, and only then get their name, which nothing that's there ever loses.
final class SMBDrive: CloudDrive {
  typealias Dial = @Sendable (SMBTarget) async throws -> any SMBLink

  private let connection: Connection

  /// - Parameter dial: How to reach the server. Tests hand over a server in the same process.
  init(_ account: CloudAccount, router: NetworkRouter = .shared, dial: Dial? = nil) {
    connection = Connection(account, router: router, dial: dial ?? { try await SMBDrive.dial($0, router: router) })
  }

  static func dial(_ target: SMBTarget, router: NetworkRouter) async throws -> any SMBLink {
    do {
      return try await router.connect(.smb, to: target.host, port: target.port, timeout: .seconds(15), waitingAtMost: .seconds(20))
    } catch {
      throw CloudError.from(route: error, host: target.host)
    }
  }

  /// Connects when needed, and again when the connection was lost since.
  private actor Connection {
    private let account: CloudAccount
    private let router: NetworkRouter
    private let dial: Dial
    /// The same for every connection of this drive, as servers expect.
    private let guid = SMBText.random(16)
    private var share: SMBShare?
    private var opening: Task<SMBShare, any Error>?

    init(_ account: CloudAccount, router: NetworkRouter, dial: @escaping Dial) {
      self.account = account
      self.router = router
      self.dial = dial
    }

    func ready() async throws -> SMBShare {
      if let share, !share.isClosed { return share }
      if let opening { return try await opening.value }
      let task = Task { [account, router, dial, guid] in
        let target = try SMBTarget(account)
        let link = try await dial(target)
        let host = target.host
        let (connection, tree) = try await SMBConnection.open(target, over: link, guid: guid) { router.refusal(.smb, to: host) ?? .offline }
        return SMBShare(connection, tree: tree, base: target.folder)
      }
      opening = task
      defer { opening = nil }
      let opened = try await task.value
      share = opened
      return opened
    }

    func close() {
      share?.close()
      share = nil
    }
  }

  /// In the cloud's words, for something called `name`.
  private func run<T: Sendable>(_ name: String, _ body: () async throws -> T) async throws -> T {
    do { return try await body() } catch let error as SMBError { throw error.cloud(name) }
  }

  /// For what only looks: after a connection was lost since it was last used, once more on a new one.
  private func reading<T: Sendable>(_ name: String, _ body: @Sendable (SMBShare) async throws -> T) async throws -> T {
    try await run(name) {
      let share = try await connection.ready()
      do { return try await body(share) } catch {
        // Only a connection that was lost, not one that something was wrong with, such as an answer that was changed.
        let problem = (error as? SMBError)?.cloud("") ?? error as? CloudError
        guard share.isClosed, !Task.isCancelled, problem?.isTemporary == true else { throw error }
        return try await body(try await connection.ready())
      }
    }
  }

  func list(_ folder: String) async throws -> [CloudItem] {
    try await reading(CloudPath.name(folder)) { share in
      do { return try await share.list(folder) } catch SMBError.status(SMBStatus.notADirectory) { throw SMBError.status(SMBStatus.objectPathNotFound) }
    }
  }

  func createFolder(_ path: String) async throws { try await run(CloudPath.name(path)) { try await connection.ready().makeFolders(path) } }

  func delete(_ item: CloudItem) async throws {
    try await run(item.name) { try await remove(item, from: try await connection.ready(), depth: 0) }
  }

  private func remove(_ item: CloudItem, from share: SMBShare, depth: Int) async throws {
    if item.isFolder {
      guard depth < 128 else { throw CloudError.invalidName }
      for child in try await share.list(item.path) { try await remove(child, from: share, depth: depth + 1) }
    }
    try await share.remove(item.path, isFolder: item.isFolder)
  }

  func read(_ item: CloudItem, range: Range<Int64>) async throws -> Data { try await readVersioned(item, range: range).data }

  /// With the size and the time of the last change that opening the file says, so that every read says its version.
  func readVersioned(_ item: CloudItem, range: Range<Int64>) async throws -> CloudBytes {
    guard !range.isEmpty, range.lowerBound >= 0 else { return CloudBytes(data: Data()) }
    return try await reading(item.name) { share in
      let handle = try await share.create(
        item.path, access: SMBShare.Access.readData | SMBShare.Access.readAttributes | SMBShare.Access.synchronize, disposition: SMBShare.Disposition.open,
        options: SMBShare.Options.file)
      do {
        let data = try await Self.read(share, handle, range)
        await share.release(handle)
        return CloudBytes(data: data, version: CloudVersion(modified: handle.modified.map { "\($0.timeIntervalSince1970)" }, size: handle.size))
      } catch {
        await share.release(handle)
        throw error
      }
    }
  }

  /// A few blocks at a time. A block that comes back short is where the file ends.
  private static func read(_ share: SMBShare, _ handle: SMBShare.Handle, _ range: Range<Int64>) async throws -> Data {
    let end = min(range.upperBound, max(handle.size, range.lowerBound)), block = Int64(share.block)
    guard end > range.lowerBound else { return Data() }
    let starts = Array(stride(from: range.lowerBound, to: end, by: Int(block)))
    return try await withThrowingTaskGroup(of: (Int64, Data).self) { group in
      var output = Data(count: Int(end - range.lowerBound)), shortest = end, next = 0
      func add() {
        let start = starts[next]
        next += 1
        group.addTask { (start, try await share.read(handle, at: start, count: Int(min(block, end - start)))) }
      }
      while next < min(starts.count, 4) { add() }
      while let (start, data) = try await group.next() {
        let position = Int(start - range.lowerBound)
        output.replaceSubrange(position..<position + data.count, with: data)
        if Int64(data.count) < min(block, end - start) { shortest = min(shortest, start + Int64(data.count)) }
        if next < starts.count { add() }
      }
      return Data(output.prefix(Int(shortest - range.lowerBound)))
    }
  }

  func close() async { await connection.close() }
}

// MARK: - Uploads

extension SMBDrive {
  func write(
    to path: String, size: Int64?, resuming checkpoint: CloudCheckpoint?, progress: @escaping @Sendable (Int64) -> Void
  ) async throws -> any CloudWriter {
    let name = CloudPath.name(path), unfinished = CloudPath.unfinished(path)
    return try await run(name) {
      let share = try await connection.ready()
      if checkpoint == nil {
        try await share.makeFolders(CloudPath.parent(path))
        // A link isn't in listings, so whoever chose the name can't know about it. Better to say so before sending anything.
        if try await share.exists(path) { throw CloudError.alreadyExists(name) }
        if let size, let space = try? await share.space(), size > space.available { throw CloudError.storageFull }
      }
      // Counted before anything is made on the server, which would stay there if there were no room.
      let memory = try await WriterMemory.open(need: SMBWriter.need)
      let handle: SMBShare.Handle
      do {
        // A new file is only made if nothing has its name, not even another upload on its way. One that's continued may
        // have been lost by the server, and then begins again.
        handle = try await share.create(
          unfinished, access: SMBShare.Access.writeData | SMBShare.Access.readAttributes | SMBShare.Access.writeAttributes | SMBShare.Access.synchronize,
          disposition: checkpoint == nil ? SMBShare.Disposition.create : SMBShare.Disposition.openIf, options: SMBShare.Options.file | SMBShare.Options.sequential,
          sharing: 0x1)
      } catch SMBError.status(SMBStatus.objectNameCollision) {
        memory.close()
        throw CloudError.alreadyExists(name)
      } catch {
        memory.close()
        throw error
      }
      // The end of what arrived before a connection broke may not be on the disk yet, so a little is sent again.
      let start = checkpoint.map { max(min($0.offset, handle.size) - 4 * 1_048_576, 0) } ?? 0
      return SMBWriter(share, path: path, handle: handle, start: start, memory: memory, progress: progress)
    }
  }
}

/// Sends a file a block at a time at its place, a few blocks on their way at once. It works out SHA-256 while sending, so
/// that reading the file back can be compared, and compares the size before the file gets its name.
private actor SMBWriter: CloudWriter {
  let start: Int64
  nonisolated let memoryNeed = SMBWriter.need
  private let share: SMBShare
  private let path: String
  private let unfinished: String
  private let handle: SMBShare.Handle
  private let progress: @Sendable (Int64) -> Void
  private let memory: WriterMemory
  /// What the blocks on their way, and their encrypted copies, take at most.
  private var room: Counted?
  private var offset: Int64
  private var arrived: Int64
  private var running: [(size: Int64, task: Task<Void, any Error>)] = []
  private var sums: Checksums
  private var isOver = false
  private(set) var receipt: CloudReceipt?
  private static let atOnce = 4
  static let need = (1 << 20) * atOnce * 2

  init(_ share: SMBShare, path: String, handle: SMBShare.Handle, start: Int64, memory: WriterMemory, progress: @escaping @Sendable (Int64) -> Void) {
    self.share = share
    self.path = path
    unfinished = CloudPath.unfinished(path)
    self.handle = handle
    self.start = start
    self.memory = memory
    self.progress = progress
    offset = start
    arrived = start
    sums = Checksums(start == 0 ? [.sha256] : [])
  }

  func write(_ data: Data) async throws {
    guard !isOver else { throw CancellationError() }
    do {
      if room == nil { room = try await memory.take(Self.need, waiting: true) }
      sums.update(data)
      let size = share.block
      var rest = data[...]
      while !rest.isEmpty {
        let block = Data(rest.prefix(size))
        rest = rest.dropFirst(block.count)
        while running.count >= Self.atOnce { try await collect() }
        let position = offset
        offset += Int64(block.count)
        running.append((Int64(block.count), Task { [share, handle] in try await share.write(handle, block, at: position) }))
      }
    } catch let error as SMBError {
      throw error.cloud(CloudPath.name(path))
    }
  }

  private func collect() async throws {
    guard let first = running.first else { return }
    try await first.task.value
    running.removeFirst()
    arrived += first.size
    progress(arrived)
  }

  func finish() async throws {
    guard !isOver else { throw CancellationError() }
    let name = CloudPath.name(path)
    do {
      while !running.isEmpty { try await collect() }
      try await share.flush(handle)
      // A file that was continued after a longer try ends where this one does.
      if try await share.size(handle) > offset { try await share.setSize(handle, offset) }
      let size = try await share.size(handle)
      try await share.close(handle)
      guard size == offset else {
        await share.removeUnfinished(unfinished)
        throw CloudError.damaged(name)
      }
      let place = try await publish()
      receipt = CloudReceipt(path: place, size: offset, verification: .sizeMatches, sha256: start == 0 ? sums.finalize()[.sha256] : nil)
      isOver = true
    } catch {
      room = nil
      memory.close()
      if let error = error as? SMBError { throw error.cloud(name) }
      throw error
    }
    room = nil
    memory.close()
  }

  /// Gives the file its name, never one that something else has. If that's taken by now, it gets another free one.
  private func publish() async throws -> String {
    var target = path, tried: [String] = []
    for _ in 0..<5 {
      do {
        try await share.rename(unfinished, to: target)
        return target
      } catch SMBError.status(SMBStatus.objectNameCollision) {
        tried.append(CloudPath.name(target))
        let parent = CloudPath.parent(target), there = (try? await share.list(parent)) ?? []
        target = CloudPath.join(parent, CloudPath.available(CloudPath.name(path), among: CloudPath.taken(there) + tried))
      }
    }
    throw CloudError.alreadyExists(CloudPath.name(target))
  }

  func cancel() async {
    // A file that has its name stays.
    guard receipt == nil else { return }
    isOver = true
    let tasks = running.map(\.task)
    running = []
    for task in tasks { task.cancel() }
    // A block still on its way could otherwise arrive after the file was deleted.
    for task in tasks { _ = try? await task.value }
    await share.release(handle)
    await share.removeUnfinished(unfinished)
    room = nil
    memory.close()
  }

  func checkpoint() async -> CloudCheckpoint? { CloudCheckpoint(offset: arrived) }
}

// MARK: - Organizing

extension SMBDrive {
  var capabilities: CloudCapabilities { [.rename, .move, .copy, .space, .search] }

  func rename(_ item: CloudItem, to name: String) async throws -> CloudItem {
    guard let target = try renamedPath(item, to: name) else { return item }
    try await run(name) { try await connection.ready().rename(item.path, to: target) }
    return await moved(item, to: target)
  }

  func move(_ item: CloudItem, to folder: String) async throws -> CloudItem {
    guard let target = try movedPath(item, into: folder) else { return item }
    try await run(item.name) { try await connection.ready().rename(item.path, to: target) }
    return await moved(item, to: target)
  }

  /// On the server itself, where it can copy files by itself.
  func copy(_ item: CloudItem, to folder: String) async throws -> CloudItem {
    let target = try copiedPath(item, into: folder)
    try await run(item.name) {
      let share = try await connection.ready()
      guard item.isFolder else { return try await share.copyFile(item.path, to: target) }
      let inside = try await everything(in: item.path)
      // A folder that's there isn't joined, so that nothing in it is ever replaced.
      if try await share.exists(target) { throw CloudError.alreadyExists(CloudPath.name(target)) }
      try await share.makeFolders(target)
      // Folders come before what's in them.
      for child in inside {
        let place = CloudPath.join(target, String(child.path.dropFirst(item.path.count + 1)))
        if child.isFolder { try await share.makeFolders(place) } else { try await share.copyFile(child.path, to: place) }
      }
    }
    return await moved(item, to: target)
  }

  func space() async throws -> CloudSpace {
    let (total, available, free) = try await reading("") { try await $0.space() }
    return CloudSpace(total: total, used: max(total - free, 0), available: available)
  }

  func search(_ text: String, in folder: String) async throws -> [CloudItem] { try await searchByWalking(text, in: folder) }
}
