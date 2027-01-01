import Foundation
import Synchronization

/// What carries SFTP to a server and back. Reading and writing wait, so they happen on threads of their own.
protocol SFTPTransport: AnyObject, Sendable {
  func write(_ data: Data) throws
  /// Nil once the connection has ended.
  func read(upTo count: Int) -> Data?
  /// The server's key, as a line in OpenSSH's list of known servers.
  func hostKey() -> String?
  /// Why the connection ended.
  func problem() -> CloudError
  func stop()
}

/// An SFTP server, reached with the SSH client that comes with macOS, or with `SecureShell` where there's none.
/// The connection is protected with post-quantum key exchange wherever the server does that too.
final class SFTPDrive: CloudDrive {
  #if os(macOS)
  /// Prints the password when SSH asks for it. The app keeps it in its Resources.
  nonisolated(unsafe) static var askpass = Bundle.main.url(forResource: "ssh-askpass", withExtension: "sh")
  static let start: @Sendable (CloudAccount) async throws -> any SFTPTransport = { try await SSHSession.start($0) }
  #else
  static let start: @Sendable (CloudAccount) async throws -> any SFTPTransport = SecureShell.start
  #endif

  let connection: Connection

  init(_ account: CloudAccount, start: @escaping @Sendable (CloudAccount) async throws -> any SFTPTransport = SFTPDrive.start) {
    connection = Connection(account, start)
  }

  /// The server's key, once connected, to save with the account.
  var hostKey: String? { get async { await connection.hostKey } }

  /// Connects when needed, and again if the connection was lost since.
  actor Connection {
    private let account: CloudAccount
    private var client: SFTPClient?
    private var opening: Task<SFTPClient, any Error>?
    /// The server's keys as the last connection knew them.
    private var savedKey: String?
    private let start: @Sendable (CloudAccount) async throws -> any SFTPTransport

    /// The server's keys, with those it proved since it was connected (hostkeys-00@openssh.com).
    var hostKey: String? { client?.hostKey ?? savedKey }

    init(_ account: CloudAccount, _ start: @escaping @Sendable (CloudAccount) async throws -> any SFTPTransport) {
      self.account = account
      self.start = start
      savedKey = account.hostKey
    }

    func ready() async throws -> SFTPClient {
      if let client, !client.isClosed { return client }
      if let opening { return try await opening.value }
      var account = account
      account.hostKey = hostKey
      savedKey = account.hostKey
      let task = Task { [account, start] in try await SFTPClient.connect(try await start(account)) }
      opening = task
      defer { opening = nil }
      let client = try await task.value
      self.client = client
      savedKey = client.hostKey ?? savedKey
      return client
    }

    func close() {
      savedKey = hostKey
      client?.close()
      client = nil
    }
  }

  func list(_ folder: String) async throws -> [CloudItem] { try await connection.ready().list(folder) }

  func createFolder(_ path: String) async throws { try await connection.ready().createFolder(path) }

  func delete(_ item: CloudItem) async throws {
    let client = try await connection.ready()
    if item.isFolder {
      for child in try await client.list(item.path) { try await delete(child) }
      try await client.removeFolder(item.path)
    } else {
      try await client.removeFile(item.path)
    }
  }

  func read(_ item: CloudItem, range: Range<Int64>) async throws -> Data { try await connection.ready().read(item.path, range) }

