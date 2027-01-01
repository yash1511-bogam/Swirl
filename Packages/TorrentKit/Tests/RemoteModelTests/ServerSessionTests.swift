import Foundation
import Synchronization
import Testing
import TorrentCore
import TorrentEngine
@testable import RemoteKit
@testable import RemoteModel

/// Plays a server's engine: counts every call, answers some, and can hold an answer back or lose the connection meanwhile.
final class FakeEngine: Sendable {
  private struct State {
    var calls: [String] = []
    var held: [CheckedContinuation<Void, Never>] = []
    var holds = false
    var refuses: Set<String> = []
  }

  private let state = Mutex(State())
  /// Runs while a call is being answered, with its method, such as to cut the connection before the answer gets back.
  let during = Mutex<(@Sendable (String) -> Void)?>(nil)

  func count(_ method: String) -> Int { state.withLock { $0.calls.filter { $0 == method }.count } }
  func hold(_ on: Bool) { state.withLock { $0.holds = on } }
  func refuse(_ method: String) { state.withLock { _ = $0.refuses.insert(method) } }

  func release() {
    let waiting = state.withLock { state in
      defer { state.held = [] }
      state.holds = false
      return state.held
    }
    for continuation in waiting { continuation.resume() }
  }

  var handler: RemoteHandler {
    { [self] call in
      let (holds, refuses) = state.withLock { state in
        state.calls.append(call.method)
        return (state.holds, state.refuses.contains(call.method))
      }
      if holds {
        await withCheckedContinuation { continuation in
          // Released meanwhile: then it goes on at once.
          let goesOn = state.withLock { state in
            if state.holds { state.held.append(continuation) }
            return !state.holds
          }
          if goesOn { continuation.resume() }
        }
      }
      during.withLock { $0 }?(call.method)
      if refuses { throw RemoteFailure(code: "notFound", message: "This transfer isn’t there any more.") }
      switch call.method {
      case "torrent.inspect": return ["token": "T1", "name": "Ubuntu"]
      case "torrent.add", "torrent.addMagnet": return ["id": .string(Shapes.other)]
      case "settings.get": return ["downloadFolderPath": "/srv/downloads"]
      default: return .null
      }
    }
  }
}

/// Links in this process to a server in this process, as TLS would make them, and the last one, to cut.
final class MemoryConnector: RemoteConnector {
  let server: RemoteServer
  let key = Data.random(32)
  private let last = Mutex<MemoryLink?>(nil)
  private let fails = Mutex(false)

  init(server: RemoteServer) { self.server = server }

  func open(_ endpoint: RemoteEndpoint, pin: Data?) async throws -> any RemoteLink {
    if fails.withLock({ $0 }) { throw RemoteError.unreachable("nobody there") }
    if let pin, pin != server.key { throw RemoteError.wrongServer }
    guard server.gate.accepts(key: key) else { throw RemoteError.unreachable("handshake") }
    let binding = Data.random(32)
    let pair = MemoryLink.pair(
      client: LinkFacts(peerKey: server.key, ownKey: key, binding: binding, address: nil),
      server: LinkFacts(peerKey: key, ownKey: server.key, binding: binding, address: RemoteAddress("192.168.1.20:50000")))
    await server.accept(pair.server)
    last.withLock { $0 = pair.client }
    return pair.client
  }

  func cut() { last.withLock { $0 }?.close() }
  func failFromNowOn() { fails.withLock { $0 = true } }
}

@Suite("A paired server's engine from this device", .timeLimit(.minutes(1)))
struct ServerSessionTests {
  static let me = DeviceDescription(name: "Anna’s iPhone", system: "iOS 26.1", app: "Swirl 1.0")
  let id = TorrentID(rawValue: Shapes.id)

  func server(_ engine: FakeEngine) -> RemoteServer {
    let configuration = RemoteServer.Configuration(name: "Mac mini", version: "1.0", extraAddresses: [RemoteAddress("192.168.1.5:7443")!])
    return RemoteServer(configuration: configuration, key: .random(32), store: nil, handler: engine.handler)
  }

