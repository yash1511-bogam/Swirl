import Foundation
import RemoteKit
import ServerCore
import Testing

@testable import Compatibility

@Suite("Transmission's RPC")
struct TransmissionTests {
  /// Sends one request the way programs do, through `open` and `handle`.
  static func send(_ service: TransmissionService, body: String, session: String?, auth: String? = Fixture.basic("swirl", Fixture.password), peer: String = "192.168.1.20")
    async -> HTTPResponse
  {
    var text = "POST /transmission/rpc HTTP/1.1\nHost: 192.168.1.5:9091\nContent-Type: application/json\nContent-Length: \(body.utf8.count)\n"
    if let auth { text += "Authorization: \(auth)\n" }
    if let session { text += "X-Transmission-Session-Id: \(session)\n" }
    let head = Fixture.head(text + "\n")
    switch await service.open(head, peer: peer) {
    case .answer(let response): return response
    case .read(let limit, let admission):
      #expect(limit == body.utf8.count)
      return await service.handle(HTTPRequest(head: head, body: Data(body.utf8), peer: peer), admission: admission)
    }
  }

  static func make(rights: Set<CompatibilitySettings.Right> = [.add, .control]) async -> (TransmissionService, FakeEngine) {
    let engine = await Fixture.engine()
    let service = TransmissionService(
      settings: Fixture.interface(.transmission, rights: rights), engine: engine, ownNames: ["nas"], networks: { [] }, clock: { Fixture.time })
    return (service, engine)
  }

