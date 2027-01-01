#if os(Android) || os(Linux)
import CCurl
#endif
import Foundation
import Synchronization

/// Sends a file to a WebDAV server that takes no parts, in one request, while the file is still being made. Only a few
/// megabytes are in memory at a time, and nothing is written to this device.
///
/// Such a request can't be continued: if it breaks, the file starts again. A small file waits until it's complete and then
/// goes as a whole, which is tried again by itself. A larger one starts once it's more than that, and goes as it's made, so a
/// file that's made slowly also has to arrive in the time the server waits for more of it.
///
/// Until it's complete, it's called "….part" on servers that would show it before. Then it gets its name, never one that
/// something else has: if that's taken by then, it gets another free one. Nextcloud and ownCloud don't take such names and
/// show nothing before it's complete, so there it goes straight to its name.
actor WebDAVStreamWriter: CloudWriter {
  /// What's kept before the request starts. A file that's complete by then goes as a whole.
  static let head = 4 << 20
  /// How much goes into the request at a time, which is also what the pipe holds.
  static let slice = 1 << 20
  static let need = head + 2 * slice

  private enum Stage {
    case open, finished, cancelled
    case failed(any Error)
  }

  /// What the server said once the request was complete: Nextcloud's checksum of what it got, if it said one.
  private struct Arrival: Sendable {
    var hash: Data?
  }

  let start: Int64 = 0
  nonisolated let memoryNeed = WebDAVStreamWriter.need
  private let drive: WebDAVDrive
  private let layout: WebDAVDrive.Layout
  private var path: String
  /// Where it is until it's complete.
  private var unfinished: String
  private let usesPartName: Bool
  private let size: Int64?
  private let progress: @Sendable (Int64) -> Void
  private let memory: WriterMemory
  private var room: Counted?
  /// What's kept before the request starts.
  private var head = Data()
  private var pipe: BodyPipe?
  private var request: Task<Arrival, any Error>?
  /// Whether something of it may be on the server, which cancelling removes.
  private var hasBegun = false
  private var sent: Int64 = 0
  private var sums = Checksums([.sha256])
  private var stage = Stage.open
  private(set) var receipt: CloudReceipt?

  private init(
    _ drive: WebDAVDrive, path: String, layout: WebDAVDrive.Layout, size: Int64?, memory: WriterMemory, progress: @escaping @Sendable (Int64) -> Void
  ) {
    self.drive = drive
    self.layout = layout
    self.path = path
    usesPartName = layout.cloud == nil
    unfinished = usesPartName ? CloudPath.unfinished(path) : path
    self.size = size
    self.memory = memory
    self.progress = progress
  }

  /// - Throws: `CloudError.alreadyExists` if another upload is on its way under this name.
  static func make(
    _ drive: WebDAVDrive, path: String, layout: WebDAVDrive.Layout, size: Int64?, progress: @escaping @Sendable (Int64) -> Void
  ) async throws -> WebDAVStreamWriter {
    if layout.cloud == nil, try await drive.item(at: CloudPath.unfinished(path)) != nil { throw CloudError.alreadyExists(CloudPath.name(path)) }
    let memory = try await WriterMemory.open(need: need)
    return WebDAVStreamWriter(drive, path: path, layout: layout, size: size, memory: memory, progress: progress)
  }

  // MARK: Writing

  func write(_ data: Data) async throws {
    try checkOpen()
    guard !data.isEmpty else { return }
    do {
      if room == nil { room = try await memory.take(Self.need, waiting: true) }
      try checkOpen()
      sums.update(data)
      if pipe == nil, head.count + data.count <= Self.head {
        head.append(data)
        return
      }
      if pipe == nil { try await begin() }
      try await push(data)
    } catch {
      await stop(error)
      throw error
    }
  }

  /// Starts the request. Right before, it looks again that its place is free: some servers, such as nginx, replace what's
  /// there although they're asked not to.
  private func begin() async throws {
    if usesPartName, try await drive.item(at: unfinished) != nil { throw CloudError.alreadyExists(CloudPath.name(path)) }
    try checkOpen()
    let pipe = BodyPipe(holding: Self.slice), drive = drive, url = layout.url(unfinished), name = CloudPath.name(path)
    var fields = ["If-None-Match": "*", "Content-Type": "application/octet-stream", "X-Hash": "sha256"]
    if let size {
      fields["Content-Length"] = String(size)
    } else {
      #if os(Android) || os(Linux)
      // Without a length, its Foundation doesn't say how the body ends.
      fields["Transfer-Encoding"] = "chunked"
      #endif
    }
    let headers = fields
    self.pipe = pipe
    hasBegun = true
    request = Task {
      // However it ends, nothing waits for it to take more.
      defer { pipe.abandon() }
      return try await drive.streaming {
        let answer = try await drive.send("PUT", url, name: name, headers: headers, pipe: pipe)
        return Arrival(hash: WebDAVDrive.hash(answer))
      }
    }
    let first = head
    head = Data()
    try await push(first)
  }

  private func push(_ data: Data) async throws {
    guard let pipe else { return }
    var rest = data
    while !rest.isEmpty {
      try checkOpen()
      let slice = rest.prefix(Self.slice)
      rest = rest.dropFirst(slice.count)
      do { try await pipe.write(slice) } catch {
        // The request ended. What it said is why.
        throw await requestProblem() ?? error
      }
      sent += Int64(slice.count)
      progress(sent)
    }
  }

  /// Why the request ended before it took everything.
  private func requestProblem() async -> (any Error)? {
    guard let request else { return nil }
    do {
      _ = try await request.value
      return CloudError.busy
    } catch {
      return error
    }
  }

  // MARK: Finishing

  func finish() async throws {
    try checkOpen()
    do {
      // Nextcloud says the checksum of what it got, if it's asked to.
      let stated: Data?
      if let pipe, let request {
        await pipe.close()
        stated = try await request.value.hash
      } else {
        let answer = try await sendWhole()
        stated = WebDAVDrive.hash(answer)
      }
      progress(sent)
      let ours = sums.finalize()[.sha256], name = CloudPath.name(path)
      if let stated, let ours, stated != ours { throw await damaged() }
      guard let found = try await drive.item(at: unfinished), !found.isFolder else { throw CloudError.damaged(name) }
      if let size = found.size, size != sent { throw await damaged() }
      if usesPartName { path = try await publish() }
      let verification: CloudVerification = stated != nil && ours != nil ? .checked : found.size == sent ? .sizeMatches : .notChecked
      receipt = CloudReceipt(path: path, size: sent, verification: verification, sha256: ours)
      stage = .finished
      room = nil
      memory.close()
    } catch {
      await stop(error)
      throw error
    }
  }

  /// A file that's complete before the request started goes as a whole, and again if the connection breaks. Where its name
  /// was taken meanwhile, it goes under another free one.
  private func sendWhole() async throws -> HTTPClient.Response {
    let body = head
    hasBegun = true
    for attempt in 1...3 {
      do {
        let answer = try await drive.send(
          "PUT", layout.url(unfinished), name: CloudPath.name(path), headers: ["If-None-Match": "*", "X-Hash": "sha256"], body: body, attempts: 5,
          progress: { [progress] in progress($0) })
        sent = Int64(body.count)
        head = Data()
        return answer
      } catch CloudError.alreadyExists where attempt < 3 {
        // Not this upload's: nothing of it is removed.
        hasBegun = false
        path = try await drive.freeName(like: path)
        unfinished = usesPartName ? CloudPath.unfinished(path) : path
        try checkOpen()
        hasBegun = true
      }
    }
    throw CloudError.alreadyExists(CloudPath.name(path))
  }

  /// Gives the file its name, never one that something else has. If that's taken by now, it gets another free one.
  private func publish() async throws -> String {
    var target = path, tried: [String] = []
    for _ in 0..<5 {
      do {
        try await drive.send(
          "MOVE", layout.url(unfinished), name: CloudPath.name(target), headers: ["Destination": layout.url(target).absoluteString, "Overwrite": "F"])
        return target
      } catch CloudError.alreadyExists {
        tried.append(CloudPath.name(target))
        let parent = CloudPath.parent(target), there = (try? await drive.list(parent)) ?? []
        target = CloudPath.join(parent, CloudPath.available(CloudPath.name(path), among: CloudPath.taken(there) + tried))
      }
    }
    throw CloudError.alreadyExists(CloudPath.name(target))
  }

  /// Removes what arrived otherwise than it was sent.
  private func damaged() async -> CloudError {
    let name = CloudPath.name(path)
    if hasBegun { _ = try? await drive.send("DELETE", layout.url(unfinished), name: name, attempts: 2) }
    hasBegun = false
    return CloudError.damaged(name)
  }

  // MARK: Stopping

  func cancel() async {
    // A file that has its name stays.
    guard receipt == nil else { return }
    if case .open = stage { stage = .cancelled }
    await endRequest()
    // On Nextcloud and ownCloud nothing is there before it's complete, and what has its name may be someone else's.
    if hasBegun, usesPartName { _ = try? await drive.send("DELETE", layout.url(unfinished), name: CloudPath.name(path), attempts: 1) }
    hasBegun = false
    head = Data()
    room = nil
    memory.close()
  }

  /// Nothing can be continued: an interrupted file starts again.
  func checkpoint() async -> CloudCheckpoint? { nil }

  /// After an error it does nothing more, and gives back its memory.
  private func stop(_ error: any Error) async {
    guard case .open = stage else { return }
    stage = .failed(error)
    await endRequest()
    head = Data()
    room = nil
    memory.close()
  }

  private func endRequest() async {
    pipe?.abandon()
    request?.cancel()
    if let request { _ = try? await request.value }
    request = nil
    pipe = nil
  }

  private func checkOpen() throws {
    switch stage {
    case .open: return
    case .failed(let error): throw error
    case .finished, .cancelled: throw CancellationError()
    }
  }
}

