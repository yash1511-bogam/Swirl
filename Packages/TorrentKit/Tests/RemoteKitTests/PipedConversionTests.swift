#if canImport(Darwin)
import Foundation
import Synchronization
import Testing
@testable import RemoteKit

/// How many times something happened, from any task.
final class Tally: Sendable {
  private let value = Mutex(0)
  func add() { value.withLock { $0 += 1 } }
  var count: Int { value.withLock { $0 } }
}

/// A host whose converter is a program that writes into a pipe, as the Mac's media service's FFmpeg does: here the film is
/// written into it at once, and the pipe stays open while `keepsWriting` says that the program is still at work.
final class PipeConverter: RemoteConverter {
  let places: RemoteConversionPlaces
  let ended = Tally()
  private let keepsWriting: Bool
  private let writers = Mutex<[FileHandle]>([])

  init(limit: Int = 2, keepsWriting: Bool = false) {
    places = RemoteConversionPlaces(limit: limit)
    self.keepsWriting = keepsWriting
  }

  func profiles() async -> [String] { ["720p"] }

  func start(_ address: String, profile: String, from start: Double) async throws -> any RemoteConverterRun {
    guard places.take() else { throw RemoteConversionRequest.busy }
    let pipe = Pipe()
    // A little more than a kilobyte, which the pipe holds without anyone reading.
    try pipe.fileHandleForWriting.write(contentsOf: Data(Film.whole))
    if keepsWriting {
      writers.withLock { $0.append(pipe.fileHandleForWriting) }
    } else {
      try pipe.fileHandleForWriting.close()
    }
    return PipedConversionRun(output: pipe.fileHandleForReading, length: 10) { [self] in
      ended.add()
      places.give()
    }
  }

  /// The programs that were still at work end.
  func finish() { for writer in writers.withLock({ $0 }) { try? writer.close() } }
}

@Suite("Converting on a Mac", .timeLimit(.minutes(1)))
struct PipedConversionTests {
  let me = RemoteDevice(name: "iPhone", system: "iOS", app: "Swirl", key: Data(repeating: 4, count: 32), rights: .control, paired: Date(), lastUsed: Date())
  let other = RemoteDevice(name: "Pixel", system: "Android", app: "Swirl", key: Data(repeating: 5, count: 32), rights: .control, paired: Date(), lastUsed: Date())

  private func call(_ engine: RemoteEngine, _ method: String, _ arguments: JSONValue, as device: RemoteDevice? = nil) async throws -> JSONValue {
    try await engine.handle(RemoteCall(method: method, arguments: arguments, device: device ?? me))
  }

  private func failure(_ engine: RemoteEngine, _ method: String, _ arguments: JSONValue, as device: RemoteDevice? = nil) async -> RemoteFailure? {
    do {
      _ = try await call(engine, method, arguments, as: device)
      return nil
    } catch {
      return RemoteFailure(error)
    }
  }

  private func read(_ engine: RemoteEngine, _ id: String, _ part: String?) async throws -> Data {
    var arguments: [String: JSONValue] = ["id": .string(id), "offset": 0, "length": .integer(1 << 20)]
    if let part { arguments["part"] = .string(part) }
    return try #require(try await call(engine, "stream.read", .object(arguments))["data"]?.bytesValue)
  }

  @Test func handsOutTheConvertedPartsInOrder() async throws {
    let converter = PipeConverter()
    let engine = RemoteEngine(dispatcher: Dispatch().dispatcher, converter: converter)
    let answer = try await call(engine, "torrent.streamURL", ["id": "abc", "index": 0, "convert": "720p"])
    let id = try #require(answer["url"]?.stringValue.flatMap(RemoteStream.id(in:)))
    #expect(answer["conversion"] == ["profile": "720p", "start": 0, "length": 10])
    #expect(try await read(engine, id, "init.mp4") == Data(Film.beginning))
    #expect(try await read(engine, id, "0.m4s") == Data(Film.piece(0) + Film.piece(1)))
    #expect(try await read(engine, id, "1.m4s") == Data(Film.piece(2) + Film.piece(3)))
    #expect(try await read(engine, id, "2.m4s") == Data(Film.piece(4)))
    let playlist = String(decoding: try await read(engine, id, nil), as: UTF8.self)
    #expect(playlist.hasSuffix("#EXTINF:4.00000,\n0.m4s\n#EXTINF:4.00000,\n1.m4s\n#EXTINF:2.00000,\n2.m4s\n#EXT-X-ENDLIST\n"))

    // The program ended by itself, and closing the stream doesn't end it a second time.
    _ = try await call(engine, "stream.close", ["id": .string(id)])
    #expect(converter.ended.count == 1)
    #expect(converter.places.count == 0)
  }

