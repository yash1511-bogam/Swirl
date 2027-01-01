import Foundation
import Synchronization
import Testing
@testable import RemoteKit

/// A clock that only moves when a test says so.
final class TestClock: Sendable {
  private let value = Mutex(Date(timeIntervalSince1970: 1_800_000_000))

  var now: Date { value.withLock { $0 } }
  func advance(_ seconds: TimeInterval) { value.withLock { $0 = $0.addingTimeInterval(seconds) } }
}

/// Keeps the paired devices in memory.
final class MemoryStore: RemoteDeviceStore {
  private let devices = Mutex<[RemoteDevice]>([])

  func load() throws -> [RemoteDevice] { devices.withLock { $0 } }
  func save(_ list: [RemoteDevice]) throws { devices.withLock { $0 = list } }
  var saved: [RemoteDevice] { devices.withLock { $0 } }
}

/// Plays the engine: remembers every call, and answers a few of them.
final class Recorder: Sendable {
  private let calls = Mutex<[RemoteCall]>([])

  var all: [RemoteCall] { calls.withLock { $0 } }
  func count(_ method: String) -> Int { all.filter { $0.method == method }.count }

  var handler: RemoteHandler {
    { [self] call in
      calls.withLock { $0.append(call) }
      switch call.method {
      case "settings.get": return ["listenPort": 6_881, "proxyPassword": "hunter2", "feedAddress": "https://anna:secret@feeds.example/rss"]
      case "torrent.addMagnet": return ["id": "0123456789abcdef0123456789abcdef01234567"]
      case "torrent.details": throw RemoteFailure(code: "notFound", message: "Not found", detail: nil)
      default: return .null
      }
    }
  }
}

/// A device's connection to a server in the same process, with what TLS would have proved about it.
struct MemoryConnector: RemoteConnector {
  let server: RemoteServer
  let clientKey: Data
  /// The key the device sees, which is the server's own unless someone is in between.
  var shownKey: Data
  var address = RemoteAddress("192.168.1.20:50000")!

  init(server: RemoteServer, clientKey: Data = .random(32)) {
    self.server = server
    self.clientKey = clientKey
    shownKey = server.key
  }

  func open(_ endpoint: RemoteEndpoint, pin: Data?) async throws -> any RemoteLink {
    if let pin, pin != shownKey { throw RemoteError.wrongServer }
    // As TLS does: the server's verify block lets only paired keys finish, unless someone is pairing.
    guard server.gate.accepts(key: clientKey) else { throw RemoteError.unreachable("handshake") }
    let (client, far) = Harness.link(client: clientKey, sees: shownKey, server: server.key, address: address)
    await server.accept(far)
    return client
  }
}

enum Harness {
  static let me = DeviceDescription(name: "Anna’s iPhone", system: "iOS 26.1", app: "Swirl 1.0")
  static let anywhere = RemoteEndpoint.address(RemoteAddress("192.168.1.5:7443")!)

  static func link(client: Data, sees shown: Data, server: Data, address: RemoteAddress?, binding: Data = .random(32)) -> (MemoryLink, MemoryLink) {
    let pair = MemoryLink.pair(
      client: LinkFacts(peerKey: shown, ownKey: client, binding: binding, address: nil),
      server: LinkFacts(peerKey: client, ownKey: server, binding: binding, address: address))
    return (pair.client, pair.server)
  }

  static func server(
    _ recorder: Recorder = Recorder(), clock: TestClock = TestClock(), store: MemoryStore = MemoryStore(), folders: [String] = [],
    limits: RemoteLimits = RemoteLimits()
  ) -> RemoteServer {
    // An address of its own, so nothing depends on the networks of the machine that runs the tests.
    let configuration = RemoteServer.Configuration(
      name: "Mac mini", version: "1.0", folders: folders, extraAddresses: [RemoteAddress("192.168.1.5:7443")!], limits: limits)
    return RemoteServer(configuration: configuration, key: .random(32), store: store, handler: recorder.handler, now: { clock.now })
  }

  /// Pairs a new device by QR code, with these rights.
  static func pair(_ server: RemoteServer, rights: RemoteRight = .control, connector: MemoryConnector? = nil) async throws -> (PairedServer, MemoryConnector) {
    let connector = connector ?? MemoryConnector(server: server)
    let invitation = await server.openPairing(rights: rights)
    let paired = try await RemotePairing.pair(invitation.link, as: me, using: connector)
    return (paired, connector)
  }

  static func hello(_ versions: [Int] = [1], extra: [String: JSONValue] = [:]) -> JSONValue {
    var members: [String: JSONValue] = ["versions": .array(versions.map { .integer(Int64($0)) }), "device": Harness.me.json]
    members.merge(extra) { _, new in new }
    return Wire.message("hello", members)
  }

  /// A raw connection that the test speaks itself.
  static func raw(_ server: RemoteServer, key: Data = .random(32), address: String = "192.168.1.30:40000") async -> Exchange {
    let (client, far) = link(client: key, sees: server.key, server: server.key, address: RemoteAddress(address))
    await server.accept(far)
    return Exchange(client, limit: 64 << 20)
  }

  /// Every message until the server closes the connection.
  static func rest(_ exchange: inout Exchange) async -> [Wire.Message] {
    var messages: [Wire.Message] = []
    while let message = try? await exchange.receive(within: .seconds(30)) { messages.append(message) }
    return messages
  }

  /// The reason of the goodbye that ends what's left.
  static func bye(_ exchange: inout Exchange) async -> String? {
    await rest(&exchange).last { $0.type == "bye" }?["reason"]?.stringValue
  }
}
