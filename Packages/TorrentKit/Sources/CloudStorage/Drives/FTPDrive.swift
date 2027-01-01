import CCurl
import Foundation
import NetworkRoute
import Synchronization

/// An FTP server, protected with TLS unless the person chose otherwise. It goes the way the route says for FTP: see `FTPWay`.
final class FTPDrive: CloudDrive {
  private let server: FTPServer
  private let router: NetworkRouter
  private let relay: LocalRelay
  /// Looking around and playing happen side by side, so each has its own connection.
  let browsing: FTPConnection
  private let reading: FTPConnection
  private let knownFeatures = Mutex<FTPReplies.Features?>(nil)

  /// - Parameter tls: Which versions of TLS it may use. Only tests choose.
  init(_ account: CloudAccount, router: NetworkRouter = .shared, relay: LocalRelay = .shared, tls: FTPServer.TLSVersions = .best) {
    var server = FTPServer(account)
    server.tls = tls
    self.server = server
    self.router = router
    self.relay = relay
    browsing = FTPConnection(server, router: router, relay: relay)
    reading = FTPConnection(server, router: router, relay: relay)
  }

  func list(_ folder: String) async throws -> [CloudItem] {
    let name = CloudPath.name(folder)
    do {
      let text = try await browsing.run(.init(path: folder, isFolder: true, listing: "MLSD"), name: name)
      return FTPListing.machine(String(decoding: text, as: UTF8.self), in: folder)
    } catch FTPServer.Unsupported.command {
      let text = try await browsing.run(.init(path: folder, isFolder: true), name: name)
      return FTPListing.unix(String(decoding: text, as: UTF8.self), in: folder)
    }
  }

  func createFolder(_ path: String) async throws {
    guard !path.isEmpty else { return }
    let parent = CloudPath.parent(path), name = CloudPath.name(path)
    if try await exists(path) { return }
    if !parent.isEmpty { try await createFolder(parent) }
    try await browsing.run(.init(command: "MKD \(path)"), name: name)
  }

  private func exists(_ folder: String) async throws -> Bool {
    do { return try await list(CloudPath.parent(folder)).contains { $0.path == folder && $0.isFolder } } catch CloudError.notFound { return false }
  }

  func delete(_ item: CloudItem) async throws {
    if item.isFolder {
      for child in try await list(item.path) { try await delete(child) }
      try await browsing.run(.init(command: "RMD \(item.path)"), name: item.name)
    } else {
      try await browsing.run(.init(command: "DELE \(item.path)"), name: item.name)
    }
  }

  func read(_ item: CloudItem, range: Range<Int64>) async throws -> Data {
    try await reading.run(.init(path: item.path, range: "\(range.lowerBound)-\(range.upperBound - 1)", limit: Int(range.count) + 65_536), name: item.name)
  }

  func write(
    to path: String, size: Int64?, resuming checkpoint: CloudCheckpoint?, progress: @escaping @Sendable (Int64) -> Void
  ) async throws -> any CloudWriter {
    var start: Int64 = 0
    let unfinished = CloudPath.unfinished(path), name = CloudPath.name(path), parent = CloudPath.parent(path)
    if checkpoint != nil {
      // What the server really has is what counts.
      start = try await list(parent).first { $0.path == unfinished }?.size ?? 0
    } else {
      try await createFolder(parent)
      // FTP replaces files without asking, so it looks first. Another upload on its way under the name is never touched either.
      if try await list(parent).contains(where: { $0.path == path || $0.path == unfinished }) { throw CloudError.alreadyExists(name) }
    }
    // Only a file sent from its first byte can be compared as a whole.
    let compared = start == 0 ? await features().checksums.first : nil
    let memory = try await WriterMemory.open(need: FTPWriter.need)
    let checksums: Set<Checksum> = start == 0 ? Set([Checksum.sha256] + (compared.map { [$0] } ?? [])) : []
    return FTPWriter(FTPConnection(server, router: router, relay: relay), path: unfinished, start: start, memory: memory, checksums: checksums, progress: progress) {
      [self] size, sums in
      try await publish(path, size: size, sums: sums, compared: compared)
    } discard: { [browsing] in
      _ = try? await browsing.run(.init(command: "DELE \(unfinished)"), name: name)
    }
  }

