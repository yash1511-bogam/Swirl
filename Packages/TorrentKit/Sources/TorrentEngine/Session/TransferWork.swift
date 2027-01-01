import Foundation
import Synchronization

/// Whether there's anything among the torrents worth keeping a device awake for, and anything left that "When everything
/// is done" waits for: data that's really moving, rather than transfers that only wait or seed, and what the engine does
/// with files besides, such as checking, moving and unpacking them, or changing many transfers at once.
///
/// `ActiveTransfers` is what the icons show, and a download is in it for as long as it's wanted, also one that hasn't found
/// anyone to load from in days. This looks closer, and remembers when each torrent last got or gave something.
public struct TransferWork: Sendable {
  /// How long a torrent that gets or gives nothing still counts. Peers come and go, and a computer that went to sleep in
  /// such a break wouldn't finish. A download that has only just started gets as long to find someone.
  public static let patience: Duration = .seconds(2 * 60)
  /// The same for a download that's passed on to somewhere else. While its pieces are sent there, none arrive, and what
  /// has all arrived is still on its way. How far the sending is can't be seen from here, so this is a guess at how long it takes.
  public static let destinationPatience: Duration = .seconds(15 * 60)
  /// How long work on files still counts without news of it. The session says that it goes on about once a minute
  /// (`BusyWork.beatInterval`), so this only ends it for an engine that has stopped answering.
  public static let busyPatience: Duration = .seconds(5 * 60)

  /// What moves among the torrents: data arrives or leaves, they're being checked, their files are moved or unpacked, many
  /// are changed at once, or one stopped getting or giving data only a moment ago.
  public private(set) var moving: Set<WorkState.Kind> = []
  /// What's left among them without moving: downloads that wait for their turn or haven't got anything for a while, and
  /// checks that wait for another one or for the device to cool down.
  public private(set) var waiting: Set<WorkState.Kind> = []
  /// Torrents are offered to others, whether or not anyone takes them.
  public private(set) var isSeeding = false
  /// When the first of what counts now stops counting, unless something new comes by then. Nothing has to change for
  /// that, so it's when to look again. Nil if nothing counts.
  public private(set) var lapses: ContinuousClock.Instant?

  public var isMoving: Bool { !moving.isEmpty }
  public var state: WorkState { WorkState(moving: moving, waiting: waiting, isSeeding: isSeeding) }

  private struct Arrival {
    var last: ContinuousClock.Instant
    var patience: Duration
  }

  /// When each download last got something, and how long it's waited for.
  private var arrivals: [TorrentID: Arrival] = [:]
  /// When each running torrent last gave something to others.
  private var departures: [TorrentID: ContinuousClock.Instant] = [:]
  /// When a torrent was last seen being checked.
  private var checked: ContinuousClock.Instant?
  /// The downloads of the update before, to tell which have just started.
  private var downloading: Set<TorrentID> = []
  /// What the engine does with files, and when it last said so. Each piece of it ends when it does, so it needs no patience
  /// for breaks, only for an engine that has stopped answering.
  private var busy: (kinds: Set<WorkState.Kind>, said: ContinuousClock.Instant)?
  /// What the last update said is left without moving, besides downloads that have waited too long for data.
  private var left: Set<WorkState.Kind> = []

  public init() {}

  /// Takes in an update of the session: its torrents, and what it does with their files besides.
  public mutating func update(_ update: SessionUpdate, now: ContinuousClock.Instant = .now) {
    self.update(update.torrents, busy: update.work.kinds, now: now)
  }

  /// Takes in how the torrents are now.
  /// - Parameters:
  ///   - torrents: Every torrent there is. What isn't among them anymore doesn't count.
  ///   - busy: What the session does with files besides, from `SessionUpdate.work`.
  public mutating func update(_ torrents: [TorrentSnapshot], busy: Set<WorkState.Kind> = [], now: ContinuousClock.Instant = .now) {
    var downloads: [TorrentID: Duration] = [:]
    var running: Set<TorrentID> = []
    var isChecking = false
    var working = busy
    var left: Set<WorkState.Kind> = []
    isSeeding = false
    for torrent in torrents {
      switch torrent.activity {
      case .downloading, .fetchingMetadata:
        // With a notice nothing is sent on either: it waits until the destination can be reached again.
        let patience = torrent.destination != nil && torrent.notice == nil ? Self.destinationPatience : Self.patience
        downloads[torrent.id] = patience
        running.insert(torrent.id)
        // One that has only just started, or started again, is waited for as if it had just got something.
        if torrent.downloadRate >= 1 || !downloading.contains(torrent.id) {
          arrivals[torrent.id] = Arrival(last: now, patience: patience)
        } else {
          arrivals[torrent.id]?.patience = patience
        }
      case .seeding:
        isSeeding = true
        running.insert(torrent.id)
      // Its turn comes by itself, or once the conditions let it go.
      case .queuedForDownload: left.insert(.download)
      case .checking, .paused, .stopped, .queuedForSeeding, .error: break
      }
      // A check reads the files, also a regular one while the transfer seeds. One the person paused doesn't count, like a
      // paused transfer, and one that waits for another on the same drive, or for the device to cool down, is left to do.
      if let check = torrent.check {
        if !check.isPaused {
          if check.isWaiting { left.insert(.check) } else { isChecking = true }
        }
      } else if torrent.activity == .checking {
        isChecking = true
      }
      // What happens after it finished, while the engine does it. What the app does, such as a copy to the cloud, counts
      // with the app's own work, so that it isn't counted twice.
      if let kind = torrent.afterwards?.step?.work { working.insert(kind) }
      // Pieces also leave a download that gets nothing itself.
      if running.contains(torrent.id), torrent.uploadRate >= ActiveTransfers.minimumUploadRate { departures[torrent.id] = now }
    }
    // What was paused, failed, finished or removed isn't waited for.
    arrivals = arrivals.filter { downloads[$0.key] != nil }
    departures = departures.filter { running.contains($0.key) }
    downloading = Set(downloads.keys)
    checked = isChecking ? now : nil
    self.busy = working.isEmpty ? nil : (kinds: working, said: now)
    self.left = left
    look(at: now)
  }