  @Test func runsAsManyAtOnceAsTheHostAllows() async throws {
    let converter = PipeConverter(limit: 2, keepsWriting: true)
    defer { converter.finish() }
    let engine = RemoteEngine(dispatcher: Dispatch().dispatcher, converter: converter)
    _ = try await call(engine, "torrent.streamURL", ["id": "abc", "index": 0, "convert": "720p"])
    let second = try await call(engine, "torrent.streamURL", ["id": "abc", "index": 1, "convert": "720p"], as: other)
    #expect(await failure(engine, "torrent.streamURL", ["id": "abc", "index": 2, "convert": "720p"], as: other)?.code == "busy")
    #expect(converter.places.count == 2)

    let id = try #require(second["url"]?.stringValue.flatMap(RemoteStream.id(in:)))
    _ = try await call(engine, "stream.close", ["id": .string(id)], as: other)
    #expect(converter.places.count == 1)
    _ = try await call(engine, "torrent.streamURL", ["id": "abc", "index": 2, "convert": "720p"], as: other)
    #expect(converter.places.count == 2)

    // A host that stops answering devices ends them all.
    await engine.endConversions()
    #expect(converter.ended.count == 3)
    #expect(converter.places.count == 0)
  }

  @Test func endsOnceTheDeviceStopsReading() async throws {
    let pipe = Pipe()
    defer { try? pipe.fileHandleForWriting.close() }
    // The program is still at work: more would come, but nobody reads it.
    try pipe.fileHandleForWriting.write(contentsOf: Data(Film.whole))
    let ended = Tally(), told = Tally()
    let run = PipedConversionRun(output: pipe.fileHandleForReading, length: nil) { ended.add() }
    var limits = RemoteConversion.Limits()
    limits.idleTime = .milliseconds(200)
    let conversion = RemoteConversion(run: run, profile: "720p", start: 0, limits: limits) { told.add() }
    try await conversion.begin()
    #expect(try await conversion.read(part: "0.m4s", offset: 0, length: 1 << 20).data == Data(Film.piece(0) + Film.piece(1)))

    let deadline = ContinuousClock.now + .seconds(30)
    while told.count == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
    #expect(told.count == 1)
    #expect(ended.count == 1)
    await #expect(throws: RemoteFailure.self) { try await conversion.read(part: "1.m4s", offset: 0, length: 1 << 20) }
  }

  @Test func readsWhatTheProgramWritesUntilItEnds() async throws {
    let pipe = Pipe()
    let run = PipedConversionRun(output: pipe.fileHandleForReading, length: 12) {}
    try pipe.fileHandleForWriting.write(contentsOf: Data("abc".utf8))
    try pipe.fileHandleForWriting.close()
    var all = Data()
    while let data = await run.read() { all += data }
    #expect(all == Data("abc".utf8))
    #expect(await run.length() == 12)
    await run.stop()
  }

  @Test func stopsOnceAndThenReadsNothing() async throws {
    let pipe = Pipe()
    defer { try? pipe.fileHandleForWriting.close() }
    let ended = Tally()
    let run = PipedConversionRun(output: pipe.fileHandleForReading, length: nil) { ended.add() }
    // A read that waits for a program that hasn't written anything, and never does.
    let waiting = Task { await run.read() }
    async let one: Void = run.stop()
    async let two: Void = run.stop()
    _ = await (one, two)
    #expect(ended.count == 1)
    #expect(await waiting.value == nil)
    #expect(await run.read() == nil)
  }

  @Test func givesOutNoMorePlacesThanItHas() {
    let places = RemoteConversionPlaces(limit: 2)
    #expect(places.take())
    #expect(places.take())
    #expect(!places.take())
    places.give()
    #expect(places.take())
    #expect(places.count == 2)
    places.give()
    places.give()
    places.give()
    #expect(places.count == 0)
    #expect(!RemoteConversionPlaces(limit: 0).take())
  }
}
#endif
