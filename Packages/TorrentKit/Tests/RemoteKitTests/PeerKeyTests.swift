#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation
import Testing
@testable import RemoteKit

/// What Linux's TLS checks of the other side itself (Docs/REMOTE.md, "TLS"), and the server's key as it's kept.
@Suite("Keys that Swirl checks itself")
struct PeerKeyTests {
  private func info(_ key: SoftwareKey) throws -> Data {
    let point = try P256.Signing.PrivateKey(rawRepresentation: key.rawRepresentation).publicKey.x963Representation
    return try #require(RemoteCertificate.subjectPublicKeyInfo(x963: point))
  }

  @Test func takesOnlyAP256KeyInItsUsualForm() throws {
    let key = SoftwareKey()
    let spki = try info(key)
    #expect(PeerKey.fingerprint(ofSubjectPublicKeyInfo: spki) == key.fingerprint)
    #expect(PeerKey.fingerprint(ofSubjectPublicKeyInfo: spki + Data([0])) == nil)
    #expect(PeerKey.fingerprint(ofSubjectPublicKeyInfo: Data(spki.dropLast())) == nil)
    #expect(PeerKey.fingerprint(ofSubjectPublicKeyInfo: Data()) == nil)
    #expect(PeerKey.fingerprint(ofSubjectPublicKeyInfo: Data([0x30, 0x59]) + Data(spki.dropFirst(2)).reversed()) == nil)
    // A compressed point, another curve's name, and a point that isn't on the curve.
    var compressed = spki
    compressed[compressed.startIndex + RemoteCertificate.publicKeyPrefix.count] = 0x02
    #expect(PeerKey.fingerprint(ofSubjectPublicKeyInfo: compressed) == nil)
    var curve = spki
    curve[curve.startIndex + 22] ^= 0x01
    #expect(PeerKey.fingerprint(ofSubjectPublicKeyInfo: curve) == nil)
    var off = spki
    off[off.startIndex + off.count - 1] ^= 0x01
    #expect(PeerKey.fingerprint(ofSubjectPublicKeyInfo: off) == nil)
  }

  @Test func goesOnOnlyWithThePairedKey() {
    let key = Data.random(32), other = Data.random(32)
    #expect(PeerKey.isAccepted(key, pin: key))
    #expect(!PeerKey.isAccepted(other, pin: key))
    // Pairing by a typed code takes any P-256 key, which CPace proves afterwards; nothing else is a key.
    #expect(PeerKey.isAccepted(key, pin: nil))
    #expect(!PeerKey.isAccepted(nil, pin: nil))
    #expect(!PeerKey.isAccepted(nil, pin: key))
    #expect(!PeerKey.isAccepted(Data(key.prefix(31)), pin: nil))
  }

  @Test func sealsTheServersKeyWithItsSecret() throws {
    let key = SoftwareKey(), secret = Data.random(32)
    let sealed = try key.sealed(with: secret)
    #expect(try SoftwareKey(sealed: sealed, with: secret).fingerprint == key.fingerprint)
    // Nothing of the key is in what's kept, and every sealing is different.
    #expect(sealed.range(of: key.rawRepresentation) == nil)
    #expect(try key.sealed(with: secret) != sealed)
    #expect(throws: SealedKeyError.otherSecret) { try SoftwareKey(sealed: sealed, with: .random(32)) }
    var changed = sealed
    changed[changed.startIndex + changed.count - 1] ^= 0x01
    #expect(throws: SealedKeyError.otherSecret) { try SoftwareKey(sealed: changed, with: secret) }
    #expect(throws: SealedKeyError.damaged) { try SoftwareKey(sealed: Data(sealed.dropLast()), with: secret) }
    #expect(throws: SealedKeyError.damaged) { try SoftwareKey(sealed: Data("SWRK2".utf8) + sealed.dropFirst(5), with: secret) }
    #expect(throws: SealedKeyError.damaged) { try SoftwareKey(sealed: Data(), with: secret) }
  }
}

/// Swirl Server's seam: a `RemoteServer` for each person behind one listener (`RemoteGates`), each with `RemoteEngine` in front
/// of that person's engine and only that person's downloads allowed, as `RemoteControl` wires them.
@Suite("Several people behind one listener", .timeLimit(.minutes(1)))
struct ServerSeamTests {
  /// One person's engine: which calls reached it, with their arguments.
  final class Engine: Sendable {
    private let calls = Shared<[(String, JSONValue)]>([])
    var all: [(String, JSONValue)] { calls.withLock { $0 } }

    var dispatcher: EngineDispatcher {
      { [self] method, data in
        let arguments = (try? JSONValue(parsing: data)) ?? .null
        calls.withLock { $0.append((method, arguments)) }
        let answer: JSONValue = method == "settings.get" ? ["ok": ["listenPort": 51_413, "webdavPassword": "hunter2"]] : ["ok": .null]
        return answer.serialized
      }
    }
  }

  struct Person {
    let engine = Engine()
    let server: RemoteServer
    let folder: URL

