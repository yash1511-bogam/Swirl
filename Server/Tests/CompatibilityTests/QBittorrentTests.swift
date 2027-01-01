import Foundation
import RemoteKit
import ServerCore
import Testing

@testable import Compatibility

@Suite("qBittorrent's WebUI API")
struct QBittorrentTests {
  static func make(rights: Set<CompatibilitySettings.Right> = [.add, .control]) async -> (QBittorrentService, FakeEngine) {
    let engine = await Fixture.engine()
    let service = QBittorrentService(
      settings: Fixture.interface(.qbittorrent, rights: rights), engine: engine, ownNames: ["nas"], networks: { [] }, clock: { Fixture.time })
    return (service, engine)
  }

  /// One request as a program sends it: a head with these lines, and a body.
  static func send(
    _ service: QBittorrentService, _ method: String, _ target: String, headers: [String] = [], body: Data = Data(), peer: String = "192.168.1.20"
  ) async -> HTTPResponse {
    var text = "\(method) \(target) HTTP/1.1\nHost: 192.168.1.5:8080\n"
    for header in headers { text += header + "\n" }
    if !body.isEmpty || method == "POST" { text += "Content-Length: \(body.count)\n" }
    let head = Fixture.head(text + "\n")
    switch await service.open(head, peer: peer) {
    case .answer(let response): return response
    case .read(_, let admission): return await service.handle(HTTPRequest(head: head, body: body, peer: peer), admission: admission)
    }
  }

  static func form(_ fields: [(String, String)]) -> (header: String, body: Data) {
    ("Content-Type: application/x-www-form-urlencoded", Data(Form.encode(fields).utf8))
  }

  /// Signs in as qbittorrent-api and Sonarr do, and gives back the SID.
  static func login(_ service: QBittorrentService, password: String = Fixture.password, headers: [String] = []) async -> (HTTPResponse, String?) {
    let form = form([("username", "swirl"), ("password", password)])
    let response = await send(service, "POST", "/api/v2/auth/login", headers: [form.header] + headers, body: form.body)
    let cookie = response.header("Set-Cookie")
    let sid = cookie?.split(separator: ";").first.flatMap { $0.hasPrefix("SID=") ? String($0.dropFirst(4)) : nil }
    return (response, sid)
  }

  @Test("Signing in gives a SID cookie; a wrong password says Fails. and makes the address wait")
  func signIn() async throws {
    let (service, _) = await Self.make()
    let (wrong, none) = await Self.login(service, password: "guess")
    #expect(wrong.text == "Fails.")
    #expect(none == nil)
    let (banned, _) = await Self.login(service)
    #expect(banned.status == 403)
    let (stillWaiting, sid) = await Self.login(service, headers: ["Referer: http://192.168.1.5:8080/"])
    #expect(stillWaiting.status == 403)
    let other = await Self.send(service, "GET", "/api/v2/app/version", peer: "192.168.1.30")
    #expect(other.status == 403)
    #expect(sid == nil)
  }

  @Test("A session reads and changes; without one, everything is forbidden")
  func session() async throws {
    let (service, _) = await Self.make()
    let (right, sid) = await Self.login(service)
    #expect(right.text == "Ok.")
    let cookie = try #require(right.header("Set-Cookie"))
    #expect(cookie.contains("HttpOnly"))
    #expect(cookie.contains("SameSite=Strict"))
    let id = try #require(sid)
    let version = await Self.send(service, "GET", "/api/v2/app/version", headers: ["Cookie: SID=\(id)"])
    #expect(version.text == "v4.6.7")
    let api = await Self.send(service, "GET", "/api/v2/app/webapiVersion", headers: ["Cookie: SID=\(id)"])
    #expect(api.text == "2.9.3")
    let without = await Self.send(service, "GET", "/api/v2/torrents/info")
    #expect(without.status == 403)
    // Changing things needs a POST, as qBittorrent 4.4 and later have it.
    let get = await Self.send(service, "GET", "/api/v2/torrents/pause?hashes=all", headers: ["Cookie: SID=\(id)"])
    #expect(get.status == 405)
    let logout = await Self.send(service, "POST", "/api/v2/auth/logout", headers: ["Cookie: SID=\(id)"])
    #expect(logout.status == 200)
    let after = await Self.send(service, "GET", "/api/v2/app/version", headers: ["Cookie: SID=\(id)"])
    #expect(after.status == 403)
  }

