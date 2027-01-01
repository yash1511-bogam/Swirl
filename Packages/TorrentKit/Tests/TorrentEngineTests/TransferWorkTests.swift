import Foundation
import Testing

@testable import TorrentEngine

@Suite("Transfer work", .timeLimit(.minutes(1)))
struct TransferWorkTests {
  private let start = ContinuousClock.now

  private func transfer(
    _ activity: TorrentActivity, down: Double = 0, up: Double = 0, destination: String? = nil, notice: String? = nil,
    name: String = UUID().uuidString
  ) -> TorrentSnapshot {
    var snapshot = TorrentSnapshot.samples[0]
    snapshot.id = TorrentID(rawValue: name)
    snapshot.name = name
    snapshot.activity = activity
    snapshot.hasMetadata = activity != .fetchingMetadata
    snapshot.progress = activity == .seeding ? 1 : 0.5
    snapshot.downloadRate = down
    snapshot.uploadRate = up
    snapshot.destination = destination
    snapshot.notice = notice
    return snapshot
  }

  /// How the torrents are some seconds after the start.
  private func look(_ work: inout TransferWork, at torrents: [TorrentSnapshot], after seconds: Int = 0) {
    work.update(torrents, now: start + .seconds(seconds))
  }

  @Test func aDownloadCountsWhileDataArrives() {
    var work = TransferWork()
    look(&work, at: [transfer(.downloading, down: 50_000)])
    #expect(work.moving == [.download])
    #expect(!work.isSeeding)
    #expect(work.state == WorkState(moving: [.download], isSeeding: false))
    // Even if nothing more is heard of it, it's looked at again.
    #expect(work.lapses == start + TransferWork.patience)
  }

  @Test func oneThatHasJustStartedGetsTimeToFindPeers() {
    var work = TransferWork()
    let added = [transfer(.fetchingMetadata, name: "magnet"), transfer(.downloading, name: "file")]
    look(&work, at: added)
    #expect(work.moving == [.download])
    look(&work, at: added, after: 119)
    #expect(work.isMoving)
    look(&work, at: added, after: 120)
    #expect(!work.isMoving)
    #expect(work.lapses == nil)
    // However long it's there.
    look(&work, at: added, after: 86_400)
    #expect(!work.isMoving)
  }

  @Test func startingAgainGivesTimeAgain() {
    var work = TransferWork()
    look(&work, at: [transfer(.downloading, name: "a")])
    look(&work, at: [transfer(.downloading, name: "a")], after: 200)
    #expect(!work.isMoving)
    look(&work, at: [transfer(.paused, name: "a")], after: 300)
    look(&work, at: [transfer(.downloading, name: "a")], after: 400)
    #expect(work.isMoving)
  }

  @Test func waitingIsNoWork() {
    var work = TransferWork()
    look(&work, at: [transfer(.queuedForDownload), transfer(.queuedForSeeding), transfer(.paused), transfer(.stopped), transfer(.error)])
    #expect(!work.isMoving)
    #expect(!work.isSeeding)
    #expect(work.lapses == nil)
  }

  @Test func aShortBreakIsWaitedFor() {
    var work = TransferWork()
    look(&work, at: [transfer(.downloading, down: 50_000, name: "a")])
    look(&work, at: [transfer(.downloading, name: "a")], after: 60)
    #expect(work.isMoving)
    #expect(work.lapses == start + TransferWork.patience)
    look(&work, at: [transfer(.downloading, name: "a")], after: 121)
    #expect(!work.isMoving)
    #expect(work.lapses == nil)
    // And it counts again as soon as something arrives.
    look(&work, at: [transfer(.downloading, down: 2_000, name: "a")], after: 500)
    #expect(work.isMoving)
  }

  @Test func timeIsEnoughWithoutAnyNews() throws {
    // The engine says nothing while nothing changes, or when it stopped answering.
    var work = TransferWork()
    look(&work, at: [transfer(.downloading, down: 50_000, name: "a")])
    look(&work, at: [transfer(.downloading, name: "a")], after: 10)
    work.look(at: start + .seconds(100))
    #expect(work.isMoving)
    let lapses = try #require(work.lapses)
    work.look(at: lapses)
    #expect(!work.isMoving)
    #expect(work.lapses == nil)
  }

  @Test func whatStoppedIsNotWaitedFor() {
    for ended in [TorrentActivity.paused, .stopped, .error, .queuedForDownload] {
      var work = TransferWork()
      look(&work, at: [transfer(.downloading, down: 50_000, name: "a")])
      look(&work, at: [transfer(ended, name: "a")], after: 1)
      #expect(!work.isMoving)
      #expect(work.lapses == nil)
    }
    // One that was removed, too.
    var work = TransferWork()
    look(&work, at: [transfer(.downloading, down: 50_000, name: "a")])
    look(&work, at: [], after: 1)
    #expect(!work.isMoving)
  }

