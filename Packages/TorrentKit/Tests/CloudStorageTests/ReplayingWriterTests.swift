import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import CloudStorage

/// A service's writer that keeps what it gets, and has some of the file already, as after an interruption.
private actor KeptWriter: CloudWriter {
  let start: Int64
  private(set) var bytes: Data
  private(set) var isFinished = false
  private(set) var isCancelled = false
  /// How much the limit had let through when each write arrived.
  private(set) var allowedAtWrites: [Int] = []
  private let allowed: (@Sendable () -> Int)?

  init(having bytes: Data = Data(), allowed: (@Sendable () -> Int)? = nil) {
    self.bytes = Data(bytes)
    start = Int64(bytes.count)
    self.allowed = allowed
  }

  /// What arrived since it went on.
  var received: Int { bytes.count - Int(start) }

  func write(_ data: Data) async throws {
    if let allowed { allowedAtWrites.append(allowed()) }
    bytes.append(data)
  }

  func finish() async throws { isFinished = true }
  func cancel() async { isCancelled = true }
  func checkpoint() async -> CloudCheckpoint? { CloudCheckpoint(offset: Int64(bytes.count)) }
}

/// A limit that lets everything through at once and counts it.
private final class CountingBandwidth: CloudBandwidth {
  private let taken = Mutex(0)
  var total: Int { taken.withLock { $0 } }
  func take(_ bytes: Int) async { taken.withLock { $0 += bytes } }
}

/// What a writer gave back of the memory that was counted for it.
private final class CountedHold: CloudMemoryHold {
  private let log = Mutex<[Int]>([])
  var releases: [Int] { log.withLock { $0 } }
  func release(_ bytes: Int) { log.withLock { $0.append(bytes) } }
}

private func pattern(_ size: Int) -> Data {
  Data((0..<size).map { UInt8(truncatingIfNeeded: ($0 &* 2_654_435_761) >> 11) })
}

private func send(_ data: Data, to writer: any CloudWriter, step: Int = 65_536) async throws {
  var offset = data.startIndex
  while offset < data.endIndex {
    let end = min(offset + step, data.endIndex)
    try await writer.write(data[offset..<end])
    offset = end
  }
}

/// Everything this device sends to the cloud takes its bytes from one limit first.
@Suite("Uploads within the limit")
struct LimitedWriterTests {
  @Test func everyByteIsTakenBeforeItGoes() async throws {
    let bandwidth = CountingBandwidth()
    let inner = KeptWriter(allowed: { bandwidth.total })
    let writer = inner.limited(by: bandwidth)
    for size in [1_000, 70_000, 5] { try await writer.write(Data(count: size)) }
    try await writer.finish()
    #expect(bandwidth.total == 71_005)
    #expect(await inner.allowedAtWrites == [1_000, 71_000, 71_005])
    #expect(await inner.isFinished)
    #expect(await writer.checkpoint()?.offset == 71_005)
  }

  @Test func withoutALimitTheWriterStaysItsOwn() {
    let inner = KeptWriter()
    #expect(inner.limited(by: nil) as? KeptWriter === inner)
  }
}

/// A video converted on its way to the cloud goes on where the service got to after an interruption, although it's made
/// again from its start, and only if it comes out the same.
@Suite("Files made again from their start")
struct ReplayingWriterTests {
  @Test func aNewFileGoesWholeAndIsNoted() async throws {
    let bytes = pattern(300_000)
    let inner = KeptWriter()
    let writer = await ReplayingWriter.make(inner, resuming: nil)
    try await send(bytes, to: writer)
    let note = try #require(await writer.note())
    #expect(note.known == 300_000 && note.checkpoint.offset == 300_000)
    #expect(note.digest == Data(SHA256.hash(data: bytes)))
    #expect(try JSONDecoder().decode(ReplayingWriter.Note.self, from: JSONEncoder().encode(note)) == note)
    try await writer.finish()
    #expect(await inner.bytes == bytes)
    #expect(await inner.isFinished)
  }

  @Test func goesOnWhereTheServiceGotToAndSendsOnlyTheRest() async throws {
    let bytes = pattern(1_000_000)
    // The first time, 600 000 bytes were made, and the service kept 400 000 of them when the connection broke.
    let before = await ReplayingWriter.make(KeptWriter(), resuming: nil)
    try await send(bytes.prefix(600_000), to: before)
    var note = try #require(await before.note())
    note.checkpoint = CloudCheckpoint(offset: 400_000)
    let again = KeptWriter(having: bytes.prefix(400_000))
    let writer = await ReplayingWriter.make(again, resuming: note)
    try await send(bytes, to: writer)
    try await writer.finish()
    #expect(await again.bytes == bytes)
    #expect(await again.received == 600_000)
  }

