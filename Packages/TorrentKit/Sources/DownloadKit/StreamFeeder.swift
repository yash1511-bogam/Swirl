import Foundation

/// Passes a download on to a stream destination, such as cloud storage, in order and without the disk. Bytes that arrive
/// before their turn wait in memory that's counted. The connection that loads the next bytes never needs any, so the
/// download always gets on, however little memory there is. With hashes of parts, each part is checked before it's sent.
actor StreamFeeder {
  let stream: any DownloadStream
  /// The next byte the stream takes.
  private(set) var position: Int64
  /// Everything before this has been sent. With part hashes, it's where the part that's being collected begins.
  private(set) var sent: Int64
  private var early: [Int64: (data: Data, hold: (any DownloadMemoryHold)?)] = [:]
  private(set) var earlyBytes: Int64 = 0
  private var hashers: [DigestHasher]
  private let pieces: DownloadPieces?
  private let size: Int64?
  private var collected = Data()
  /// The file's first bytes, to see whether they fit its name.
  private(set) var start = Data()
  /// Writes to the stream go one after the other, in order, also while one of them waits for the destination.
  private var isBusy = false
  private var waiting: [CheckedContinuation<Void, Never>] = []

  /// The largest part that's held back for its check. Larger ones go on at once and are checked with the whole file.
  static let largestCheckedPart: Int64 = 16 << 20

  /// - Parameters:
  ///   - begin: Where the stream continues, from its `start`.
  ///   - algorithms: Checksums of the whole file to work out. Only when it begins at 0 can they be.
  init(stream: any DownloadStream, begin: Int64, algorithms: [DownloadDigest.Algorithm], pieces: DownloadPieces?, size: Int64?) {
    self.stream = stream
    position = begin
    sent = begin
    hashers = begin == 0 ? algorithms.map { DigestHasher($0) } : []
    self.size = size
    if let pieces, let size, pieces.fits(size: size), pieces.length <= Self.largestCheckedPart, begin % pieces.length == 0 {
      self.pieces = pieces
    } else {
      self.pieces = nil
    }
  }

  /// Whether every part is checked before it leaves.
  var checksParts: Bool { pieces != nil }
  var hashesWholeFile: Bool { !hashers.isEmpty }

  private func lock() async {
    guard isBusy else {
      isBusy = true
      return
    }
    // Whoever lets go hands the turn over, so it stays busy.
    await withCheckedContinuation { waiting.append($0) }
  }

  private func unlock() {
    if waiting.isEmpty { isBusy = false } else { waiting.removeFirst().resume() }
  }

  /// Takes bytes that belong at `offset`, and passes on whatever is now next. Returns the stretches whose parts didn't match
  /// their hashes: they were dropped, and have to be loaded again.
  func put(_ data: Data, at offset: Int64, hold: (any DownloadMemoryHold)?) async throws -> [Range<Int64>] {
    await lock()
    defer { unlock() }
    let end = offset + Int64(data.count)
    guard end > position else {
      hold?.release(data.count)
      return []
    }
    if offset > position {
      if let old = early[offset] {
        // The same bytes again: the longer one stays.
        guard old.data.count < data.count else {
          hold?.release(data.count)
          return []
        }
        old.hold?.release(old.data.count)
        earlyBytes -= Int64(old.data.count)
      }
      early[offset] = (data, hold)
      earlyBytes += Int64(data.count)
      return []
    }
    var damaged = try await take(offset == position ? data : Data(data.dropFirst(Int(position - offset))))
    hold?.release(data.count)
    // What waited may be next now.
    while let key = early.keys.filter({ $0 <= position }).min(), let entry = early.removeValue(forKey: key) {
      earlyBytes -= Int64(entry.data.count)
      if key + Int64(entry.data.count) > position {
        damaged += try await take(key == position ? entry.data : Data(entry.data.dropFirst(Int(position - key))))
      }
      entry.hold?.release(entry.data.count)
    }
    return damaged
  }

  private func take(_ chunk: Data) async throws -> [Range<Int64>] {
    guard let pieces else {
      try await emit(chunk)
      position += Int64(chunk.count)
      sent = position
      return []
    }
    position += Int64(chunk.count)
    collected.append(chunk)
    var damaged: [Range<Int64>] = []
    while true {
      let index = Int(sent / pieces.length)
      guard index < pieces.hashes.count else { break }
      let range = pieces.range(index, size: size ?? DownloadLimits.largestFile)
      let length = Int(range.upperBound - range.lowerBound)
      guard length > 0, collected.count >= length else { break }
      let part = Data(collected.prefix(length))
      if DigestHasher.hash(part, pieces.algorithm) == pieces.hashes[index] {
        try await emit(part)
        sent += Int64(length)
        collected = Data(collected.dropFirst(length))
      } else {
        // Everything from the bad part on is dropped, and the stream waits there again.
        damaged.append(range.lowerBound..<position)
        position = range.lowerBound
        collected = Data()
        break
      }
    }
    return damaged
  }

  /// Sends bytes that begin at `sent`.
  private func emit(_ bytes: Data) async throws {
    if Int64(start.count) == sent, start.count < ContentSniffer.window { start.append(bytes.prefix(ContentSniffer.window - start.count)) }
    for index in hashers.indices { hashers[index].update(bytes) }
    do {
      try await stream.write(bytes)
    } catch {
      throw Self.problem(error)
    }
  }

  /// Sends what's left of a file whose last part had nothing to be checked against.
  func flush() async throws {
    await lock()
    defer { unlock() }
    guard !collected.isEmpty else { return }
    let rest = collected
    collected = Data()
    try await emit(rest)
    sent = position
  }

  /// The whole file's checksums, if everything since its first byte went through here.
  func digests() -> [DownloadDigest.Algorithm: Data] {
    Dictionary(hashers.map { ($0.algorithm, $0.finalize()) }, uniquingKeysWith: { first, _ in first })
  }

  /// The file is complete and checked: it appears at its destination.
  func commit() async throws {
    await lock()
    defer { unlock() }
    do {
      try await stream.finish()
    } catch {
      throw Self.problem(error)
    }
  }

  /// Gives up: what was sent is removed, and what waited is let go.
  func cancel() async {
    await lock()
    defer { unlock() }
    dropEarly()
    collected = Data()
    await stream.cancel()
  }

  /// Lets go of what waited for its turn, such as when the connections stop.
  func dropEarly() {
    for entry in early.values { entry.hold?.release(entry.data.count) }
    early = [:]
    earlyBytes = 0
  }

  func checkpoint() async -> Data? { await stream.checkpoint() }

  private static func problem(_ error: any Error) -> any Error {
    if error is CancellationError || error is DownloadError { return error }
    return DownloadError.destination(reason: error.localizedDescription)
  }
}