  func paired(_ server: RemoteServer, rights: RemoteRight = .control) async throws -> (PairedServer, MemoryConnector) {
    let connector = MemoryConnector(server: server)
    let invitation = await server.openPairing(rights: rights)
    return (try await RemotePairing.pair(invitation.link, as: Self.me, using: connector), connector)
  }

  func publish(_ server: RemoteServer, activity: String = "downloading") async throws {
    await server.publish("update", try Shapes.parse(Shapes.update([Shapes.torrent(activity: activity)])))
  }

  /// The next view that the condition holds for.
  func view(_ views: inout AsyncStream<ServerSession.View>.Iterator, _ condition: (ServerSession.View) -> Bool) async -> ServerSession.View? {
    while let view = await views.next() {
      if condition(view) { return view }
    }
    return nil
  }

  func activity(_ view: ServerSession.View) -> TorrentActivity? { view.transfers?.torrents.first?.activity }

  @Test func showsAChangeAtOnceAndKeepsItOnceTheServerDidIt() async throws {
    let engine = FakeEngine(), server = server(engine)
    try await publish(server)
    let (paired, connector) = try await paired(server)
    let session = ServerSession(server: paired, as: Self.me, using: connector)
    var views = session.views.makeAsyncIterator()
    await session.start()
    let first = await view(&views) { $0.isCurrent && $0.transfers != nil }
    #expect(first.flatMap(activity) == .downloading)

    engine.hold(true)
    let id = id
    let call = Task { try await session.call("torrent.pause", ["ids": [.string(id.rawValue)]], change: .pause, on: [id]) }
    // Before the server answers, the transfer looks paused already.
    let shown = await view(&views) { activity($0) == .paused }
    #expect(shown?.pending == 1)
    engine.release()
    _ = try await call.value
    #expect(engine.count("torrent.pause") == 1)
    // The server's state shows it now, and nothing is left on top.
    try await publish(server, activity: "paused")
    let settled = await view(&views) { $0.pending == 0 && activity($0) == .paused }
    #expect(settled != nil)
    await session.stop()
  }

