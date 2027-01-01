import Foundation

/// Sends a copy of a transfer's files from this device to another place, for a transfer that's saved here and goes
/// to the cloud too. It only reads pieces that passed their check, a megabyte at a time, in the order of the files, as
/// fast as its destination takes them, so the download never waits for it: the files on this device are its buffer.
/// Each copy has its own progress, checkpoint and retries, and goes on from where it got to after any interruption. One
/// whose destination forgot an unfinished file starts that file again from the copy here, without downloading anything.
actor DestinationMirror {
  enum Event: Sendable {
    /// Something arrived.
    case advanced
    /// All wanted files arrived.
    case finished
    case failed(message: String, problem: DestinationProblem)
  }

  /// The files on this device aren't there as they were checked, such as after they were moved.
  struct SourceMissing: Error, LocalizedError {
    var errorDescription: String? { String(localized: "The files on this device can’t be read, so their copy in the cloud waits.") }
  }

  /// What's read from the files at once.
  static let chunk = 1 << 20

  /// The destination's name, which the app knows it by.
  let name: String
  private let layout: StorageLayout
  private let destination: any TorrentDestination
  private let isTemporary: @Sendable (any Error) -> Bool
  /// Where the checked pieces are.
  private let source: any TorrentStorage
  private let memory: TransferMemory?
  /// The limits for what goes to the cloud, and the speed of this copy.
  private let limiter: LimiterChain
  private let report: @Sendable (Event) -> Void
  private let isMultiFile: Bool
  private let torrentName: String
  private let paths: [[String]]

  private(set) var progress: StreamProgress
  private var wanted: Set<Int> = []
  private var have: Bitfield
  private var file: Int?
  private var position: Int64 = 0
  private var sink: (any TorrentFileSink)?
  private var pumping: Task<Void, Never>?
  /// Changes whenever it starts afresh or stops, so an older attempt notices that it's over.
  private var generation = 0
  private enum Phase { case stopped, running, done, failed }
  private var phase = Phase.stopped
  private var meter = SpeedMeter()
  /// What stopped it last, until it gets on again.
  private(set) var problem: DestinationProblem?

  init(
    name: String, info: TorrentInfo, destination: any TorrentDestination, isTemporary: @escaping @Sendable (any Error) -> Bool,
    progress: StreamProgress, renames: [Int: [String]], source: any TorrentStorage, memory: TransferMemory?, limiter: LimiterChain,
    report: @escaping @Sendable (Event) -> Void
  ) {
    self.name = name
    layout = StorageLayout(info: info)
    self.destination = destination
    self.isTemporary = isTemporary
    self.progress = progress
    self.source = source
    self.memory = memory
    self.limiter = limiter
    self.report = report
    isMultiFile = info.isMultiFile
    torrentName = info.name
    var paths = info.files.map(\.path)
    for (index, path) in renames where paths.indices.contains(index) {
      let safe = PathSanitizer.path(path)
      if !safe.isEmpty { paths[index] = safe }
    }
    self.paths = paths
    have = Bitfield(count: info.pieceCount)
  }

  // MARK: Sending

  /// Starts, or starts again after a problem, from where it got to.
  func start(wanted: Set<Int>, have: Bitfield) {
    generation += 1
    pumping?.cancel()
    pumping = nil
    sink = nil
    file = nil
    phase = .running
    self.wanted = wanted
    if have.count == self.have.count { self.have = have }
    kick()
  }

  /// More pieces passed their check, or other files are wanted. The file being sent is finished first.
  func update(wanted: Set<Int>, have: Bitfield) {
    self.wanted = wanted
    if have.count == self.have.count { self.have = have }
    // A copy that was complete goes on with files that are wanted now.
    if phase == .done, !wanted.isSubset(of: progress.finished) { phase = .running }
    kick()
  }

  private func kick() {
    guard phase == .running, pumping == nil else { return }
    let current = generation
    pumping = Task(priority: .utility) { [weak self] in
      await self?.pump(current)
    }
  }

  private func pump(_ current: Int) async {
    defer { if generation == current { pumping = nil } }
    do {
      while generation == current, !Task.isCancelled {
        if sink == nil {
          try await openNext(current)
          guard generation == current else { return }
          if file == nil {
            phase = .done
            report(.finished)
            return
          }
        }
        guard let file, let sink else { return }
        let size = layout.files[file].length
        if position >= size {
          try await sink.finish()
          guard generation == current else { return }
          arrived(file, at: sink.place, check: sink.check)
          self.sink = nil
          report(.advanced)
          continue
        }
        let piece = layout.piece(forFile: file, offset: position)
        // It waits for the download, which `update` tells it about.
        guard have[piece] else { return }
        let within = Int(layout.files[file].offset + position - Int64(piece) * Int64(layout.pieceLength))
        let count = Int(min(Int64(min(Self.chunk, layout.pieceSize(piece) - within)), size - position))
        guard count > 0 else { throw SourceMissing() }
        var room: MemoryHold?
        if let memory {
          // Without an account the transfer has stopped.
          guard let taken = await memory.take(count, as: .uploads) else { return }
          room = taken
        }
        guard generation == current else {
          room?.release()
          return
        }
        let data: Data
        do {
          guard let read = try await source.read(piece: piece, offset: within, length: count), read.count == count else { throw SourceMissing() }
          data = read
        } catch {
          room?.release()
          throw SourceMissing()
        }
        await limiter.acquire(count)
        guard generation == current else {
          room?.release()
          return
        }
        if let room { try await sink.write(data, counted: room) } else { try await sink.write(data) }
        guard generation == current else { return }
        position += Int64(count)
        meter.record(count)
        problem = nil
      }
    } catch {
      await stopped(by: error, current)
    }
  }

  private func openNext(_ current: Int) async throws {
    file = nil
    while let next = (progress.current.flatMap { wanted.contains($0) ? $0 : nil }) ?? nextFile {
      let checkpoint = progress.current == next ? progress.checkpoint : nil
      let size = layout.files[next].length, target = path(of: next), destination = self.destination
      let opened = try await TransferMemoryScope.$current.withValue(memory) {
        try await destination.open(target, size: size, resuming: checkpoint)
      }
      guard generation == current else { return }
      let start = await opened.start
      if start >= size {
        try await opened.finish()
        guard generation == current else { return }
        arrived(next, at: opened.place, check: opened.check)
        continue
      }
      if progress.current != next {
        progress = StreamProgress(finished: progress.finished, current: next, places: progress.places, checks: progress.checks)
      }
      sink = opened
      file = next
      position = min(max(start, 0), size)
      return
    }
    progress.current = nil
    progress.checkpoint = nil
  }

  private var nextFile: Int? { wanted.subtracting(progress.finished).min() }

  private func path(of index: Int) -> [String] { isMultiFile ? [torrentName] + paths[index] : paths[index] }

  private func arrived(_ index: Int, at place: String, check: FileCheck) {
    progress = StreamProgress(
      finished: progress.finished.union([index]), places: (progress.places ?? [:]).merging([index: place]) { $1 },
      checks: (progress.checks ?? [:]).merging([index: check]) { $1 })
  }

  private func stopped(by error: any Error, _ current: Int) async {
    guard generation == current else { return }
    // The files here may be back later, such as a drive that's connected again.
    let problem = error is SourceMissing ? .temporary : DestinationProblem.of(error, at: destination, isTemporary: isTemporary)
    if problem == .lost {
      // The copy here is still whole, so the file only starts again at its destination.
      progress.checkpoint = (error as? UnfinishedFileIsGone)?.remaining
    } else {
      await remember()
    }
    guard generation == current else { return }
    generation += 1
    phase = .failed
    sink = nil
    file = nil
    self.problem = problem
    report(.failed(message: error.localizedDescription, problem: problem))
  }

  // MARK: Progress

  /// Notes how far the current file safely got.
  @discardableResult
  func remember() async -> StreamProgress {
    if let sink, let file, progress.current == file, let checkpoint = await sink.checkpoint() { progress.checkpoint = checkpoint }
    return progress
  }

  /// Stops where it is. What arrived stays, and is continued next time.
  func stop() async -> StreamProgress {
    await remember()
    generation += 1
    phase = .stopped
    pumping?.cancel()
    pumping = nil
    sink = nil
    file = nil
    return progress
  }

  /// What arrived of the wanted files.
  var sent: Int64 {
    var total: Int64 = 0
    for index in wanted where layout.files.indices.contains(index) {
      if progress.finished.contains(index) { total += layout.files[index].length } else if index == file { total += position }
    }
    return total
  }

  /// What reaches the destination now, in bytes per second.
  func rate() -> Double { meter.rate() }

  /// Whether every wanted file arrived.
  var isDone: Bool { wanted.isSubset(of: progress.finished) }

  // MARK: Removing

  /// Removes the unfinished file at the destination. Finished ones stay where they are.
  func deleteUnfinished() async {
    _ = await stop()
    if let index = progress.current, let checkpoint = progress.checkpoint, layout.files.indices.contains(index) {
      await (try? destination.open(path(of: index), size: layout.files[index].length, resuming: checkpoint))?.cancel()
    }
    progress.current = nil
    progress.checkpoint = nil
  }

  /// Deletes the files that arrived. If that fails, the ones that are left are still known.
  func deleteFinished() async throws {
    for index in progress.finished.sorted() where layout.files.indices.contains(index) {
      try await destination.delete(path(of: index), size: layout.files[index].length, place: progress.places?[index])
      progress.finished.remove(index)
      progress.places?[index] = nil
      progress.checks?[index] = nil
    }
  }
}
