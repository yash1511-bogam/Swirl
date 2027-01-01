#if os(Android) || os(Linux)
import Crypto
import CryptoExtras
#else
import CryptoKit
#endif
import Foundation

/// Sends a file to cloud storage while it's still being made, from its first byte to its last. Nothing is written to this
/// device: what hasn't been sent yet is only in memory, and that memory is counted in the app's budget (`CloudMemory`).
public protocol CloudWriter: Sendable {
  /// Where the first bytes belong. After an interruption, that's as far as the file safely got.
  var start: Int64 { get async }
  /// Adds the next bytes. Waits while too much is still on its way, which slows down whoever makes them.
  func write(_ data: Data) async throws
  /// Like `write`, for bytes whose memory is counted already by whoever made them. The writer keeps `hold` for as long as
  /// it keeps the bytes, and gives back as many as have safely arrived or were dropped.
  func write(_ data: Data, counted hold: any CloudMemoryHold) async throws
  /// How many bytes it has to be able to keep in memory at least, to get on. Nothing for writers that send at once.
  var memoryNeed: Int { get }
  /// Sends what's left and compares what arrived with what was sent. The file appears in the storage once this returns.
  /// - Throws: `CloudError.damaged` if the service has something else than what was sent, which is removed again.
  ///   `CloudError.alreadyExists` if something else took the name meanwhile, and the service can't give the file another one.
  func finish() async throws
  /// Gives up and removes what was sent.
  func cancel() async
  /// Where to continue after an interruption, if the service can.
  func checkpoint() async -> CloudCheckpoint?
  /// Where the file is, and how sure it is that it arrived whole. Nil until `finish()` has returned.
  var receipt: CloudReceipt? { get async }
}

extension CloudWriter {
  /// A writer that compares nothing says nothing.
  public var receipt: CloudReceipt? { get async { nil } }

  public var verification: CloudVerification { get async { await receipt?.verification ?? .notChecked } }
}

/// How far an unfinished file got. It holds the service's names for the parts, never any of the file.
public struct CloudCheckpoint: Codable, Sendable, Equatable {
  /// The bytes that have safely arrived, counted from the start.
  public var offset: Int64
  var id: String = ""
  var tags: [String] = []
  var partSize: Int64 = 0
  /// What's known of each part beyond its tag. Checkpoints of earlier versions don't have it.
  var parts: [PartRecord]?
  /// How far the checksums of the whole file got, for those that can be continued.
  var sums: [String: String]?
  /// For a file that's encrypted on its way (`CryptWriter`): its nonce, and how much of what's encrypted arrived, which is
  /// further than `offset` says of the file itself.
  var cipherNonce: Data?
  var cipherOffset: Int64?
}

/// One part that arrived: what the service needs to put the parts together, and what checking the whole needs later.
struct PartRecord: Codable, Sendable, Equatable {
  var tag: String
  /// What was sent in it, as each service wants it: MD5 in hexadecimal, SHA-256 in Base64.
  var md5: String?
  var sha256: String?
  var size: Int64?
  /// Whether the service's own checksum of the part was the same as what was sent.
  var isConfirmed = false
}

extension HTTPClient {
  /// How many more copies of a request's body are made while it's on its way. Foundation on Android copies each body once.
  #if os(Android) || os(Linux)
  static let bodyCopies = 1
  #else
  static let bodyCopies = 0
  #endif
}

/// How a service takes a file in parts.
struct PartService: Sendable {
  struct Part: Sendable {
    var index: Int
    var data: Data
    /// Worked out once before the part is sent, so that trying again doesn't read it again.
    var sums: [Checksum: Data] = [:]
  }

  /// What's known when the file is complete, for checking it.
  struct Arrival: Sendable {
    var path: String
    var size: Int64
    /// The checksums of the whole file that could be worked out.
    var sums: [Checksum: Data]
    /// Nil when it went in one go.
    var parts: [PartRecord]?
    /// What the service answered last.
    var answer: HTTPClient.Response?
  }

  /// Where the file goes.
  var path: String
  /// Its size, if that's known.
  var size: Int64?
  var partSize: Int64
  /// How many parts to send at once, if there's room for them. Some services only take them in order.
  var atOnce = 3
  /// What's worked out of each part before it's sent, and of the whole file while it goes.
  var partSums: Set<Checksum> = []
  var fileSums: Set<Checksum> = []

