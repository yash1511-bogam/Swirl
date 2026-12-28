import Foundation
import XCTest
@testable import Swirl

/// Between two times that the app speaks up, widgets carry on by themselves. That must never show more than what's likely.
final class WidgetStateTests: XCTestCase {
  private func state(progress: Double = 0.5, eta: Double? = 100, isPaused: Bool = false, activity: String = "downloading") -> SharedTransferState {
    var state = SharedTransferState()
    state.appIsRunning = true
    state.downloadRate = 1_000_000
    state.overallProgress = progress
    state.transfers = [.init(id: "a", name: "A", progress: progress, downloadRate: 1_000_000, uploadRate: 0, eta: eta, activity: activity, isPaused: isPaused, isComplete: false)]
    return state
  }

  func testProgressGoesOn() {
    let later = state().advanced(by: 50)
    XCTAssertEqual(later.transfers[0].progress, 0.75, accuracy: 0.001)
    XCTAssertEqual(later.transfers[0].eta ?? 0, 50, accuracy: 0.001)
    XCTAssertEqual(later.overallProgress ?? 0, 0.75, accuracy: 0.001)
  }

  func testItNeverSaysThatItsDone() {
    let later = state().advanced(by: 1_000)
    XCTAssertEqual(later.transfers[0].progress, 0.99, accuracy: 0.001)
    XCTAssertGreaterThan(later.transfers[0].eta ?? 0, 0)
    // One that was nearly done doesn't go back either.
    XCTAssertEqual(state(progress: 0.997).advanced(by: 1_000).transfers[0].progress, 0.997, accuracy: 0.0001)
  }

  func testWhatRestsStaysWhereItIs() {
    for one in [state(isPaused: true, activity: "paused"), state(eta: nil), state(activity: "converting")] {
      XCTAssertEqual(one.advanced(by: 60).transfers, one.transfers)
      XCTAssertEqual(one.timeline().count, 1)
    }
  }

  func testTheTimelineMoves() {
    let states = state().timeline()
    XCTAssertGreaterThan(states.count, 10)
    XCTAssertTrue(zip(states, states.dropFirst()).allSatisfy { $0.date < $1.date && $0.state.transfers[0].progress <= $1.state.transfers[0].progress })
  }

  func testAnAppThatStoppedShowsNoSpeed() {
    var old = state()
    old.updated = .now - 600
    XCTAssertEqual(old.timeline().count, 1)
    XCTAssertEqual(old.timeline()[0].state.downloadRate, 0)
  }

  func testOnlyWhatSomeoneWouldNoticeIsFar() {
    let shown = state()
    XCTAssertFalse(state(progress: 0.51).isFar(from: shown))
    XCTAssertTrue(state(progress: 0.6).isFar(from: shown))
    var faster = state()
    faster.downloadRate = 2_000_000
    XCTAssertTrue(faster.isFar(from: shown))
  }

  func testNothingArrivesOnceTheAppHasStopped() {
    var old = state()
    old.updated = .now - 300
    XCTAssertEqual(old.current().downloadRate, 0)
    XCTAssertNil(old.current().transfers.first?.eta)
    XCTAssertNil(old.current().remaining)
    XCTAssertNotNil(state().current().remaining)
  }

  func testThePickerShowsAnExampleWhileNothingIsDownloading() {
    var idle = state()
    idle.downloadingCount = 0
    for nothing in [nil, idle] { XCTAssertEqual(SharedTransferState.snapshot(of: nothing, isPreview: true)?.transfers.count, SharedTransferState.preview.transfers.count) }
    var busy = state()
    busy.downloadingCount = 1
    XCTAssertEqual(SharedTransferState.snapshot(of: busy, isPreview: true)?.transfers.first?.name, busy.transfers.first?.name)
    // On the Home Screen it's always what there is.
    XCTAssertNil(SharedTransferState.snapshot(of: nil, isPreview: false))
    XCTAssertEqual(SharedTransferState.snapshot(of: idle, isPreview: false)?.downloadingCount, 0)
  }

  func testWhatAnOlderVersionWroteCanBeRead() throws {
    let json = #"{"id":"a","name":"A","progress":0.5,"downloadRate":1,"uploadRate":0,"activity":"downloading","isPaused":false,"isComplete":false}"#
    let transfer = try JSONDecoder().decode(SharedTransferState.Transfer.self, from: Data(json.utf8))
    XCTAssertNil(transfer.isMedia)
    XCTAssertEqual(transfer.link.absoluteString, "swirl://transfer/a")
  }
}