  /// Checks a complete upload, then gives it its name. FTP has no way to make a file only if nothing has the name, so the
  /// folder is looked at right before, and a name that was taken meanwhile is left alone for another free one. Something
  /// could still take it in the moment between. Internal for FTPServerTests, which give it what a faulty server would keep.
  func publish(_ path: String, size: Int64, sums: [Checksum: Data], compared: Checksum?) async throws -> CloudReceipt {
    let unfinished = CloudPath.unfinished(path), name = CloudPath.name(path), parent = CloudPath.parent(path)
    func damaged() async -> CloudError {
      _ = try? await browsing.run(.init(command: "DELE \(unfinished)"), name: name)
      return CloudError.damaged(name)
    }
    var verification = CloudVerification.notChecked
    if let stated = try await list(parent).first(where: { $0.path == unfinished })?.size {
      guard stated == size else { throw await damaged() }
      verification = .sizeMatches
    }
    if let compared, let ours = sums[compared], let stated = await checksum(of: unfinished, compared) {
      guard stated == ours else { throw await damaged() }
      verification = .checked
    }
    var target = path, tried: [String] = []
    for _ in 0..<5 {
      let there = try await list(parent)
      if !there.contains(where: { $0.path == target }) {
        try await browsing.run(.init(command: "RNFR \(unfinished)", then: "RNTO \(target)"), name: CloudPath.name(target))
        return CloudReceipt(path: target, size: size, verification: verification, sha256: sums[.sha256])
      }
      tried.append(CloudPath.name(target))
      target = CloudPath.join(parent, CloudPath.available(name, among: CloudPath.taken(there) + tried))
    }
    throw CloudError.alreadyExists(name)
  }

  /// What the server can do beyond the basics, asked once.
  func features() async -> FTPReplies.Features {
    if let known = knownFeatures.withLock({ $0 }) { return known }
    // Without an answer this time, it's asked again the next time.
    guard let answer = try? await browsing.run(.init(command: "FEAT"), name: "") else { return FTPReplies.Features() }
    let features = FTPReplies.features(String(decoding: answer, as: UTF8.self))
    knownFeatures.withLock { $0 = features }
    return features
  }

  /// The server's own checksum of a file, with HASH or one of the older commands it names. Nil if it offers none, or doesn't
  /// answer in time, which can happen with very large files.
  private func checksum(of path: String, _ kind: Checksum) async -> Data? {
    let features = await features(), name = CloudPath.name(path)
    let answer: Data?
    if let algorithm = kind.ftpName, features.hash.contains(algorithm) {
      answer = try? await browsing.run(.init(command: "OPTS HASH \(algorithm)", then: "HASH \(path)"), name: name)
    } else if let command = FTPReplies.command(for: kind), features.commands.contains(command) {
      answer = try? await browsing.run(.init(command: "\(command) \(path)"), name: name)
    } else {
      return nil
    }
    return answer.flatMap { FTPReplies.checksum(in: String(decoding: $0, as: UTF8.self), kind) }
  }

  func close() async {
    browsing.close()
    reading.close()
  }
}

/// Where a server is and how to sign in.
struct FTPServer: Sendable {
  /// The server doesn't know a newer command, so an older one is tried.
  enum Unsupported: Error { case command }

  let host: String
  let port: Int?
  let security: FTPSecurity
  let user: String
  let password: String
  /// Which versions of TLS it may use. The best is 1.3 where the TLS library continues its sessions on the connections for
  /// data (`ccurl_resumes_tls13`), and 1.2 elsewhere.
  var tls = TLSVersions.best

  enum TLSVersions: Sendable { case best, only12, only13 }

  /// Servers that didn't take a TLS 1.3 session on a connection for data and did take TLS 1.2, since the app started.
  static let onlyTLS12 = Mutex<Set<String>>([])

  /// Whether this libcurl's TLS library continues TLS 1.3 sessions on the connections for data: OpenSSL's for iOS and
  /// BoringSSL on Android do, macOS's LibreSSL doesn't.
  static var continuesTLS13: Bool { ccurl_resumes_tls13() != 0 }

  /// Where it is, as `onlyTLS12` knows it.
  var address: String { "\(host):\(port ?? (security == .implicitTLS ? 990 : 21))" }

  init(_ account: CloudAccount) {
    // People paste whole addresses, too.
    let text = account[.host]
    let url = text.contains("://") ? URL(string: text) : nil
    host = url?.host() ?? text.split(separator: "/").first.map(String.init) ?? text
    port = Int(account[.port]) ?? url?.port
    security = FTPSecurity(rawValue: account[.security]) ?? .explicitTLS
    user = account[.username]
    password = account[.password]
  }