  /// Sends a file that goes in one go. `body` is the file when it's called, and again when it throws.
  var whole: @Sendable (_ path: String, _ body: inout Data, _ sums: [Checksum: Data], _ sent: @escaping @Sendable (Int64) -> Void) async throws
    -> HTTPClient.Response
  var begin: @Sendable () async throws -> String
  var part: @Sendable (_ id: String, Part, _ sent: @escaping @Sendable (Int64) -> Void) async throws -> PartRecord
  /// Puts the parts together, and says where the file is, which can be another name if the service could give it one.
  var complete: @Sendable (_ id: String, _ parts: [PartRecord], _ sums: [Checksum: Data]) async throws -> (path: String, answer: HTTPClient.Response?)
  var abort: @Sendable (_ id: String) async -> Void
  /// Compares what arrived with what was sent. If it's something else, it's removed and this throws `CloudError.damaged`.
  var check: @Sendable (Arrival) async throws -> CloudVerification
  /// Another free name like the one that was taken, for a file that's still in memory as a whole. Nil if there's none.
  var rename: (@Sendable (_ taken: String) async throws -> String)?
  /// How many parts go to the service at once, for all of its files together. Without it, `atOnce` do.
  var pace: PartPace?
  /// Where Swirl notes the uploads it begins at this service, until they're complete or removed (`UploadLedger`).
  var ledger: UploadLedger.Tag?
  /// For parts that the system sends instead (`CloudHandOver`): a request for a part that proves who's sending for long
  /// enough by itself, and what the service's answer to it means. Nil where the service needs Swirl's own connections.
  var prepare: (@Sendable (_ id: String, _ part: PreparedPart) async throws -> PreparedRequest)?
  var accept: (@Sendable (_ id: String, _ part: PreparedPart, _ answer: HTTPClient.Response) async throws -> PartRecord)?
}

