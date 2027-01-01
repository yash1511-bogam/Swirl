import Foundation
import Testing
@testable import RemoteKit

@Suite("Server", .timeLimit(.minutes(1)))
struct ServerTests {
  private func connect(_ server: RemoteServer, rights: RemoteRight) async throws -> RemoteConnection {
    let (paired, connector) = try await Harness.pair(server, rights: rights)
    return try await RemoteConnection.open(to: paired, as: Harness.me, using: connector)
  }

  /// The error of a call, or nil when it worked.
  private func failure(_ connection: RemoteConnection, _ method: String, _ arguments: JSONValue = [:], once: String? = nil) async -> RemoteError? {
    do {
      _ = try await connection.call(method, arguments, once: once)
      return nil
    } catch {
      return error as? RemoteError
    }
  }

  @Test func checksRightsForEveryMethod() async throws {
    let recorder = Recorder()
    let server = Harness.server(recorder)
    let look = try await connect(server, rights: .look)
    let settings = try await look.call("settings.get")
    #expect(settings["listenPort"] == 6_881)
    let pausing = await failure(look, "torrent.pause", ["ids": ["a"]])
    #expect(pausing == .forbidden)
    let methods = await look.methods
    #expect(!methods.contains("torrent.pause"))
    #expect(methods.contains("torrent.details"))

    let add = try await connect(server, rights: .add)
    let added = try await add.call("torrent.addMagnet", ["uri": "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"])
    #expect(added["id"] != nil)
    let removing = await failure(add, "torrent.remove", ["ids": ["a"]])
    #expect(removing == .forbidden)

    let control = try await connect(server, rights: .control)
    _ = try await control.call("torrent.remove", ["ids": ["a"]])
    let deleting = await failure(control, "torrent.remove", ["ids": ["a"], "deleteData": true])
    #expect(deleting == .forbidden)
    // The engine takes numbers and numbers in text as flags too, so those need the same right.
    for flag: JSONValue in ["1", 0.5, 1] {
      let sneaking = await failure(control, "torrent.remove", ["ids": ["a"], "deleteFiles": flag])
      #expect(sneaking == .forbidden, "\(flag)")
    }
    let deletingFile = await failure(control, "media.remove", ["id": "a", "deleteFile": "1"])
    #expect(deletingFile == .forbidden)
    _ = try await control.call("media.remove", ["id": "a", "deleteFile": false])
    let changing = await failure(control, "settings.set", ["listenPort": 1])
    #expect(changing == .forbidden)

    let manage = try await connect(server, rights: .manage)
    _ = try await manage.call("torrent.remove", ["ids": ["a"], "deleteData": true])
    _ = try await manage.call("settings.set", ["listenPort": 1])
    // Methods that only make sense on the device itself, and ones that don't exist, are refused before the engine sees them.
    let samples = await failure(manage, "app.samples")
    #expect(samples == .unknownMethod("app.samples"))
    let sharing = await failure(manage, "media.share", ["path": "/etc/passwd"])
    #expect(sharing == .unknownMethod("media.share"))
    // What the engine throws arrives with its code.
    let missing = await failure(manage, "torrent.details", ["id": "x"])
    #expect(missing == .failed(RemoteFailure(code: "notFound", message: "Not found")))

    #expect(recorder.count("torrent.pause") == 0)
    #expect(recorder.count("torrent.remove") == 2)
    #expect(recorder.count("app.samples") == 0)
    #expect(recorder.all.first { $0.method == "torrent.remove" }?.device.rights == .control)
  }