  @Test("Requests from another site are refused, the owner's extension is allowed")
  func crossSite() async throws {
    let (service, _) = await Self.make()
    let (_, sid) = await Self.login(service)
    let id = try #require(sid)
    let evil = await Self.send(service, "POST", "/api/v2/torrents/pause", headers: ["Cookie: SID=\(id)", "Origin: https://evil.example"])
    #expect(evil.status == 401)
    let referer = await Self.send(service, "POST", "/api/v2/torrents/pause", headers: ["Cookie: SID=\(id)", "Referer: https://evil.example/page"])
    #expect(referer.status == 401)
    let own = await Self.send(service, "GET", "/api/v2/app/version", headers: ["Cookie: SID=\(id)", "Origin: http://192.168.1.5:8080"])
    #expect(own.status == 200)
    let extensionOrigin = await Self.send(service, "GET", "/api/v2/app/version", headers: ["Cookie: SID=\(id)", "Origin: chrome-extension://abcdefghijklmnop"])
    #expect(extensionOrigin.status == 200)
    let rebinding = Fixture.head("GET /api/v2/app/version HTTP/1.1\nHost: attacker.example:8080\nCookie: SID=\(id)\n\n")
    guard case .answer(let refused) = await service.open(rebinding, peer: "192.168.1.20") else { Issue.record("DNS rebinding got through"); return }
    #expect(refused.status == 400)
  }

  @Test("torrents/info with filters, categories by name and tags from labels")
  func info() async throws {
    let (service, _) = await Self.make()
    let (_, sid) = await Self.login(service)
    let id = try #require(sid)
    let all = await Self.send(service, "GET", "/api/v2/torrents/info", headers: ["Cookie: SID=\(id)"])
    let torrents = try #require(all.json?.arrayValue)
    #expect(torrents.count == 2)
    let ubuntu = try #require(torrents.first { $0["hash"]?.stringValue == Fixture.v1 })
    #expect(ubuntu["state"] == "downloading")
    #expect(ubuntu["category"] == "tv")
    #expect(ubuntu["tags"] == "linux")
    #expect(ubuntu["amount_left"] == 500)
    #expect(ubuntu["dlspeed"] == 2048)
    let bunny = try #require(torrents.first { $0["name"] == "Big Buck Bunny" })
    #expect(bunny["state"] == "stalledUP" || bunny["state"] == "uploading")
    #expect(bunny["infohash_v2"]?.stringValue == Fixture.v2)
    let seeding = await Self.send(service, "GET", "/api/v2/torrents/info?filter=seeding", headers: ["Cookie: SID=\(id)"])
    #expect(seeding.json?.arrayValue?.count == 1)
    let tv = await Self.send(service, "GET", "/api/v2/torrents/info?category=tv", headers: ["Cookie: SID=\(id)"])
    #expect(tv.json?.arrayValue?.first?["name"] == "Ubuntu 24.04")
    let categories = await Self.send(service, "GET", "/api/v2/torrents/categories", headers: ["Cookie: SID=\(id)"])
    #expect(categories.json?["tv"]?["savePath"]?.stringValue == Fixture.downloads + "/TV")
    #expect(categories.json?["movies"]?["savePath"] == "")
  }