  func write(
    to path: String, size: Int64?, resuming checkpoint: CloudCheckpoint?, progress: @escaping @Sendable (Int64) -> Void
  ) async throws -> any CloudWriter {
    let client = try await connection.ready()
    let name = CloudPath.name(path), unfinished = CloudPath.unfinished(path)
    if checkpoint == nil {
      try await client.createFolder(CloudPath.parent(path))
      // Links aren't in listings, so whoever chose the name can't know about one. It's better to say so before sending anything.
      if try await client.exists(path) { throw CloudError.alreadyExists(name) }
    }
    // Counted before anything is made on the server, which would stay there if there were no room.
    let memory = try await WriterMemory.open(need: SFTPWriter.need)
    let handle: Data
    do {
      // A new file is only made if nothing has its name, not even another upload that's on its way.
      handle = try await client.open(unfinished, isNew: checkpoint == nil)
    } catch let error where checkpoint == nil {
      memory.close()
      if (try? await client.exists(unfinished)) == true { throw CloudError.alreadyExists(name) }
      throw error
    }
    // The end of what arrived before a connection broke may have gaps, so a little is sent again.
    let start = checkpoint == nil ? 0 : max(try await client.size(of: handle) - 4 * 1_048_576, 0)
    // Only a file sent from its first byte can be compared as a whole.
    let compared = start == 0 ? client.checksums.first : nil
    return SFTPWriter(client, path: path, handle: handle, start: start, memory: memory, compared: compared, progress: progress)
  }

  func close() async { await connection.close() }
}