    init(clock: TestClock, name: String) throws {
      folder = FileManager.default.temporaryDirectory.appending(path: "swirl-seam-\(name)-\(UUID().uuidString)")
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      let remote = RemoteEngine(dispatcher: engine.dispatcher)
      let configuration = RemoteServer.Configuration(
        name: "NAS", version: "1.0", folders: [folder.path], extraAddresses: [RemoteAddress("192.168.1.5:7443")!])
      server = RemoteServer(configuration: configuration, key: .random(32), store: MemoryStore(), handler: remote.handler, now: { clock.now })
      remote.attach(server)
    }
  }

  private func failure(_ connection: RemoteConnection, _ method: String, _ arguments: JSONValue) async -> RemoteError? {
    do {
      _ = try await connection.call(method, arguments)
      return nil
    } catch {
      return error as? RemoteError
    }
  }

  @Test func checksRightsAndFoldersBeforeAPersonsEngine() async throws {
    let clock = TestClock()
    let anna = try Person(clock: clock, name: "anna"), ben = try Person(clock: clock, name: "ben")
    defer {
      try? FileManager.default.removeItem(at: anna.folder)
      try? FileManager.default.removeItem(at: ben.folder)
    }
    let (paired, connector) = try await Harness.pair(anna.server, rights: .add)
    let device = try await RemoteConnection.open(to: paired, as: Harness.me, using: connector)

    // Looking and adding reach Anna's engine, with passwords left out of the answer.
    let settings = try await device.call("settings.get")
    #expect(settings["listenPort"] == 51_413)
    #expect(settings["webdavPassword"] == nil)
    // Ben's downloads aren't a folder of Anna's devices, however the path is written.
    let outside = await failure(device, "torrent.addMagnet", ["uri": "magnet:?", "save": ["folder": .string(ben.folder.path)]])
    #expect(outside == .forbiddenFolder)
    let around = await failure(device, "torrent.addMagnet", ["uri": "magnet:?", "save": ["folder": .string(anna.folder.path + "/../" + ben.folder.lastPathComponent)]])
    #expect(around == .forbiddenFolder)
    _ = try await device.call("torrent.addMagnet", ["uri": "magnet:?", "save": ["folder": .string(anna.folder.path + "/Films/../")]])
    // Deleting data and changing settings are more than adding.
    #expect(await failure(device, "torrent.remove", ["ids": ["a"], "deleteData": true]) == .forbidden)
    #expect(await failure(device, "settings.set", ["listenPort": 1]) == .forbidden)
    #expect(await failure(device, "app.samples", [:]) == .unknownMethod("app.samples"))

    let reached = anna.engine.all.map(\.0)
    #expect(reached == ["settings.get", "torrent.addMagnet"])
    let save = anna.engine.all.last?.1["save"]?["folder"]?.stringValue
    #expect(save?.hasSuffix(anna.folder.lastPathComponent) == true)
    #expect(ben.engine.all.isEmpty)
  }

  @Test func letsAKeyThroughForItsOwnerOnly() async throws {
    let clock = TestClock()
    let anna = try Person(clock: clock, name: "anna"), ben = try Person(clock: clock, name: "ben")
    defer {
      try? FileManager.default.removeItem(at: anna.folder)
      try? FileManager.default.removeItem(at: ben.folder)
    }
    let gates = RemoteGates([anna.server.gate, ben.server.gate])
    let (paired, connector) = try await Harness.pair(anna.server, rights: .control)
    // Once the five minutes after the QR code was used are over, only paired keys get through.
    clock.advance(PairingInvitation.lifetime + 1)
    await anna.server.sweep()
    #expect(gates.accepts(key: connector.clientKey))
    #expect(!ben.server.gate.accepts(key: connector.clientKey))
    #expect(!gates.accepts(key: .random(32)))
    // Removed, it's out of TLS at once.
    await anna.server.remove(paired.device.id)
    #expect(!gates.accepts(key: connector.clientKey))
  }

  @Test func makesAnAddressWaitEverywhereAfterAFailure() async throws {
    let clock = TestClock()
    let anna = try Person(clock: clock, name: "anna"), ben = try Person(clock: clock, name: "ben")
    defer {
      try? FileManager.default.removeItem(at: anna.folder)
      try? FileManager.default.removeItem(at: ben.folder)
    }
    let gates = RemoteGates([anna.server.gate, ben.server.gate])
    let address = RemoteAddress("192.168.1.40:50000")!
    #expect(gates.admits(address))
    gates.finished(address, succeeded: false)
    #expect(!gates.admits(address))
    clock.advance(1.5)
    #expect(gates.admits(address))
    gates.finished(address, succeeded: true)
    // A failure that only one person's server saw, such as a wrong pairing code, holds for both, and the others don't keep
    // counting a handshake that didn't start.
    ben.server.gate.finished(address, succeeded: false)
    #expect(!gates.admits(address))
    #expect(anna.server.gate.admits(address))
    anna.server.gate.finished(address, succeeded: true)
    // Strangers from one address: at most two handshakes at once, whoever they're for.
    clock.advance(5)
    let other = RemoteAddress("192.168.1.41:50000")!
    #expect(gates.admits(other))
    #expect(gates.admits(other))
    #expect(!gates.admits(other))
    gates.finished(other, succeeded: true)
    #expect(gates.admits(other))
  }
}