extension WebDAVDrive {
  /// Runs a request whose body is made while it's sent. On Android, Foundation reads such a body on the thread that runs
  /// all the requests of its session, and waits there for more, so the request gets a session of its own.
  func streaming<T: Sendable>(_ work: @Sendable () async throws -> T) async throws -> T {
    #if os(Android) || os(Linux)
    let way = HTTPClient.makeWay()
    defer { way.sessions.invalidate() }
    return try await HTTPClient.$taskWay.withValue(way) { try await work() }
    #else
    return try await work()
    #endif
  }
}

/// The body of a request that's sent while it's made. Writing waits while the request hasn't taken what came before, so only
/// what the pipe holds is on its way at a time.
final class BodyPipe: @unchecked Sendable {  // Its streams are only used on its queue, and by the request that reads them.
  let input: InputStream
  #if os(Android) || os(Linux)
  private let bytes: BytePipe
  #else
  private let output: OutputStream
  private let queue = DispatchQueue(label: "Swirl.webdav-body", qos: .utility)
  private let isAbandoned = Flag()
  #endif

  init(holding size: Int) {
    #if os(Android) || os(Linux)
    bytes = BytePipe(capacity: size)
    input = PipeInput(bytes)
    #else
    var input: InputStream?, output: OutputStream?
    Stream.getBoundStreams(withBufferSize: size, inputStream: &input, outputStream: &output)
    self.input = input ?? InputStream(data: Data())
    self.output = output ?? OutputStream(toMemory: ())
    queue.async { [self] in self.output.open() }
    #endif
  }