/// Sends a file in small blocks, many on their way at once so distance doesn't slow it down. It works out SHA-256 while
/// sending, and the checksum the server offers if that's another one, and compares them before the file gets its name.
private actor SFTPWriter: CloudWriter {
  let start: Int64
  nonisolated let memoryNeed = SFTPWriter.need
  private let client: SFTPClient
  private var path: String
  private let unfinished: String
  private let handle: Data
  private let progress: @Sendable (Int64) -> Void
  private let memory: WriterMemory
  /// What the blocks on their way, and their messages waiting to be sent, take at most.
  private var room: Counted?
  private var offset: Int64
  private var arrived: Int64
  private var running: [(size: Int64, task: Task<Void, any Error>)] = []
  private var sums: Checksums
  /// The server's own checksum that's compared at the end.
  private let compared: Checksum?
  private var isOver = false
  private(set) var receipt: CloudReceipt?
  private static let block = 32_768
  private static let atOnce = 128
  static let need = block * atOnce * 2

  init(
    _ client: SFTPClient, path: String, handle: Data, start: Int64, memory: WriterMemory, compared: Checksum?,
    progress: @escaping @Sendable (Int64) -> Void
  ) {
    self.client = client
    self.path = path
    unfinished = CloudPath.unfinished(path)
    self.handle = handle
    self.start = start
    self.memory = memory
    self.compared = compared
    self.progress = progress
    offset = start
    arrived = start
    sums = Checksums(start == 0 ? Set([Checksum.sha256] + (compared.map { [$0] } ?? [])) : [])
  }

  func write(_ data: Data) async throws {
    guard !isOver else { throw CancellationError() }
    if room == nil { room = try await memory.take(Self.need, waiting: true) }
    sums.update(data)
    var rest = data[...]
    while !rest.isEmpty {
      let block = Data(rest.prefix(Self.block))
      rest = rest.dropFirst(Self.block)
      while running.count >= Self.atOnce { try await collect() }
      let position = offset
      offset += Int64(block.count)
      running.append((Int64(block.count), Task { [client, handle] in try await client.write(block, to: handle, at: position) }))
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
    do {
      while !running.isEmpty { try await collect() }
      try await client.setSize(offset, of: handle)
      try await client.closeHandle(handle)
      var receipt = try await check()
      receipt.path = try await publish()
      self.receipt = receipt
      isOver = true
    } catch {
      room = nil
      memory.close()
      throw error
    }
    room = nil
    memory.close()
  }

  /// Compares the size, and the server's checksum where it offers one, before the file gets its name.
  private func check() async throws -> CloudReceipt {
    let name = CloudPath.name(path), ours = sums.finalize()
    var verification = CloudVerification.notChecked
    if let size = try await client.size(of: unfinished) {
      guard size == offset else {
        try? await client.removeFile(unfinished)
        throw CloudError.damaged(name)
      }
      verification = .sizeMatches
    }
    if let compared, let value = ours[compared], let stated = try? await client.checksum(of: unfinished, compared) {
      guard stated == value else {
        try? await client.removeFile(unfinished)
        throw CloudError.damaged(name)
      }
      verification = .checked
    }
    return CloudReceipt(path: path, size: offset, verification: verification, sha256: ours[.sha256])
  }

  /// Gives the file its name, never one that something else has. If that's taken by now, it gets another free one.
  private func publish() async throws -> String {
    var target = path, tried: [String] = []
    for _ in 0..<5 {
      do {
        try await client.rename(unfinished, to: target)
        return target
      } catch CloudError.alreadyExists {
        tried.append(CloudPath.name(target))
        let parent = CloudPath.parent(target), there = (try? await client.list(parent)) ?? []
        target = CloudPath.join(parent, CloudPath.available(CloudPath.name(path), among: CloudPath.taken(there) + tried))
      }
    }
    throw CloudError.alreadyExists(CloudPath.name(target))
  }

  func cancel() async {
    // A file that has its name stays.
    guard receipt == nil else { return }
    isOver = true
    for item in running { item.task.cancel() }
    running = []
    try? await client.closeHandle(handle)
    try? await client.removeFile(unfinished)
    room = nil
    memory.close()
  }

  func checkpoint() async -> CloudCheckpoint? { CloudCheckpoint(offset: arrived) }
}

/// Speaks SFTP, version 3, with a server at the other end of an SSH connection.
final class SFTPClient: Sendable {
  private struct State {
    var next: UInt32 = 1
    var waiting: [UInt32: CheckedContinuation<Reply, any Error>] = [:]
    var failure: (any Error)?
    /// Where the server puts people when they sign in. Everything is relative to it.
    var home = ""
    var hostKey: String?
    /// What the server offers beyond version 3, by name, as it said when the connection began.
    var extensions: [String: String] = [:]
  }
  struct Reply: Sendable {
    var kind: UInt8
    var body: Data
  }

  private let state = Mutex(State())
  private let session: any SFTPTransport
  private let writing = DispatchQueue(label: "Swirl.sftp.write", qos: .utility)

  var isClosed: Bool { state.withLock { $0.failure != nil } }
  var hostKey: String? { session.hostKey() ?? state.withLock { $0.hostKey } }
  /// What the server offers beyond version 3, such as "statvfs@openssh.com" (SFTPDrive+Manage.swift).
  var offers: [String: String] { state.withLock { $0.extensions } }

  /// The checksums the server works out of its own files ("check-file"), those Swirl knows, the best first. Most servers
  /// have none, OpenSSH's included.
  var checksums: [Checksum] {
    let extensions = state.withLock { $0.extensions }
    guard let offer = ["check-file", "check-file-name", "check-file-handle"].lazy.compactMap({ extensions[$0] }).first else { return [] }
    let named = Set(offer.lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
    let known: [Checksum] = [.sha256, .sha1, .md5, .crc32]
    // Servers that don't say which ones offer the usual ones.
    return named.isEmpty ? known : known.filter { $0.sftpName.map(named.contains) ?? false }
  }

  private init(_ session: any SFTPTransport) { self.session = session }

  static func connect(_ session: any SFTPTransport) async throws -> SFTPClient {
    let client = SFTPClient(session)
    do {
      let greeting = try await client.hello()
      guard greeting.kind == 2 else { throw CloudError.noFileAccess }
      let extensions = Self.extensions(in: greeting.body)
      let home = try await client.realPath(".")
      let key = client.session.hostKey()
      client.state.withLock {
        $0.home = home
        $0.hostKey = key
        $0.extensions = extensions
      }
      return client
    } catch {
      client.close()
      throw error
    }
  }

  /// The pairs of names and data after the version in the server's greeting. What doesn't make sense is left out.
  static func extensions(in greeting: Data) -> [String: String] {
    var reader = SFTPReader(greeting), result: [String: String] = [:]
    guard (try? reader.integer()) != nil else { return [:] }
    while !reader.isAtEnd, result.count < 64 {
      guard let name = try? reader.string(), let data = try? reader.string(), name.count <= 256, data.count <= 4096 else { break }
      result[String(decoding: name, as: UTF8.self)] = String(decoding: data, as: UTF8.self)
    }
    return result
  }

  func close() { fail(CloudError.offline) }

  private func fail(_ error: any Error) {
    let waiting = state.withLock { state in
      if state.failure == nil { state.failure = error }
      defer { state.waiting = [:] }
      return Array(state.waiting.values)
    }
    for continuation in waiting { continuation.resume(throwing: error) }
    session.stop()
  }

  // MARK: Files

  func full(_ path: String) -> String {
    let home = state.withLock { $0.home }
    return path.isEmpty ? home : home == "/" ? "/" + path : home + "/" + path
  }

  func list(_ folder: String) async throws -> [CloudItem] {
    let name = CloudPath.name(folder)
    let handle = try handle(try await send(11) { $0.append(string: self.full(folder)) }, name)
    var items: [CloudItem] = [], rounds = 0
    while true {
      // Answers that are all empty, or all names that are skipped, would go on for ever too.
      rounds += 1
      guard rounds <= 100_000 else { throw CloudError.busy }
      let reply = try await send(12) { $0.append(string: handle) }
      guard reply.kind == 104 else {
        try check(reply, name, allowsEnd: true)
        break
      }
      var reader = SFTPReader(reply.body)
      for _ in 0..<(try reader.integer()) {
        let name = String(decoding: try reader.string(), as: UTF8.self)
        _ = try reader.string()
        let attributes = try reader.attributes()
        // Folders and files, and links, whose targets aren't looked up.
        guard CloudPath.isValidName(name) else { continue }
        let kind = (attributes.permissions ?? 0o100000) & 0o170000
        guard kind == 0o040000 || kind == 0o100000 else { continue }
        items.append(
          CloudItem(
            path: CloudPath.join(folder, name), isFolder: kind == 0o040000, size: kind == 0o040000 ? nil : attributes.size,
            modified: attributes.modified))
        // A server that never ends its listing would fill the memory.
        guard items.count <= 2_000_000 else { throw CloudError.busy }
      }
    }
    try await closeHandle(handle)
    return items
  }

  func createFolder(_ path: String) async throws {
    guard !path.isEmpty else { return }
    if try await isFolder(path) { return }
    try await createFolder(CloudPath.parent(path))
    try check(
      try await send(14) {
        $0.append(string: self.full(path))
        $0.append(integer: 0)
      }, CloudPath.name(path))
  }

  private func isFolder(_ path: String) async throws -> Bool {
    let reply = try await send(17) { $0.append(string: self.full(path)) }
    guard reply.kind == 105 else { return false }
    var reader = SFTPReader(reply.body)
    return (try reader.attributes().permissions ?? 0) & 0o170000 == 0o040000
  }

  func removeFile(_ path: String) async throws { try check(try await send(13) { $0.append(string: self.full(path)) }, CloudPath.name(path)) }
  func removeFolder(_ path: String) async throws { try check(try await send(15) { $0.append(string: self.full(path)) }, CloudPath.name(path)) }

  /// Never replaces or deletes what has the name already.
  func rename(_ path: String, to new: String) async throws {
    // Some servers refuse to replace a file, but without a clear reason, and others just do it. So it's checked first.
    if try await exists(new) { throw CloudError.alreadyExists(CloudPath.name(new)) }
    let reply = try await send(18) {
      $0.append(string: self.full(path))
      $0.append(string: self.full(new))
    }
    do { try check(reply, CloudPath.name(new)) } catch {
      // Something got the name in the moment between, and the server wouldn't replace it.
      if (try? await exists(new)) == true { throw CloudError.alreadyExists(CloudPath.name(new)) }
      throw error
    }
  }

  /// Whether anything has this name: a file, a folder, or a link, wherever that leads.
  func exists(_ path: String) async throws -> Bool {
    let name = CloudPath.name(path)
    let reply = try await send(7) { $0.append(string: self.full(path)) }
    if reply.kind == 105 { return true }
    do { try check(reply, name) } catch CloudError.notFound { return false }
    throw CloudError.busy
  }

  /// How large a file is, or nil if the server doesn't say.
  func size(of path: String) async throws -> Int64? {
    let reply = try await send(17) { $0.append(string: self.full(path)) }
    guard reply.kind == 105 else {
      try check(reply, CloudPath.name(path))
      return nil
    }
    var reader = SFTPReader(reply.body)
    return try reader.attributes().size
  }

  /// The server's own checksum of a whole file, with "check-file". Nil if it doesn't work it out.
  func checksum(of path: String, _ kind: Checksum) async throws -> Data? {
    guard let name = kind.sftpName, checksums.contains(kind) else { return nil }
    let reply = try await send(200) {
      $0.append(string: "check-file-name")
      $0.append(string: self.full(path))
      $0.append(string: name)
      $0.append(long: 0)
      $0.append(long: 0)
      $0.append(integer: 0)
    }
    // A status instead says that it can't, which doesn't stop anything.
    guard reply.kind == 201 else { return nil }
    return Self.checkFileReply(reply.body, kind)
  }

  /// What "check-file" answers: the name of the checksum it used, then the checksum itself. Some servers put the name of
  /// the extension first. Nil for anything that isn't exactly one checksum of this kind.
  static func checkFileReply(_ body: Data, _ kind: Checksum) -> Data? {
    var reader = SFTPReader(body)
    guard var name = try? reader.string() else { return nil }
    if name == Data("check-file".utf8) {
      guard let next = try? reader.string() else { return nil }
      name = next
    }
    guard String(decoding: name, as: UTF8.self).lowercased() == kind.sftpName else { return nil }
    let value = reader.rest
    return value.count == kind.size ? value : nil
  }

  /// - Parameter isNew: Only if nothing has the name yet. Otherwise it's continued where it ended.
  func open(_ path: String, isNew: Bool) async throws -> Data {
    let name = CloudPath.name(path)
    let reply = try await send(3) {
      $0.append(string: self.full(path))
      $0.append(integer: isNew ? 0x2A : 0x0A)  // Write and create, and fail if it's there unless it's continued.
      $0.append(integer: 0)
    }
    return try handle(reply, name)
  }

  func size(of handle: Data) async throws -> Int64 {
    let reply = try await send(8) { $0.append(string: handle) }
    guard reply.kind == 105 else { return 0 }
    var reader = SFTPReader(reply.body)
    return try reader.attributes().size ?? 0
  }

  func setSize(_ size: Int64, of handle: Data) async throws {
    // Only matters if a longer file was continued. Not every server allows it, so a refusal is fine.
    _ = try await send(10) {
      $0.append(string: handle)
      $0.append(integer: 1)
      $0.append(long: UInt64(size))
    }
  }

  func write(_ data: Data, to handle: Data, at offset: Int64) async throws {
    let reply = try await send(6) {
      $0.append(string: handle)
      $0.append(long: UInt64(offset))
      $0.append(string: data)
    }
    try check(reply, "", isWriting: true)
  }

  func closeHandle(_ handle: Data) async throws { try check(try await send(4) { $0.append(string: handle) }, "", isWriting: true) }

  func read(_ path: String, _ range: Range<Int64>) async throws -> Data {
    let name = CloudPath.name(path)
    let handle = try handle(
      try await send(3) {
        $0.append(string: self.full(path))
        $0.append(integer: 1)
        $0.append(integer: 0)
      }, name)
    let starts = stride(from: range.lowerBound, to: range.upperBound, by: 32_768)
    let result: Data
    do {
      result = try await withThrowingTaskGroup(of: (Int64, Data).self) { group in
        for start in starts {
          group.addTask { (start, try await self.readBlock(handle, start..<min(start + 32_768, range.upperBound), name)) }
        }
        var output = Data(count: range.count)
        var end = 0
        for try await (start, data) in group {
          let position = Int(start - range.lowerBound)
          output.replaceSubrange(position..<position + data.count, with: data)
          end = max(end, position + data.count)
        }
        return Data(output.prefix(end))
      }
    } catch {
      // The server only has so many handles for one connection.
      try? await closeHandle(handle)
      throw error
    }
    try await closeHandle(handle)
    return result
  }

  /// Servers may send less than was asked for, so the rest is asked for again.
  private func readBlock(_ handle: Data, _ range: Range<Int64>, _ name: String) async throws -> Data {
    var data = Data()
    while data.count < range.count {
      let offset = range.lowerBound + Int64(data.count)
      let reply = try await send(5) {
        $0.append(string: handle)
        $0.append(long: UInt64(offset))
        $0.append(integer: UInt32(range.upperBound - offset))
      }
      guard reply.kind == 103 else {
        try check(reply, name, allowsEnd: true)
        break
      }
      var reader = SFTPReader(reply.body)
      let part = try reader.string()
      if part.isEmpty { break }
      // More than was asked for would land outside the block it was read into.
      guard part.count <= Int(range.upperBound - offset) else { throw CloudError.busy }
      data += part
    }
    return data
  }

  private func realPath(_ path: String) async throws -> String {
    let reply = try await send(16) { $0.append(string: path) }
    guard reply.kind == 104 else {
      try check(reply, "")
      return "/"
    }
    var reader = SFTPReader(reply.body)
    _ = try reader.integer()
    return String(decoding: try reader.string(), as: UTF8.self)
  }

  // MARK: Messages

  func handle(_ reply: Reply, _ name: String) throws -> Data {
    guard reply.kind == 102 else {
      try check(reply, name)
      throw CloudError.busy
    }
    var reader = SFTPReader(reply.body)
    let handle = try reader.string()
    // Handles are short, as the draft says (256 bytes at most). A longer one is a server that isn't speaking SFTP.
    guard !handle.isEmpty, handle.count <= 256 else { throw CloudError.busy }
    return handle
  }

  /// Throws what a status says. Anything else isn't an answer to a request that wants a status, so it doesn't count as one
  /// that went well.
  func check(_ reply: Reply, _ name: String, allowsEnd: Bool = false, isWriting: Bool = false) throws {
    guard reply.kind == 101 else { throw CloudError.busy }
    var reader = SFTPReader(reply.body)
    let code = try reader.integer()
    let message = (try? reader.string()).map { String(decoding: $0, as: UTF8.self) } ?? ""
    switch code {
    case 0: return
    case 1 where allowsEnd: return
    case 2: throw CloudError.notFound(name)
    case 3: throw CloudError.accessDenied
    case 6, 7: throw CloudError.offline
    // Version 3 has no code of its own for a full disk.
    case 4 where isWriting || message.localizedCaseInsensitiveContains("space") || message.localizedCaseInsensitiveContains("quota"):
      throw CloudError.storageFull
    default: throw CloudError.server(message.isEmpty ? String(localized: "The server couldn’t do this.") : message)
    }
  }

  /// The first message, which has no number.
  private func hello() async throws -> Reply {
    startReading()
    // A server that takes the subsystem and then says nothing would hold the connection for ever.
    let watchdog = Task { [self] in
      guard (try? await Task.sleep(for: .seconds(60))) != nil else { return }
      fail(CloudError.timedOut)
    }
    defer { watchdog.cancel() }
    return try await withCheckedThrowingContinuation { continuation in
      register(0, continuation)
      transmit(Data([1, 0, 0, 0, 3]))
    }
  }

  func send(_ kind: UInt8, _ fill: (inout Data) -> Void) async throws -> Reply {
    var fields = Data()
    fill(&fields)
    let body = fields
    // A server that keeps its connection alive but never answers would hold this request for ever.
    let watchdog = Task { [self] in
      guard (try? await Task.sleep(for: .seconds(900))) != nil else { return }
      fail(CloudError.timedOut)
    }
    defer { watchdog.cancel() }
    return try await withCheckedThrowingContinuation { continuation in
      let id = state.withLock { state in
        defer { state.next &+= state.next == .max ? 2 : 1 }
        return state.next
      }
      register(id, continuation)
      var message = Data([kind])
      message.append(integer: id)
      transmit(message + body)
    }
  }

  private func register(_ id: UInt32, _ continuation: CheckedContinuation<Reply, any Error>) {
    let failure = state.withLock { state in
      if state.failure == nil { state.waiting[id] = continuation }
      return state.failure
    }
    if let failure { continuation.resume(throwing: failure) }
  }

  private func transmit(_ message: Data) {
    var packet = Data()
    packet.append(integer: UInt32(message.count))
    let whole = packet + message
    writing.async { [self] in
      do { try session.write(whole) } catch { fail(session.problem()) }
    }
  }

  private func startReading() {
    Thread.detachNewThread { [self] in
      func read(_ count: Int) -> Data? {
        var data = Data()
        while data.count < count {
          guard let part = session.read(upTo: count - data.count), !part.isEmpty else { return nil }
          data += part
        }
        return data
      }
      while let header = read(4) {
        let length = Int(header.reduce(0) { $0 << 8 | UInt32($1) })
        guard (1...(4 * 1_048_576)).contains(length), let message = read(length) else { break }
        let kind = message[0]
        let isGreeting = kind == 2
        guard isGreeting || length >= 5 else { break }
        let id = isGreeting ? 0 : message[1..<5].reduce(0) { $0 << 8 | UInt32($1) }
        let continuation = state.withLock { $0.waiting.removeValue(forKey: id) }
        continuation?.resume(returning: Reply(kind: kind, body: Data(message.dropFirst(isGreeting ? 1 : 5))))
      }
      fail(session.problem())
    }
  }
}

struct SFTPReader {
  private let data: Data
  /// A place in the message, so that reading doesn't copy what's left each time: a long listing is one message.
  private var offset: Int
  init(_ data: Data) {
    self.data = data
    offset = data.startIndex
  }

  var isAtEnd: Bool { offset >= data.endIndex }
  /// Everything that's left.
  var rest: Data { Data(data[offset...]) }

  mutating func take(_ count: Int) throws -> Data {
    guard count >= 0, data.endIndex - offset >= count else { throw CloudError.busy }
    defer { offset += count }
    return Data(data[offset..<offset + count])
  }
  mutating func integer() throws -> UInt32 { try take(4).reduce(0) { $0 << 8 | UInt32($1) } }
  mutating func long() throws -> UInt64 { try take(8).reduce(0) { $0 << 8 | UInt64($1) } }
  mutating func string() throws -> Data { try take(Int(try integer())) }

  mutating func attributes() throws -> (size: Int64?, permissions: UInt32?, modified: Date?) {
    let flags = try integer()
    let size = flags & 1 != 0 ? Int64(clamping: try long()) : nil
    if flags & 2 != 0 { _ = try take(8) }
    let permissions = flags & 4 != 0 ? try integer() : nil
    var modified: Date?
    if flags & 8 != 0 {
      _ = try integer()
      modified = Date(timeIntervalSince1970: TimeInterval(try integer()))
    }
    if flags & 0x8000_0000 != 0 {
      for _ in 0..<(try integer()) {
        _ = try string()
        _ = try string()
      }
    }
    return (size, permissions, modified)
  }
}

extension Data {
  fileprivate mutating func append(integer: UInt32) { Swift.withUnsafeBytes(of: integer.bigEndian) { append(contentsOf: $0) } }
  fileprivate mutating func append(long: UInt64) { Swift.withUnsafeBytes(of: long.bigEndian) { append(contentsOf: $0) } }
  fileprivate mutating func append(string: Data) {
    append(integer: UInt32(string.count))
    append(string)
  }
  fileprivate mutating func append(string: String) { append(string: Data(string.utf8)) }
}