  func url(_ path: String, isFolder: Bool) -> String {
    let scheme = security == .implicitTLS ? "ftps" : "ftp"
    let escaped = CloudPath.escape(path)
    return "\(scheme)://\(host.contains(":") ? "[\(host)]" : host)\(port.map { ":\($0)" } ?? "")/\(escaped)\(isFolder && !escaped.isEmpty ? "/" : "")"
  }

  func problem(_ code: Int32, reply: Int, name: String) -> any Error {
    switch code {
    case 6: CloudError.hostNotFound(host)
    case 7: CloudError.refused(host)
    case 28: CloudError.timedOut
    case 35 where security == .implicitTLS, 64: CloudError.noEncryption
    case 51, 58, 60, 77, 83, 90, 91: CloudError.untrustedCertificate
    case 67: CloudError.invalidCredentials
    case 70: CloudError.storageFull
    case 42: CancellationError()
    case 18, 52, 55, 56, 8, 12, 35: CloudError.offline
    // The relay, as a proxy, didn't connect it. Why, the route says, if it was the route.
    case 5, 97: CloudError.offline
    default:
      switch reply {
      case 430, 530: CloudError.invalidCredentials
      case 452, 552: CloudError.storageFull
      case 500...504: Unsupported.command
      case 521: CloudError.alreadyExists(name)
      case 550 where code == 9 || code == 78 || code == 19: CloudError.notFound(name)
      case 532, 550, 553: CloudError.accessDenied
      case 421, 425, 426: CloudError.busy
      default: CloudError.busy
      }
    }
  }
}

/// One connection, which does one thing at a time.
final class FTPConnection: @unchecked Sendable {
  struct Request: Sendable {
    var path = ""
    var isFolder = false
    var listing: String?
    var command: String?
    var then: String?
    var range: String?
    var append = false
    /// The most the server may send: what was asked for of a file, or what any listing or answer needs.
    var limit = HTTPClient.answerLimit
  }

  private let server: FTPServer
  private let router: NetworkRouter
  private let relay: LocalRelay
  private let queue = DispatchQueue(label: "Swirl.ftp", qos: .utility)
  /// Only touched on `queue`.
  private var handle: UnsafeMutableRawPointer?
  /// The way the connection of `handle` went. Only touched on `queue`.
  private var handleWay: FTPWay?

  init(_ server: FTPServer, router: NetworkRouter = .shared, relay: LocalRelay = .shared) {
    self.server = server
    self.router = router
    self.relay = relay
  }
  deinit { if let handle { ccurl_close(handle) } }

  func close() {
    queue.async {
      if let handle = self.handle { ccurl_close(handle) }
      self.handle = nil
      self.handleWay = nil
    }
  }

  fileprivate final class Exchange {
    var received = Data()
    /// The most it takes from the server: a listing or answer that goes on without end would fill the memory.
    let limit: Int
    var isTooLarge = false
    /// Whether the pipe gave anything already, which can't be given again.
    var hasSent = false
    let pipe: BytePipe?
    let isCancelled: () -> Bool
    /// The way it went isn't the way anymore. It stops, and isn't the person stopping it.
    let isStale: () -> Bool
    let progress: ((Int64) -> Void)?
    init(limit: Int, pipe: BytePipe?, isCancelled: @escaping () -> Bool, isStale: @escaping () -> Bool, progress: ((Int64) -> Void)?) {
      self.limit = limit
      self.pipe = pipe
      self.isCancelled = isCancelled
      self.isStale = isStale
      self.progress = progress
    }
  }