  @Test func eachDownloadIsWaitedForByItself() {
    var work = TransferWork()
    look(&work, at: [transfer(.downloading, down: 50_000, name: "a"), transfer(.downloading, name: "dead")])
    look(&work, at: [transfer(.downloading, down: 50_000, name: "a"), transfer(.downloading, name: "dead")], after: 150)
    #expect(work.isMoving)
    // The one that moved has finished. The other never got anything.
    look(&work, at: [transfer(.seeding, name: "a"), transfer(.downloading, name: "dead")], after: 155)
    #expect(!work.isMoving)
    #expect(work.isSeeding)
  }

  @Test func onTheWayToADestinationNothingArrivesForLonger() {
    var work = TransferWork()
    look(&work, at: [transfer(.downloading, down: 50_000, destination: "cloud", name: "a")])
    look(&work, at: [transfer(.downloading, destination: "cloud", name: "a")], after: 600)
    #expect(work.isMoving)
    #expect(work.lapses == start + TransferWork.destinationPatience)
    look(&work, at: [transfer(.downloading, destination: "cloud", name: "a")], after: 901)
    #expect(!work.isMoving)
  }

  @Test func oneThatCannotReachItsDestinationOnlyWaits() {
    var work = TransferWork()
    look(&work, at: [transfer(.downloading, down: 50_000, destination: "cloud", name: "a")])
    look(&work, at: [transfer(.downloading, destination: "cloud", notice: "No connection", name: "a")], after: 60)
    #expect(work.isMoving)
    #expect(work.lapses == start + TransferWork.patience)
    look(&work, at: [transfer(.downloading, destination: "cloud", notice: "No connection", name: "a")], after: 121)
    #expect(!work.isMoving)
  }

  @Test func seedsCountWhileSomeoneTakesFromThem() {
    var work = TransferWork()
    let idle = transfer(.seeding, name: "seed")
    look(&work, at: [idle])
    #expect(!work.isMoving)
    #expect(work.isSeeding)
    #expect(work.lapses == nil)
    look(&work, at: [transfer(.seeding, up: 5_000, name: "seed")], after: 10)
    #expect(work.moving == [.upload])
    // Peers ask for pieces now and then, so a short break is waited for here, too.
    look(&work, at: [idle], after: 60)
    #expect(work.moving == [.upload])
    #expect(work.lapses == start + .seconds(10) + TransferWork.patience)
    look(&work, at: [idle], after: 130)
    #expect(!work.isMoving)
    #expect(work.isSeeding)
  }

  @Test func aTrickleIsNoUpload() {
    var work = TransferWork()
    look(&work, at: [transfer(.seeding, up: ActiveTransfers.minimumUploadRate - 1)])
    #expect(!work.isMoving)
  }

  @Test func aSeedThatStopsStopsCountingAtOnce() {
    var work = TransferWork()
    look(&work, at: [transfer(.seeding, up: 5_000, name: "seed")])
    look(&work, at: [transfer(.paused, name: "seed")], after: 1)
    #expect(!work.isMoving)
    #expect(!work.isSeeding)
    look(&work, at: [transfer(.queuedForSeeding, name: "seed")], after: 2)
    #expect(!work.isSeeding)
  }

  @Test func aDownloadThatOnlyGivesIsUploading() {
    var work = TransferWork()
    look(&work, at: [transfer(.downloading, up: 5_000, name: "a")])
    look(&work, at: [transfer(.downloading, up: 5_000, name: "a")], after: 200)
    #expect(work.moving == [.upload])
  }

  @Test func checkingCounts() {
    var work = TransferWork()
    look(&work, at: [transfer(.checking)])
    #expect(work.moving == [.check])
    look(&work, at: [transfer(.paused)], after: 1)
    #expect(!work.isMoving)
  }

  @Test func aCheckThatIsNeverHeardOfAgainStopsCounting() {
    var work = TransferWork()
    look(&work, at: [transfer(.checking)])
    work.look(at: start + TransferWork.patience)
    #expect(!work.isMoving)
    #expect(work.lapses == nil)
  }

  @Test func theFirstToLapseIsWhenToLookAgain() {
    var work = TransferWork()
    look(&work, at: [transfer(.downloading, down: 1_000, name: "a"), transfer(.seeding, up: 5_000, name: "b")])
    look(&work, at: [transfer(.downloading, name: "a"), transfer(.seeding, up: 5_000, name: "b")], after: 30)
    #expect(work.moving == [.download, .upload])
    #expect(work.lapses == start + TransferWork.patience)
    work.look(at: start + TransferWork.patience)
    #expect(work.moving == [.upload])
    #expect(work.lapses == start + .seconds(30) + TransferWork.patience)
  }

