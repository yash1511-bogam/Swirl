import Foundation
import Observation
import TorrentEngine

/// All the work there is on this device, as one list: what really moves now, and what's left without moving. Keeping a
/// device awake goes by it on every system, and so does "When everything is done" on a Mac, so that both count the same.
///
/// Each kind says itself when it starts and ends: torrents in the session's updates (`TransferWork`), with what the engine
/// does with files besides, such as checking, moving and unpacking them, and changing many transfers at once; video and
/// audio; web downloads, also while one that's done is put in its folder and unpacked; files on their way to the cloud,
/// which only wait while the conditions hold them back; and folders kept in step with the cloud. A kind counts once, however
/// many parts of it there are, and a step that hands work to another part, such as a copy to the cloud after a transfer
/// finished, counts with that part. Another kind of work comes in with `watch`.
@Observable
@MainActor
final class WorkMonitor {
  /// What moves now, what's left, and whether torrents are offered to others.
  private(set) var state = WorkState()
  /// Whether `state` is known: it's being watched, and this device's library has been read. Until then nothing counts as
  /// done, so that nothing happens because of what isn't known yet.
  private(set) var isKnown = false

  @ObservationIgnored private let store: TorrentStore
  @ObservationIgnored private var torrents = TransferWork()
  /// The torrents and the engine's work on files as `torrents` last took them in. Other changes don't say anything new
  /// about them.
  @ObservationIgnored private var seen: (torrents: [TorrentSnapshot], work: SessionWork)?
  /// What else can move, from `watch`.
  @ObservationIgnored private var others: [(kind: WorkState.Kind, isMoving: @MainActor () -> Bool)] = []
  @ObservationIgnored private var isWatching = false
  /// Goes up whenever watching starts again, so that only the newest watch carries on.
  @ObservationIgnored private var generation = 0
  @ObservationIgnored private var lapse: (at: ContinuousClock.Instant, task: Task<Void, Never>)?

  init(store: TorrentStore) {
    self.store = store
  }

  /// Starts watching the torrents, and the other kinds of work as far as the store has them.
  func start() {
    guard !isWatching else { return }
    isWatching = true
    observe()
  }

  /// Something else that can move. `isMoving` is asked again whenever anything it read has changed, so it should only read
  /// observable state, and answer at once.
  func watch(_ kind: WorkState.Kind, isMoving: @escaping @MainActor () -> Bool) {
    others.append((kind: kind, isMoving: isMoving))
    if isWatching { observe() }
  }

  func stop() {
    isWatching = false
    generation += 1
    lapse?.task.cancel()
    lapse = nil
    if state != WorkState() { state = WorkState() }
    if isKnown { isKnown = false }
  }

  // MARK: Watching

  private func observe() {
    generation += 1
    let current = generation
    let now = withObservationTracking { look() } onChange: { [weak self] in
      Task { @MainActor [weak self] in
        guard let self, self.isWatching, self.generation == current else { return }
        self.observe()
      }
    }
    publish(now)
  }

  /// What there is now, and whether that's known. Whatever it reads is watched while it runs in `observe`.
  private func look() -> (state: WorkState, isKnown: Bool) {
    // This device's own torrents, also while a paired server's are shown.
    let update = store.localUpdate
    var work = WorkState()
    for other in others where other.isMoving() { work.add(other.kind, moving: true) }
    if let media = store.media {
      work.add(.media, moving: media.items.contains(where: \.isRunning), waiting: media.items.contains { $0.isActive && !$0.isRunning })
    }
    if let web = store.web {
      // Files from the web also wait for their turn, and one that's done is put in its folder and unpacked first.
      work.add(.web, moving: web.isMoving, waiting: web.downloads.contains { $0.isActive && !$0.state.isRunning })
    }
    // One with a problem waits until it's tried again, and none moves while the conditions hold them all back.
    if let uploads = store.uploads, uploads.items.contains(where: { $0.problem == nil }) {
      work.add(.cloud, moving: !uploads.isHeld, waiting: uploads.isHeld)
    }
    if let sync = store.sync { work.add(.sync, moving: sync.isSyncing) }
    // Samples for pictures aren't anything to stay awake for, and nothing is done while they're shown.
    guard !store.isShowingSamples else { return (WorkState(), false) }
    if let update {
      if seen?.torrents != update.torrents || seen?.work != update.work {
        seen = (update.torrents, update.work)
        torrents.update(update)
      } else {
        torrents.look()
      }
    }
    work.moving.formUnion(torrents.moving)
    work.waiting.formUnion(torrents.waiting)
    work.isSeeding = torrents.isSeeding
    // Web downloads are read in after the start, and until then some could be missing.
    return (work, update != nil && store.web?.hasLoaded != false)
  }

  private func publish(_ new: (state: WorkState, isKnown: Bool)) {
    if new.state != state { state = new.state }
    if new.isKnown != isKnown { isKnown = new.isKnown }
    // Nothing may be heard of the torrents for a while, so what counts now is looked at again when it would lapse.
    let lapses = isWatching ? torrents.lapses : nil
    guard lapses != lapse?.at else { return }
    lapse?.task.cancel()
    lapse = nil
    guard let lapses else { return }
    let task = Task { [weak self] in
      try? await Task.sleep(until: lapses, clock: .continuous)
      guard !Task.isCancelled, let self, self.isWatching else { return }
      self.lapse = nil
      self.publish(self.look())
    }
    lapse = (lapses, task)
  }
}

extension KeepAwake {
  /// The choice, as it's shown on every device.
  var title: String {
    switch self {
    case .whileTransferring: String(localized: "While downloading or uploading")
    case .alsoWhileSeeding: String(localized: "Also while seeding")
    case .never: String(localized: "Never")
    }
  }

  /// One of `batteryLevels`, as it's shown: how far a battery may run down while the device is kept awake.
  static func batteryTitle(_ level: Int) -> String {
    switch level {
    case ...0: String(localized: "At any charge")
    case 100...: String(localized: "Never")
    default: String(localized: "Above \(level) percent")
    }
  }
}
