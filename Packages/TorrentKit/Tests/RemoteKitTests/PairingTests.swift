import Foundation
import Testing
@testable import RemoteKit

@Suite("Pairing", .timeLimit(.minutes(1)))
struct PairingTests {
  @Test func writesAndReadsTheQRCode() throws {
    let link = PairingLink(
      server: .random(32), secret: .random(16), addresses: [RemoteAddress("192.168.1.5:7443")!, RemoteAddress("[fd00::5]:7443")!],
      service: "Mac mini", name: "Anna & Ben’s Mac=1", expires: Date(timeIntervalSince1970: 1_800_000_300))
    #expect(link.text.hasPrefix("swirl://pair?v=1&"))
    #expect(PairingLink(link.text) == link)
  }

  @Test(arguments: [
    "", "https://pair?v=1", "swirl://open?v=1", "swirl://pair?v=2&k=AAAA&s=AAAA&a=1.2.3.4:5&e=1",
    "swirl://pair?v=1&k=AAAA&s=AAAAAAAAAAAAAAAAAAAAAA&a=1.2.3.4:5&e=1", "swirl://pair?v=1&k=\(String(repeating: "A", count: 43))&s=AA&a=1.2.3.4:5&e=1",
    "swirl://pair?v=1&k=\(String(repeating: "A", count: 43))&s=\(String(repeating: "A", count: 22))&e=1",
    "swirl://pair?v=1&k=\(String(repeating: "A", count: 43))&s=\(String(repeating: "A", count: 22))&a=1.2.3.4:5",
    "swirl://pair?v=1&k=\(String(repeating: "+", count: 43))&s=\(String(repeating: "A", count: 22))&a=1.2.3.4:5&e=1",
    "swirl://pair?v=1&k=\(String(repeating: "A", count: 43))&s=\(String(repeating: "A", count: 22))&a=not%20an%20address&e=1",
    // A Bonjour name that's nothing but a space, and no address.
    "swirl://pair?v=1&k=\(String(repeating: "A", count: 43))&s=\(String(repeating: "A", count: 22))&b=%20&e=1",
    "swirl://pair?v=1&" + String(repeating: "a=1.2.3.4:5&", count: 200),
  ])
  func refusesWhatIsNoPairingCode(text: String) {
    #expect(PairingLink(text) == nil)
  }

  @Test func readsTypedCodes() {
    #expect(PairingInvitation.normalize("1234 5678") == "12345678")
    #expect(PairingInvitation.normalize(" 1234-5678 ") == "12345678")
    #expect(PairingInvitation.normalize("१२३४५६७८") == "12345678")
    #expect(PairingInvitation.normalize("1234567") == nil)
    #expect(PairingInvitation.normalize("123456789") == nil)
    #expect(PairingInvitation.normalize("1234567a") == nil)
    #expect(PairingInvitation.makeCode().count == 8)
  }

  @Test func pairsByQRCode() async throws {
    let store = MemoryStore()
    let server = Harness.server(store: store)
    let (paired, connector) = try await Harness.pair(server, rights: .add)
    #expect(paired.key == server.key)
    #expect(paired.name == "Mac mini")
    #expect(paired.device.rights == .add)
    #expect(paired.endpoints.contains(.address(RemoteAddress("192.168.1.5:7443")!)))
    let devices = await server.pairedDevices
    #expect(devices.map(\.key) == [connector.clientKey])
    #expect(devices.first?.name == "Anna’s iPhone")
    await server.stop()
    #expect(store.saved.map(\.key) == [connector.clientKey])
    // A connection afterwards is welcomed as this device.
    let again = Harness.server(store: store)
    let reconnector = MemoryConnector(server: again, clientKey: connector.clientKey)
    let known = PairedServer(
      key: again.key, name: paired.name, version: paired.version, endpoints: paired.endpoints, device: paired.device, paired: paired.paired, lastConnected: nil)
    let connection = try await RemoteConnection.open(to: known, as: Harness.me, using: reconnector)
    #expect(await connection.device.id == paired.device.id)
    await connection.close()
  }

