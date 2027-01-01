import Foundation
import XCTest
@testable import Swirl

/// What widgets, controls and Shortcuts know of paired servers: names and rights, never anything that signs in, and
/// what their buttons show before the server answers.
final class ServerWidgetStateTests: XCTestCase {
  private let id = String(repeating: "ab", count: 32)

  private func list(rights: String) -> SharedServers {
    var list = SharedServers()
    list.servers = [.init(id: id, name: "NAS", rights: rights, isConnected: true, hasEnded: false)]
    list.shown = id
    list.device = "This iPhone"
    list.isRunning = true
    return list
  }

  private var moving: SharedTransferState.Transfer {
    .init(id: "a", name: "A", progress: 0.5, downloadRate: 1_000, uploadRate: 10, eta: 30, activity: "downloading", isPaused: false, isComplete: false)
  }

  func testChoicesMeanThePlaceTheyName() {
    let shown = list(rights: "control")
    XCTAssertEqual(shown.place(of: .shown), .server(shown.servers[0]))
    XCTAssertEqual(shown.place(of: .device), .device)
    XCTAssertEqual(shown.place(of: .server(id)), .server(shown.servers[0]))
    // One that was removed stays chosen, and says so rather than showing something else.
    XCTAssertEqual(shown.place(of: .server(String(repeating: "cd", count: 32))), .gone)
    var device = shown
    device.shown = nil
    XCTAssertEqual(device.place(of: .shown), .device)
    XCTAssertEqual(device.shownName, "This iPhone")
    XCTAssertEqual(shown.shownName, "NAS")
  }

  func testTheStoredFormGoesBothWays() {
    for source in [SharedSource.shown, .device, .server(id)] { XCTAssertEqual(SharedSource(source.rawValue), source) }
    XCTAssertEqual(SharedSource(nil), .shown)
  }

  func testRightsIncludeTheOnesBefore() {
    XCTAssertFalse(list(rights: "look").servers[0].mayAdd)
    XCTAssertTrue(list(rights: "add").servers[0].mayAdd)
    XCTAssertFalse(list(rights: "add").servers[0].mayControl)
    XCTAssertTrue(list(rights: "control").servers[0].mayControl)
    XCTAssertFalse(list(rights: "control").servers[0].mayManage)
    XCTAssertTrue(list(rights: "manage").servers[0].mayManage)
    // A right that a newer server names counts as the least, not the most.
    XCTAssertFalse(list(rights: "everything").servers[0].mayAdd)
  }

  func testOnlyAKeysHashIsAFileName() {
    XCTAssertTrue(SharedServers.isServerID(id))
    for bad in ["", "../../Library", String(repeating: "AB", count: 32), String(repeating: "ab", count: 33), String(repeating: "zz", count: 32)] {
      XCTAssertFalse(SharedServers.isServerID(bad))
    }
  }

  func testOnlyAnAppThatRunsTakesOrders() {
    var running = list(rights: "control")
    running.updated = .now - 30
    XCTAssertTrue(running.takesOrders())
    running.updated = .now - 300
    XCTAssertFalse(running.takesOrders())
    var closed = list(rights: "control")
    closed.isRunning = false
    XCTAssertFalse(closed.takesOrders())
  }

  func testAnOldSummaryMovesNoMore() {
    var state = SharedTransferState()
    state.appIsRunning = true
    state.downloadRate = 1_000
    state.transfers = [moving]
    let known = state.updated
    state.becomeOld()
    XCTAssertEqual(state.asOf, known)
    XCTAssertFalse(state.appIsRunning)
    XCTAssertEqual(state.downloadRate, 0)
    XCTAssertNil(state.transfers[0].eta)
    // Once old, it keeps when that was.
    state.updated = known + 60
    state.becomeOld()
    XCTAssertEqual(state.asOf, known)
  }

  func testAButtonShowsAtOnce() {
    var state = SharedTransferState()
    state.downloadRate = 1_000
    state.transfers = [moving]
    state.pause("a")
    XCTAssertTrue(state.transfers[0].isPaused)
    XCTAssertEqual(state.transfers[0].downloadRate, 0)
    state.resumeEverything()
    XCTAssertFalse(state.transfers[0].isPaused)
    state.pauseEverything()
    XCTAssertEqual(state.downloadRate, 0)
    XCTAssertTrue(state.transfers[0].isPaused)
  }

  func testLinksNameThePlace() {
    let transfer = SharedTransferState.Transfer(id: "a", name: "A", progress: 0, downloadRate: 0, uploadRate: 0, eta: nil, activity: "paused", isPaused: true, isComplete: false)
    XCTAssertEqual(transfer.link(on: id).absoluteString, "swirl://transfer/a?server=\(id)")
    XCTAssertEqual(transfer.link(on: nil).absoluteString, "swirl://transfer/a?server=")
  }

  func testWhatAnOlderVersionWroteIsTheShownOne() throws {
    // A summary from before servers has no time it was known: it's this device's own, and current.
    let json = #"{"version":1,"updated":0,"downloadRate":0,"uploadRate":0,"activeCount":0,"downloadingCount":0,"seedingCount":0,"queuedCount":0,"pausedCount":0,"completedCount":0,"totalCount":0,"alternativeSpeeds":false,"sessionDownloaded":0,"sessionUploaded":0,"appIsRunning":true,"transfers":[],"recentlyCompleted":[]}"#
    let state = try JSONDecoder().decode(SharedTransferState.self, from: Data(json.utf8))
    XCTAssertNil(state.asOf)
    XCTAssertTrue(state.appIsRunning)
  }
}