  @discardableResult
  func run(_ request: Request, name: String, sending pipe: BytePipe? = nil, progress: (@Sendable (Int64) -> Void)? = nil) async throws -> Data {
    // A line break would start another command.
    guard !(request.path + (request.command ?? "") + (request.then ?? "")).unicodeScalars.contains(where: { $0.value < 32 }) else { throw CloudError.invalidName }
    // It waits here while the route isn't ready, and never goes another way meanwhile.
    let way = try await FTPWay.current(to: server.host, router: router, relay: relay)
    let cancelled = Flag(), stale = Flag()
    // Straight there, nothing else would end a connection that the route left behind, such as when the VPN is turned on.
    // Through the relay, it ends what it carries itself.
    let watch = router.watch(way.route) {
      stale.set()
      pipe?.stop()
    }
    defer { watch.cancel() }
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, any Error>) in
        queue.async {
          let exchange = Exchange(limit: request.limit, pipe: pipe, isCancelled: { cancelled.isSet }, isStale: { stale.isSet }, progress: progress)
          continuation.resume(with: Result { try self.perform(request, name, way, exchange) })
        }
      }
    } onCancel: {
      cancelled.set()
      pipe?.stop()
    }
  }

  private func perform(_ request: Request, _ name: String, _ way: FTPWay, _ exchange: Exchange) throws -> Data {
    let versions = server.tls == .best && FTPServer.onlyTLS12.withLock({ $0.contains(server.address) }) ? .only12 : server.tls
    var (code, reply) = attempt(request, way, exchange, versions)
    // A server that wants the data in the TLS session of the commands, and didn't take it with TLS 1.3, gets TLS 1.2 from
    // now on, whose sessions all of them continue. It's tried again at once unless something was sent already, which
    // couldn't be sent again: then the next time goes with TLS 1.2.
    if code != 0, versions == .best, server.security != .none, ccurl_resumes_tls13() != 0, [425, 522].contains(reply), !exchange.isCancelled(),
      !exchange.isStale()
    {
      if exchange.hasSent {
        FTPServer.onlyTLS12.withLock { _ = $0.insert(server.address) }
      } else {
        exchange.received = Data()
        (code, reply) = attempt(request, way, exchange, .only12)
        if code == 0 { FTPServer.onlyTLS12.withLock { _ = $0.insert(server.address) } }
      }
    }
    guard code != 0 else { return exchange.received }
    if exchange.isTooLarge { throw CloudError.server(String(localized: "The server sent much more than expected.")) }
    let problem = server.problem(code, reply: reply, name: name)
    // The route changed under it, which isn't the person stopping it: it goes again, the new way.
    if exchange.isStale(), !exchange.isCancelled() { throw CloudError.offline }
    // Through the relay, curl only sees the connection fail. When the route was why, it says so.
    if way.proxy != nil, [5, 6, 7, 18, 28, 52, 55, 56, 97].contains(code), let refusal = router.refusal(.ftp, to: server.host) { throw refusal }
    throw problem
  }

  /// One go of the request with libcurl, on the connection that's kept. After a failure the connection may be in any state,
  /// so the next request starts a new one.
  private func attempt(_ request: Request, _ way: FTPWay, _ exchange: Exchange, _ versions: FTPServer.TLSVersions) -> (code: Int32, reply: Int) {
    // A connection that went another way is never used again.
    if let handle, handleWay != way {
      ccurl_close(handle)
      self.handle = nil
    }
    if handle == nil {
      handle = ccurl_open()
      handleWay = way
    }
    // curl's "failed to start", which is temporary.
    guard let handle else { return (2, 0) }
    let security: ccurl_security =
      switch server.security {
      case .none: ccurl_plain
      case .explicitTLS: ccurl_explicit_tls
      case .implicitTLS: ccurl_implicit_tls
      }
    let tls: ccurl_tls =
      switch versions {
      case .best: ccurl_tls_best
      case .only12: ccurl_tls_12
      case .only13: ccurl_tls_13
      }
    var reply = 0
    let context = Unmanaged.passUnretained(exchange).toOpaque()
    // The relay's address has its password, so it's wiped afterwards like the others.
    let texts = [server.url(request.path, isFolder: request.isFolder), server.user, server.password] + (way.proxy.map { [$0] } ?? [])
    let code = withStrings(texts) { base in
      withOptionalString(request.listing) { listing in
        withOptionalString(request.command) { command in
          withOptionalString(request.then) { then in withOptionalString(request.range) { range in
            var options = ccurl_request(
              url: base[0], user: base[1], password: base[2], security: security, tls: tls, listing: listing, command: command, then: then,
              range: range, upload: exchange.pipe == nil ? 0 : 1, append: request.append ? 1 : 0, proxy: base.count > 3 ? base[3] : nil)
            return ccurl_perform(
              handle, &options,
              { bytes, count, context in
                let exchange = Unmanaged<Exchange>.fromOpaque(context!).takeUnretainedValue()
                guard exchange.received.count + count <= exchange.limit else {
                  exchange.isTooLarge = true
                  return 0
                }
                exchange.received.append(UnsafeRawPointer(bytes).assumingMemoryBound(to: UInt8.self), count: count)
                return count
              },
              { bytes, count, context in
                let exchange = Unmanaged<Exchange>.fromOpaque(context!).takeUnretainedValue()
                let given = exchange.pipe?.read(into: UnsafeMutableRawBufferPointer(start: bytes, count: count)) ?? ccurl_stop
                if given > 0, given != ccurl_stop { exchange.hasSent = true }
                return given
              },
              { context, uploaded in
                let exchange = Unmanaged<Exchange>.fromOpaque(context!).takeUnretainedValue()
                exchange.progress?(uploaded)
                return exchange.isCancelled() || exchange.isStale() ? 1 : 0
              }, context, &reply)
          } }
        }
      }
    }
    if code != 0 {
      ccurl_close(handle)
      self.handle = nil
      self.handleWay = nil
    }
    return (code, reply)
  }

  private func withStrings<R>(_ strings: [String], _ body: ([UnsafePointer<CChar>]) -> R) -> R {
    let copies = strings.map { strdup($0)! }
    defer {
      // The password was in one of these.
      for copy in copies {
        ccurl_wipe(copy)
        free(copy)
      }
    }
    return body(copies.map { UnsafePointer($0) })
  }

  private func withOptionalString<R>(_ string: String?, _ body: (UnsafePointer<CChar>?) -> R) -> R {
    if let string { string.withCString(body) } else { body(nil) }
  }
}

