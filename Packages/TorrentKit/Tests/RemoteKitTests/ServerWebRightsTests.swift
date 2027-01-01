import Foundation
import Testing

@testable import RemoteKit

/// What a server's web downloads need from afar (Rights.swift), the folders in their arguments, and how their state travels
/// (MergePatch.swift).
@Suite struct ServerWebRightsTests {
  @Test func eachRightDoesItsPart() throws {
    for method in ["web.inspect", "web.links", "web.pageLinks", "web.add", "web.addMetalink", "web.addPage"] {
      #expect(RemoteMethods.all[method]?.right == .add, "\(method)")
    }
    for method in ["web.pause", "web.resume", "web.retry", "web.pauseAll", "web.resumeAll", "web.move", "web.setSpeedLimit", "web.addChecksum", "web.setSignIn", "web.addMirror", "web.replaceLink"] {
      #expect(RemoteMethods.all[method]?.right == .control, "\(method)")
    }
    // Removing one that isn't finished, or starting over, throws away what it loaded.
    for method in ["web.remove", "web.removeFinished", "web.startOver"] {
      #expect(RemoteMethods.all[method]?.right == .manage, "\(method)")
    }
    // The server's own screen: showing a file, and opening links or a page's offer there.
    for method in ["web.reveal", "web.open", "web.offerPage", "web.takeOffer", "web.dismissOffer"] {
      #expect(RemoteMethods.all[method] == nil, "\(method)")
    }
  }

  @Test func aTypedAddressNeedsTheRightToManage() throws {
    for method in ["web.inspect", "web.pageLinks", "web.add", "web.addMetalink", "web.addPage"] {
      let rule = try #require(RemoteMethods.all[method])
      #expect(rule.needs(["url": "https://example.org/a"]) == .add)
      #expect(rule.needs(["url": "https://example.org/a", "typed": false]) == .add)
      #expect(rule.needs(["url": "http://192.168.1.1/", "typed": true]) == .manage)
      // Anything but a plain no is a yes, as the engine reads flags.
      #expect(rule.needs(["url": "http://192.168.1.1/", "typed": "false"]) == .manage)
      #expect(rule.needs(["url": "http://192.168.1.1/", "typed": 1]) == .manage)
    }
    // A new address for a download there is controlling it, also typed only with the right to manage.
    let replacing = try #require(RemoteMethods.all["web.replaceLink"])
    #expect(replacing.needs(["id": "a", "url": "https://example.org/a"]) == .control)
    #expect(replacing.needs(["id": "a", "url": "https://example.org/a", "typed": false]) == .control)
    #expect(replacing.needs(["id": "a", "url": "http://192.168.1.1/a", "typed": true]) == .manage)
  }

  @Test func foldersInTheArgumentsAreChecked() throws {
    let none = FolderRule([])
    for method in ["web.add", "web.addMetalink", "web.addPage"] {
      let rule = try #require(RemoteMethods.all[method])
      #expect(none.check(["urls": ["https://example.org/a"], "save": ["folder": "/etc"]], rule.paths) == nil)
      #expect(none.check(["urls": ["https://example.org/a"], "save": ["folder": "../../etc"]], rule.paths) == nil)
      // The server's usual place, and a place in the cloud, are no paths on the server.
      let usual: JSONValue = ["urls": ["https://example.org/a"]]
      #expect(none.check(usual, rule.paths) == usual)
      let cloud: JSONValue = ["urls": ["https://example.org/a"], "save": ["cloud": ["account": "x", "path": "Films"]]]
      #expect(none.check(cloud, rule.paths) == cloud)
    }
    let folder = FileManager.default.temporaryDirectory.appending(path: "Swirl web \(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let allowed = FolderRule([folder.path])
    let add = try #require(RemoteMethods.all["web.add"])
    let inside = allowed.check(["urls": ["https://example.org/a"], "save": ["folder": .string(folder.path + "/Films")]], add.paths)
    #expect(inside?["save"]?["folder"]?.stringValue?.hasSuffix("/Films") == true)
  }

  @Test func downloadsTravelByID() throws {
    let shape = try #require(RemoteTopics.states["web"])
    let state: JSONValue = ["downloads": [["id": "a", "name": "A"], ["id": "b", "name": "B"]], "hasLoaded": true]
    let flat = shape.flatten(state)
    #expect(flat["downloads"]?["@order"] == JSONValue.array(["a", "b"]))
    #expect(shape.unflatten(flat) == state)
    // One that changes travels alone.
    let next: JSONValue = ["downloads": [["id": "a", "name": "A"], ["id": "b", "name": "B, renamed"]], "hasLoaded": true]
    let patch = try #require(MergePatch.diff(from: flat, to: shape.flatten(next)))
    let expected: JSONValue = ["downloads": ["@items": ["b": ["name": "B, renamed"]]]]
    #expect(patch == expected)
    #expect(RemoteTopics.events.isSuperset(of: ["webCompleted", "webFailed"]))
    // What a category does on the server itself stays there.
    #expect(!RemoteTopics.all.contains("webNotify") && !RemoteTopics.all.contains("webAutomation"))
  }
}
