import Foundation
import Synchronization
import Testing
@testable import RemoteKit

/// An engine with a finished video that's a file on the server, such as a WebM from a website: it plays by its path, and for
/// converting it's given out at an address of the engine's own, as the bridge does (Engine+PlayingFiles.swift).
final class FinishedFiles: Sendable {
  static let path = "/Downloads/Film.webm"
  static let served = "http://127.0.0.1:7000/secret/Film.webm"
  private let calls = Mutex<[(method: String, arguments: JSONValue)]>([])

  func arguments(_ method: String) -> [JSONValue] { calls.withLock { $0.filter { $0.method == method }.map(\.arguments) } }

  var dispatcher: EngineDispatcher {
    { [self] method, data in
      let arguments = (try? JSONValue(parsing: data)) ?? .null
      calls.withLock { $0.append((method, arguments)) }
      guard method == "media.playURL" else { return JSONValue.object(["ok": .null]).serialized }
      let isForConverting = arguments[RemoteConversionRequest.forConverting] == true
      return JSONValue.object(["ok": ["url": .string(isForConverting ? Self.served : Self.path)]]).serialized
    }
  }
}

@Suite("Converting a finished file", .timeLimit(.minutes(1)))
struct ConvertingFilesTests {
  let me = RemoteDevice(name: "iPad", system: "iPadOS", app: "Swirl", key: Data(repeating: 3, count: 32), rights: .control, paired: Date(), lastUsed: Date())

  private func call(_ engine: RemoteEngine, _ method: String, _ arguments: JSONValue) async throws -> JSONValue {
    try await engine.handle(RemoteCall(method: method, arguments: arguments, device: me))
  }

  private func read(_ engine: RemoteEngine, _ id: String, _ part: String) async throws -> Data {
    let chunk = try await call(engine, "stream.read", ["id": .string(id), "offset": 0, "length": .integer(1 << 20), "part": .string(part)])
    return try #require(chunk["data"]?.bytesValue)
  }

  @Test func convertsAFinishedFileFromTheEnginesOwnAddress() async throws {
    let files = FinishedFiles(), converter = FakeConverter()
    let engine = RemoteEngine(dispatcher: files.dispatcher, converter: converter)
    let answer = try await call(engine, "media.playURL", ["id": "done", "convert": "480p", "start": 90])
    // The engine is asked to give the file out at an address, and FFmpeg reads that address, never the file.
    #expect(files.arguments("media.playURL") == [["id": "done", "forConverting": true]])
    #expect(converter.started.map { $0.address } == [FinishedFiles.served])
    #expect(converter.started.map { $0.start } == [90])
    #expect(answer["conversion"] == ["profile": "480p", "start": 90, "length": 10])
    let id = try #require(answer["url"]?.stringValue.flatMap(RemoteStream.id(in:)))
    #expect(try await read(engine, id, "init.mp4") == Data(Film.beginning))
    #expect(try await read(engine, id, "0.m4s") == Data(Film.piece(0) + Film.piece(1)))

    // Once it ends, the engine lets go of the address, as of a file in the cloud.
    _ = try await call(engine, "stream.close", ["id": .string(id)])
    #expect(files.arguments("cloud.stopPlaying") == [["url": .string(FinishedFiles.served)]])
  }

  @Test func playsAFinishedFileAsItIsWithoutAnAddress() async throws {
    let files = FinishedFiles()
    let engine = RemoteEngine(dispatcher: files.dispatcher, converter: FakeConverter())
    let answer = try await call(engine, "media.playURL", ["id": "done"])
    // Only converting asks for the address; there's no file at this path here, so it's passed on as it is.
    #expect(files.arguments("media.playURL") == [["id": "done"]])
    #expect(answer["url"] == .string(FinishedFiles.path))
    #expect(answer["conversion"] == nil)
  }
}