final class Flag: Sendable {
  private let value = Atomic(false)
  var isSet: Bool { value.load(ordering: .relaxed) }
  func set() { value.store(true, ordering: .relaxed) }
}

/// Hands bytes from async code to code that waits for them, holding only a few megabytes. Each chunk stays counted in
/// the app's memory until the connection has taken all of it.
final class BytePipe: @unchecked Sendable {
  static let capacity = 8 * 1_048_576
  private let condition = NSCondition()
  private var chunks: [(data: Data, memory: Counted?)] = []
  /// How much of the first chunk was taken already.
  private var offset = 0
  private var count = 0
  private var isEnded = false
  private var isStopped = false
  private var waiting: [CheckedContinuation<Void, Never>] = []
  private let capacity: Int

  init(capacity: Int = BytePipe.capacity) { self.capacity = capacity }

  /// Returns false once the other side is gone.
  func write(_ data: Data, counted memory: Counted? = nil) async -> Bool {
    guard !data.isEmpty else {
      memory?.release()
      return true
    }
    await withCheckedContinuation { continuation in
      condition.withLock {
        if isStopped || count < capacity { continuation.resume() } else { waiting.append(continuation) }
      }
    }
    return condition.withLock {
      guard !isStopped else { return false }
      chunks.append((data, memory))
      count += data.count
      condition.signal()
      return true
    }
  }

  func end() {
    condition.withLock {
      isEnded = true
      condition.signal()
    }
  }

  func stop() {
    let (released, dropped) = condition.withLock {
      isStopped = true
      defer {
        waiting = []
        chunks = []
        offset = 0
        count = 0
      }
      condition.broadcast()
      return (waiting, chunks.compactMap { $0.memory })
    }
    for memory in dropped { memory.release() }
    for continuation in released { continuation.resume() }
  }

  /// Waits for bytes. Returns 0 at the end.
  func read(into buffer: UnsafeMutableRawBufferPointer) -> Int {
    condition.lock()
    while chunks.isEmpty, !isEnded, !isStopped { condition.wait() }
    guard !isStopped else {
      condition.unlock()
      return ccurl_stop
    }
    guard let first = chunks.first, let target = buffer.baseAddress, buffer.count > 0 else {
      condition.unlock()
      return 0
    }
    // From where the last read ended, without copying what's left of the chunk.
    let length = min(first.data.count - offset, buffer.count), from = first.data.startIndex + offset
    first.data.copyBytes(to: target.assumingMemoryBound(to: UInt8.self), from: from..<from + length)
    offset += length
    var taken: Counted?
    if offset == first.data.count {
      taken = chunks.removeFirst().memory
      offset = 0
    }
    count -= length
    let released = count < capacity ? waiting : []
    if !released.isEmpty { waiting = [] }
    condition.unlock()
    taken?.release()
    for continuation in released { continuation.resume() }
    return length
  }
}

