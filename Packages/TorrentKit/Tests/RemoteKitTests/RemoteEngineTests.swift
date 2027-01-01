import Foundation
import Synchronization
import Testing
@testable import RemoteKit

/// Plays the bridge's dispatcher: remembers every call with its arguments, and answers in the bridge's envelope.
final class Dispatch: Sendable {
  private let calls = Mutex<[(method: String, arguments: JSONValue)]>([])
  /// What `media.playURL` answers: a file on the server.
  let file: String

  init(file: String = "/nowhere/film.mp4") { self.file = file }

  func count(_ method: String) -> Int { calls.withLock { $0.filter { $0.method == method }.count } }
  func arguments(_ method: String) -> [JSONValue] { calls.withLock { $0.filter { $0.method == method }.map(\.arguments) } }

  var dispatcher: EngineDispatcher {
    { [self] method, data in
      let arguments = (try? JSONValue(parsing: data)) ?? .null
      calls.withLock { $0.append((method, arguments)) }
      let answer: JSONValue
      switch method {
      case "settings.get": answer = ["ok": ["listenPort": 6_881, "proxyPassword": "hunter2"]]
      case "torrent.details": answer = ["error": ["message": "Not found", "code": "notFound"]]
      // A report whose words give away where the server is, which remote control takes out (FromAfar.swift).
      case "diagnostics.report":
        answer = [
          "ok": ["text": "Listening on 192.168.1.5:51413 and [fe80::1]:51413, at 12:30:45, see https://example.org/help, mail anna@example.org, in /Users/anna/Films."]
        ]
      case "torrent.streamURL": answer = ["ok": ["url": "http://127.0.0.1:5000/token/abc/0/Film%20One.mkv"]]
      case "cloud.playURL": answer = ["ok": ["url": "http://127.0.0.1:6000/key/index.m3u8", "type": "application/vnd.apple.mpegurl"]]
      case "media.playURL":
        // A video that's still on the website plays from there.
        answer = arguments["id"] == "site" ? ["ok": ["url": "https://videos.example/watch?v=1"]] : ["ok": ["url": .string(file)]]
      default: answer = ["ok": .null]
      }
      return answer.serialized
    }
  }
}

/// Reads what the engine plays: ten digits for an address on the server, and the real file for a file.
final class Reads: Sendable {
  private let log = Mutex<[(address: String, part: String?, offset: Int64, length: Int)]>([])
  let gate: Gate?

  init(gate: Gate? = nil) { self.gate = gate }

  var all: [(address: String, part: String?, offset: Int64, length: Int)] { log.withLock { $0 } }

  var reader: RemoteStreams.Reader {
    { [self] source, part, offset, length, time in
      log.withLock { $0.append((source.address, part, offset, length)) }
      await gate?.pass()
      if case .file = source.kind { return try await StreamReading.read(source, part: part, offset: offset, length: length, time: time) }
      let content = Data("0123456789".utf8)
      let start = Int(min(offset, Int64(content.count)))
      return RemoteStreams.Piece(data: Data(content[start..<min(start + length, content.count)]), size: Int64(content.count), type: "video/x-matroska")
    }
  }
}

/// Holds reads until a test lets them go.
actor Gate {
  private var waiting: [CheckedContinuation<Void, Never>] = []
  private var isOpen = false
  private(set) var entered = 0

  func pass() async {
    entered += 1
    guard !isOpen else { return }
    await withCheckedContinuation { waiting.append($0) }
  }

  func open() {
    isOpen = true
    for continuation in waiting { continuation.resume() }
    waiting = []
  }
}

/// A server with `RemoteEngine` in front of a dispatcher, as the Mac and Swirl Server run it.
struct Rig {
  let clock: TestClock
  let dispatch: Dispatch
  let reads: Reads
  let streams: RemoteStreams
  let engine: RemoteEngine
  let server: RemoteServer