  @Test("sync/maindata: everything first, then only what changed since the rid")
  func mainData() async throws {
    let (service, engine) = await Self.make()
    let (_, sid) = await Self.login(service)
    let id = try #require(sid)
    let first = try #require(await Self.send(service, "GET", "/api/v2/sync/maindata?rid=0", headers: ["Cookie: SID=\(id)"]).json)
    #expect(first["full_update"] == true)
    #expect(first["torrents"]?.objectValue?.count == 2)
    #expect(first["server_state"]?["dht_nodes"] == 120)
    let rid = try #require(first["rid"]?.intValue)
    var update = Fixture.update.objectValue ?? [:]
    var torrents = update["torrents"]?.arrayValue ?? []
    var changed = torrents[0].objectValue ?? [:]
    changed["downloadRate"] = 4096
    torrents = [.object(changed)]
    update["torrents"] = .array(torrents)
    await engine.set("update", .object(update))
    let second = try #require(await Self.send(service, "GET", "/api/v2/sync/maindata?rid=\(rid)", headers: ["Cookie: SID=\(id)"]).json)
    #expect(second["full_update"] == nil)
    #expect(second["torrents"]?[Fixture.v1]?.objectValue?.keys.contains("dlspeed") == true)
    #expect(second["torrents"]?[Fixture.v1]?["name"] == nil)
    #expect(second["torrents_removed"] == [.string(String(Fixture.v2.prefix(40)))])
    // An old rid gets everything again.
    let again = try #require(await Self.send(service, "GET", "/api/v2/sync/maindata?rid=\(rid)", headers: ["Cookie: SID=\(id)"]).json)
    #expect(again["full_update"] == true)
  }

  @Test("torrents/add with a file from Sonarr and a magnet link, into a category it makes")
  func add() async throws {
    let (service, engine) = await Self.make()
    await engine.answer("torrent.inspect", ["token": "t1", "name": "Show S01E01"])
    await engine.answer("torrent.add", ["id": .string(Fixture.v1)])
    await engine.answer("torrent.addMagnet", ["id": .string(Fixture.v2)])
    let (_, sid) = await Self.login(service)
    let id = try #require(sid)
    let body = Multipart.make(
      boundary: "----SonarrBoundary", fields: [("category", "tv"), ("paused", "false"), ("savepath", Fixture.downloads + "/TV"), ("urls", "magnet:?xt=urn:btih:\(Fixture.v2)")],
      files: [(name: "torrents", filename: "show.torrent", data: Data("d4:infod6:lengthi1eee".utf8))])
    let response = await Self.send(
      service, "POST", "/api/v2/torrents/add", headers: ["Cookie: SID=\(id)", "Content-Type: multipart/form-data; boundary=----SonarrBoundary"], body: body)
    #expect(response.text == "Ok.")
    let added = try #require(await engine.last("torrent.add"))
    #expect(added["category"] == "c1")
    #expect(added["paused"] == false)
    #expect(added["save"]?["folder"]?.stringValue == Fixture.downloads + "/TV")
    #expect(await engine.last("torrent.addMagnet")?["uri"]?.stringValue == "magnet:?xt=urn:btih:\(Fixture.v2)")

    let outside = Self.form([("urls", "magnet:?xt=urn:btih:\(Fixture.v1)"), ("savepath", "/root")])
    let refused = await Self.send(service, "POST", "/api/v2/torrents/add", headers: ["Cookie: SID=\(id)", outside.header], body: outside.body)
    #expect(refused.status == 403)
  }

