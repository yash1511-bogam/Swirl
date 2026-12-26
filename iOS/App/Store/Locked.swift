import Foundation

/// Forwards progress from a background task to the main actor, throttled to whole percents.
final class ProgressRelay: Sendable {
  private let handler: @MainActor @Sendable (Double) -> Void
  private let last = Locked<Int>(-1)

  init(handler: @escaping @MainActor @Sendable (Double) -> Void) { self.handler = handler }

  func send(_ value: Double) {
    let percent = Int(value * 100)
    let changed = last.withLock { previous -> Bool in
      defer { previous = percent }
      return previous != percent
    }
    guard changed else { return }
    Task { @MainActor in handler(value) }
  }
}

/// A small lock-protected value usable from any thread.
final class Locked<Value: Sendable>: @unchecked Sendable {
  private var value: Value
  private let lock = NSLock()
  init(_ value: Value) { self.value = value }
  func withLock<R>(_ body: (inout Value) -> R) -> R {
    lock.lock()
    defer { lock.unlock() }
    return body(&value)
  }
}
