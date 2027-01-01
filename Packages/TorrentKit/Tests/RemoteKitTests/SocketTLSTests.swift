#if os(Linux)
import Foundation
import Glibc
import Testing
@testable import RemoteKit

/// TLS 1.3 with OpenSSL on Linux, over loopback, as Swirl Server and a device speak it (Docs/REMOTE.md, "Linux"). Keys are kept
/// in memory there, so these run with every test run, unlike the keychain's on Apple's systems.
@Suite("TLS on Linux", .timeLimit(.minutes(1)))
struct SocketTLSTests {
  /// A server with the identity's key, and a listener on a port the system chooses.
  private func makeServer(_ recorder: Recorder = Recorder(), rules: ((RemoteServer) -> SocketListener.Rules)? = nil) throws -> (RemoteServer, SocketIdentity, SocketListener) {
    let identity = try SocketIdentity(SoftwareKey())
    let configuration = RemoteServer.Configuration(name: "NAS", version: "1.0", extraAddresses: [RemoteAddress("127.0.0.1:7443")!])
    let server = RemoteServer(configuration: configuration, key: identity.key, store: MemoryStore(), handler: recorder.handler)
    let listener = try SocketListener(identity: identity, bindings: [("127.0.0.1", 0)], rules: rules?(server) ?? SocketListener.Rules(server: server))
    return (server, identity, listener)
  }

  private func endpoint(_ listener: SocketListener) -> RemoteEndpoint { .address(RemoteAddress(host: "127.0.0.1", port: listener.ports[0])!) }

  @Test func pairsAndAnswersOverTLS() async throws {
    let (server, identity, listener) = try makeServer()
    defer { listener.stop() }
    let connector = SocketConnector(identity: try SocketIdentity(SoftwareKey()))
    var link = await server.openPairing(rights: .look).link
    link.addresses = [RemoteAddress(host: "127.0.0.1", port: listener.ports[0])!]
    let paired = try await RemotePairing.pair(link, as: Harness.me, using: connector)
    #expect(paired.key == identity.key)
    #expect(paired.device.rights == .look)
    let connection = try await RemoteConnection.open(to: paired, as: Harness.me, using: connector)
    let settings = try await connection.call("settings.get")
    #expect(settings["listenPort"] == 6_881)
    #expect(settings["proxyPassword"] == nil)
    await server.stop()
  }

  @Test func bindsBothSidesToTheSameConnection() async throws {
    let taken = Shared<(any RemoteLink)?>(nil)
    let (server, identity, listener) = try makeServer { server in
      let gate = server.gate
      return SocketListener.Rules(
        admits: { gate.admits($0) }, accepts: { _ in true }, finished: { gate.finished($0, succeeded: $1) }, take: { link in taken.withLock { $0 = link } })
    }
    defer { listener.stop() }
    let client = try SocketIdentity(SoftwareKey())
    let near = try await SocketConnector(identity: client).open(endpoint(listener), pin: identity.key)
    defer { near.close() }
    // The server's side arrives once its handshake is done too.
    var far: (any RemoteLink)?
    for _ in 0..<500 {
      far = taken.withLock { $0 }
      if far != nil { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    let other = try #require(far)
    #expect(near.facts.binding.count == 32)
    #expect(near.facts.binding == other.facts.binding)
    #expect(near.facts.peerKey == identity.key && near.facts.ownKey == client.key)
    #expect(other.facts.peerKey == client.key && other.facts.ownKey == identity.key)
    #expect(other.facts.address?.host == "127.0.0.1")
    // Bytes go both ways, in order, also more than one record holds.
    let large = Data((0..<100_000).map { UInt8(truncatingIfNeeded: $0) })
    near.send(large)
    var received = Data()
    while received.count < large.count { received += try await other.receive(maximum: 64 << 10) }
    #expect(received == large)
    other.send(Data("pong".utf8))
    #expect(try await near.receive(maximum: 16) == Data("pong".utf8))
    // A goodbye ends the other side's reading.
    other.finish(with: Data("bye".utf8))
    #expect(try await near.receive(maximum: 16) == Data("bye".utf8))
    await #expect(throws: (any Error).self) { _ = try await near.receive(maximum: 16) }
    await server.stop()
  }

  @Test func refusesAServerWithAnotherKey() async throws {
    let (server, _, listener) = try makeServer()
    defer { listener.stop() }
    let connector = SocketConnector(identity: try SocketIdentity(SoftwareKey()))
    await #expect(throws: RemoteError.wrongServer) { _ = try await connector.open(endpoint(listener), pin: .random(32)) }
    await server.stop()
  }

  @Test func letsUnknownDevicesNoFurtherThanTheHandshake() async throws {
    let recorder = Recorder()
    let (server, identity, listener) = try makeServer(recorder)
    defer { listener.stop() }
    // Nobody pairs, so the server refuses the device's certificate; TLS 1.3 tells the device once it reads.
    let stranger = SocketConnector(identity: try SocketIdentity(SoftwareKey()))
    if let link = try? await stranger.open(endpoint(listener), pin: identity.key) {
      link.send(Frame.encode(Harness.hello()))
      await #expect(throws: (any Error).self) { _ = try await link.receive(maximum: 1_024) }
    }
    #expect(recorder.all.isEmpty)
    // And its address waits before it may try again.
    try await Task.sleep(for: .milliseconds(200))
    #expect(!server.gate.admits(RemoteAddress("127.0.0.1:1")!))
    await server.stop()
  }

  @Test func refusesWhatIsntTLS() async throws {
    let (server, _, listener) = try makeServer()
    defer { listener.stop() }
    // Plain bytes, as a browser or a scanner would send, end the connection before anything reaches the server.
    let descriptor = try await SocketConnector.connect(RemoteAddress(host: "127.0.0.1", port: listener.ports[0])!, within: 5)
    defer { close(descriptor) }
    let request = Array("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8)
    _ = request.withUnsafeBytes { send(descriptor, $0.baseAddress, $0.count, Int32(MSG_NOSIGNAL)) }
    var buffer = [UInt8](repeating: 0, count: 256)
    var total = 0
    for _ in 0..<200 {
      let count = buffer.withUnsafeMutableBytes { recv(descriptor, $0.baseAddress, $0.count, Int32(MSG_DONTWAIT)) }
      if count == 0 { break }
      if count > 0 { total += count }
      try await Task.sleep(for: .milliseconds(10))
    }
    // At most a TLS alert came back, never an answer.
    #expect(total < 64)
    await server.stop()
  }
}
#endif