  @Test("Rights: a program that may only add can't pause, and none may change settings beyond speed limits")
  func rights() async throws {
    let (service, engine) = await Self.make(rights: [.add])
    let (_, sid) = await Self.login(service)
    let id = try #require(sid)
    let pause = Self.form([("hashes", Fixture.v1)])
    let paused = await Self.send(service, "POST", "/api/v2/torrents/pause", headers: ["Cookie: SID=\(id)", pause.header], body: pause.body)
    #expect(paused.status == 403)
    #expect(await !engine.methods().contains("torrent.pause"))
    let (controlling, other) = await Self.make()
    let (_, otherSID) = await Self.login(controlling)
    let second = try #require(otherSID)
    let speed = Self.form([("json", #"{"dl_limit":1048576,"up_limit":0}"#)])
    let set = await Self.send(controlling, "POST", "/api/v2/app/setPreferences", headers: ["Cookie: SID=\(second)", speed.header], body: speed.body)
    #expect(set.status == 200)
    #expect(await other.last("settings.set") == ["downloadLimitEnabled": true, "downloadLimit": 1024, "uploadLimitEnabled": false])
    let port = Self.form([("json", #"{"listen_port":6881}"#)])
    let refused = await Self.send(controlling, "POST", "/api/v2/app/setPreferences", headers: ["Cookie: SID=\(second)", port.header], body: port.body)
    #expect(refused.status == 403)
    let delete = Self.form([("hashes", Fixture.v1), ("deleteFiles", "true")])
    let deleting = await Self.send(controlling, "POST", "/api/v2/torrents/delete", headers: ["Cookie: SID=\(second)", delete.header], body: delete.body)
    #expect(deleting.status == 403)
  }

  @Test("Categories, tags, priorities and limits map to the bridge")
  func changes() async throws {
    let (service, engine) = await Self.make()
    await engine.answer("category.add", ["id": "c3", "name": "music"])
    let (_, sid) = await Self.login(service)
    let id = try #require(sid)
    func post(_ path: String, _ fields: [(String, String)]) async -> HTTPResponse {
      let form = Self.form(fields)
      return await Self.send(service, "POST", path, headers: ["Cookie: SID=\(id)", form.header], body: form.body)
    }
    #expect(await post("/api/v2/torrents/createCategory", [("category", "music"), ("savePath", Fixture.downloads + "/Music")]).status == 200)
    #expect(await engine.last("category.save")?["category"]?["place"]?["folder"]?.stringValue == Fixture.downloads + "/Music")
    #expect(await post("/api/v2/torrents/createCategory", [("category", "tv")]).status == 409)
    #expect(await post("/api/v2/torrents/setCategory", [("hashes", Fixture.v1), ("category", "nothing")]).status == 409)
    #expect(await post("/api/v2/torrents/setCategory", [("hashes", Fixture.v1), ("category", "movies")]).status == 200)
    #expect(await engine.last("category.assign") == ["ids": [.string(Fixture.v1)], "category": "c2"])
    #expect(await post("/api/v2/torrents/addTags", [("hashes", Fixture.v1), ("tags", "a, b")]).status == 200)
    #expect(await engine.last("category.relabel") == ["ids": [.string(Fixture.v1)], "adding": ["a", "b"], "removing": []])
    #expect(await post("/api/v2/torrents/filePrio", [("hash", Fixture.v1), ("id", "0|2"), ("priority", "7")]).status == 200)
    #expect(await engine.last("torrent.setFilePriorities") == ["id": .string(Fixture.v1), "priorities": ["0": 7, "2": 7]])
    #expect(await post("/api/v2/torrents/filePrio", [("hash", Fixture.v1), ("id", "0"), ("priority", "3")]).status == 400)
    #expect(await post("/api/v2/torrents/setDownloadLimit", [("hashes", Fixture.v1), ("limit", "65536")]).status == 200)
    #expect(await engine.last("torrent.setLimits") == ["id": .string(Fixture.v1), "download": 65536, "upload": .null])
    #expect(await post("/api/v2/torrents/topPrio", [("hashes", String(Fixture.v2.prefix(40)))]).status == 200)
    #expect(await engine.last("torrent.moveInQueue") == ["ids": [.string(Fixture.v2)], "to": 0])
    #expect(await post("/api/v2/torrents/removeCategories", [("categories", "tv")]).status == 403)
    let missing = await Self.send(service, "GET", "/api/v2/torrents/properties?hash=0000000000000000000000000000000000000000", headers: ["Cookie: SID=\(id)"])
    #expect(missing.status == 404)
  }

  @Test("A length that isn't one number is refused, and a program's rid can't overflow")
  func limits() async throws {
    let (service, engine) = await Self.make()
    let (_, sid) = await Self.login(service)
    let id = try #require(sid)
    let head = Fixture.head("POST /api/v2/torrents/pause HTTP/1.1\nHost: 192.168.1.5:8080\nCookie: SID=\(id)\nContent-Length: 5\nContent-Length: 6\n\n")
    guard case .answer(let refused) = await service.open(head, peer: "192.168.1.20") else { Issue.record("Two lengths got through"); return }
    #expect(refused.status == 400)
    await engine.answer("torrent.details", ["peers": []])
    let peers = await Self.send(service, "GET", "/api/v2/sync/torrentPeers?hash=\(Fixture.v1)&rid=9223372036854775807", headers: ["Cookie: SID=\(id)"])
    #expect(peers.json?["rid"] == .integer(Int64(Int32.max) + 1))
  }

  @Test("States from Swirl's activities")
  func states() {
    func transfer(_ activity: String, complete: Bool = false, forced: Bool = false) -> Transfer {
      Transfer(["activity": .string(activity), "isComplete": .bool(complete), "isForceStarted": .bool(forced)])
    }
    #expect(QBittorrentService.state(transfer("paused", complete: true)) == "pausedUP")
    #expect(QBittorrentService.state(transfer("stopped")) == "pausedDL")
    #expect(QBittorrentService.state(transfer("checking", complete: true)) == "checkingUP")
    #expect(QBittorrentService.state(transfer("fetchingMetadata")) == "metaDL")
    #expect(QBittorrentService.state(transfer("downloading", forced: true)) == "forcedDL")
    #expect(QBittorrentService.state(transfer("queuedForSeeding")) == "queuedUP")
    #expect(QBittorrentService.state(transfer("error")) == "error")
    #expect(QBittorrentService.authority(of: "https://user@nas.local:8080/x?y") == "nas.local:8080")
  }
}

@Suite("Who may use the interfaces")
struct GateTests {
  let gate = Gate(Fixture.interface(.transmission), ownNames: ["nas", "nas.local"], networks: { [Gate.Network(address: [0x20, 0x01, 0x0d, 0xb8] + [UInt8](repeating: 0, count: 11) + [5], prefix: 64)] })

  @Test("The home network and loopback, not the internet or Tailscale unless chosen")
  func home() {
    #expect(gate.decide(peer: "192.168.1.20", headers: ["host": "192.168.1.5:9091"]) == .allowed(client: "192.168.1.20", isEncrypted: false))
    #expect(gate.decide(peer: "::ffff:10.0.0.7", headers: ["host": "nas.local"]) == .allowed(client: "::ffff:10.0.0.7", isEncrypted: false))
    #expect(gate.decide(peer: "fe80::1%eth0", headers: ["host": "[fe80::5]:9091"]) == .allowed(client: "fe80::1%eth0", isEncrypted: false))
    #expect(gate.decide(peer: "2001:db8::77", headers: ["host": "nas"]) == .allowed(client: "2001:db8::77", isEncrypted: false))
    #expect(gate.decide(peer: "2001:db9::77", headers: ["host": "nas"]) == .outside)
    #expect(gate.decide(peer: "203.0.113.9", headers: ["host": "nas"]) == .outside)
    #expect(gate.decide(peer: "100.101.102.103", headers: ["host": "nas"]) == .outside)
    var settings = Fixture.interface(.transmission)
    settings.reach = .homeAndVPN
    #expect(Gate(settings, ownNames: [], networks: { [] }).decide(peer: "100.101.102.103", headers: ["host": "nas.local"]) != .outside)
  }

  @Test("A trusted proxy says whom it's for, and whether it came encrypted")
  func proxies() {
    let https = gate.decide(peer: "127.0.0.1", headers: ["host": "swirl.example.org", "x-forwarded-for": "203.0.113.9", "x-forwarded-proto": "https"])
    #expect(https == .wrongHost)
    var settings = Fixture.interface(.transmission)
    settings.hosts = ["*.example.org"]
    let named = Gate(settings, ownNames: [], networks: { [] })
    #expect(
      named.decide(peer: "127.0.0.1", headers: ["host": "swirl.example.org", "x-forwarded-for": "198.51.100.1, 203.0.113.9", "x-forwarded-proto": "https"])
        == .allowed(client: "203.0.113.9", isEncrypted: true))
    #expect(named.decide(peer: "127.0.0.1", headers: ["host": "swirl.example.org", "x-forwarded-for": "203.0.113.9", "x-forwarded-proto": "http"]) == .outside)
    #expect(named.decide(peer: "127.0.0.1", headers: ["host": "swirl.example.org"]) == .unnamedProxy)
    #expect(
      named.decide(peer: "127.0.0.1", headers: ["host": "swirl.example.org", "forwarded": "for=\"[2001:db8::17]:4711\";proto=https"])
        == .allowed(client: "2001:db8::17", isEncrypted: true))
    // Someone else can't pretend to be the proxy.
    #expect(named.decide(peer: "192.168.1.20", headers: ["host": "swirl.example.org", "x-forwarded-for": "203.0.113.9"]) == .allowed(client: "192.168.1.20", isEncrypted: false))
  }

  @Test("Host names against DNS rebinding")
  func hosts() {
    #expect(gate.allows(host: "192.168.1.5:9091"))
    #expect(gate.allows(host: "[::1]:9091"))
    #expect(gate.allows(host: "localhost:9091"))
    #expect(gate.allows(host: "NAS.local."))
    #expect(!gate.allows(host: "evil.example"))
    #expect(!gate.allows(host: nil))
    #expect(!gate.allows(host: "nas.local:90x"))
  }

  @Test("Waits grow after each failure and are forgotten after a success")
  func waits() {
    var waits = Waits()
    #expect(waits.waiting("a", now: 0) == nil)
    waits.failed("a", now: 0)
    #expect(waits.waiting("a", now: 0.5) != nil)
    #expect(waits.waiting("a", now: 1.5) == nil)
    waits.failed("a", now: 2)
    waits.failed("a", now: 2)
    #expect(waits.waiting("a", now: 5) != nil)
    #expect(waits.waiting("b", now: 5) == nil)
    waits.succeeded("a")
    #expect(waits.waiting("a", now: 5) == nil)
    var rate = RequestRate(perMinute: 60, burst: 2)
    #expect(rate.take("a", now: 0) == true)
    #expect(rate.take("a", now: 0) == true)
    #expect(rate.take("a", now: 0) == false)
    #expect(rate.take("a", now: 1.5) == true)
  }
}

@Suite("Passwords")
struct PasswordTests {
  static func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined() }

  @Test("scrypt and PBKDF2 match RFC 7914's test vectors")
  func vectors() throws {
    let empty = try Password.scrypt(password: [], salt: [], cost: 16, blockSize: 1, parallelism: 1, length: 64)
    #expect(
      Self.hex(empty)
        == "77d6576238657b203b19ca42c18a0497f16b4844e3074ae8dfdffa3fede21442fcd0069ded0948f8326a753a0fc81f17e8d3e0fb2e0d3628cf35e20c38d18906")
    let nacl = try Password.scrypt(password: Array("password".utf8), salt: Array("NaCl".utf8), cost: 1024, blockSize: 8, parallelism: 16, length: 64)
    #expect(
      Self.hex(nacl)
        == "fdbabe1c9d3472007856e7190d01e9fe7c6ad7cbc8237830e77376634b3731622eaf30d92e22a3886ff109279d9830dac727afb94a83ee6d8360cbdfa2cc0640")
    let pbkdf2 = Password.pbkdf2(password: Array("passwd".utf8), salt: Array("salt".utf8), iterations: 1, length: 64)
    #expect(
      Self.hex(pbkdf2)
        == "55ac046e56e3089fec1691c22544b605f94185216dde0465e68b9d57c20dacbc49ca9cccf179b645991664b39d77ef317c71b845b1e30bd509112041d3a19783")
  }

