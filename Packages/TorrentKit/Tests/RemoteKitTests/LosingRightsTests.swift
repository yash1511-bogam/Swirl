import Foundation
import Testing
@testable import RemoteKit

/// A device whose rights drop below what reading a stream needs (`control`), or that's removed: what it plays ends at once,
/// its conversions and its streams, rather than once nobody read them for a while (`RemoteEngine.devicesChanged`).
@Suite("Losing the right to play", .timeLimit(.minutes(1)))
struct LosingRightsTests {
  let me = RemoteDevice(name: "iPhone", system: "iOS", app: "Swirl", key: Data(repeating: 1, count: 32), rights: .control, paired: Date(), lastUsed: Date())
  let other = RemoteDevice(name: "Pixel", system: "Android", app: "Swirl", key: Data(repeating: 2, count: 32), rights: .control, paired: Date(), lastUsed: Date())

  private func call(_ engine: RemoteEngine, _ method: String, _ arguments: JSONValue, as device: RemoteDevice) async throws -> JSONValue {
    try await engine.handle(RemoteCall(method: method, arguments: arguments, device: device))
  }

  private func failure(_ engine: RemoteEngine, _ method: String, _ arguments: JSONValue, as device: RemoteDevice) async -> RemoteFailure? {
    do {
      _ = try await call(engine, method, arguments, as: device)
      return nil
    } catch {
      return RemoteFailure(error)
    }
  }

  @Test func endsWhatADeviceMayNoLongerReadAtOnce() async throws {
    let dispatch = Dispatch()
    let engine = RemoteEngine(dispatcher: dispatch.dispatcher, converter: FakeConverter())
    let converted = try await call(engine, "torrent.streamURL", ["id": "abc", "index": 0, "convert": "720p"], as: me)
    let conversion = try #require(converted["url"]?.stringValue.flatMap(RemoteStream.id(in:)))
    let played = try await call(engine, "cloud.playURL", ["id": "x", "path": "/Films/Film.mkv"], as: me)
    let stream = try #require(played["stream"]?["id"]?.stringValue)
    _ = try await call(engine, "torrent.streamURL", ["id": "abc", "index": 0, "convert": "720p"], as: other)
    let running = await engine.conversions.entries(notOf: [])
    let mine = try #require(running.first { $0.device == me.id })
    let theirs = try #require(running.first { $0.device == other.id })
    #expect(await engine.streams.count == 1)

    // A change that leaves both the right to play, such as a new name, ends nothing.
    var renamed = me
    renamed.name = "Anna’s iPhone"
    await engine.devicesChanged([renamed, other])
    #expect(await engine.conversions.count == 2)
    #expect(await engine.streams.count == 1)

    var lowered = me
    lowered.rights = .add
    await engine.devicesChanged([lowered, other])
    #expect(mine.conversion.isStopped)
    #expect(!theirs.conversion.isStopped)
    #expect(await engine.conversions.count == 1)
    #expect(await engine.streams.count == 0)
    #expect(await failure(engine, "stream.read", ["id": .string(conversion), "offset": 0], as: me)?.code == "notFound")
    #expect(await failure(engine, "stream.read", ["id": .string(stream), "offset": 0], as: me)?.code == "notFound")
    // What the cloud played for it is let go of on the server, as when the device closes the stream itself.
    #expect(dispatch.arguments("cloud.stopPlaying") == [["url": "http://127.0.0.1:6000/key/index.m3u8"]])

    // The other device plays on until it's removed.
    await engine.devicesChanged([lowered])
    #expect(theirs.conversion.isStopped)
    #expect(await engine.conversions.count == 0)
  }
}
