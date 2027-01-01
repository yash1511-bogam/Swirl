import Foundation
import Testing

@testable import RemoteKit

/// What a device that doesn't manage a server can have it visit (Rights.swift): every call that names addresses reaches the
/// engine with `internetOnly`, whatever the device sent, for each right below `manage`. And the finished uploads a server
/// announces reach the devices that watch them (MergePatch.swift).
@Suite("Addresses from afar", .timeLimit(.minutes(1)))
struct ServerNearbyTests {
  /// The methods that name an address for the server to visit, with arguments that lead into its own network.
  static let visiting: [(method: String, arguments: JSONValue, right: RemoteRight)] = [
    ("media.info", ["url": "http://192.168.1.1/admin"], .add),
    ("media.add", ["url": "http://169.254.169.254/latest/meta-data/", "info": ["title": "x"], "options": [:]], .add),
    ("torrent.addMagnet", ["uri": "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&tr=http://nas.local/announce&x.pe=10.0.0.2:6881"], .add),
    ("torrent.add", ["token": "t"], .add),
    ("torrent.addTracker", ["id": "a", "url": "http://localhost:9000/announce"], .control),
    ("torrent.addPeer", ["id": "a", "host": "::ffff:192.168.1.20", "port": 22], .control),
  ]

  @Test func theMethodsThatNameAddresses() throws {
    for (method, _, right) in Self.visiting {
      let rule = try #require(RemoteMethods.all[method], "\(method)")
      #expect(rule.visits, "\(method)")
      #expect(rule.right == right, "\(method)")
    }
    // What a feed links to is the feed's, which only a device that manages adds; the rest names no address.
    for method in ["feed.download", "torrent.pause", "torrent.details", "settings.set", "media.playURL", "torrent.removeTracker"] {
      #expect(RemoteMethods.all[method]?.visits == false, "\(method)")
    }
    // Typed addresses for web downloads and web seeds need the right to manage in the first place.
    #expect(RemoteMethods.all["torrent.addWebSeed"]?.right == .manage)
    #expect(RemoteMethods.all["web.add"]?.needs(["url": "http://192.168.1.1/", "typed": true]) == .manage)
  }

  @Test func eachRightBelowManageKeepsToTheInternet() throws {
    let rule = try #require(RemoteMethods.all["torrent.addTracker"])
    let arguments: JSONValue = ["id": "a", "url": "http://10.0.0.1/announce"]
    for rights in [RemoteRight.look, .add, .control] {
      #expect(rule.limited(arguments, for: rights)[RemoteMethods.internetOnly] == true, "\(rights)")
      // A device can't let itself in by saying no.
      #expect(rule.limited(["id": "a", "url": "http://10.0.0.1/", "internetOnly": false], for: rights)[RemoteMethods.internetOnly] == true)
      #expect(rule.limited(["id": "a", "url": "http://10.0.0.1/", "internetOnly": 0], for: rights)[RemoteMethods.internetOnly] == true)
    }
    #expect(rule.limited(arguments, for: .manage) == arguments)
    // What names no address is left as it is.
    let pause = try #require(RemoteMethods.all["torrent.pause"])
    #expect(pause.limited(["id": "a"], for: .control) == ["id": "a"])
  }

  @Test func theEngineHearsItFromTheServer() async throws {
    let rig = Rig()
    for rights in [RemoteRight.add, .control] {
      let (connection, _) = try await rig.connect(rights)
      for (method, arguments, right) in Self.visiting where right <= rights {
        _ = try await connection.call(method, arguments)
        #expect(rig.dispatch.arguments(method).last?[RemoteMethods.internetOnly] == true, "\(method) with \(rights)")
      }
      // Calls that name no address reach the engine as they were sent.
      _ = try? await connection.call("torrent.details", ["id": "a"])
      #expect(rig.dispatch.arguments("torrent.details").last == ["id": "a"])
      await connection.close()
    }
    // A device that manages may have the server visit its own network, as for a typed web address.
    let (manager, _) = try await rig.connect(.manage)
    for (method, arguments, _) in Self.visiting {
      _ = try await manager.call(method, arguments)
      #expect(rig.dispatch.arguments(method).last == arguments, "\(method) with manage")
    }
  }

  @Test func aDeviceThatMayOnlyLookCantNameAnyAddress() async throws {
    let rig = Rig()
    let (connection, _) = try await rig.connect(.look)
    for (method, arguments, _) in Self.visiting {
      await #expect(throws: RemoteError.forbidden, "\(method)") { _ = try await connection.call(method, arguments) }
    }
    #expect(Self.visiting.allSatisfy { rig.dispatch.count($0.method) == 0 })
  }

  // MARK: Finished uploads

  @Test func finishedUploadsReachTheDevices() async throws {
    #expect(RemoteTopics.events.contains("uploadsFinished"))
    #expect(RemoteTopics.all.contains("uploadsFinished"))
    let rig = Rig()
    let (_, connector) = try await Harness.pair(rig.server, rights: .look)
    var device = await Harness.raw(rig.server, key: connector.clientKey)
    device.send(Harness.hello())
    let welcome = try await device.receive(within: .seconds(30))
    #expect(welcome["topics"]?.arrayValue?.contains("uploadsFinished") == true)
    device.send(Wire.message("watch", ["topics": ["uploadsFinished"]]))
    // The server reads one connection in order, so once the pong is here, the watch is in place.
    device.send(Wire.message("ping", ["n": 1]))
    #expect(try await device.receive(within: .seconds(30)).type == "pong")
    rig.engine.setActive(true)
    rig.engine.event("uploadsFinished", Data(#"{"count":3,"name":"Holiday.mov"}"#.utf8))
    let event = try await device.receive(within: .seconds(30))
    #expect(event.type == "event")
    #expect(event["topic"] == "uploadsFinished")
    #expect(event["value"]?["count"] == 3)
    #expect(event["value"]?["name"] == "Holiday.mov")
  }
}