/// Cuts a file into parts and sends several at a time.
///
/// Each part is counted in the app's memory before it's filled, and the count goes back once the service has confirmed it.
/// Bytes that are counted already, such as a torrent's pieces, aren't counted again: whole parts of them are sent as they
/// are, and their count goes back when the last of those parts has arrived. When there's no room for more parts, fewer go
/// at once, down to one.
actor PartWriter: CloudWriter {
  private struct Running {
    var index: Int
    var task: Task<PartRecord, any Error>
    /// What counts the part's memory. Its count goes back once the part has arrived and this is dropped, or once it's in its
    /// file, for a part that the system sends.
    var memory: [Counted]
    /// The whole file's checksums that can be continued, as they are with this part, for a checkpoint that ends with it.
    var sums: [String: String]
    /// What the service said about it, once it has arrived while parts before it are still on their way.
    var record: PartRecord?
  }

  private enum Stage {
    case open, finished, cancelled
    case failed(any Error)
  }

  private let service: PartService
  private let progress: @Sendable (Int64) -> Void
  private let memory: WriterMemory
  nonisolated let memoryNeed: Int
  let start: Int64

  private var path: String
  private var id: String?
  /// The part being filled, and what counts its memory.
  private var filling = Data()
  private var fillingMemory: [Counted] = []
  /// Where the next byte that hasn't gone out goes in the file, which is the start of the part being filled.
  private var position: Int64
  /// What the service said about each part that arrived, without gaps.
  private var records: [PartRecord]
  private var running: [Running] = []
  /// Stopped after an error, but maybe still on their way. Cancelling waits for them, so that nothing arrives afterwards.
  private var abandoned: [Task<PartRecord, any Error>] = []
  private var started: Int
  /// Of the whole file, worked out from the parts as they go, in order, whichever way each of them goes.
  private var sums: Checksums
  /// What can be continued of them, as it was with the last part that arrived, so a checkpoint can say how far they got.
  private var collected: [String: String]
  /// Whether its parts may go to the system while Swirl isn't running (`CloudHandOver`), as it was where it was made.
  private let source = CloudHandOver.source
  private var stage = Stage.open
  private(set) var receipt: CloudReceipt?
  private let sent: PartProgress
  private let partSize: Int

  init(
    _ service: PartService, memory: WriterMemory, resuming checkpoint: CloudCheckpoint? = nil, progress: @escaping @Sendable (Int64) -> Void
  ) {
    var service = service
    if let checkpoint, checkpoint.partSize > 0 { service.partSize = checkpoint.partSize }
    self.service = service
    self.memory = memory
    self.progress = progress
    partSize = Int(clamping: max(service.partSize, 1))
    path = service.path
    id = checkpoint.flatMap { $0.id.isEmpty ? nil : $0.id }
    records = checkpoint.map { $0.parts ?? $0.tags.map { PartRecord(tag: $0) } } ?? []
    started = records.count
    start = checkpoint?.offset ?? 0
    position = start
    let sums = Checksums(service.fileSums, continuing: checkpoint?.sums, at: start)
    self.sums = sums
    collected = sums.state
    sent = PartProgress(before: start)
    memoryNeed = PartWriter.need(for: service)
    // Continued: it's in use again.
    if let known = checkpoint.flatMap({ $0.id.isEmpty ? nil : $0.id }), let tag = service.ledger {
      UploadLedger.shared.opened(tag, token: known, path: service.path)
    }
  }

  deinit {
    // Forgotten without being finished or cancelled: what's there may still be continued another time.
    if let id { UploadLedger.shared.idle(id) }
  }

  /// Opens the writer's memory first: whoever gave it an account made room for what it needs.
  static func make(
    _ service: PartService, resuming checkpoint: CloudCheckpoint? = nil, progress: @escaping @Sendable (Int64) -> Void
  ) async throws -> PartWriter {
    var planned = service
    if let checkpoint, checkpoint.partSize > 0 { planned.partSize = checkpoint.partSize }
    let memory = try await WriterMemory.open(need: need(for: planned))
    return PartWriter(service, memory: memory, resuming: checkpoint, progress: progress)
  }

  /// One part on its way, and the copy that Android's Foundation makes of it.
  static func need(for service: PartService) -> Int {
    let part = Int(clamping: max(service.partSize, 1))
    let first = service.size.map { min(Int(clamping: max($0, 0)), part) } ?? part
    return max(first, 1) * (1 + HTTPClient.bodyCopies)
  }

  // MARK: Writing

  func write(_ data: Data) async throws {
    try checkOpen()
    try await add(data, given: nil)
  }

  func write(_ data: Data, counted hold: any CloudMemoryHold) async throws {
    // From now on the writer counts these bytes, and gives back their count when it doesn't keep them anymore.
    let given = Counted(given: hold, bytes: data.count)
    guard case .open = stage else {
      given.release()
      throw stopReason
    }
    try await add(data, given: given)
  }

  private func add(_ data: Data, given: Counted?) async throws {
    do {
      var rest = data
      var isShared = false
      // Whole parts of counted bytes go as they are, as slices of the same memory, which stays counted by whoever made it.
      if let given, filling.isEmpty {
        while rest.count >= partSize, rest.count > partSize || isKnownToGoOn(after: position + Int64(partSize)) {
          let part = rest.prefix(partSize)
          rest = rest.dropFirst(partSize)
          try await launch(part, memory: [given])
          isShared = true
        }
      }
      // The rest is copied into the part that's being filled, whose memory is counted first.
      while !rest.isEmpty {
        try checkOpen()
        if filling.count >= partSize { try await launchFilling() }
        let room = partSize - filling.count
        let piece = rest.prefix(room)
        try await ensureRoom(filling.count + piece.count)
        try checkOpen()
        filling.append(piece)
        rest = rest.dropFirst(piece.count)
        // A full part goes as soon as it's certain that it isn't the last one.
        if filling.count == partSize, isKnownToGoOn(after: position + Int64(partSize)) { try await launchFilling() }
      }
      // Nothing of them is kept anymore, unless parts are slices of them.
      if !isShared { given?.release() }
    } catch {
      stop(error)
      throw error
    }
  }

  /// Whether more of the file is known to come after this offset, so that a full part ending there isn't its last one.
  private func isKnownToGoOn(after offset: Int64) -> Bool { service.size.map { offset < $0 } ?? false }

  /// Makes sure the part being filled has counted room for `total` bytes before they're copied into it.
  private func ensureRoom(_ total: Int) async throws {
    let counted = fillingMemory.reduce(0) { $0 + $1.bytes }
    guard total > counted else { return }
    var more = total - counted
    if counted == 0 {
      // Room for the whole part at once, so that it isn't copied again while it grows.
      let remaining = service.size.map { Int(clamping: max($0 - position, 0)) }
      more = max(more, remaining.map { min($0, partSize) } ?? partSize)
    }
    let room = try await reserve(more)
    fillingMemory.append(room)
    filling.reserveCapacity(counted + more)
  }

  /// Counts memory for the writer. Beyond what it needs, it only takes what's free, and otherwise waits for its oldest part.
  private func reserve(_ bytes: Int) async throws -> Counted {
    while true {
      if let counted = try await memory.take(bytes, waiting: running.isEmpty) { return counted }
      try await collect()
      try checkOpen()
    }
  }

  private func launchFilling() async throws {
    let data = filling, held = fillingMemory
    filling = Data()
    fillingMemory = []
    try await launch(data, memory: held)
  }

  private func launch(_ data: Data, memory held: [Counted]) async throws {
    // The system sends the part instead, where it takes it (`CloudHandOver`). Its memory goes back once it's in its file,
    // so more parts can be on their way then.
    let isHanded = service.canHandOver && !data.isEmpty && CloudHandOver.takes(source, size: data.count)
    while running.count >= (isHanded ? service.handedAtOnce : service.atOnce) { try await collect() }
    try checkOpen()
    var held = held
    if !isHanded, HTTPClient.bodyCopies > 0, !data.isEmpty { held.append(try await reserve(data.count * HTTPClient.bodyCopies)) }
    let id = try await uploadID()
    try checkOpen()
    // The service's pace decides how many of its parts go at once, for all of its files together.
    if !isHanded, let pace = service.pace {
      try await pace.take()
      do { try checkOpen() } catch {
        pace.failed()
        throw error
      }
    }
    let index = started
    started += 1
    position += Int64(data.count)
    // In the order of the file, whichever way each part goes.
    sums.update(data)
    let task: Task<PartRecord, any Error>
    if isHanded {
      let bytes = PartBytes(data)
      let released: @Sendable () async -> Void = { [weak self] in await self?.handed(index) }
      task = Task { [service, progress, sent] in
        try await CloudHandOver.send(bytes, index: index, upload: id, of: service, sent: { progress(sent.update(index, $0)) }, released: released)
      }
    } else {
      task = Task { [service, progress, sent] in
        // The system sent it before Swirl was started again, and nobody was there to hear the answer.
        if service.canHandOver, let record = await CloudHandOver.adopted(index: index, upload: id, data: data, of: service) {
          service.pace?.arrived(Int64(data.count))
          progress(sent.update(index, Int64(data.count)))
          return record
        }
        var part = PartService.Part(index: index, data: data)
        part.sums = Checksums.of(data, service.partSums)
        do {
          let record = try await PartPace.$current.withValue(service.pace) { try await service.part(id, part) { progress(sent.update(index, $0)) } }
          service.pace?.arrived(Int64(data.count))
          progress(sent.update(index, Int64(data.count)))
          return record
        } catch {
          service.pace?.failed()
          throw error
        }
      }
    }
    running.append(Running(index: index, task: task, memory: held, sums: sums.state))
    // Noted once it's there, not only when its place is needed: a checkpoint counts it then, and its memory goes back.
    Task { [weak self] in
      if let record = try? await task.value { await self?.arrived(index, record) }
    }
  }

  /// Notes a part that arrived, and every one after it that did so before. Without gaps, as a checkpoint needs them.
  private func arrived(_ index: Int, _ record: PartRecord) {
    guard let place = running.firstIndex(where: { $0.index == index }) else { return }
    running[place].record = record
    running[place].memory = []
    while let first = running.first, let record = first.record {
      running.removeFirst()
      records.append(record)
      collected = first.sums
    }
  }

  /// A part that the system sends is in its file. Its memory goes back now, while it's on its way.
  private func handed(_ index: Int) {
    guard let place = running.firstIndex(where: { $0.index == index }) else { return }
    running[place].memory = []
  }

  private func uploadID() async throws -> String {
    if let id { return id }
    let new = try await service.begin()
    // Another call may have begun one meanwhile. The first one counts, and the other would only be charged for.
    if let id {
      await service.abort(new)
      return id
    }
    // Given up while it began, when cancelling didn't know yet what to remove.
    guard case .open = stage else {
      await service.abort(new)
      throw stopReason
    }
    id = new
    if let tag = service.ledger { UploadLedger.shared.opened(tag, token: new, path: path) }
    return new
  }

  /// Waits for the oldest part. The others stay on their way.
  private func collect() async throws {
    guard let first = running.first else { return }
    let task = first.task, record: PartRecord
    do {
      record = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    } catch {
      stop(error)
      throw error
    }
    guard running.first?.index == first.index else { return }
    running.removeFirst()
    records.append(record)
    collected = first.sums
  }

  // MARK: Finishing

  func finish() async throws {
    try checkOpen()
    do {
      // A small file goes in one go, unless the system takes it: then as an upload of a single part, which it can send.
      if id == nil, started == 0, !(service.canHandOver && !filling.isEmpty && CloudHandOver.takes(source, size: filling.count)) {
        try await sendWhole()
      } else {
        if !filling.isEmpty { try await launchFilling() }
        while !running.isEmpty { try await collect() }
        try checkOpen()
        guard let id else { throw CloudError.busy }
        let total = sums.finalize()
        let (place, answer) = try await service.complete(id, records, total)
        UploadLedger.shared.closed(id)
        path = place
        let verification = try await service.check(.init(path: path, size: position, sums: total, parts: records, answer: answer))
        receipt = CloudReceipt(path: path, size: position, verification: verification, sha256: total[.sha256])
      }
      stage = .finished
      memory.close()
    } catch {
      stop(error)
      throw error
    }
  }

  private func sendWhole() async throws {
    var body = filling, held = fillingMemory
    filling = Data()
    fillingMemory = []
    if HTTPClient.bodyCopies > 0, !body.isEmpty { held.append(try await reserve(body.count * HTTPClient.bodyCopies)) }
    let size = Int64(body.count)
    // SHA-256 as well, which costs little for a file that's in memory anyway: reading it back can be compared with it.
    let total = Checksums.of(body, service.partSums.union(service.fileSums).union([.sha256]))
    var answer: HTTPClient.Response?
    var tries = 0
    while answer == nil {
      do {
        answer = try await service.whole(path, &body, total) { [progress] in progress($0) }
      } catch let error as CloudError {
        // Something took the name while the file was on its way. It's still here, so it goes again under another one.
        guard case .alreadyExists = error, tries < 3, let rename = service.rename else { throw error }
        tries += 1
        path = try await rename(path)
        try checkOpen()
      }
    }
    progress(size)
    position = size
    let verification = try await service.check(.init(path: path, size: size, sums: total, parts: nil, answer: answer))
    receipt = CloudReceipt(path: path, size: size, verification: verification, sha256: total[.sha256])
    for counted in held { counted.release() }
  }

  // MARK: Stopping

  func cancel() async {
    if case .finished = stage { return }
    if case .open = stage { stage = .cancelled }
    let tasks = running.map(\.task) + abandoned
    running = []
    abandoned = []
    filling = Data()
    fillingMemory = []
    for task in tasks { task.cancel() }
    // A part that's still on its way could arrive after the upload was given up, and be stored and charged for.
    for task in tasks { _ = try? await task.value }
    memory.close()
    if let id {
      await service.abort(id)
      UploadLedger.shared.closed(id)
    }
  }

  func checkpoint() async -> CloudCheckpoint? {
    guard let id, !records.isEmpty else { return nil }
    // The last part is shorter than the others, once it has arrived too.
    let offset = records.reduce(Int64(0)) { $0 + ($1.size ?? Int64(partSize)) }
    return CloudCheckpoint(offset: offset, id: id, tags: records.map(\.tag), partSize: Int64(partSize), parts: records, sums: collected)
  }

  /// After an error it does nothing more, and gives back all of its memory at once.
  private func stop(_ error: any Error) {
    guard case .open = stage else { return }
    stage = .failed(error)
    if let id { UploadLedger.shared.idle(id) }
    abandoned += running.map(\.task)
    for part in running { part.task.cancel() }
    running = []
    filling = Data()
    fillingMemory = []
    memory.close()
  }

  private func checkOpen() throws {
    guard case .open = stage else { throw stopReason }
  }

  private var stopReason: any Error {
    if case .failed(let error) = stage { return error }
    return CancellationError()
  }
}