  init(folders: [String] = [], dispatch: Dispatch = Dispatch(), reads: Reads = Reads()) {
    let clock = TestClock()
    self.clock = clock
    self.dispatch = dispatch
    self.reads = reads
    let streams = RemoteStreams(limits: RemoteStreams.Limits(), now: { clock.now }, reader: reads.reader)
    let engine = RemoteEngine(dispatcher: dispatch.dispatcher, streams: streams)
    let configuration = RemoteServer.Configuration(
      name: "Mac mini", version: "1.0", folders: folders, extraAddresses: [RemoteAddress("192.168.1.5:7443")!])
    let server = RemoteServer(configuration: configuration, key: .random(32), store: MemoryStore(), handler: engine.handler, now: { clock.now })
    engine.attach(server)
    self.streams = streams
    self.engine = engine
    self.server = server
  }

  func connect(_ rights: RemoteRight) async throws -> (RemoteConnection, MemoryConnector) {
    let (paired, connector) = try await Harness.pair(server, rights: rights)
    return (try await RemoteConnection.open(to: paired, as: Harness.me, using: connector), connector)
  }
}

@Suite("Engine behind the server", .timeLimit(.minutes(1)))
struct RemoteEngineTests {
  private func failure(_ connection: RemoteConnection, _ method: String, _ arguments: JSONValue = [:], once: String? = nil) async -> RemoteError? {
    do {
      _ = try await connection.call(method, arguments, once: once)
      return nil
    } catch {
      return error as? RemoteError
    }
  }

  private func code(_ error: RemoteError?) -> String? {
    if case .failed(let failure)? = error { failure.code } else { nil }
  }

  @Test func answersInTheBridgesWords() async throws {
    let rig = Rig()
    let (connection, _) = try await rig.connect(.look)
    let settings = try await connection.call("settings.get")
    #expect(settings["listenPort"] == 6_881)
    #expect(settings["proxyPassword"] == nil)
    // The engine's own code arrives as it is.
    let missing = await failure(connection, "torrent.details", ["id": "x"])
    #expect(missing == .failed(RemoteFailure(code: "notFound", message: "Not found")))
    #expect(rig.dispatch.arguments("torrent.details") == [["id": "x"]])
  }

  @Test func checksRightsForEachArgument() async throws {
    let rig = Rig()
    let (control, _) = try await rig.connect(.control)
    _ = try await control.call("torrent.remove", ["ids": ["a"]])
    for flag in ["deleteData", "deleteFiles"] {
      let deleting = await failure(control, "torrent.remove", ["ids": ["a"], flag: true])
      #expect(deleting == .forbidden, "\(flag)")
    }
    let deletingFile = await failure(control, "media.remove", ["id": "m", "deleteFile": true])
    #expect(deletingFile == .forbidden)
    let changing = await failure(control, "settings.set", ["dhtEnabled": false])
    #expect(changing == .forbidden)
    #expect(rig.dispatch.count("torrent.remove") == 1)
    #expect(rig.dispatch.count("media.remove") == 0)
    #expect(rig.dispatch.count("settings.set") == 0)

    let (manage, _) = try await rig.connect(.manage)
    _ = try await manage.call("torrent.remove", ["ids": ["a"], "deleteData": true])
    _ = try await manage.call("media.remove", ["id": "m", "deleteFile": true])
    #expect(rig.dispatch.arguments("torrent.remove").last?["deleteData"] == true)
    #expect(rig.dispatch.count("media.remove") == 1)
    // Methods of the device itself never reach the engine, whatever the rights.
    let samples = await failure(manage, "app.samples")
    #expect(samples == .unknownMethod("app.samples"))
    #expect(rig.dispatch.count("app.samples") == 0)
  }