  /// Hands bytes to the request. Returns once it has taken them, apart from what the pipe holds.
  /// - Throws: `CloudError.offline` once the request takes nothing more.
  func write(_ data: Data) async throws {
    #if os(Android) || os(Linux)
    guard await bytes.write(data) else { throw CloudError.offline }
    #else
    let isWritten: Bool = await withCheckedContinuation { continuation in
      queue.async { [self] in continuation.resume(returning: put(data)) }
    }
    guard isWritten else { throw CloudError.offline }
    #endif
  }

  /// The end of the body, once everything written was taken.
  func close() async {
    #if os(Android) || os(Linux)
    bytes.end()
    #else
    await withCheckedContinuation { continuation in
      queue.async { [self] in
        output.close()
        continuation.resume()
      }
    }
    #endif
  }

  /// Ends it at once, also a write that waits.
  func abandon() {
    #if os(Android) || os(Linux)
    bytes.stop()
    #else
    isAbandoned.set()
    queue.async { [self] in output.close() }
    #endif
  }

  #if canImport(Darwin)
  /// Writes without waiting in the stream itself, so that giving up is noticed within a moment.
  private func put(_ data: Data) -> Bool {
    data.withUnsafeBytes { buffer -> Bool in
      guard let start = buffer.bindMemory(to: UInt8.self).baseAddress else { return true }
      var written = 0
      while written < buffer.count {
        guard !isAbandoned.isSet else { return false }
        switch output.streamStatus {
        case .error, .closed, .atEnd: return false
        default: break
        }
        guard output.hasSpaceAvailable else {
          Thread.sleep(forTimeInterval: 0.005)
          continue
        }
        let count = output.write(start + written, maxLength: min(buffer.count - written, 65_536))
        guard count > 0 else { return false }
        written += count
      }
      return true
    }
  }
  #endif
}

#if os(Android) || os(Linux)
/// Foundation on Android ends a body as soon as its stream has nothing at the moment, so this one says that it has bytes
/// until its end, and waits for them when it's read.
private final class PipeInput: InputStream {
  private let bytes: BytePipe
  private let status = Mutex(Stream.Status.notOpen)

  init(_ bytes: BytePipe) {
    self.bytes = bytes
    super.init(data: Data())
  }

  override func open() { status.withLock { $0 = .open } }

  override func close() {
    status.withLock { $0 = .closed }
    bytes.stop()
  }

  override var streamStatus: Stream.Status { status.withLock { $0 } }
  override var hasBytesAvailable: Bool { status.withLock { $0 == .open } }

  override func read(_ buffer: UnsafeMutablePointer<UInt8>, maxLength length: Int) -> Int {
    let count = bytes.read(into: UnsafeMutableRawBufferPointer(start: buffer, count: length))
    if count == ccurl_stop {
      status.withLock { $0 = .error }
      return -1
    }
    if count == 0 { status.withLock { $0 = .atEnd } }
    return count
  }

  override func getBuffer(_ buffer: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>, length: UnsafeMutablePointer<Int>) -> Bool { false }
}
#endif