  // MARK: Work on files, and what's left

  /// A finished transfer with a step of what its category does next.
  private func finishing(_ step: AfterwardsStatus.Step, name: String = UUID().uuidString) -> TorrentSnapshot {
    var snapshot = transfer(.seeding, name: name)
    snapshot.afterwards = AfterwardsStatus(step: step, done: 0, total: 1, progress: nil, isWaiting: step.work == nil, problems: [], results: [])
    return snapshot
  }

  @Test func movingUnpackingAndBatchesCountUntilTheyEnd() {
    let seed = [transfer(.seeding, name: "seed")]
    for kind in [WorkState.Kind.move, .unpack, .batch] {
      var work = TransferWork()
      work.update(seed, busy: [kind], now: start)
      #expect(work.moving == [kind])
      #expect(!work.state.isDone)
      #expect(KeepAwake.whileTransferring.holds(work.state, power: .mains, batteryLevel: 20))
      // It ends when the session says so, without waiting.
      work.update(seed, now: start + .seconds(1))
      #expect(!work.isMoving)
      #expect(work.state.isDone)
      #expect(!KeepAwake.whileTransferring.holds(work.state, power: .mains, batteryLevel: 20))
      #expect(work.lapses == nil)
    }
  }

  @Test func longWorkCountsWhileTheSessionSaysItGoesOn() {
    var work = TransferWork()
    let seed = [transfer(.seeding, name: "seed")]
    // A copy to another drive that takes an hour, while the session says once a minute that it goes on.
    for minute in 0...60 { work.update(seed, busy: [.move], now: start + .seconds(minute * 60)) }
    #expect(work.moving == [.move])
    #expect(work.lapses == start + .seconds(3_600) + TransferWork.busyPatience)
    // An engine that stops answering doesn't keep a device awake for ever.
    work.look(at: start + .seconds(3_600) + TransferWork.busyPatience)
    #expect(!work.isMoving)
    #expect(work.lapses == nil)
  }

  @Test func whatIsBeingFinishedCountsWhileTheEngineDoesIt() {
    var work = TransferWork()
    look(&work, at: [finishing(.rename, name: "a"), finishing(.unpack, name: "b")])
    #expect(work.moving == [.move, .unpack])
    #expect(!work.state.isDone)
    // A copy to the cloud counts with the uploads, so it isn't counted twice, and a Shortcut that waits for the app isn't work.
    look(&work, at: [finishing(.copyToCloud, name: "a"), finishing(.automation, name: "b")], after: 1)
    #expect(!work.isMoving)
    #expect(work.waiting.isEmpty)
    #expect(work.state.isDone)
    #expect(work.isSeeding)
  }

  @Test func whatWaitsIsLeftWithoutMoving() {
    var work = TransferWork()
    look(&work, at: [transfer(.queuedForDownload, name: "queued"), transfer(.seeding, name: "seed")])
    #expect(!work.isMoving)
    #expect(work.waiting == [.download])
    #expect(!work.state.isDone)
    // A download that has found nobody for a while is left, too.
    look(&work, at: [transfer(.downloading, name: "dead")], after: 1)
    #expect(work.moving == [.download])
    #expect(work.waiting.isEmpty)
    look(&work, at: [transfer(.downloading, name: "dead")], after: 200)
    #expect(!work.isMoving)
    #expect(work.waiting == [.download])
    #expect(!work.state.isDone)
    // What's paused, stopped, failed or seeding isn't.
    look(&work, at: [transfer(.paused), transfer(.stopped), transfer(.error), transfer(.queuedForSeeding), transfer(.seeding, up: 5_000)], after: 201)
    #expect(work.waiting.isEmpty)
    #expect(work.moving == [.upload])
    #expect(work.state.isDone)
  }

  @Test func checksCountAlsoWhileSeeding() {
    var work = TransferWork()
    var regular = transfer(.seeding, name: "regular")
    regular.check = CheckStatus(kind: .regular, progress: 0.4)
    look(&work, at: [regular])
    #expect(work.moving == [.check])
    #expect(work.isSeeding)
    // One that waits for another on the same drive is left to do, and one the person paused is like a paused transfer.
    regular.check = CheckStatus(kind: .regular, progress: 0.4, isWaiting: true)
    look(&work, at: [regular], after: 1)
    #expect(!work.isMoving)
    #expect(work.waiting == [.check])
    regular.check = CheckStatus(kind: .regular, progress: 0.4, isPaused: true)
    look(&work, at: [regular], after: 2)
    #expect(!work.isMoving)
    #expect(work.waiting.isEmpty)
  }
}
