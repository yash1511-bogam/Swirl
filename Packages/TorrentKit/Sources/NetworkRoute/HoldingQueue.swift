import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A delegate that sometimes can't take any more, and whose sessions wait for it then with `holdingQueue`.
public protocol HoldingDelegate: URLSessionDelegate {
  var holdingQueue: HoldingQueue { get }
}

/// Where a session on Android and Linux calls its delegate, one call after the other, and what makes it wait.
///
/// There, holding a task (`suspend`) and letting it go on starts its request again from the beginning, and the same bytes come
/// twice. So the connection is held instead: FoundationNetworking puts every call into this queue from the one thread that
/// reads the connection. While that waits here, nothing is read, and the server has to wait as well.
public final class HoldingQueue: OperationQueue, @unchecked Sendable {
  private let condition = NSCondition()
  private var isHeld = false
  private var isOver = false
  /// The longest wait at a time. Then a little more is let in, so that the session doesn't take the connection for a dead one.
  static let longestWait: TimeInterval = 10

  public override init() {
    super.init()
    maxConcurrentOperationCount = 1
  }

  /// Holds what reads the connection, or lets it go on.
  public func hold(_ held: Bool) {
    condition.lock()
    isHeld = held
    if !held { condition.broadcast() }
    condition.unlock()
  }

  /// Nothing waits here from now on, so that the session can end.
  public func end() {
    condition.lock()
    isOver = true
    condition.broadcast()
    condition.unlock()
  }

  public override func addOperation(_ block: @escaping @Sendable () -> Void) {
    super.addOperation(block)
    let latest = Date(timeIntervalSinceNow: Self.longestWait)
    condition.lock()
    while isHeld, !isOver, condition.wait(until: latest) {}
    condition.unlock()
  }

  /// The queue for a session with this delegate: its own on Android and Linux, if it has one, and the session's elsewhere.
  public static func forSession(of delegate: any URLSessionDelegate) -> OperationQueue? {
    #if canImport(Darwin)
    nil
    #else
    (delegate as? any HoldingDelegate)?.holdingQueue
    #endif
  }
}