  @Test func takesAChangeBackWhenTheServerRefuses() async throws {
    let engine = FakeEngine(), server = server(engine)
    engine.refuse("torrent.stop")
    try await publish(server)
    let (paired, connector) = try await paired(server)
    let session = ServerSession(server: paired, as: Self.me, using: connector)
    var views = session.views.makeAsyncIterator()
    await session.start()
    _ = await view(&views) { $0.isCurrent && $0.transfers != nil }
    await #expect(throws: RemoteError.failed(RemoteFailure(code: "notFound", message: "This transfer isn’t there any more."))) {
      try await session.call("torrent.stop", ["ids": [.string(Shapes.id)]], change: .stop, on: [id])
    }
    let back = await view(&views) { $0.pending == 0 }
    #expect(back.flatMap(activity) == .downloading)
    await session.stop()
  }

  @Test func aCallCutOffBeforeItsAnswerIsntDoneTwice() async throws {
    let engine = FakeEngine(), server = server(engine)
    try await publish(server)
    let (paired, connector) = try await paired(server)
    let session = ServerSession(server: paired, as: Self.me, using: connector)
    var views = session.views.makeAsyncIterator()
    await session.start()
    _ = await view(&views) { $0.isCurrent && $0.transfers != nil }
    // The server does it, and the connection is gone before the answer arrives. The call that comes again is answered from the
    // first time, so its handler only ever runs once.
    engine.during.withLock { $0 = { method in if method == "torrent.recheck" { connector.cut() } } }
    _ = try await session.call("torrent.recheck", ["ids": [.string(Shapes.id)]], change: .recheck, on: [id])
    // Sent once more on the next connection with the same key, and answered from the first time.
    #expect(engine.count("torrent.recheck") == 1)
    let added = try await session.add(magnet: "magnet:?xt=urn:btih:\(Shapes.other)", options: RemoteAddOptions())
    #expect(added == TorrentID(rawValue: Shapes.other))
    #expect(engine.count("torrent.addMagnet") == 1)
    await session.stop()
  }

  @Test func whatTheRightsDontAllowIsntSent() async throws {
    let engine = FakeEngine(), server = server(engine)
    let (paired, connector) = try await paired(server, rights: .look)
    let session = ServerSession(server: paired, as: Self.me, using: connector)
    await session.start()
    await #expect(throws: RemoteError.forbidden) { try await session.call("torrent.pause", ["ids": [.string(Shapes.id)]], change: .pause, on: [id]) }
    await #expect(throws: RemoteError.forbidden) { try await session.call("torrent.remove", ["ids": [.string(Shapes.id)], "deleteData": true]) }
    // Never a method from afar: it describes the device itself.
    await #expect(throws: RemoteError.unknownMethod("app.network")) { try await session.call("app.network") }
    #expect(engine.count("torrent.pause") == 0 && engine.count("torrent.remove") == 0)
    await session.stop()
  }

  @Test func addsATorrentFileThroughTheServersLook() async throws {
    let engine = FakeEngine(), server = server(engine)
    let (paired, connector) = try await paired(server, rights: .add)
    let session = ServerSession(server: paired, as: Self.me, using: connector)
    await session.start()
    let added = try await session.add(torrentFile: Data("d4:infod4:name3:abcee".utf8), options: RemoteAddOptions())
    #expect(added == TorrentID(rawValue: Shapes.other))
    #expect(engine.count("torrent.inspect") == 1 && engine.count("torrent.add") == 1)
    // A folder that the server doesn't allow devices to name: it refuses before its engine sees the call.
    var options = RemoteAddOptions()
    options.place = .folder("/srv/films")
    await #expect(throws: RemoteError.forbiddenFolder) { try await session.add(torrentFile: Data("d4:infod4:name3:abcee".utf8), options: options) }
    #expect(engine.count("torrent.inspect") == 2 && engine.count("torrent.add") == 1)
    // Too large to travel as one message: refused here, before anything is sent.
    await #expect(throws: RemoteError.tooLarge) {
      try await session.add(torrentFile: Data(count: RemoteAddOptions.maximumTorrentFile + 1), options: RemoteAddOptions())
    }
    #expect(engine.count("torrent.inspect") == 2)
    await session.stop()
  }

  @Test func showsTheLastKnownStateAtOnceMarkedWithItsAge() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "RemoteModelTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: folder) }
    let cache = StateCache(url: folder.appending(path: "server.json"))
    let saved = Date(timeIntervalSince1970: 1_800_000_000)
    try cache.save(StateCache.Contents(saved: saved, states: ["update": try Shapes.parse(Shapes.update([Shapes.torrent()])), "nonsense": 1]))
    #expect(cache.load()?.states.keys.sorted() == ["update"])

    let engine = FakeEngine(), server = server(engine)
    let (paired, connector) = try await paired(server)
    // The server can't be reached now.
    connector.failFromNowOn()
    let session = ServerSession(server: paired, as: Self.me, using: connector, cache: cache)
    var views = session.views.makeAsyncIterator()
    await session.start()
    let old = await view(&views) { $0.transfers != nil }
    #expect(old?.isCurrent == false && old?.asOf == saved)
    #expect(old?.transfers?.torrents.first?.id == id)
    await session.stop()
  }

  @Test func aCacheThatIsntOneIsNoCache() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "RemoteModelTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let cache = StateCache(url: folder.appending(path: "server.json"))
    for broken in ["", "{", "[]", "{\"version\":2,\"saved\":1,\"states\":{}}", "{\"version\":1,\"saved\":\"now\",\"states\":{}}", "{\"version\":1,\"saved\":1}"] {
      try Data(broken.utf8).write(to: cache.url)
      #expect(cache.load() == nil, "\(broken)")
    }
    // A newer version's is left as it is: nothing is saved over it.
    try Data("{\"saved\":1,\"states\":{},\"version\":2}".utf8).write(to: cache.url)
    guard case .newer = cache.find() else {
      Issue.record("A newer version's cache is taken for none")
      return
    }
  }
}