  @Test func onlyNamesAllowedFolders() async throws {
    let root = URL.temporaryDirectory.appending(path: "RemoteKitTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    let allowed = root.appending(path: "Downloads", directoryHint: .isDirectory), outside = root.appending(path: "Private", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: allowed, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createSymbolicLink(at: allowed.appending(path: "away"), withDestinationURL: outside)
    try FileManager.default.createSymbolicLink(at: allowed.appending(path: "nowhere"), withDestinationURL: outside.appending(path: "later"))

    let rule = FolderRule([allowed.path])
    let real = try #require(rule.roots.first)
    #expect(rule.allows(allowed.appending(path: "Films/new").path) == real + "/Films/new")
    #expect(rule.allows(allowed.path) == real)
    #expect(rule.allows(allowed.path + "/../Private/x") == nil)
    #expect(rule.allows(allowed.path + "/away/x") == nil)
    #expect(rule.allows(allowed.path + "/nowhere/x") == nil)
    #expect(rule.allows(outside.path) == nil)
    #expect(rule.allows("Downloads/x") == nil)
    #expect(rule.allows(allowed.path + "/x\u{0}y") == nil)
    #expect(rule.allows("/" + String(repeating: "a/", count: 3_000)) == nil)
    #expect(FolderRule(["/"]).allows("/anything") != nil)

    let recorder = Recorder()
    let server = Harness.server(recorder, folders: [allowed.path])
    let device = try await connect(server, rights: .manage)
    _ = try await device.call("torrent.move", ["id": "a", "folder": .string(allowed.path + "/Films/../Films")])
    #expect(recorder.all.last?.arguments["folder"] == .string(real + "/Films"))
    let moving = await failure(device, "torrent.move", ["id": "a", "folder": .string(outside.path)])
    #expect(moving == .forbiddenFolder)
    let saving = await failure(device, "torrent.addMagnet", ["uri": "magnet:?", "save": ["folder": "/etc"]])
    #expect(saving == .forbiddenFolder)
    let uploading = await failure(device, "cloud.upload", ["id": "a", "files": [.string(allowed.path + "/ok"), "/etc/passwd"]])
    #expect(uploading == .forbiddenFolder)
    let reading = await failure(device, "torrent.inspect", ["path": .string(allowed.path + "/away/secret.torrent")])
    #expect(reading == .forbiddenFolder)
    #expect(recorder.count("cloud.upload") == 0)
    #expect(recorder.count("torrent.inspect") == 0)
  }

  @Test func neverSendsPasswords() async throws {
    let server = Harness.server()
    let device = try await connect(server, rights: .look)
    let settings = try await device.call("settings.get")
    #expect(settings["proxyPassword"] == nil)
    #expect(settings["feedAddress"] == "https://anna@feeds.example/rss")
    #expect(Redaction.isSecret("secretAccessKey"))
    #expect(Redaction.isSecret("api_key"))
    #expect(!Redaction.isSecret("token"))
  }

  @Test func refusesTheSameCallTwiceOnOneConnection() async throws {
    let recorder = Recorder()
    let server = Harness.server(recorder)
    let (paired, connector) = try await Harness.pair(server)
    let (client, far) = Harness.link(client: connector.clientKey, sees: server.key, server: server.key, address: connector.address)
    await server.accept(far)
    var raw = Exchange(client, limit: 1 << 20)
    raw.send(Harness.hello())
    let welcome = try await raw.receive(within: .seconds(30))
    #expect(welcome["device"]?["id"]?.stringValue == paired.device.id.uuidString)
    let call = Wire.message("call", ["id": 1, "method": "torrent.pause", "arguments": ["ids": ["a"]]])
    raw.send(call)
    let answer = try await raw.receive(within: .seconds(30))
    #expect(answer["id"] == 1)
    // The same message again, as if someone had recorded it.
    raw.send(call)
    let reason = await Harness.bye(&raw)
    #expect(reason == "invalid")
    #expect(recorder.count("torrent.pause") == 1)
  }

  @Test func doesACallThatIsSentAgainOnlyOnce() async throws {
    let recorder = Recorder()
    let server = Harness.server(recorder)
    let (paired, connector) = try await Harness.pair(server)
    let first = try await RemoteConnection.open(to: paired, as: Harness.me, using: connector)
    let key = UUID().uuidString
    _ = try await first.call("torrent.addMagnet", ["uri": "magnet:?"], once: key)
    await first.close()
    // After the connection was lost, the device sends it once more.
    let second = try await RemoteConnection.open(to: paired, as: Harness.me, using: connector)
    let again = try await second.call("torrent.addMagnet", ["uri": "magnet:?"], once: key)
    #expect(again["id"] == "0123456789abcdef0123456789abcdef01234567")
    #expect(recorder.count("torrent.addMagnet") == 1)
    // The same key for another method is a mistake, and nothing is done.
    let mistake = await failure(second, "torrent.pause", ["ids": ["a"]], once: key)
    #expect(mistake == .invalidArgument("once"))
    #expect(recorder.count("torrent.pause") == 0)
  }

  @Test func keepsEachDevicesAnswersApart() async throws {
    let recorder = Recorder()
    var limits = RemoteLimits()
    limits.onceKeys = 4
    let server = Harness.server(recorder, limits: limits)
    let anna = try await connect(server, rights: .add), ben = try await connect(server, rights: .add)
    _ = try await anna.call("torrent.addMagnet", ["uri": "magnet:?"], once: "anna")
    // Another device that sends very many can't push out Anna's, which is still answered from the first time.
    for index in 0..<12 { _ = try await ben.call("torrent.addMagnet", ["uri": "magnet:?"], once: "ben \(index)") }
    _ = try await anna.call("torrent.addMagnet", ["uri": "magnet:?"], once: "anna")
    #expect(recorder.count("torrent.addMagnet") == 13)
  }

  @Test func keepsNoAnswersOfCallsThatOnlyLook() async throws {
    let recorder = Recorder()
    let server = Harness.server(recorder)
    let device = try await connect(server, rights: .look)
    _ = try await device.call("settings.get", once: "same")
    _ = try await device.call("settings.get", once: "same")
    #expect(recorder.count("settings.get") == 2)
  }

  /// A link that TLS didn't prove, such as Swirl Server's web socket, never pairs: one whose device is gone hears so, also while
  /// a code is open, and one whose device is there is greeted as it.
  @Test func neverPairsOverALinkThatOnlySaysItsKey() async throws {
    let server = Harness.server()
    let invitation = await server.openPairing()
    let (client, far) = Harness.link(client: .random(32), sees: server.key, server: server.key, address: RemoteAddress("192.168.1.50:1"))
    await server.accept(SaidKeyLink(far))
    var stranger = Exchange(client, limit: 1 << 20)
    stranger.send(Harness.hello(extra: ["intent": "pair"]))
    let reason = await Harness.bye(&stranger)
    #expect(reason == "removed")
    #expect(await server.pairedDevices.isEmpty)

    let paired = try await RemotePairing.pair(invitation.link, as: Harness.me, using: MemoryConnector(server: server))
    let key = try #require(await server.pairedDevices.first?.key)
    let (known, farther) = Harness.link(client: key, sees: server.key, server: server.key, address: RemoteAddress("192.168.1.51:1"))
    await server.accept(SaidKeyLink(farther))
    var device = Exchange(known, limit: 1 << 20)
    device.send(Harness.hello())
    let welcome = try await device.receive(within: .seconds(30))
    #expect(welcome["device"]?["id"]?.stringValue == paired.device.id.uuidString)
  }

  @Test func endsARemovedDeviceAtOnce() async throws {
    let server = Harness.server()
    let (paired, connector) = try await Harness.pair(server)
    let one = try await RemoteConnection.open(to: paired, as: Harness.me, using: connector)
    let two = try await RemoteConnection.open(to: paired, as: Harness.me, using: connector)
    let connected = await server.connectedDevices
    #expect(connected == [paired.device.id])
    await server.remove(paired.device.id)
    for connection in [one, two] {
      var ending: RemoteError?
      for await event in connection.events {
        if case .ended(let error) = event { ending = error }
      }
      #expect(ending == .removed)
    }
    #expect(await server.connectedDevices.isEmpty)
    await #expect(throws: (any Error).self) { try await RemoteConnection.open(to: paired, as: Harness.me, using: connector) }
    // While someone pairs, it gets through TLS, and hears that it's no longer known. A refused try makes its address wait,
    // so this one comes from another.
    _ = await server.openPairing()
    var elsewhere = connector
    elsewhere.address = RemoteAddress("192.168.1.22:1")!
    await #expect(throws: RemoteError.removed) { try await RemoteConnection.open(to: paired, as: Harness.me, using: elsewhere) }
  }

  @Test func managesDevicesFromAfar() async throws {
    let server = Harness.server()
    let manager = try await connect(server, rights: .manage)
    let (other, otherConnector) = try await Harness.pair(server, rights: .look)
    let watcher = try await RemoteConnection.open(to: other, as: Harness.me, using: otherConnector)
    let list = try await manager.call("remote.devices")
    #expect(list.arrayValue?.count == 2)
    #expect(list.arrayValue?.contains { $0["isThis"] == true && $0["rights"] == "manage" } == true)
    _ = try await manager.call("remote.setRights", ["id": .string(other.device.id.uuidString), "rights": "control"])
    var changed: (RemoteDeviceSummary, Set<String>)?
    for await event in watcher.events {
      if case .device(let device, let methods) = event {
        changed = (device, methods)
        break
      }
    }
    #expect(changed?.0.rights == .control)
    #expect(changed?.1.contains("torrent.pause") == true)
    let nobody = await failure(manager, "remote.setRights", ["id": "nobody", "rights": "manage"])
    #expect(nobody == .invalidArgument("rights"))
    _ = try await watcher.call("remote.leave")
    #expect(await server.pairedDevices.count == 1)
  }

  @Test func sendsStatesAndThenWhatChanged() async throws {
    let server = Harness.server()
    let device = try await connect(server, rights: .look)
    let first: JSONValue = ["torrents": [["id": "a", "progress": 0.5], ["id": "b", "progress": 0.1]], "statistics": ["downloadRate": 10]]
    await server.publish("update", first)
    await device.watch(["update", "completed"])
    var updates = device.events.makeAsyncIterator()
    guard case .state("update", let value)? = await updates.next() else {
      Issue.record("No state came")
      return
    }
    #expect(value == first)
    let second: JSONValue = ["torrents": [["id": "a", "progress": 0.75], ["id": "b", "progress": 0.1]], "statistics": ["downloadRate": 10]]
    await server.publish("update", second)
    guard case .state("update", let changed)? = await updates.next() else {
      Issue.record("No change came")
      return
    }
    #expect(changed == second)
    await server.announce("completed", ["id": "a", "name": "Film"])
    guard case .event("completed", let event)? = await updates.next() else {
      Issue.record("No event came")
      return
    }
    #expect(event["name"] == "Film")
  }

  /// A change that doesn't follow the device's state means that something was missed, and the whole state is asked for again.
  @Test func asksForTheWholeStateAfterAGap() async throws {
    let (client, server) = Harness.link(client: .random(32), sees: .random(32), server: .random(32), address: nil)
    var far = Exchange(server, limit: 1 << 20)
    async let opened = RemoteConnection.greet(client, as: Harness.me, timeout: .seconds(30))
    let hello = try await far.receive(within: .seconds(30))
    #expect(hello.type == "hello")
    far.send(
      Wire.message(
        "welcome",
        ["version": 1, "server": ["id": "x", "name": "Server"], "device": ["id": .string(UUID().uuidString), "name": "Me", "rights": "look"]]))
    let connection = try await opened
    far.send(Wire.message("state", ["topic": "media", "seq": 1, "value": ["items": ["@items": [:], "@order": []]]]))
    far.send(Wire.message("change", ["topic": "media", "seq": 9, "base": 7, "patch": ["x": 1]]))
    let resync = try await far.receive(within: .seconds(30))
    #expect(resync.type == "resync")
    #expect(resync["topics"] == JSONValue.array(["media"]))
    await connection.close()
  }

  @Test func makesAddressesWaitLongerAfterEachFailure() {
    let clock = TestClock()
    let gate = RemoteGate(reach: .homeNetwork, limits: RemoteLimits(), now: { clock.now })
    let address = RemoteAddress("192.168.1.9:1000")!
    #expect(gate.admits(address))
    gate.finished(address, succeeded: false)
    #expect(!gate.admits(address))
    clock.advance(1.5)
    #expect(gate.admits(address))
    gate.finished(address, succeeded: false)
    clock.advance(1.5)
    // The second failure waits two seconds.
    #expect(!gate.admits(address))
    clock.advance(1)
    #expect(gate.admits(address))
    gate.finished(address, succeeded: true)
    // Addresses outside the home network don't get as far as a handshake, and unknown keys don't finish one.
    #expect(!gate.admits(RemoteAddress("8.8.8.8:1")!))
    #expect(!gate.accepts(key: .random(32)))
  }

  @Test func limitsHandshakesFromOneAddress() {
    let gate = RemoteGate(reach: .homeNetwork, limits: RemoteLimits(), now: { Date() })
    let address = RemoteAddress("192.168.1.9:1000")!
    #expect(gate.admits(address))
    #expect(gate.admits(address))
    #expect(!gate.admits(address))
    gate.finished(address, succeeded: true)
    #expect(gate.admits(address))
  }

  /// A website that someone has open can't send commands to the server's web page.
  @Test func guardsTheWebPage() {
    let hosts: Set<String> = ["192.168.1.5:7443", "mac-mini.local:7443"]
    #expect(WebGuard.allows(method: "GET", host: "192.168.1.5:7443", origin: nil, fetchSite: "none", hosts: hosts))
    #expect(WebGuard.allows(method: "POST", host: "Mac-Mini.local:7443", origin: "https://mac-mini.local:7443", fetchSite: "same-origin", hosts: hosts))
    // Another name for the same address, as DNS rebinding gives it.
    #expect(!WebGuard.allows(method: "GET", host: "evil.example:7443", origin: nil, fetchSite: nil, hosts: hosts))
    #expect(!WebGuard.allows(method: "GET", host: nil, origin: nil, fetchSite: nil, hosts: hosts))
    // From another website's page.
    #expect(!WebGuard.allows(method: "POST", host: "192.168.1.5:7443", origin: "https://evil.example", fetchSite: "cross-site", hosts: hosts))
    #expect(!WebGuard.allows(method: "POST", host: "192.168.1.5:7443", origin: nil, fetchSite: nil, hosts: hosts))
    #expect(!WebGuard.allows(method: "GET", host: "192.168.1.5:7443", origin: nil, fetchSite: "cross-site", hosts: hosts))
    #expect(!WebGuard.allows(method: "OPTIONS", host: "192.168.1.5:7443", origin: "https://evil.example", fetchSite: "cross-site", hosts: hosts))
    #expect(WebGuard.headers["Access-Control-Allow-Origin"] == nil)
  }
}

/// A link that only says its key, as Swirl Server's web socket does, over one in memory.
private final class SaidKeyLink: RemoteLink {
  private let inner: MemoryLink

  init(_ inner: MemoryLink) { self.inner = inner }

  var facts: LinkFacts { inner.facts }
  var pendingBytes: Int { inner.pendingBytes }
  func send(_ bytes: Data) { inner.send(bytes) }
  func receive(maximum: Int) async throws -> Data { try await inner.receive(maximum: maximum) }
  func close() { inner.close() }
}