  @Test("A hash reads back from its text, and checks the right password only")
  func hashes() async throws {
    let hash = try Password.hash("a long enough password", logCost: 14)
    let text = hash.description
    #expect(text.hasPrefix("$scrypt$ln=14,r=8,p=1$"))
    #expect(PasswordHash(text) == hash)
    #expect(await Password.check("a long enough password", against: hash) == true)
    #expect(await Password.check("a long enough passworD", against: hash) == false)
    #expect(PasswordHash("$scrypt$ln=20,r=8,p=1$AAAAAAAAAAAAAAAAAAAAAA$" + String(repeating: "A", count: 43)) == nil)
    #expect(PasswordHash("$scrypt$ln=14,r=8,p=2$AAAAAAAAAAAAAAAAAAAAAA$" + String(repeating: "A", count: 43)) == nil)
    #expect(PasswordHash("$pbkdf2$whatever") == nil)
    #expect(PasswordHash(String(repeating: "$", count: 400)) == nil)
    #expect(throws: Password.Failure.self) { try Password.hash("x", logCost: 19) }
  }
}

@Suite("Requests from strangers")
struct QBittorrentLimitTests {
  @Test("Damaged forms, multipart bodies and cookies are read with limits, never trusted")
  func damaged() {
    #expect(Form.decode("a=1&&=x&b=%ZZ&c") == ["a": "1", "b": "", "c": ""])
    #expect(Multipart.parse(Data("--x\r\nno head end".utf8), type: "multipart/form-data; boundary=x") == nil)
    #expect(Multipart.parse(Data("anything".utf8), type: "multipart/form-data") == nil)
    let long = String(repeating: "b", count: 80)
    #expect(Multipart.boundary(of: "multipart/form-data; boundary=\(long)") == nil)
    let body = Multipart.make(boundary: "B", fields: [("a", "1")], files: [(name: "torrents", filename: "x.torrent", data: Data([0, 1, 2]))])
    let parts = Multipart.parse(body, type: "multipart/form-data; boundary=\"B\"")
    #expect(parts?.count == 2)
    #expect(parts?.last?.data == Data([0, 1, 2]))
    let head = Fixture.head("GET / HTTP/1.1\nHost: x\nCookie: SID=abc; other=1; broken\n\n")
    #expect(HTTPRequest(head: head, peer: "1.2.3.4").cookies == ["SID": "abc", "other": "1"])
    #expect(IPAddress.bytes("not an address") == nil)
    #expect(IPAddress.bytes("::ffff:192.168.1.2") == [192, 168, 1, 2])
    // A lone CR ends a line for some readers and not for others.
    #expect(throws: HTTPRequestHead.Problem.self) { try HTTPRequestHead.parse(Array("GET / HTTP/1.1\r\nHost: x\rContent-Length: 5\r\n\r\n".utf8)) }
  }

  @Test("No program names a torrent file by its path on the server, or a speed the engine can't count")
  func engineCalls() async {
    let engine = await Fixture.engine()
    let access = EngineAccess(engine: engine, rights: [.add, .control])
    await #expect(throws: Refusal.self) { try await access.call("torrent.inspect", ["path": "/etc/passwd"]) }
    #expect(await !engine.methods().contains("torrent.inspect"))
    _ = try? await access.call("settings.set", ["uploadLimit": .integer(.max), "alternativeUploadLimit": .double(-3.5)])
    #expect(await engine.last("settings.set") == ["uploadLimit": .integer(EngineAccess.fastestLimit), "alternativeUploadLimit": 0])
  }
}
