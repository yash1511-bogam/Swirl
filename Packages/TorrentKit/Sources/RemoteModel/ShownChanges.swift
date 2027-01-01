import Foundation

/// Changes this device made to what a paired server shows besides its transfers, such as its feeds, uploads and cloud
/// connections (the apps' ServerMirror.swift), on top of the server's own state. The same rules as `PendingChanges`: a change
/// shows from the moment it's made, goes at once when the server refuses, stays for `PendingChanges.grace` after the server
/// said yes, since the state that shows it can come a moment later, and goes after `PendingChanges.patience` without an answer.
/// Time is given by whoever asks, so that its tests don't wait for it.
public struct ShownChanges<Value, Topic: Hashable> {
  public struct Change {
    public let id: Int
    /// What it changes, so that only those are shown again.
    public let topics: Set<Topic>
    public let made: Date
    /// When the server said it did it.
    public fileprivate(set) var confirmed: Date?
    fileprivate let apply: (inout Value) -> Void
  }

  public private(set) var changes: [Change] = []
  private var next = 1

  public init() {}

  public var isEmpty: Bool { changes.isEmpty }

  /// - Returns: The change's number, for its answer.
  public mutating func add(_ topics: Set<Topic>, at time: Date, _ apply: @escaping (inout Value) -> Void) -> Int {
    let id = next
    next += 1
    changes.append(Change(id: id, topics: topics, made: time, apply: apply))
    return id
  }

  /// The server did it: the change stays a little longer, until its state shows it.
  public mutating func confirm(_ id: Int, at time: Date) {
    guard let index = changes.firstIndex(where: { $0.id == id }) else { return }
    changes[index].confirmed = time
  }

  /// The server refused: the change goes, and what it covered shows the server's state again.
  /// - Returns: The topics it changed, which show something else now; none if it had gone already.
  @discardableResult
  public mutating func refuse(_ id: Int) -> Set<Topic> {
    guard let index = changes.firstIndex(where: { $0.id == id }) else { return [] }
    return changes.remove(at: index).topics
  }

  /// Drops the changes that the server confirmed a while ago, and those that never got an answer.
  public mutating func settle(at time: Date) {
    changes.removeAll { change in
      guard let confirmed = change.confirmed else { return time.timeIntervalSince(change.made) >= PendingChanges.patience }
      return time.timeIntervalSince(confirmed) >= PendingChanges.grace
    }
  }

  /// The server's state with every change on top, in the order they were made.
  public func shown(over value: Value) -> Value {
    var shown = value
    for change in changes { change.apply(&shown) }
    return shown
  }
}