extension CloudDrive {
  /// Uploads a file from this device.
  /// - Parameter bandwidth: The limit its bytes take their turns in, such as the one for everything this device sends to the
  ///   cloud. Nil for none.
  @discardableResult
  public func upload(
    _ file: URL, to path: String, within bandwidth: (any CloudBandwidth)? = nil, progress: @escaping @Sendable (Int64) -> Void
  ) async throws -> CloudReceipt? {
    guard let handle = try? FileHandle(forReadingFrom: file), let size = try? handle.seekToEnd() else {
      throw CloudError.fileMissing(file.lastPathComponent)
    }
    defer { try? handle.close() }
    try handle.seek(toOffset: 0)
    let writer = try await write(to: path, size: Int64(size), resuming: nil, progress: progress).limited(by: bandwidth)
    do {
      while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty { try await writer.write(chunk) }
      try await writer.finish()
      return await writer.receipt
    } catch {
      await Task.detached { await writer.cancel() }.value
      throw error
    }
  }

  /// A name like this one that's free in its folder, also of files that are still on their way.
  public func freeName(like path: String) async throws -> String {
    let parent = CloudPath.parent(path)
    let there: [CloudItem]
    do { there = try await list(parent) } catch CloudError.notFound { there = [] }
    return CloudPath.join(parent, CloudPath.available(CloudPath.name(path), among: CloudPath.taken(there)))
  }
}
