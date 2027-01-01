import Foundation
import Testing

@testable import RemoteKit

/// What the files that arrived in a server's cloud, the estimate before seeding from it and the temporary space a torrent needs
/// on its way there need from afar (Rights.swift), and the methods about the device itself, which no right reaches.
@Suite("Uploads, the estimate and temporary space from afar", .timeLimit(.minutes(1)))
struct UploadsAndSpaceRightsTests {
  private func failure(_ connection: RemoteConnection, _ method: String, _ arguments: JSONValue = [:]) async -> RemoteError? {
    do {
      _ = try await connection.call(method, arguments)
      return nil
    } catch {
      return error as? RemoteError
    }
  }

  @Test func eachNeedsItsRight() throws {
    #expect(RemoteMethods.all["cloudSeeding.estimate"]?.right == .look)
    #expect(RemoteMethods.all["torrent.space"]?.right == .add)
    #expect(RemoteMethods.all["uploads.compare"]?.right == .control)
    #expect(RemoteMethods.all["uploads.clear"]?.right == .control)
    // None of them names a file or folder on the server or an address for it to visit, so no argument asks for more.
    for method in ["cloudSeeding.estimate", "torrent.space", "uploads.compare", "uploads.clear"] {
      let rule = try #require(RemoteMethods.all[method])
      #expect(rule.paths.isEmpty, "\(method)")
      #expect(rule.destructive.isEmpty, "\(method)")
      #expect(!rule.visits, "\(method)")
      #expect(rule.needs(["id": "x", "deleteData": true, "typed": true]) == rule.right, "\(method)")
    }
    // The space of a torrent that was looked at only names its token, which reaches the engine as it came.
    let space = try #require(RemoteMethods.all["torrent.space"])
    let arguments: JSONValue = ["token": "t", "skipped": [1, 2]]
    #expect(space.limited(arguments, for: .add) == arguments)
    #expect(FolderRule([]).check(arguments, space.paths) == arguments)
  }

  @Test func whatIsAboutTheDeviceItselfIsNeverOffered() {
    for method in [
      "torrent.file", "pairingCode.start", "pairingCode.finish", "pairingCode.cancel", "ssh.answer", "ssh.decline", "ssh.signed", "ssh.deviceKey",
      "ssh.certificate", "ssh.authority", "app.memoryPressure", "app.memoryUsage", "app.cameToFront", "app.samples", "app.network",
    ] {
      #expect(RemoteMethods.all[method] == nil, "\(method)")
    }
    #expect(!RemoteMethods.all.keys.contains { $0.hasPrefix("ssh.") || $0.hasPrefix("pairingCode.") || $0.hasPrefix("app.") })
  }

  @Test func theServerTakesThemByTheRights() async throws {
    let rig = Rig()
    let (look, _) = try await rig.connect(.look)
    _ = try await look.call("cloudSeeding.estimate")
    #expect(rig.dispatch.count("cloudSeeding.estimate") == 1)
    for method in ["torrent.space", "uploads.compare", "uploads.clear"] {
      let refused = await failure(look, method, ["token": "t", "id": .string(UUID().uuidString)])
      #expect(refused == .forbidden, "\(method)")
    }
    let (add, _) = try await rig.connect(.add)
    _ = try await add.call("torrent.space", ["token": "t", "skipped": [0]])
    #expect(rig.dispatch.arguments("torrent.space").last == ["token": "t", "skipped": [0]])
    let clearing = await failure(add, "uploads.clear", ["id": .string(UUID().uuidString)])
    #expect(clearing == .forbidden)
    let (control, _) = try await rig.connect(.control)
    let id = JSONValue.string(UUID().uuidString)
    _ = try await control.call("uploads.compare", ["id": id])
    _ = try await control.call("uploads.clear", ["id": id])
    #expect(rig.dispatch.count("uploads.compare") == 1)
    #expect(rig.dispatch.count("uploads.clear") == 1)
    // The welcome lists what each device may call, which is what Android asks before it sends anything there.
    let looking = await look.methods, adding = await add.methods, controlling = await control.methods
    #expect(looking.contains("cloudSeeding.estimate"))
    #expect(!looking.contains("torrent.space"))
    #expect(adding.contains("torrent.space"))
    #expect(!adding.contains("uploads.clear"))
    #expect(controlling.isSuperset(of: ["uploads.compare", "uploads.clear", "torrent.space", "cloudSeeding.estimate"]))
    // What's about the device itself is refused before the engine sees it, whatever the rights.
    let (manage, _) = try await rig.connect(.manage)
    for method in ["torrent.file", "pairingCode.start", "ssh.answer", "app.memoryUsage"] {
      let unknown = await failure(manage, method, ["id": "x"])
      #expect(unknown == .unknownMethod(method), "\(method)")
      #expect(rig.dispatch.count(method) == 0, "\(method)")
    }
  }
}
