#if canImport(Security)
import Foundation
import NetworkRoute
import Testing
@testable import RemoteKit

/// TLS 1.3 over loopback with keys in the keychain. A test process may not be allowed to use the keychain, and the first use
/// can ask for a password, so these only run with SWIRL_REMOTE_TLS=1 (Docs/BUILDING.md).
@Suite("TLS", .serialized, .timeLimit(.minutes(1)), .enabled(if: ProcessInfo.processInfo.environment["SWIRL_REMOTE_TLS"] != nil))
struct TLSTests {
  @Test func pairsAndCallsOverTLS() async throws {
    let serverLabel = "app.bitrig.swirl.remote.test-server", clientLabel = "app.bitrig.swirl.remote.test-client"
    defer {
      RemoteIdentity.remove(label: serverLabel)
      RemoteIdentity.remove(label: clientLabel)
    }
    let serverIdentity = try RemoteIdentity.load(label: serverLabel), clientIdentity = try RemoteIdentity.load(label: clientLabel)
    #expect(try RemoteIdentity.load(label: serverLabel).key == serverIdentity.key)
    let recorder = Recorder()
    let server = RemoteServer(configuration: .init(name: "Test", version: "1.0", port: 0), key: serverIdentity.key, store: nil, handler: recorder.handler)
    let listener = RemoteListener(server: server, identity: serverIdentity, port: 0, service: nil)
    let port = try await listener.start()
    defer { listener.stop() }
    let connector = TLSConnector(identity: clientIdentity)
    let address = try #require(RemoteAddress(host: "127.0.0.1", port: port))

    let invitation = await server.openPairing(rights: .look)
    let link = PairingLink(server: serverIdentity.key, secret: invitation.link.secret, addresses: [address], service: nil, name: "Test", expires: invitation.expires)
    let paired = try await RemotePairing.pair(link, as: Harness.me, using: connector)
    #expect(paired.key == serverIdentity.key)

    let connection = try await RemoteConnection.open(to: paired, as: Harness.me, using: connector)
    let settings = try await connection.call("settings.get")
    #expect(settings["listenPort"] == 6_881)
    await connection.close()

    // A server with another key isn't the paired one.
    let impostor = PairedServer(
      key: .random(32), name: paired.name, version: paired.version, endpoints: [.address(address)], device: paired.device, paired: paired.paired,
      lastConnected: nil)
    await #expect(throws: RemoteError.wrongServer) { try await RemoteConnection.open(to: impostor, as: Harness.me, using: connector) }

    // Pairing by code takes any key at first, and CPace then proves it.
    let second = await server.openPairing()
    let other = try RemoteIdentity.load(label: clientLabel + ".2")
    defer { RemoteIdentity.remove(label: clientLabel + ".2") }
    let byCode = try await RemotePairing.pair(code: second.code, at: .address(address), as: Harness.me, using: TLSConnector(identity: other))
    #expect(byCode.key == serverIdentity.key)
    await server.stop()
  }

  /// With a VPN required that isn't there, nothing of remote control goes, and what was open ends as the way changes.
  @Test func endsWhenTheWayGoesAway() async throws {
    let serverLabel = "app.bitrig.swirl.remote.test-server", clientLabel = "app.bitrig.swirl.remote.test-client"
    defer {
      RemoteIdentity.remove(label: serverLabel)
      RemoteIdentity.remove(label: clientLabel)
    }
    let serverIdentity = try RemoteIdentity.load(label: serverLabel), clientIdentity = try RemoteIdentity.load(label: clientLabel)
    let router = NetworkRouter(watchesNetworks: false)
    let relay = LocalRelay(router: router)
    let server = RemoteServer(configuration: .init(name: "Test", version: "1.0", port: 0), key: serverIdentity.key, store: nil, handler: Recorder().handler)
    let listener = RemoteListener(server: server, identity: serverIdentity, port: 0, service: nil, router: router)
    let port = try await listener.start()
    defer { listener.stop() }
    let connector = TLSConnector(identity: clientIdentity, router: router, relay: relay, waitTime: .zero)
    let address = try #require(RemoteAddress(host: "127.0.0.1", port: port))
    let invitation = await server.openPairing(rights: .look)
    let link = PairingLink(server: serverIdentity.key, secret: invitation.link.secret, addresses: [address], service: nil, name: "Test", expires: invitation.expires)
    let paired = try await RemotePairing.pair(link, as: Harness.me, using: connector)
    let connection = try await RemoteConnection.open(to: paired, as: Harness.me, using: connector)
    #expect(listener.isCurrent)

    router.configure(RouteRules(everything: .vpn))
    var ended = false
    for await event in connection.events {
      if case .ended = event {
        ended = true
        break
      }
    }
    #expect(ended)
    #expect(!listener.isCurrent)
    // Neither listening nor connecting starts again while the VPN isn't there.
    await #expect(throws: RouteError.notReady(.lookingForNetworks)) {
      try await RemoteListener(server: server, identity: serverIdentity, port: 0, service: nil, router: router).start()
    }
    let elsewhere = PairedServer(
      key: paired.key, name: paired.name, version: paired.version, endpoints: [.address(try #require(RemoteAddress(host: "192.0.2.10", port: port)))],
      device: paired.device, paired: paired.paired, lastConnected: nil)
    await #expect(throws: RemoteError.unreachable(RouteWait.lookingForNetworks.description)) {
      try await RemoteConnection.open(to: elsewhere, as: Harness.me, using: connector)
    }
    await server.stop()
  }
}
#endif