/// Sends a file in one long upload. It works out SHA-256 while sending, and the checksum the server offers if that's
/// another one, and compares them before the file gets its name.
private actor FTPWriter: CloudWriter {
  /// The pipe, and a chunk that waits to go into it.
  static let need = BytePipe.capacity + 1_048_576

  let start: Int64
  nonisolated let memoryNeed = FTPWriter.need
  private let pipe = BytePipe()
  private let upload: Task<Void, any Error>
  private let connection: FTPConnection
  private let memory: WriterMemory
  private var sums: Checksums
  private var written: Int64
  /// Checks the file, and gives it its name once it's complete.
  private let publish: @Sendable (_ size: Int64, _ sums: [Checksum: Data]) async throws -> CloudReceipt
  private let discard: @Sendable () async -> Void
  private(set) var receipt: CloudReceipt?
  private var isOver = false

  init(
    _ connection: FTPConnection, path: String, start: Int64, memory: WriterMemory, checksums: Set<Checksum>,
    progress: @escaping @Sendable (Int64) -> Void, publish: @escaping @Sendable (Int64, [Checksum: Data]) async throws -> CloudReceipt,
    discard: @escaping @Sendable () async -> Void
  ) {
    self.connection = connection
    self.start = start
    self.memory = memory
    sums = Checksums(checksums)
    self.publish = publish
    self.discard = discard
    written = start
    let pipe = pipe
    upload = Task {
      do {
        try await connection.run(.init(path: path, append: start > 0), name: CloudPath.name(path), sending: pipe) { progress(start + $0) }
      } catch {
        pipe.stop()
        throw error
      }
    }
  }

  func write(_ data: Data) async throws {
    guard !isOver else { throw CancellationError() }
    // Counted before it waits in the pipe, and given back once the connection has taken it.
    let counted = try await memory.take(data.count, waiting: true)
    try await send(data, counted: counted)
  }

  func write(_ data: Data, counted hold: any CloudMemoryHold) async throws {
    // These stay where they are until the connection has taken them, counted by whoever made them.
    let given = Counted(given: hold, bytes: data.count)
    guard !isOver else { throw CancellationError() }
    try await send(data, counted: given)
  }

  private func send(_ data: Data, counted: Counted?) async throws {
    sums.update(data)
    written += Int64(data.count)
    // When the upload failed, its error says why.
    guard await pipe.write(data, counted: counted) else {
      try await upload.value
      throw CancellationError()
    }
  }

  func finish() async throws {
    guard !isOver else { throw CancellationError() }
    do {
      pipe.end()
      try await withTaskCancellationHandler { try await upload.value } onCancel: { upload.cancel() }
      connection.close()
      receipt = try await publish(written, sums.finalize())
      isOver = true
      memory.close()
    } catch {
      memory.close()
      throw error
    }
  }

  func cancel() async {
    // A file that has its name stays.
    guard receipt == nil else { return }
    isOver = true
    upload.cancel()
    pipe.stop()
    _ = try? await upload.value
    connection.close()
    memory.close()
    await discard()
  }

  /// The server knows how much it has, so there's nothing to remember but that it was started.
  func checkpoint() async -> CloudCheckpoint? { CloudCheckpoint(offset: start) }
}

/// What FTP servers answer to FEAT, and to the commands that give a file's checksum.
enum FTPReplies {
  struct Features: Sendable, Equatable {
    /// The algorithms HASH offers, in the server's words, such as "SHA-256".
    var hash: Set<String> = []
    /// The older commands it names, such as "XSHA256".
    var commands: Set<String> = []

    /// The checksums it can compare, the best first.
    var checksums: [Checksum] {
      [Checksum.sha256, .sha1, .md5, .crc32].filter { kind in
        kind.ftpName.map(hash.contains) == true || FTPReplies.command(for: kind).map(commands.contains) == true
      }
    }
  }

