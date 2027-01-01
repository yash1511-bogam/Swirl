import Foundation

/// Reads a file in cloud storage from its start to its end, for copying it to another place through this device: a few
/// megabytes at a time, with the next ones already on their way, each counted in the app's memory (`CloudMemoryScope`) while
/// it's held here. What arrives has to be exactly what was asked for. A file that ends early, or sends more, isn't the one that
/// was listed anymore, and that stops the copy before anything wrong arrives at the other end. The writer there compares what
/// arrived with what was sent, as for every upload.
public actor CloudFileReader {
  public nonisolated let item: CloudItem
  public nonisolated let size: Int64
  private let drive: any CloudDrive
  private let block: Int
  private var memory: WriterMemory?
  /// Where the next byte that's handed out is in the file.
  private var offset: Int64 = 0
  /// What was read and not handed out yet, and how much of it was.
  private var buffer = Data()
  private var taken = 0
  private var bufferMemory: Counted?
  private var ahead: (start: Int64, task: Task<Block, any Error>)?

  private struct Block: Sendable {
    var data: Data
    var memory: Counted?
  }

  /// - Parameter size: As the file was listed. Nothing beyond it is read.
  public init(_ item: CloudItem, on drive: any CloudDrive, size: Int64, block: Int = 4 << 20) {
    self.item = item
    self.size = max(size, 0)
    self.drive = drive
    self.block = max(block, 64 << 10)
  }

  /// Goes on from this byte, as after an interruption.
  public func seek(to position: Int64) {
    ahead?.task.cancel()
    ahead = nil
    release()
    offset = min(max(position, 0), size)
  }

  /// The next bytes, at most `count`, as a copy of their own. Empty at the end.
  public func read(upTo count: Int) async throws -> Data {
    guard count > 0, offset < size else { return Data() }
    if taken >= buffer.count {
      release()
      let next = try await following()
      buffer = next.data
      bufferMemory = next.memory
    }
    let end = min(taken + count, buffer.count)
    let piece = Data(buffer[buffer.startIndex + taken..<buffer.startIndex + end])
    taken = end
    offset += Int64(piece.count)
    if taken >= buffer.count { release() }
    return piece
  }

  /// Gives back all of its memory, and stops what's on its way.
  public func close() {
    ahead?.task.cancel()
    ahead = nil
    release()
    memory?.close()
    memory = nil
  }

  private func release() {
    buffer = Data()
    taken = 0
    bufferMemory?.release()
    bufferMemory = nil
  }

  /// The block at `offset`, from what's on its way already if it's that one. The one after it starts right away.
  private func following() async throws -> Block {
    if memory == nil { memory = try await WriterMemory.open(need: block * 2) }
    let task = ahead?.start == offset ? ahead?.task : nil
    ahead = nil
    let current = task ?? fetch(from: offset)
    let next = try await withTaskCancellationHandler { try await current.value } onCancel: { current.cancel() }
    let end = offset + Int64(next.data.count)
    if end < size { ahead = (end, fetch(from: end)) }
    return next
  }

  private func fetch(from start: Int64) -> Task<Block, any Error> {
    let end = min(start + Int64(block), size)
    return Task { [drive, item, memory] in
      let room = try await memory?.take(Int(end - start), waiting: true)
      do {
        return Block(data: try await Self.exactly(start..<end, of: item, on: drive), memory: room)
      } catch {
        room?.release()
        throw error
      }
    }
  }

  /// Exactly these bytes. A service may send less than was asked for at once, so the rest is asked for again.
  static func exactly(_ range: Range<Int64>, of item: CloudItem, on drive: any CloudDrive) async throws -> Data {
    try await exactlyVersioned(range, of: item, on: drive).data
  }
}