  /// Looks again without anything new: what has waited long enough doesn't count anymore. Also when nothing is said for
  /// that long, such as by an engine that has stopped answering, so that nothing keeps a device awake for ever.
  public mutating func look(at now: ContinuousClock.Instant = .now) {
    arrivals = arrivals.filter { now - $0.value.last < $0.value.patience }
    departures = departures.filter { now - $0.value < Self.patience }
    if let checked, now - checked >= Self.patience { self.checked = nil }
    if let busy, now - busy.said >= Self.busyPatience { self.busy = nil }
    var moving = busy?.kinds ?? []
    if !arrivals.isEmpty { moving.insert(.download) }
    if !departures.isEmpty { moving.insert(.upload) }
    if checked != nil { moving.insert(.check) }
    self.moving = moving
    var waiting = left
    // A download that has got nothing for longer than it's waited for doesn't move, but is still left to do.
    if downloading.contains(where: { arrivals[$0] == nil }) { waiting.insert(.download) }
    self.waiting = waiting
    var ends = arrivals.values.map { $0.last + $0.patience } + departures.values.map { $0 + Self.patience }
    if let checked { ends.append(checked + Self.patience) }
    if let busy { ends.append(busy.said + Self.busyPatience) }
    lapses = ends.min()
  }
}

/// What the session does with files besides moving data, as an update says it: moving and unpacking them, and changing
/// many transfers at once. Checks and what happens after finishing are in the snapshots as well.
public struct SessionWork: Sendable, Hashable {
  /// What's under way now: `.move`, `.unpack` or `.batch`.
  public var kinds: Set<WorkState.Kind>
  /// Counts up about once a minute while anything is under way, so that an update says it goes on, also when nothing else
  /// has changed. Without such news, `TransferWork` stops counting it after a while.
  public var beat: Int

  public init(kinds: Set<WorkState.Kind> = [], beat: Int = 0) {
    self.kinds = kinds
    self.beat = beat
  }
}

/// The session's work on files while it goes on, for `SessionWork`. Each piece of work notes when it starts and when it
/// ends, with `TorrentSession.beginWork` and a `defer` with `endWork` right after, so that two at once are both counted,
/// and one that fails or is cancelled ends all the same.
final class BusyWork: Sendable {
  struct Token: Sendable, Hashable {
    fileprivate let number: UInt64
  }

  /// How often an update says that work goes on, while nothing else changes.
  static let beatInterval: Duration = .seconds(60)

  private struct State: Sendable {
    var next: UInt64 = 0
    var running: [UInt64: WorkState.Kind] = [:]
    var beat = 0
    var lastBeat = ContinuousClock.now
  }

  private let state = Mutex(State())

  func begin(_ kind: WorkState.Kind, at now: ContinuousClock.Instant = .now) -> Token {
    state.withLock { state -> Token in
      // The first beat comes a while after the work started.
      if state.running.isEmpty { state.lastBeat = now }
      state.next += 1
      state.running[state.next] = kind
      return Token(number: state.next)
    }
  }

  /// Ending a piece of work twice, or one that's unknown, changes nothing.
  func end(_ token: Token) {
    state.withLock { _ = $0.running.removeValue(forKey: token.number) }
  }

  /// What's under way, for the next update.
  func report(at now: ContinuousClock.Instant = .now) -> SessionWork {
    state.withLock { state -> SessionWork in
      guard !state.running.isEmpty else { return SessionWork() }
      if now - state.lastBeat >= Self.beatInterval {
        state.beat += 1
        state.lastBeat = now
      }
      return SessionWork(kinds: Set(state.running.values), beat: state.beat)
    }
  }
}

extension TorrentSession {
  /// Notes work on files that starts now, such as a move, and refreshes soon, so that the apps hear of it at once. Every
  /// call is followed by `defer { endWork(…) }`.
  func beginWork(_ kind: WorkState.Kind) -> BusyWork.Token {
    let token = busyWork.begin(kind)
    // Unlike a plain wake, this isn't lost while a refresh is under way: the loop refreshes again right after it.
    requestQueueUpdate()
    return token
  }

  /// The work has ended, also when it failed or was cancelled. What it held back may start now.
  func endWork(_ token: BusyWork.Token) {
    busyWork.end(token)
    requestQueueUpdate()
  }
}

extension AfterwardsStatus.Step {
  /// The work the engine does for this step once a transfer is finished. Nil for what the app does: a copy to the cloud
  /// counts with the uploads, and telling the person or running a Shortcut happens at once, or waits for the app to be open.
  var work: WorkState.Kind? {
    switch self {
    case .rename, .move: WorkState.Kind.move
    case .unpack: WorkState.Kind.unpack
    case .copyToCloud, .notify, .automation: nil
    }
  }
}