  @Test func refusesAWrongSecret() async throws {
    let server = Harness.server()
    let invitation = await server.openPairing()
    var wrong = invitation.link
    wrong.secret = .random(16)
    await #expect(throws: RemoteError.pairingRefused) {
      try await RemotePairing.pair(wrong, as: Harness.me, using: MemoryConnector(server: server))
    }
    // The address has to wait before it tries again.
    #expect(!server.gate.admits(RemoteAddress("192.168.1.20:1")!))
    #expect(await server.pairedDevices.isEmpty)
  }

  @Test func refusesAnExpiredCode() async throws {
    let clock = TestClock()
    let server = Harness.server(clock: clock)
    let invitation = await server.openPairing()
    clock.advance(PairingInvitation.lifetime + 1)
    await #expect(throws: RemoteError.expired) {
      try await RemotePairing.pair(invitation.link, as: Harness.me, using: MemoryConnector(server: server))
    }
    // From another address, since a refused try makes its address wait.
    var other = MemoryConnector(server: server)
    other.address = RemoteAddress("192.168.1.21:1")!
    await #expect(throws: RemoteError.expired) {
      try await RemotePairing.pair(code: invitation.code, at: Harness.anywhere, as: Harness.me, using: other)
    }
  }

  @Test func usesACodeOnlyOnce() async throws {
    let server = Harness.server()
    let invitation = await server.openPairing()
    _ = try await RemotePairing.pair(invitation.link, as: Harness.me, using: MemoryConnector(server: server))
    // Another device with the same QR code.
    await #expect(throws: RemoteError.used) {
      try await RemotePairing.pair(invitation.link, as: Harness.me, using: MemoryConnector(server: server))
    }
    await #expect(throws: (any Error).self) {
      try await RemotePairing.pair(code: invitation.code, at: Harness.anywhere, as: Harness.me, using: MemoryConnector(server: server))
    }
    #expect(await server.pairedDevices.count == 1)
  }

  @Test func pairsByTypedCode() async throws {
    let server = Harness.server()
    let invitation = await server.openPairing(rights: .manage)
    let connector = MemoryConnector(server: server)
    let paired = try await RemotePairing.pair(code: invitation.shownCode, at: Harness.anywhere, as: Harness.me, using: connector)
    #expect(paired.key == server.key)
    #expect(paired.device.rights == .manage)
    #expect(await server.pairedDevices.map(\.key) == [connector.clientKey])
  }

  @Test func refusesWrongCodesAndThenTheCode() async throws {
    let server = Harness.server()
    let invitation = await server.openPairing()
    let wrong = invitation.code == "00000000" ? "11111111" : "00000000"
    for attempt in 0..<3 {
      // From other addresses, so that no address waits.
      var connector = MemoryConnector(server: server)
      connector.address = RemoteAddress("192.168.1.\(100 + attempt):1")!
      await #expect(throws: RemoteError.wrongCode) {
        try await RemotePairing.pair(code: wrong, at: Harness.anywhere, as: Harness.me, using: connector)
      }
    }
    // After three wrong ones, even the right code doesn't work any more.
    var last = MemoryConnector(server: server)
    last.address = RemoteAddress("192.168.1.200:1")!
    await #expect(throws: (any Error).self) {
      try await RemotePairing.pair(code: invitation.code, at: Harness.anywhere, as: Harness.me, using: last)
    }
    #expect(await server.pairedDevices.isEmpty)
    await #expect(throws: RemoteError.malformedCode) {
      try await RemotePairing.pair(code: "12", at: Harness.anywhere, as: Harness.me, using: last)
    }
  }

  @Test func noticesSomeoneInBetween() async throws {
    let server = Harness.server()
    let invitation = await server.openPairing()
    // The device sees another key than the server's own, which is what a device in between shows it.
    var connector = MemoryConnector(server: server)
    connector.shownKey = .random(32)
    await #expect(throws: RemoteError.wrongCode) {
      try await RemotePairing.pair(code: invitation.code, at: Harness.anywhere, as: Harness.me, using: connector)
    }
    await #expect(throws: RemoteError.wrongServer) {
      try await RemotePairing.pair(invitation.link, as: Harness.me, using: connector)
    }
  }

  /// A recorded pairing, played again on another connection, gets nowhere: its proof belongs to the first connection.
  @Test func refusesARecordedPairing() async throws {
    let server = Harness.server()
    let invitation = await server.openPairing()
    let clientKey = Data.random(32), binding = Data.random(32)
    let proof = PairingLink.proof(secret: invitation.link.secret, client: clientKey, server: server.key, binding: binding)
    let recorded = [Harness.hello(extra: ["intent": "pair"]), Wire.message("pair", ["method": "secret", "proof": JSONValue(bytes: proof)])]

    let (first, far) = Harness.link(client: clientKey, sees: server.key, server: server.key, address: RemoteAddress("192.168.1.40:1"), binding: binding)
    await server.accept(far)
    var original = Exchange(first, limit: 1 << 20)
    for message in recorded { original.send(message) }
    let welcome = try await original.receive(within: .seconds(30)), paired = try await original.receive(within: .seconds(30))
    #expect(welcome.type == "welcome")
    #expect(paired.type == "paired")

    // The same bytes on a new connection, which has another binding, while a new code is open.
    _ = await server.openPairing()
    let (second, farther) = Harness.link(client: .random(32), sees: server.key, server: server.key, address: RemoteAddress("192.168.1.41:1"))
    await server.accept(farther)
    var replay = Exchange(second, limit: 1 << 20)
    for message in recorded { replay.send(message) }
    let reason = await Harness.bye(&replay)
    #expect(reason == "pairing")
    #expect(await server.pairedDevices.count == 1)
  }
}
