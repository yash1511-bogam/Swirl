import Foundation
import Testing
import TorrentCore
import TorrentEngine
@testable import RemoteModel

@Suite("Changes shown before the server confirms them")
struct PendingChangesTests {
  let start = Date(timeIntervalSince1970: 1_800_000_000)

  func torrent(_ number: Int, _ activity: TorrentActivity = .downloading) -> TorrentSnapshot {
    var t = TorrentSnapshot(
      described: TorrentID(rawValue: String(repeating: String(number), count: 40)), name: "Transfer \(number)", addedDate: start)
    t.activity = activity
    t.hasMetadata = true
    t.wantedSize = 100
    t.completedSize = 50
    t.progress = 0.5
    t.downloadRate = 1_000
    t.queuePosition = number
    return t
  }

  @Test func aChangeShowsAtOnceAndGoesWhenTheServerRefuses() {
    let server = [torrent(1), torrent(2)]
    var pending = PendingChanges()
    let id = pending.add(.pause, on: [server[0].id], at: start)
    let shown = pending.applied(to: server)
    #expect(shown[0].activity == .paused && shown[0].downloadRate == 0)
    #expect(shown[1].activity == .downloading)
    pending.refuse(id)
    #expect(pending.applied(to: server) == server)
    #expect(pending.isEmpty)
  }

  @Test func aConfirmedChangeStaysUntilTheServerShowsIt() {
    var server = [torrent(1)]
    var pending = PendingChanges()
    let id = pending.add(.pause, on: [server[0].id], at: start)
    // The answer can come before the state that shows it.
    pending.confirm(id, at: start.addingTimeInterval(0.2), server: server)
    #expect(pending.applied(to: server)[0].activity == .paused)
    pending.settle(with: server, at: start.addingTimeInterval(1))
    #expect(!pending.isEmpty)
    server[0].activity = .paused
    pending.settle(with: server, at: start.addingTimeInterval(1.5))
    #expect(pending.isEmpty)
  }

  @Test func aConfirmedChangeThatTheServerNeverShowsGoesAfterTheGrace() {
    let server = [torrent(1)]
    var pending = PendingChanges()
    let id = pending.add(.priority(.high), on: [server[0].id], at: start)
    pending.confirm(id, at: start, server: server)
    #expect(pending.nextSettlement == start.addingTimeInterval(PendingChanges.grace))
    pending.settle(with: server, at: start.addingTimeInterval(PendingChanges.grace - 0.1))
    #expect(pending.applied(to: server)[0].priority == .high)
    pending.settle(with: server, at: start.addingTimeInterval(PendingChanges.grace))
    // Someone else may have changed it back meanwhile: the server's word counts.
    #expect(pending.applied(to: server)[0].priority == .normal)
  }

  @Test func aChangeWithoutAnAnswerGoesAfterPatience() {
    var pending = PendingChanges()
    _ = pending.add(.stop, on: [torrent(1).id], at: start)
    pending.settle(with: [torrent(1)], at: start.addingTimeInterval(PendingChanges.patience - 1))
    #expect(!pending.isEmpty)
    pending.settle(with: [torrent(1)], at: start.addingTimeInterval(PendingChanges.patience))
    #expect(pending.isEmpty)
  }

  @Test func changesFollowEachOther() {
    let server = [torrent(1, .paused), torrent(2), torrent(3)]
    var pending = PendingChanges()
    _ = pending.add(.resume, on: [server[0].id], at: start)
    _ = pending.add(.relabel(adding: "Linux", removing: nil), on: [server[0].id, server[1].id], at: start)
    _ = pending.add(.relabel(adding: nil, removing: "Linux"), on: [server[1].id], at: start)
    _ = pending.add(.name("Renamed"), on: [server[2].id], at: start)
    _ = pending.add(.remove, on: [server[1].id], at: start)
    let shown = pending.applied(to: server)
    #expect(shown.map(\.id) == [server[0].id, server[2].id])
    #expect(shown[0].activity == .downloading && shown[0].labels == ["Linux"])
    #expect(shown[1].name == "Renamed")
    #expect(pending.applied(to: server[1]) == nil)
    #expect(pending.applied(to: server[0])?.labels == ["Linux"])
  }

  @Test func resumingShowsWhatTheTransferWillDo() {
    var complete = torrent(1, .stopped)
    complete.progress = 1
    complete.completedSize = 100
    var withoutMetadata = torrent(2, .error)
    withoutMetadata.hasMetadata = false
    withoutMetadata.errorMessage = "No peers"
    var pending = PendingChanges()
    _ = pending.add(.forceStart, on: [complete.id, withoutMetadata.id], at: start)
    let shown = pending.applied(to: [complete, withoutMetadata])
    #expect(shown[0].activity == .seeding && shown[0].isForceStarted)
    #expect(shown[1].activity == .fetchingMetadata && shown[1].errorMessage == nil)
  }

  /// The same as `TorrentSession.moveInQueue`.
  @Test func movingInTheQueueKeepsTheOrderOfTheMovedOnes() {
    let server = (0..<5).map { torrent($0) }
    var pending = PendingChanges()
    _ = pending.add(.queue(to: 0), on: [server[3].id, server[1].id], at: start)
    let top = pending.applied(to: server).sorted { $0.queuePosition < $1.queuePosition }.map(\.name)
    #expect(top == ["Transfer 1", "Transfer 3", "Transfer 0", "Transfer 2", "Transfer 4"])
    var bottom = PendingChanges()
    _ = bottom.add(.queue(to: Int.max), on: [server[0].id], at: start)
    #expect(bottom.applied(to: server).sorted { $0.queuePosition < $1.queuePosition }.last?.name == "Transfer 0")
  }

  @Test func whatTheServerShowsDecidesForEveryTransferOfAChange() {
    var server = [torrent(1), torrent(2)]
    var pending = PendingChanges()
    let id = pending.add(.sequential(true), on: server.map(\.id), at: start)
    pending.confirm(id, at: start, server: server)
    server[0].isSequential = true
    pending.settle(with: server, at: start.addingTimeInterval(1))
    #expect(!pending.isEmpty)
    // A transfer that's gone has nothing left to show.
    pending.settle(with: [server[0]], at: start.addingTimeInterval(1))
    #expect(pending.isEmpty)
  }
}
