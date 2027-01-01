import Foundation
import TorrentCore
import TorrentEngine

/// A change of transfers that this device asked a server for. It's shown at once, as the server will show it, and taken back
/// if the server refuses, so a slow line doesn't make every tap wait for an answer.
public enum TransferChange: Sendable, Hashable {
  case pause, resume, stop, forceStart, recheck, remove
  /// A label more and one less, whatever else each transfer has.
  case relabel(adding: String?, removing: String?)
  case labels([String])
  case priority(TransferPriority)
  case sequential(Bool)
  case name(String)
  case limits(download: Int?, upload: Int?)
  case ratioLimit(Double?)
  /// Both seeding goals at once, as `torrent.setSeedingGoals` sets them.
  case seedingGoals(ratio: Double?, minutes: Int?)
  case superSeeding(Bool)
  /// To this place in the queue, as `TorrentSession.moveInQueue` does it.
  case queue(to: Int)

  /// The transfer as it looks once the server did it.
  func applied(to snapshot: TorrentSnapshot) -> TorrentSnapshot {
    var t = snapshot
    switch self {
    case .pause:
      if t.activity != .stopped { t.activity = .paused }
      Self.halt(&t)
    case .stop:
      t.activity = .stopped
      Self.halt(&t)
    case .resume, .forceStart:
      if [.paused, .stopped, .error].contains(t.activity) {
        t.activity = !t.hasMetadata ? .fetchingMetadata : (t.isComplete ? .seeding : .downloading)
        t.errorMessage = nil
      }
      if self == .forceStart { t.isForceStarted = true }
    case .recheck:
      t.activity = .checking
      t.checkProgress = 0
    case .remove, .queue: break
    case .relabel(let adding, let removing):
      if let removing { t.labels.removeAll { $0 == removing } }
      if let adding, !t.labels.contains(adding) { t.labels.append(adding) }
    case .labels(let labels): t.labels = labels
    case .priority(let priority): t.priority = priority
    case .sequential(let on): t.isSequential = on
    case .name(let name): t.name = name
    case .limits(let download, let upload):
      t.downloadLimit = download
      t.uploadLimit = upload
    case .ratioLimit(let ratio): t.ratioLimit = ratio
    case .seedingGoals(let ratio, let minutes):
      t.ratioLimit = ratio
      t.seedTimeLimitMinutes = minutes
    case .superSeeding(let on): t.isSuperSeeding = on
    }
    return t
  }

  /// Whether the server's own state shows it already, so it needn't be shown on top any more.
  func isShown(in t: TorrentSnapshot) -> Bool {
    switch self {
    case .pause: t.activity == .paused || t.activity == .stopped
    case .stop: t.activity == .stopped
    case .resume: t.activity != .paused && t.activity != .stopped
    case .forceStart: t.isForceStarted
    case .recheck: t.activity == .checking || t.check != nil
    // While the server still lists it, it isn't gone; the order is only known as a whole.
    case .remove, .queue: false
    case .relabel(let adding, let removing): adding.map { t.labels.contains($0) } != false && removing.map { !t.labels.contains($0) } != false
    case .labels(let labels): t.labels == labels
    case .priority(let priority): t.priority == priority
    case .sequential(let on): t.isSequential == on
    case .name(let name): t.name == name
    case .limits(let download, let upload): t.downloadLimit == download && t.uploadLimit == upload
    case .ratioLimit(let ratio): t.ratioLimit == ratio
    case .seedingGoals(let ratio, let minutes): t.ratioLimit == ratio && t.seedTimeLimitMinutes == minutes
    case .superSeeding(let on): t.isSuperSeeding == on
    }
  }

  private static func halt(_ t: inout TorrentSnapshot) {
    t.downloadRate = 0
    t.uploadRate = 0
    t.eta = nil
  }
}

/// The changes that a server hasn't shown yet in its state, in the order they were made.
///
/// A change is shown from the moment it's made. When the server refuses, it goes at once. When the server says yes, it stays
/// until the server's state shows it too, or for `grace`, since the state that follows an answer can come a moment later. One
/// that never gets an answer goes after `patience`.
public struct PendingChanges: Sendable, Hashable {
  public struct Change: Sendable, Hashable, Identifiable {
    public let id: Int
    public let change: TransferChange
    public let torrents: [TorrentID]
    public let made: Date
    /// When the server said it did it.
    public fileprivate(set) var confirmed: Date?
  }

