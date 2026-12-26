import Dispatch
import Foundation
import Synchronization

public struct NWPath: Sendable {
  public enum Status: Sendable { case satisfied, unsatisfied }
  public let status: Status
}

/// Whether there's a network. Android tells the app, and the app calls `report`.
public final class NWPathMonitor: Sendable {
  private static let shared = Mutex<(isAvailable: Bool, watching: [ObjectIdentifier: NWPathMonitor])>((true, [:]))
  private let handler = Mutex<(@Sendable (NWPath) -> Void)?>(nil)

  public init() {}

  public var pathUpdateHandler: (@Sendable (NWPath) -> Void)? {
    get { handler.withLock { $0 } }
    set { handler.withLock { $0 = newValue } }
  }

  public func start(queue: DispatchQueue) {
    let isAvailable = Self.shared.withLock { shared in
      shared.watching[ObjectIdentifier(self)] = self
      return shared.isAvailable
    }
    queue.async { self.tell(isAvailable) }
  }

  public func cancel() { Self.shared.withLock { _ = $0.watching.removeValue(forKey: ObjectIdentifier(self)) } }

  public static func report(isAvailable: Bool) {
    let watching = shared.withLock { shared in
      shared.isAvailable = isAvailable
      return Array(shared.watching.values)
    }
    for monitor in watching { monitor.tell(isAvailable) }
  }

  private func tell(_ isAvailable: Bool) { handler.withLock { $0 }?(NWPath(status: isAvailable ? .satisfied : .unsatisfied)) }
}
