import Foundation

/// Reads a torrent's files at the place they went to and checks them against the torrent's hashes: for "Check Files
/// in the Cloud", and before anything is sent to a place that may have them already.
///
/// Each file is looked for first, where its sink said it is or else where it would be put, and only one that's there and
/// as large as it should be is read. The pieces are read in the order they come, a few megabytes at a time in one request,
/// each counted in the memory budget while it's hashed, so that neither the piece size nor the number of files decides how
/// much memory it takes or how often the service is asked. A file passes when every piece it has bytes in passed. A piece
/// whose other bytes are in a file that isn't there says nothing about a file that arrived, which keeps it, but a file that
/// would only be taken now has to pass all of its pieces.
enum CloudCheck {
  struct Result: Sendable, Equatable {
    /// Files that are complete there, with what was found of them.
    var passed: [Int: DestinationFile] = [:]
    /// Files that are missing there, another size, or have a piece that isn't right.
    var failed: Set<Int> = []
    /// Files that were read, but one of their pieces couldn't be checked, because other bytes of it aren't there.
    var unsure: Set<Int> = []
    var bytesRead: Int64 = 0
    /// It couldn't be finished, such as when the service couldn't be reached. Then nothing should be changed.
    var isIncomplete = false
  }

  /// What's read at once.
  static let chunk = 4 << 20
  /// How often one request is tried before the check gives up.
  static let attempts = 3

  /// - Parameters:
  ///   - files: The files to check, with where their sinks said they are, or nil to look where they'd be put.
  ///   - paths: Every file's folders and name, as `TorrentDestination.open` gets them.
  ///   - memory: The account what's read is counted in while it's hashed.
  ///   - account: What the reads are counted for in `ledger`.
  ///   - progress: Gets how far it is, from 0 to 1.
  static func run(
    info: TorrentInfo, destination: any ReadableTorrentDestination, files: [Int: String?], paths: [[String]], memory: TransferMemory,
    ledger: CloudReadLedger?, progress: @Sendable (Double) -> Void
  ) async -> Result {
    let layout = StorageLayout(info: info)
    var result = Result()
    // What's there of each file.
    var found: [Int: DestinationFile] = [:]
    for (index, place) in files.sorted(by: { $0.key < $1.key }) where layout.files.indices.contains(index) {
      if Task.isCancelled { return Result(isIncomplete: true) }
      let file = layout.files[index]
      guard !file.isPadding, file.length > 0 else { continue }
      do {
        if let there = try await destination.look(at: paths[index], place: place), there.size < 0 || there.size == file.length {
          found[index] = there
        } else {
          result.failed.insert(index)
        }
      } catch {
        // Not being able to look says nothing about the file.
        return Result(isIncomplete: true)
      }
    }
    // Pieces that can be read whole, and the others that the found files have bytes in.
    var outcome: [Int: Bool?] = [:]
    var checkable: [Int] = []
    for index in found.keys.sorted() {
      guard let range = layout.pieceRange(ofFile: index) else { continue }
      for piece in range where outcome[piece] == nil {
        let readable = layout.slices(piece: piece).allSatisfy { $0.isPadding || $0.length == 0 || found[$0.fileIndex] != nil }
        if readable {
          checkable.append(piece)
          outcome[piece] = .some(false)
        } else {
          outcome.updateValue(nil, forKey: piece)
        }
      }
    }
    checkable.sort()
    let total = checkable.reduce(Int64(0)) { $0 + Int64(layout.pieceSize($1)) }
    var done: Int64 = 0
    progress(0)
    // Runs of pieces that follow each other are read as one stretch.
    var start = 0
    while start < checkable.count {
      var end = start
      while end + 1 < checkable.count, checkable[end + 1] == checkable[end] + 1 { end += 1 }
      let run = checkable[start]...checkable[end]
      guard
        let passed = await check(
          run, layout: layout, info: info, found: found, destination: destination, memory: memory, ledger: ledger, read: &result.bytesRead,
          progress: { count in
            done += Int64(count)
            progress(total > 0 ? Double(done) / Double(total) : 1)
          })
      else {
        result.isIncomplete = true
        return result
      }
      for (piece, isRight) in passed { outcome[piece] = .some(isRight) }
      start = end + 1
    }
    for index in found.keys {
      guard let range = layout.pieceRange(ofFile: index) else { continue }
      let results = range.map { outcome[$0] ?? nil }
      if results.contains(where: { $0 == false }) {
        result.failed.insert(index)
      } else if results.allSatisfy({ $0 == true }) {
        result.passed[index] = found[index]
      } else {
        result.unsure.insert(index)
      }
    }
    progress(1)
    return result
  }

  /// Reads a run of pieces from start to end and hashes them as the bytes come. Nil if something couldn't be read.
  private static func check(
    _ run: ClosedRange<Int>, layout: StorageLayout, info: TorrentInfo, found: [Int: DestinationFile], destination: any ReadableTorrentDestination,
    memory: TransferMemory, ledger: CloudReadLedger?, read: inout Int64, progress: (Int) -> Void
  ) async -> [Int: Bool]? {
    var results: [Int: Bool] = [:]
    var piece = run.lowerBound
    guard var hasher = PieceHasher(info: info, piece: piece) else { return nil }
    var position = Int64(piece) * Int64(layout.pieceLength)
    let stop = Int64(run.upperBound) * Int64(layout.pieceLength) + Int64(layout.pieceSize(run.upperBound))
    // Hands bytes to the piece they belong to, and finishes each piece at its end.
    func feed(_ bytes: Data) {
      var rest = bytes[...]
      while !rest.isEmpty, piece <= run.upperBound {
        let pieceEnd = Int64(piece) * Int64(layout.pieceLength) + Int64(layout.pieceSize(piece))
        let take = min(rest.count, Int(pieceEnd - position))
        hasher.update(rest.prefix(take))
        rest = rest.dropFirst(take)
        position += Int64(take)
        if position == pieceEnd {
          results[piece] = hasher.finish() == true
          piece += 1
          if piece <= run.upperBound, let next = PieceHasher(info: info, piece: piece) { hasher = next }
        }
      }
    }
    for slice in layout.slices(spanOffset: position, length: stop - position) {
      if Task.isCancelled { return nil }
      if slice.isPadding || slice.length == 0 {
        feed(Data(count: slice.length))
        progress(slice.length)
        continue
      }
      guard let file = found[slice.fileIndex] else { return nil }
      var offset = slice.fileOffset
      let end = slice.fileOffset + Int64(slice.length)
      while offset < end {
        if Task.isCancelled { return nil }
        let count = Int(min(Int64(chunk), end - offset))
        guard let room = await memory.take(count, as: .cache) else { return nil }
        var bytes: Data?
        for attempt in 1...attempts {
          do {
            bytes = try await destination.read(file, range: offset..<offset + Int64(count)).data
            break
          } catch {
            if attempt < attempts { try? await Task.sleep(for: .seconds(attempt * 2)) }
          }
        }
        guard let bytes else {
          room.release()
          return nil
        }
        read += Int64(bytes.count)
        ledger?.count(Int64(bytes.count), for: destination.readingAccount)
        // What isn't as long as it should be isn't the file that was found anymore.
        guard bytes.count == count else {
          room.release()
          for index in run where results[index] == nil { results[index] = false }
          return results
        }
        feed(bytes)
        progress(bytes.count)
        room.release()
        offset += Int64(count)
      }
    }
    return results
  }
}
