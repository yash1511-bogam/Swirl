import Foundation
import Testing

@testable import RemoteKit

/// What a server's categories, unfinished uploads and folders kept in step need from afar (Rights.swift), and the folders in their
/// arguments that the server checks before its engine sees them. Without any allowed folder, every one of them is refused.
@Suite struct ServerListRightsTests {
  @Test func changingNeedsTheRightToManage() throws {
    #expect(RemoteMethods.all["category.list"]?.right == .look)
    #expect(RemoteMethods.all["category.preview"]?.right == .look)
    #expect(RemoteMethods.all["category.assign"]?.right == .control)
    #expect(RemoteMethods.all["category.change"]?.right == .control)
    #expect(RemoteMethods.all["category.save"]?.right == .manage)
    #expect(RemoteMethods.all["category.remove"]?.right == .manage)
    #expect(RemoteMethods.all["category.replace"]?.right == .manage)
    #expect(RemoteMethods.all["unfinished.look"]?.right == .control)
    #expect(RemoteMethods.all["unfinished.remove"]?.right == .manage)
    #expect(RemoteMethods.all["sync.preview"]?.right == .control)
    #expect(RemoteMethods.all["sync.add"]?.right == .manage)
    // Opening the list is the server's own screen.
    #expect(RemoteMethods.all["unfinished.review"] == nil)
    #expect(RemoteMethods.all["unfinished.close"] == nil)
    // Only copying what's new is controlling; replacing and deleting what the plan shows is managing.
    let run = try #require(RemoteMethods.all["sync.run"])
    #expect(run.needs(["sync": "x", "confirmed": false]) == .control)
    #expect(run.needs(["sync": "x"]) == .control)
    #expect(run.needs(["sync": "x", "confirmed": true]) == .manage)
    #expect(run.needs(["sync": "x", "confirmed": 1]) == .manage)
  }

  @Test func foldersInTheArgumentsAreChecked() throws {
    let none = FolderRule([])
    let save = try #require(RemoteMethods.all["category.save"])
    let placed: JSONValue = ["category": ["id": "films", "name": "Films", "place": ["folder": "/srv/Films"]]]
    #expect(none.check(placed, save.paths) == nil)
    let waits: JSONValue = ["category": ["id": "films", "name": "Films", "unfinishedFolder": "/srv/Waiting"]]
    #expect(none.check(waits, save.paths) == nil)
    let unpacks: JSONValue = ["category": ["id": "films", "name": "Films", "afterwards": ["unpack": ["folder": "/srv/Out"]]]]
    #expect(none.check(unpacks, save.paths) == nil)
    // A place in the cloud is no path on the server.
    let inTheCloud: JSONValue = ["category": ["id": "films", "name": "Films", "place": ["cloud": "account/Films"]]]
    #expect(none.check(inTheCloud, save.paths) == inTheCloud)

    let replace = try #require(RemoteMethods.all["category.replace"])
    let all: JSONValue = ["settings": ["categories": [["id": "a", "name": "A"], ["id": "b", "name": "B", "place": ["folder": "/srv/B"]]]]]
    #expect(none.check(all, replace.paths) == nil)

    let change = try #require(RemoteMethods.all["category.change"])
    #expect(none.check(["ids": [], "change": ["folder": "/srv/Elsewhere"]], change.paths) == nil)
    #expect(none.check(["ids": [], "change": ["addLabels": ["Films"]]], change.paths) != nil)
    let move = try #require(RemoteMethods.all["category.moveTransfers"])
    #expect(none.check(["ids": [], "folder": "/srv/Elsewhere"], move.paths) == nil)

    let add = try #require(RemoteMethods.all["sync.add"])
    #expect(none.check(["folder": "/srv/Photos", "id": "x", "direction": "upload"], add.paths) == nil)
    #expect(none.check(["folder": "../../etc", "id": "x", "direction": "upload"], add.paths) == nil)
  }
}