  @Test func checksEveryFolderInTheSettings() async throws {
    let root = URL.temporaryDirectory.appending(path: "RemoteEngineTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    let allowed = root.appending(path: "Downloads", directoryHint: .isDirectory), outside = root.appending(path: "Private", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: allowed, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let rig = Rig(folders: [allowed.path])
    let (manage, _) = try await rig.connect(.manage)
    let away = JSONValue.string(outside.path), films = JSONValue.string(allowed.appending(path: "Films").path)

    let sneaking: [JSONValue] = [
      ["downloadFolderPath": away], ["backupFolderPath": away], ["disk": ["unfinishedFolder": away]],
      ["categories": ["categories": [["id": "c", "name": "Films", "place": ["folder": away]]]]],
      ["categories": ["categories": [["id": "c", "name": "Films", "place": ["folder": films], "unfinishedFolder": away]]]],
      ["categories": ["categories": [["id": "c", "name": "Films", "afterwards": ["unpack": ["folder": away]]]]]],
      ["watchedFolders": ["folders": [["id": "w", "name": "Torrents", "path": away]]]],
      ["watchedFolders": ["folders": [["id": "w", "name": "Torrents", "path": films, "moveTo": ["name": "Done", "path": away]]]]],
      // The way out through ".." is closed as well.
      ["backupFolderPath": .string(allowed.path + "/../Private")],
    ]
    for arguments in sneaking {
      let refused = await failure(manage, "settings.set", arguments)
      #expect(refused == .forbiddenFolder, "\(arguments)")
    }
    #expect(rig.dispatch.count("settings.set") == 0)

    _ = try await manage.call("settings.set", ["categories": ["categories": [["id": "c", "name": "Films", "place": ["folder": films]]]]])
    let passed = try #require(rig.dispatch.arguments("settings.set").first)
    // The engine gets the path as it was checked, with its links followed.
    #expect(passed["categories"]?["categories"]?.arrayValue?.first?["place"]?["folder"]?.stringValue == FolderRule.resolve(films.stringValue!))
  }

  @Test func turnsEventsIntoStatesAndPatches() async throws {
    let rig = Rig()
    let (_, connector) = try await Harness.pair(rig.server, rights: .look)
    var device = await Harness.raw(rig.server, key: connector.clientKey)
    device.send(Harness.hello())
    let welcome = try await device.receive(within: .seconds(30))
    #expect(welcome.type == "welcome")
    device.send(Wire.message("watch", ["topics": ["update"]]))
    rig.engine.setActive(true)

    rig.engine.event("update", Data(#"{"torrents":[{"id":"a","progress":0.1},{"id":"b","progress":0.2}],"statistics":{"downloadRate":0}}"#.utf8))
    let state = try await device.receive(within: .seconds(30))
    #expect(state.type == "state")
    #expect(state["value"]?["torrents"]?["@items"]?["b"]?["progress"] == 0.2)
    #expect(state["value"]?["torrents"]?["@order"] == ["a", "b"])

    rig.engine.event("update", Data(#"{"torrents":[{"id":"a","progress":0.5},{"id":"b","progress":0.2}],"statistics":{"downloadRate":0}}"#.utf8))
    let change = try await device.receive(within: .seconds(30))
    #expect(change.type == "change")
    #expect(change["base"] == state["seq"])
    // Only what changed travels: one torrent's progress.
    #expect(change["patch"] == ["torrents": ["@items": ["a": ["progress": 0.5]]]])
  }

  @Test func passesOneTimeEventsOnlyWhileSomeoneIsConnected() async throws {
    let rig = Rig()
    let (_, connector) = try await Harness.pair(rig.server, rights: .look)
    var device = await Harness.raw(rig.server, key: connector.clientKey)
    device.send(Harness.hello())
    _ = try await device.receive(within: .seconds(30))
    device.send(Wire.message("watch", ["topics": ["completed", "failed"]]))
    // The server reads one connection in order, so once the pong is here, the watch is in place.
    device.send(Wire.message("ping", ["n": 1]))
    let pong = try await device.receive(within: .seconds(30))
    #expect(pong.type == "pong")
    // Something that happened while nobody was there is of no use later.
    rig.engine.event("completed", Data(#"{"id":"a","name":"Early"}"#.utf8))
    rig.engine.setActive(true)
    rig.engine.event("failed", Data(#"{"id":"b","name":"Later","message":"Disk full"}"#.utf8))
    let event = try await device.receive(within: .seconds(30))
    #expect(event.type == "event")
    #expect(event["topic"] == "failed")
    #expect(event["value"]?["message"] == "Disk full")
    // A bridge event that devices don't watch, such as the route, never leaves.
    rig.engine.event("route", Data(#"{"acceptsIncoming":true}"#.utf8))
    rig.engine.event("completed", Data(#"{"id":"c","name":"Last"}"#.utf8))
    let last = try await device.receive(within: .seconds(30))
    #expect(last["topic"] == "completed")
    #expect(last["value"]?["name"] == "Last")
  }

  @Test func endsARemovedDeviceAndItsStreamsAtOnce() async throws {
    let rig = Rig()
    let (connection, connector) = try await rig.connect(.control)
    _ = try await connection.call("torrent.streamURL", ["id": "abc", "index": 0])
    #expect(await rig.streams.count == 1)
    var second = await Harness.raw(rig.server, key: connector.clientKey)
    second.send(Harness.hello())
    _ = try await second.receive(within: .seconds(30))
    let device = try #require(await rig.server.pairedDevices.first { $0.key == connector.clientKey })

    await rig.server.remove(device.id)
    // Its connections are closed when `remove` returns: nothing waits for a timer.
    #expect((second.link as? MemoryLink)?.isClosed == true)
    let reason = await Harness.bye(&second)
    #expect(reason == "removed")
    await rig.engine.devicesChanged(await rig.server.pairedDevices)
    #expect(await rig.streams.count == 0)
    // Once the five minutes after pairing are over, its key doesn't get through TLS any more.
    rig.clock.advance(PairingInvitation.lifetime + 1)
    await rig.server.sweep()
    #expect(!rig.server.gate.accepts(key: connector.clientKey))
  }

  @Test func playsThroughTheConnection() async throws {
    let rig = Rig()
    let (connection, _) = try await rig.connect(.control)
    let played = try await connection.call("torrent.streamURL", ["id": "abc", "index": 0])
    // The server's own address never reaches the device.
    #expect(!String(decoding: played.serialized, as: UTF8.self).contains("127.0.0.1"))
    let link = try #require(played["url"]?.stringValue)
    #expect(link.hasPrefix("swirl-stream://"))
    let id = try #require(played["stream"]?["id"]?.stringValue)
    #expect(RemoteStream.id(in: link) == id)
    #expect(played["stream"]?["name"] == "Film One.mkv")

    let piece = try await connection.call("stream.read", ["id": .string(id), "offset": 2, "length": 4])
    #expect(piece["data"]?.bytesValue == Data("2345".utf8))
    #expect(piece["offset"] == 2)
    #expect(piece["size"] == 10)
    #expect(rig.reads.all.first?.address == "http://127.0.0.1:5000/token/abc/0/Film%20One.mkv")
    // The same file again keeps its stream.
    let again = try await connection.call("torrent.streamURL", ["id": "abc", "index": 0])
    #expect(again["stream"]?["id"]?.stringValue == id)
    // A website's address works on the device by itself.
    let site = try await connection.call("media.playURL", ["id": "site"])
    #expect(site["url"] == "https://videos.example/watch?v=1")
    #expect(site["stream"] == nil)
    // Nor is a path a file when there's none: Swirl Server answers with paths of its own streaming address.
    let served = try await connection.call("media.playURL", ["id": "m"])
    #expect(served["url"] == "/nowhere/film.mp4")
    #expect(served["stream"] == nil)
  }

  @Test func readsFilesInPieces() async throws {
    let file = URL.temporaryDirectory.appending(path: "RemoteEngineTests-\(UUID().uuidString).mp4")
    try Data("abcdefghij".utf8).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let rig = Rig(dispatch: Dispatch(file: file.path))
    let (connection, _) = try await rig.connect(.control)
    let played = try await connection.call("media.playURL", ["id": "m"])
    let id = try #require(played["stream"]?["id"])
    #expect(!String(decoding: played.serialized, as: UTF8.self).contains(file.path))

    let first = try await connection.call("stream.read", ["id": id, "length": 3])
    #expect(first["data"]?.bytesValue == Data("abc".utf8))
    #expect(first["size"] == 10)
    let end = try await connection.call("stream.read", ["id": id, "offset": 8, "length": 100])
    #expect(end["data"]?.bytesValue == Data("ij".utf8))
    let past = try await connection.call("stream.read", ["id": id, "offset": 50])
    #expect(past["data"]?.bytesValue == Data())
    #expect(past["size"] == 10)
    for bad: JSONValue in [["id": id, "offset": -1], ["id": id, "length": 0], ["id": id, "offset": "x"], ["id": id, "length": -5]] {
      let refused = await failure(connection, "stream.read", bad)
      #expect(refused == .invalidArgument("offset") || refused == .invalidArgument("length"), "\(bad)")
    }
    // A piece is never larger than a chunk, whatever was asked for.
    let gigabyte = 1 << 30
    _ = try await connection.call("stream.read", ["id": id, "length": JSONValue(gigabyte)])
    #expect(rig.reads.all.last?.length == RemoteStreams.Limits().chunk)
  }

  @Test func letsOnlyItsOwnDeviceReadAStream() async throws {
    let rig = Rig()
    let (anna, _) = try await rig.connect(.control)
    let id = try #require(try await anna.call("torrent.streamURL", ["id": "abc", "index": 0])["stream"]?["id"])
    let (other, _) = try await rig.connect(.control)
    let stolen = await failure(other, "stream.read", ["id": id])
    #expect(code(stolen) == "notFound")
    let made = await failure(other, "stream.read", ["id": .string(String(repeating: "0", count: 32))])
    #expect(code(made) == "notFound")
    let (look, _) = try await rig.connect(.look)
    let looking = await failure(look, "stream.read", ["id": id])
    #expect(looking == .forbidden)
    #expect(rig.reads.all.isEmpty)
  }

  @Test func readsOnlyPartsOfAPlaylist() async throws {
    let rig = Rig()
    let (connection, _) = try await rig.connect(.control)
    let playlist = try #require(try await connection.call("cloud.playURL", ["id": "x", "path": "/Films/a.mkv"])["stream"]?["id"])
    _ = try await connection.call("stream.read", ["id": playlist, "part": "file.mp4", "length": 2])
    #expect(rig.reads.all.last?.part == "file.mp4")
    #expect(rig.reads.all.last?.address == "http://127.0.0.1:6000/key/index.m3u8")
    for part in ["..", ".", "../key2/file.mp4", "a/b", "%2e%2e", "file.mp4?x=1", String(repeating: "a", count: 300)] {
      let refused = await failure(connection, "stream.read", ["id": playlist, "part": .string(part)])
      #expect(refused == .invalidArgument("part"), "\(part)")
    }
    // A film isn't a playlist: it has no parts.
    let film = try #require(try await connection.call("torrent.streamURL", ["id": "abc", "index": 0])["stream"]?["id"])
    let refused = await failure(connection, "stream.read", ["id": film, "part": "file.mp4"])
    #expect(refused == .invalidArgument("part"))
    #expect(rig.reads.all.count == 1)
  }

  @Test func stopsWhatTheCloudPlays() async throws {
    let rig = Rig()
    let (connection, _) = try await rig.connect(.control)
    let played = try await connection.call("cloud.playURL", ["id": "x", "path": "/Films/a.mkv"])
    _ = try await connection.call("cloud.stopPlaying", ["url": try #require(played["url"])])
    #expect(rig.dispatch.arguments("cloud.stopPlaying") == [["url": "http://127.0.0.1:6000/key/index.m3u8"]])
    let gone = await failure(connection, "stream.read", ["id": try #require(played["stream"]?["id"])])
    #expect(code(gone) == "notFound")
    // A torrent's stream ends without telling the cloud.
    let film = try await connection.call("torrent.streamURL", ["id": "abc", "index": 0])
    _ = try await connection.call("stream.close", ["id": try #require(film["stream"]?["id"])])
    #expect(rig.dispatch.count("cloud.stopPlaying") == 1)
    #expect(await rig.streams.count == 0)
  }

  @Test func keepsNoAnswersOfStreamsAndLimitsReadsAtOnce() async throws {
    let gate = Gate()
    let rig = Rig(reads: Reads(gate: gate))
    let (connection, _) = try await rig.connect(.control)
    let id = try #require(try await connection.call("torrent.streamURL", ["id": "abc", "index": 0])["stream"]?["id"])
    async let first = connection.call("stream.read", ["id": id, "length": 1], once: "same")
    async let second = connection.call("stream.read", ["id": id, "length": 1], once: "same")
    while await gate.entered < 2 { await Task.yield() }
    // Both were read, although they had the same key: a piece is never kept to be given again.
    let third = await failure(connection, "stream.read", ["id": id, "length": 1])
    #expect(third == .busy)
    await gate.open()
    _ = try await (first, second)
    #expect(rig.reads.all.count == 2)
  }
}

@Suite("Streams' hostile input")
struct StreamInputTests {
  @Test func readsOnlyAddressesOfTheServerItself() {
    let loopback = RemoteStreamSource("http://127.0.0.1:5000/token/abc/0/Film%20One.mkv")
    #expect(loopback?.address == "http://127.0.0.1:5000/token/abc/0/Film%20One.mkv")
    #expect(loopback?.name == "Film One.mkv")
    #expect(RemoteStreamSource("http://[::1]:5000/a/b.mp4") != nil)
    #expect(RemoteStreamSource("/Users/anna/Movies/film.mp4")?.name == "film.mp4")
    for other in [
      "", "https://example.com/film.mp4", "http://127.0.0.1.example.com/x", "http://anna:secret@127.0.0.1:5000/x", "ftp://127.0.0.1/x",
      "http://127.0.0.1:5000/", "film.mp4", "http://192.168.1.5:5000/x", "/tmp/\u{0}x", String(repeating: "/a", count: 3_000),
    ] {
      #expect(RemoteStreamSource(other) == nil, "\(other)")
    }
  }

  @Test func readsStreamLinks() {
    let id = String(repeating: "ab", count: 16)
    #expect(RemoteStream.id(in: "swirl-stream://\(id)/film.mkv") == id)
    #expect(RemoteStream.id(in: "SWIRL-STREAM://\(id.uppercased())/x") == id)
    for other in ["swirl-stream://abc/film", "https://\(id)/x", "swirl-stream://\(id)zz/x", "swirl-stream://", "swirl-stream://\(String(repeating: "g", count: 32))/x"] {
      #expect(RemoteStream.id(in: other) == nil, "\(other)")
    }
  }

  @Test func readsOnlyWellFormedRanges() {
    #expect(StreamReading.contentRange("bytes 0-1023/4096")?.start == 0)
    #expect(StreamReading.contentRange("bytes 0-1023/4096")?.size == 4_096)
    #expect(StreamReading.contentRange("bytes 5-9/*")?.size == nil)
    #expect(StreamReading.contentRange("bytes 5-9/*")?.start == 5)
    #expect(StreamReading.contentRange("bytes */4096")?.size == 4_096)
    for damaged in [
      nil, "", "bytes", "bytes 9-5/10", "bytes 0-10/10", "bytes -1-5/10", "bytes 0-1/abc", "bytes 0-1/-2", "items 0-1/2", "bytes 0-1",
      "bytes 0-1/2/3", "bytes 99999999999999999999-1/2", "bytes +1-2/3", "bytes 0 - 1/2", "bytes 0-1/" + String(repeating: "9", count: 200),
    ] {
      #expect(StreamReading.contentRange(damaged) == nil, "\(damaged ?? "nil")")
    }
  }
}