  /// As over FTP, whose server says how much it has: more than was noted, when the app ended between two notes.
  @Test func whatTheServiceHasBeyondTheNoteIsOnlyRead() async throws {
    let bytes = pattern(1_000_000)
    let before = await ReplayingWriter.make(KeptWriter(), resuming: nil)
    try await send(bytes.prefix(600_000), to: before)
    let note = try #require(await before.note())
    let again = KeptWriter(having: bytes.prefix(800_000))
    let writer = await ReplayingWriter.make(again, resuming: note)
    try await send(bytes, to: writer)
    try await writer.finish()
    #expect(await again.bytes == bytes)
    #expect(await again.received == 200_000)
  }

  /// More than a note's worth beyond it isn't taken on trust: the file goes again from its start.
  @Test func whatTheServiceHasFarBeyondTheNoteIsntTakenOnTrust() async throws {
    let bytes = pattern(1_000_000)
    let before = await ReplayingWriter.make(KeptWriter(), resuming: nil)
    try await send(bytes.prefix(600_000), to: before)
    let note = try #require(await before.note())
    let again = KeptWriter(having: Data(count: 600_001 + Int(ReplayingWriter.noteEvery)))
    let writer = await ReplayingWriter.make(again, resuming: note)
    await #expect(throws: ReplayingWriter.Changed.self) { try await send(bytes, to: writer) }
    #expect(await writer.note() == nil)
    #expect(await again.received == 0)
  }

  @Test func aFileThatComesOutDifferentlyIsGivenUp() async throws {
    let bytes = pattern(500_000)
    let before = await ReplayingWriter.make(KeptWriter(), resuming: nil)
    try await send(bytes.prefix(300_000), to: before)
    let note = try #require(await before.note())
    var other = bytes
    other[100_000] ^= 0xFF
    let again = KeptWriter(having: bytes.prefix(300_000))
    let writer = await ReplayingWriter.make(again, resuming: note)
    await #expect(throws: ReplayingWriter.Changed.self) { try await send(other, to: writer) }
    await #expect(throws: ReplayingWriter.Changed.self) { try await writer.finish() }
    #expect(await writer.note() == nil)
    #expect(await again.received == 0)
    #expect(await !again.isFinished)
  }

  @Test func aFileThatEndsSoonerIsGivenUp() async throws {
    let bytes = pattern(400_000)
    let before = await ReplayingWriter.make(KeptWriter(), resuming: nil)
    try await send(bytes.prefix(300_000), to: before)
    let note = try #require(await before.note())
    let writer = await ReplayingWriter.make(KeptWriter(having: bytes.prefix(200_000)), resuming: note)
    try await send(bytes.prefix(250_000), to: writer)
    await #expect(throws: ReplayingWriter.Changed.self) { try await writer.finish() }
  }

  @Test func untilTheBeginningIsConfirmedTheNoteStaysWhatItWas() async throws {
    let bytes = pattern(400_000)
    let before = await ReplayingWriter.make(KeptWriter(), resuming: nil)
    try await send(bytes.prefix(300_000), to: before)
    let note = try #require(await before.note())
    let writer = await ReplayingWriter.make(KeptWriter(having: bytes.prefix(100_000)), resuming: note)
    try await writer.write(bytes.prefix(200_000))
    #expect(await writer.note() == note)
    #expect(await writer.noteIfMoved() == nil)
    try await writer.write(bytes.dropFirst(200_000))
    #expect(await writer.note()?.known == 400_000)
  }

  @Test func whatIsOnlyReadIsGivenBackAtOnce() async throws {
    let bytes = pattern(200_000)
    let again = KeptWriter(having: bytes.prefix(150_000))
    let writer = await ReplayingWriter.make(again, resuming: nil)
    let first = CountedHold(), second = CountedHold()
    try await writer.write(bytes.prefix(100_000), counted: first)
    try await writer.write(bytes.dropFirst(100_000), counted: second)
    #expect(first.releases == [.max])
    // Half of the second was there already. The rest went back once the service's writer had it.
    #expect(second.releases == [50_000, .max])
    #expect(await again.bytes == bytes)
  }

  @Test func notesAreKeptEveryFewMegabytes() async throws {
    let writer = await ReplayingWriter.make(KeptWriter(), resuming: nil)
    try await writer.write(Data(count: 1_000))
    #expect(await writer.noteIfMoved() != nil)
    try await writer.write(Data(count: 1_000_000))
    #expect(await writer.noteIfMoved() == nil)
    try await writer.write(Data(count: Int(ReplayingWriter.noteStep)))
    #expect(await writer.noteIfMoved()?.known == 1_001_000 + ReplayingWriter.noteStep)
  }
}