  /// From the lines of the answer to FEAT: "211-Features:", " HASH SHA-256*;SHA-1;MD5", " XCRC", "211 End". Other lines,
  /// such as those of signing in, are left out.
  static func features(_ text: String) -> Features {
    var result = Features()
    for line in text.split(whereSeparator: \.isNewline).prefix(500) where line.first == " " {
      let words = line.trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 1)
      guard let first = words.first?.uppercased() else { continue }
      if first == "HASH", words.count > 1 {
        let names = words[1].split(separator: ";").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "* ")).uppercased() }
        result.hash = Set(names.filter { !$0.isEmpty && $0.count <= 32 })
      } else if ["XSHA256", "XSHA1", "XMD5", "XCRC"].contains(first) {
        result.commands.insert(first)
      }
    }
    return result
  }

  static func command(for kind: Checksum) -> String? {
    switch kind {
    case .sha256: "XSHA256"
    case .sha1: "XSHA1"
    case .md5: "XMD5"
    case .crc32: "XCRC"
    case .crc32c: nil
    }
  }

  /// The checksum in the last answer that says yes: "213 SHA-256 0-49 3a7b… name" to HASH, "250 3a7b…" to the older
  /// commands. Nil if there's none of this kind's size.
  static func checksum(in text: String, _ kind: Checksum) -> Data? {
    let lines = text.split(whereSeparator: \.isNewline)
    guard let line = lines.last(where: { $0.count > 4 && $0.first == "2" && $0.dropFirst(3).first == " " && $0.prefix(3).allSatisfy(\.isNumber) })
    else { return nil }
    for word in line.dropFirst(4).split(separator: " ").prefix(8) {
      // Some servers leave out the zeros at the start of a CRC.
      let digits = kind == .crc32 && word.count < 8 ? String(repeating: "0", count: 8 - word.count) + word : String(word)
      if let value = Data(hexString: digits), value.count == kind.size { return value }
    }
    return nil
  }
}

/// Reads folder listings.
enum FTPListing {
  /// The standard format of newer servers: "type=file;size=12;modify=20260102030405; name".
  static func machine(_ text: String, in folder: String) -> [CloudItem] {
    text.split(whereSeparator: \.isNewline).compactMap { line in
      guard let space = line.firstIndex(of: " ") else { return nil }
      let name = String(line[line.index(after: space)...])
      var facts: [String: String] = [:]
      for fact in line[..<space].split(separator: ";") {
        let pair = fact.split(separator: "=", maxSplits: 1)
        if pair.count == 2 { facts[pair[0].lowercased()] = String(pair[1]) }
      }
      let type = facts["type"]?.lowercased() ?? "file"
      guard type == "file" || type == "dir", CloudPath.isValidName(name) else { return nil }
      return CloudItem(
        path: CloudPath.join(folder, name), isFolder: type == "dir", size: type == "dir" ? nil : size(facts["size"]),
        modified: facts["modify"].flatMap(date))
    }
  }

  /// What "ls -l" prints, which older servers send.
  static func unix(_ text: String, in folder: String) -> [CloudItem] {
    text.split(whereSeparator: \.isNewline).compactMap { line in
      let parts = line.split(separator: " ", maxSplits: 8, omittingEmptySubsequences: true)
      guard parts.count == 9, let kind = parts[0].first, kind == "d" || kind == "-" else { return nil }
      let name = String(parts[8])
      guard CloudPath.isValidName(name) else { return nil }
      return CloudItem(path: CloudPath.join(folder, name), isFolder: kind == "d", size: kind == "d" ? nil : size(parts[4]))
    }
  }

  /// A file's size as the server wrote it. A negative one is nonsense from a server that can't be trusted, so it's unknown.
  private static func size<S: StringProtocol>(_ text: S?) -> Int64? {
    guard let text, let value = Int64(text), value >= 0 else { return nil }
    return value
  }

  private static func date(_ text: String) -> Date? {
    let digits = text.prefix(14)
    guard digits.count == 14, let number = Int(digits) else { return nil }
    return DateComponents(
      calendar: Calendar(identifier: .gregorian), timeZone: .gmt, year: number / 10_000_000_000, month: number / 100_000_000 % 100,
      day: number / 1_000_000 % 100, hour: number / 10_000 % 100, minute: number / 100 % 100, second: number % 100
    ).date
  }
}

extension CloudAccount {
  /// Whether the forms ask before this connection sends its password to an FTP server without encryption: the first time
  /// for that server, and not again for a saved connection that already went to it that way.
  public func asksBeforePlainFTP(replacing existing: CloudAccount?) -> Bool {
    guard provider == .ftp, isUnencrypted else { return false }
    guard let existing else { return true }
    return !(existing.isUnencrypted && existing[.host] == self[.host] && existing[.port] == self[.port])
  }
}