  public static let grace: TimeInterval = 5
  public static let patience: TimeInterval = 120

  public private(set) var changes: [Change] = []
  private var next = 1

  public init() {}

  public var isEmpty: Bool { changes.isEmpty }

  /// - Returns: The change's number, for its answer.
  public mutating func add(_ change: TransferChange, on torrents: [TorrentID], at time: Date) -> Int {
    let id = next
    next += 1
    changes.append(Change(id: id, change: change, torrents: torrents, made: time))
    return id
  }

  /// The server did it. With its state at hand, a change that it shows already goes now.
  public mutating func confirm(_ id: Int, at time: Date, server: [TorrentSnapshot]?) {
    guard let index = changes.firstIndex(where: { $0.id == id }) else { return }
    changes[index].confirmed = time
    if let server { settle(with: server, at: time) }
  }

  /// The server refused, or the call didn't get through: the transfers look as the server has them again.
  public mutating func refuse(_ id: Int) { changes.removeAll { $0.id == id } }

  /// Drops what the server's state shows now, what it confirmed long enough ago, and what never got an answer.
  public mutating func settle(with server: [TorrentSnapshot], at time: Date) {
    guard !changes.isEmpty else { return }
    let byID = Dictionary(server.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    changes.removeAll { change in
      guard let confirmed = change.confirmed else { return time.timeIntervalSince(change.made) >= Self.patience }
      if time.timeIntervalSince(confirmed) >= Self.grace { return true }
      // A transfer that isn't there any more has nothing left to show.
      return change.torrents.allSatisfy { id in byID[id].map { change.change.isShown(in: $0) } ?? true }
    }
  }

  /// When `settle` drops something next, with nothing new from the server.
  public var nextSettlement: Date? {
    changes.map { $0.confirmed.map { $0.addingTimeInterval(Self.grace) } ?? $0.made.addingTimeInterval(Self.patience) }.min()
  }

  /// The server's transfers with every change on top.
  public func applied(to torrents: [TorrentSnapshot]) -> [TorrentSnapshot] {
    guard !changes.isEmpty else { return torrents }
    var list = torrents
    var index = Self.index(list)
    var removed = Set<TorrentID>()
    for change in changes {
      switch change.change {
      case .remove: removed.formUnion(change.torrents)
      case .queue(let position):
        list = Self.move(change.torrents, to: position, in: list)
        index = Self.index(list)
      default:
        for id in change.torrents {
          if let position = index[id] { list[position] = change.change.applied(to: list[position]) }
        }
      }
    }
    if !removed.isEmpty { list.removeAll { removed.contains($0.id) } }
    return list
  }

  /// One transfer with its changes on top, or nil once it's being removed.
  public func applied(to snapshot: TorrentSnapshot) -> TorrentSnapshot? {
    var t = snapshot
    for change in changes where change.torrents.contains(t.id) {
      switch change.change {
      case .remove: return nil
      // The queue only changes as a whole: the list shows it.
      case .queue: continue
      default: t = change.change.applied(to: t)
      }
    }
    return t
  }

  private static func index(_ list: [TorrentSnapshot]) -> [TorrentID: Int] {
    Dictionary(list.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
  }

  /// The same as the session does with its order: the moved ones keep theirs, and go before what's at `position` now.
  static func move(_ ids: [TorrentID], to position: Int, in list: [TorrentSnapshot]) -> [TorrentSnapshot] {
    let moving = Set(ids)
    var order = list.sorted { $0.queuePosition < $1.queuePosition }
    let moved = order.filter { moving.contains($0.id) }
    guard !moved.isEmpty else { return list }
    order.removeAll { moving.contains($0.id) }
    order.insert(contentsOf: moved, at: min(max(position, 0), order.count))
    var positions: [TorrentID: Int] = [:]
    for (place, torrent) in order.enumerated() { positions[torrent.id] = place }
    return list.map { torrent in
      var t = torrent
      t.queuePosition = positions[t.id] ?? t.queuePosition
      return t
    }
  }
}
