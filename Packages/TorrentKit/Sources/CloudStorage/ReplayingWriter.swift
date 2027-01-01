#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation

/// Sends a file that's made again from its first byte whenever it's tried again, such as a video that's converted on its way
/// to the cloud, and goes on with its upload where the service got to, instead of sending all of it once more. What
/// the service has already is only read and compared, not sent: the part that was known the last time has to come out the
/// same again, by its SHA-256, or the upload is given up rather than finished with the beginning of another file. Where the
/// service can't go on (no checkpoint), it simply starts from the beginning.
public actor ReplayingWriter: CloudWriter {
  /// How far an upload got, to go on from there the next time. It names parts at the service that anyone who has it could add
  /// to, so whoever keeps it encrypts it.
  public struct Note: Codable, Sendable, Equatable {
    /// Where the service's writer got to.
    public var checkpoint: CloudCheckpoint
    /// How much of the file had been made by then, and its SHA-256, which the file has to begin with again.
    public var known: Int64
    public var digest: Data
  }

  /// The file came out differently this time, or shorter than what the service has of it, so it has to go from its start.
  public struct Changed: Error {}

  /// How much more of the file is made before a note is worth keeping again, whether or not the service got further, and how
  /// much at least while it does. Only that much is ever taken on trust when it goes on after the app was stopped.
  public static let noteEvery: Int64 = 16 << 20
  public static let noteStep: Int64 = 4 << 20

  public let start: Int64 = 0
  public nonisolated let memoryNeed: Int
  private let inner: any CloudWriter
  /// What the service has, which is read and not sent again.
  private let skip: Int64
  /// What it went on from, and the beginning that has to come out the same.
  private let resumed: Note?
  private var hasher = SHA256()
  private var position: Int64 = 0
  /// Whether the beginning that was known came out the same, or nothing was known.
  private(set) var isChecked: Bool
  private var hasChanged = false
  private var noted: (offset: Int64, position: Int64)?

  /// - Parameters:
  ///   - inner: The service's writer, opened with the note's checkpoint where there is one.
  ///   - note: Where it got to the last time. Nil for a file that starts afresh.
  public static func make(_ inner: any CloudWriter, resuming note: Note?) async -> ReplayingWriter {
    let skip = await inner.start
    return ReplayingWriter(inner, skip: max(skip, 0), resumed: note)
  }

  private init(_ inner: any CloudWriter, skip: Int64, resumed: Note?) {
    self.inner = inner
    self.skip = skip
    self.resumed = resumed
    memoryNeed = inner.memoryNeed
    // What the service has beyond the beginning that was noted is taken on trust, but never more than a note's worth, as after
    // a forced quit. Further on it could be the end of another file, so it goes from its start instead.
    if let resumed, skip - resumed.known > ReplayingWriter.noteEvery { hasChanged = true }
    isChecked = (resumed?.known ?? 0) <= 0
  }

  // MARK: Writing

  public func write(_ data: Data) async throws {
    let new = try follow(data)
    guard !new.isEmpty else { return }
    try await inner.write(new)
  }

  public func write(_ data: Data, counted hold: any CloudMemoryHold) async throws {
    let new: Data
    do { new = try follow(data) } catch {
      hold.release(.max)
      throw error
    }
    guard !new.isEmpty else { return hold.release(.max) }
    // What was only read goes back at once. The rest stays counted for as long as the service's writer keeps it.
    if new.count < data.count { hold.release(data.count - new.count) }
    try await inner.write(new, counted: hold)
  }

  /// Follows the file from its start, compares the beginning that was known, and gives back what the service doesn't have yet.
  private func follow(_ data: Data) throws -> Data {
    guard !hasChanged else { throw Changed() }
    let begin = position
    if !isChecked, let known = resumed?.known, begin < known {
      let count = Int(min(Int64(data.count), known - begin))
      hasher.update(data: data.prefix(count))
      if begin + Int64(count) == known {
        guard Data(hasher.finalize()) == resumed?.digest else {
          hasChanged = true
          throw Changed()
        }
        isChecked = true
      }
      hasher.update(data: data.dropFirst(count))
    } else {
      hasher.update(data: data)
    }
    position += Int64(data.count)
    guard position > skip else { return Data() }
    return begin >= skip ? data : data.suffix(Int(position - skip))
  }

  // MARK: Finishing

  public func finish() async throws {
    // A file that ended before the beginning that was known, or before what the service has, is another one.
    guard !hasChanged, isChecked, position >= skip else {
      hasChanged = true
      throw Changed()
    }
    try await inner.finish()
  }

  public func cancel() async { await inner.cancel() }

  public func checkpoint() async -> CloudCheckpoint? { await inner.checkpoint() }

  public var receipt: CloudReceipt? { get async { await inner.receipt } }

  // MARK: Noting

  /// Where it got to, to go on from there the next time. Nil when the service can't go on, or the file came out differently.
  /// Until the beginning that was known has come out the same again, that's still the note it went on from.
  public func note() async -> Note? {
    guard !hasChanged else { return nil }
    guard isChecked else { return resumed }
    guard let checkpoint = await inner.checkpoint() else { return nil }
    noted = (checkpoint.offset, position)
    return Note(checkpoint: checkpoint, known: position, digest: Data(hasher.finalize()))
  }

  /// The same, only once it's worth keeping again: the service got `noteStep` further, or another `noteEvery` bytes were made.
  public func noteIfMoved() async -> Note? {
    guard isChecked, !hasChanged, let checkpoint = await inner.checkpoint() else { return nil }
    if let noted {
      let made = position - noted.position
      guard made >= Self.noteEvery || made >= Self.noteStep && checkpoint.offset != noted.offset else { return nil }
    }
    noted = (checkpoint.offset, position)
    return Note(checkpoint: checkpoint, known: position, digest: Data(hasher.finalize()))
  }
}