  @Test("Hands out the session id with a 409, then answers with it, as transmission-remote expects")
  func sessionDance() async throws {
    let (service, _) = await Self.make()
    let first = await Self.send(service, body: #"{"method":"session-get","tag":1}"#, session: nil)
    #expect(first.status == 409)
    let id = try #require(first.header("X-Transmission-Session-Id"))
    #expect(id == service.sessionID)
    let second = await Self.send(service, body: #"{"method":"session-get","tag":1}"#, session: id)
    #expect(second.status == 200)
    let json = try #require(second.json)
    #expect(json["result"] == "success")
    #expect(json["tag"] == 1)
    #expect(json["arguments"]?["rpc-version"] == 17)
    #expect(json["arguments"]?["speed-limit-down"] == 5000)
    #expect(json["arguments"]?["speed-limit-down-enabled"] == true)
    #expect(json["arguments"]?["download-dir"]?.stringValue == Fixture.downloads)
    #expect(json["arguments"]?["units"]?["speed-bytes"] == 1024)
    #expect(json["arguments"]?["session-id"]?.stringValue == id)
  }

  @Test("Basic authentication: none, a wrong password, and the waits that follow")
  func authentication() async {
    let (service, _) = await Self.make()
    let none = await Self.send(service, body: #"{"method":"session-get"}"#, session: service.sessionID, auth: nil)
    #expect(none.status == 401)
    #expect(none.header("WWW-Authenticate")?.hasPrefix("Basic realm=\"Transmission\"") == true)
    let wrong = await Self.send(service, body: #"{"method":"session-get"}"#, session: service.sessionID, auth: Fixture.basic("swirl", "guess"))
    #expect(wrong.status == 401)
    // Right away again: the address waits, whatever it sends.
    let waiting = await Self.send(service, body: #"{"method":"session-get"}"#, session: service.sessionID)
    #expect(waiting.status == 403)
    #expect(waiting.header("Retry-After") != nil)
    let elsewhere = await Self.send(service, body: #"{"method":"session-get"}"#, session: service.sessionID, peer: "192.168.1.21")
    #expect(elsewhere.status == 200)
  }

  @Test("Only the home network, an encrypted proxy, and the interface's own names")
  func gate() async {
    let (service, _) = await Self.make()
    let outside = await Self.send(service, body: #"{"method":"session-get"}"#, session: service.sessionID, peer: "203.0.113.9")
    #expect(outside.status == 403)
    let head = Fixture.head(
      "POST /transmission/rpc HTTP/1.1\nHost: evil.example:9091\nAuthorization: \(Fixture.basic("swirl", Fixture.password))\nX-Transmission-Session-Id: \(service.sessionID)\nContent-Length: 2\n\n")
    guard case .answer(let rebinding) = await service.open(head, peer: "192.168.1.20") else { Issue.record("DNS rebinding got through"); return }
    #expect(rebinding.status == 421)
  }

  @Test("torrent-get as Sonarr asks for it")
  func sonarrList() async throws {
    let (service, _) = await Self.make()
    let body = #"""
      {"method":"torrent-get","arguments":{"fields":["id","hashString","name","downloadDir","totalSize","leftUntilDone","isFinished","eta","status","secondsDownloading","secondsSeeding","errorString","uploadedEver","downloadedEver","seedRatioLimit","seedRatioMode","seedIdleLimit","seedIdleMode","labels"]}}
      """#
    let response = await Self.send(service, body: body, session: service.sessionID)
    let torrents = try #require(response.json?["arguments"]?["torrents"]?.arrayValue)
    #expect(torrents.count == 2)
    let first = try #require(torrents.first { $0["hashString"]?.stringValue == Fixture.v1 })
    #expect(first["name"] == "Ubuntu 24.04")
    #expect(first["status"] == 4)
    #expect(first["leftUntilDone"] == 500)
    #expect(first["eta"] == 120)
    #expect(first["labels"] == ["linux"])
    #expect(first["errorString"] == "")
    let second = try #require(torrents.first { $0["name"] == "Big Buck Bunny" })
    // A v2-only torrent is known by the first 40 digits of its hash, as trackers and qBittorrent know it.
    #expect(second["hashString"]?.stringValue == String(Fixture.v2.prefix(40)))
    #expect(second["status"] == 6)
    #expect(second["seedRatioMode"] == 1)
    #expect(first["id"] != second["id"])
  }

  @Test("torrent-get by id and as a table, and recently-active")
  func tableAndRecent() async throws {
    let (service, _) = await Self.make()
    let all = await Self.send(service, body: #"{"method":"torrent-get","arguments":{"fields":["id","name"]}}"#, session: service.sessionID)
    let number = try #require(all.json?["arguments"]?["torrents"]?.arrayValue?.first { $0["name"] == "Big Buck Bunny" }?["id"]?.intValue)
    let table = await Self.send(
      service, body: #"{"method":"torrent-get","arguments":{"ids":[\#(number)],"fields":["id","name"],"format":"table"}}"#, session: service.sessionID)
    #expect(table.json?["arguments"]?["torrents"] == [["id", "name"], [.integer(Int64(number)), "Big Buck Bunny"]])
    let recent = await Self.send(service, body: #"{"method":"torrent-get","arguments":{"ids":"recently-active","fields":["id"]}}"#, session: service.sessionID)
    #expect(recent.json?["arguments"]?["removed"] == [])
  }

  @Test("torrent-add with metainfo goes through inspect and add, into an allowed folder")
  func addMetainfo() async throws {
    let (service, engine) = await Self.make()
    await engine.answer("torrent.inspect", ["token": "t1", "name": "Debian", "infoHash": .string(Fixture.v1)])
    await engine.answer("torrent.add", ["id": .string(Fixture.v1)])
    let body = #"{"method":"torrent-add","arguments":{"metainfo":"ZDQ6aW5mb2Rl","download-dir":"\#(Fixture.downloads)/Linux","paused":true,"labels":["iso"],"files-unwanted":[1]}}"#
    let response = await Self.send(service, body: body, session: service.sessionID)
    let added = try #require(response.json?["arguments"]?["torrent-added"])
    #expect(added["name"] == "Debian")
    #expect(added["hashString"]?.stringValue == Fixture.v1)
    let arguments = try #require(await engine.last("torrent.add"))
    #expect(arguments["token"] == "t1")
    #expect(arguments["paused"] == true)
    #expect(arguments["labels"] == ["iso"])
    #expect(arguments["filePriorities"]?["1"] == 0)
    #expect(arguments["save"]?["folder"]?.stringValue == Fixture.downloads + "/Linux")
  }

  @Test("A folder outside the allowed ones, and a path on the server, are refused")
  func forbiddenFolders() async throws {
    let (service, engine) = await Self.make()
    await engine.answer("torrent.addMagnet", ["id": .string(Fixture.v1)])
    let outside = await Self.send(
      service, body: #"{"method":"torrent-add","arguments":{"filename":"magnet:?xt=urn:btih:\#(Fixture.v1)","download-dir":"/etc"}}"#, session: service.sessionID)
    #expect(outside.json?["result"]?.stringValue?.contains("folder") == true)
    let path = await Self.send(service, body: #"{"method":"torrent-add","arguments":{"filename":"/etc/passwd"}}"#, session: service.sessionID)
    #expect(path.json?["result"] != "success")
    #expect(await !engine.methods().contains("torrent.addMagnet"))
    #expect(await !engine.methods().contains("torrent.inspect"))
  }

  @Test("Deleting files needs the right to delete, and a duplicate answers torrent-duplicate")
  func rights() async throws {
    let (service, engine) = await Self.make()
    let remove = #"{"method":"torrent-remove","arguments":{"ids":["\#(Fixture.v1)"],"delete-local-data":true}}"#
    let refused = await Self.send(service, body: remove, session: service.sessionID)
    #expect(refused.json?["result"] != "success")
    #expect(await !engine.methods().contains("torrent.remove"))
    let (allowed, other) = await Self.make(rights: [.add, .control, .delete])
    let done = await Self.send(allowed, body: remove, session: allowed.sessionID)
    #expect(done.json?["result"] == "success")
    #expect(await other.last("torrent.remove")?["deleteData"] == true)

    await other.fail("torrent.addMagnet", code: "duplicate", message: "“Ubuntu 24.04” is already in your transfers.")
    let duplicate = await Self.send(allowed, body: #"{"method":"torrent-add","arguments":{"filename":"magnet:?xt=urn:btih:\#(Fixture.v1)"}}"#, session: allowed.sessionID)
    #expect(duplicate.json?["arguments"]?["torrent-duplicate"]?["name"] == "Ubuntu 24.04")
  }

  @Test("session-set changes the speed limits, and refuses the rest unless it stays the same")
  func sessionSet() async throws {
    let (service, engine) = await Self.make()
    let speeds = await Self.send(
      service, body: #"{"method":"session-set","arguments":{"speed-limit-up":300,"speed-limit-up-enabled":true,"alt-speed-enabled":true}}"#, session: service.sessionID)
    #expect(speeds.json?["result"] == "success")
    let changes = try #require(await engine.last("settings.set"))
    #expect(changes == ["uploadLimit": 300, "uploadLimitEnabled": true, "alternativeSpeedsEnabled": true])
    let same = await Self.send(service, body: #"{"method":"session-set","arguments":{"peer-port":51413,"dht-enabled":true}}"#, session: service.sessionID)
    #expect(same.json?["result"] == "success")
    let port = await Self.send(service, body: #"{"method":"session-set","arguments":{"peer-port":6881}}"#, session: service.sessionID)
    #expect(port.json?["result"] != "success")
  }

  @Test("Starting, stopping, checking and the queue map to the bridge's methods")
  func actions() async throws {
    let (service, engine) = await Self.make()
    for (method, bridge) in [("torrent-start", "torrent.resume"), ("torrent-stop", "torrent.pause"), ("torrent-verify", "torrent.recheck"), ("torrent-reannounce", "torrent.reannounce")] {
      let response = await Self.send(service, body: #"{"method":"\#(method)","arguments":{"ids":["\#(Fixture.v1)"]}}"#, session: service.sessionID)
      #expect(response.json?["result"] == "success")
      #expect(await engine.last(bridge)?["ids"] == [.string(Fixture.v1)])
    }
    _ = await Self.send(service, body: #"{"method":"queue-move-top","arguments":{"ids":["\#(String(Fixture.v2.prefix(40)))"]}}"#, session: service.sessionID)
    #expect(await engine.last("torrent.moveInQueue") == ["ids": [.string(Fixture.v2)], "to": 0])
    let unknown = await Self.send(service, body: #"{"method":"torrent-explode"}"#, session: service.sessionID)
    #expect(unknown.json?["result"] == "method name not recognized")
    let broken = await Self.send(service, body: #"{"method":"#, session: service.sessionID)
    #expect(broken.status == 200)
    #expect(broken.json?["result"] != "success")
  }

  @Test("A length that isn't one number is refused, and speed limits stay within what the engine counts")
  func limits() async throws {
    let (service, engine) = await Self.make()
    let head = Fixture.head(
      "POST /transmission/rpc HTTP/1.1\nHost: 192.168.1.5:9091\nAuthorization: \(Fixture.basic("swirl", Fixture.password))\nX-Transmission-Session-Id: \(service.sessionID)\nContent-Length: 5\nContent-Length: 6\n\n")
    guard case .answer(let refused) = await service.open(head, peer: "192.168.1.20") else { Issue.record("Two lengths got through"); return }
    #expect(refused.status == 400)
    let huge = await Self.send(service, body: #"{"method":"session-set","arguments":{"speed-limit-down":9007199254740991}}"#, session: service.sessionID)
    #expect(huge.json?["result"] == "success")
    #expect(await engine.last("settings.set")?["downloadLimit"] == .integer(EngineAccess.fastestLimit))
  }

  @Test("Magnet links' hashes, also in base32")
  func magnetHashes() {
    #expect(TransmissionService.magnetHash("magnet:?xt=urn:btih:\(Fixture.v1.uppercased())&dn=x") == Fixture.v1)
    #expect(TransmissionService.magnetHash("magnet:?xt=urn:btih:VL2MMHO4YXUKFWV63YHTWSBM3GXKSQ2N") == Fixture.v1)
    #expect(TransmissionService.magnetHash("magnet:?xt=urn:btmh:1220\(Fixture.v2)") == Fixture.v2)
    #expect(TransmissionService.magnetHash("magnet:?dn=nothing") == nil)
    #expect(TransmissionService.scrape("http://t.example/announce?passkey=1") == "http://t.example/scrape?passkey=1")
    #expect(TransmissionService.scrape("udp://t.example:80") == "")
  }
}
