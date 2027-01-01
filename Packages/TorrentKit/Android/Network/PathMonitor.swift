import Dispatch
import Foundation
import Synchronization

/// The network apps use now, as Android says it (`app.network`).
public struct NWPath: Sendable {
  public enum Status: Sendable { case satisfied, unsatisfied }
  public let status: Status
  /// The interface of the network in use. Android has one default network for apps.
  public let availableInterfaces: [NWInterface]
  /// Metered, such as mobile data.
  public let isExpensive: Bool
  /// Android's data saver.
  public let isConstrained: Bool
  /// The routers of the network in use.
  public let gateways: [NWEndpoint]

  public init(
    status: Status, availableInterfaces: [NWInterface] = [], isExpensive: Bool = false, isConstrained: Bool = false, gateways: [NWEndpoint] = []
  ) {
    self.status = status
    self.availableInterfaces = availableInterfaces
    self.isExpensive = isExpensive
    self.isConstrained = isConstrained
    self.gateways = gateways
  }

  public func usesInterfaceType(_ type: NWInterface.InterfaceType) -> Bool { availableInterfaces.first?.type == type }
}

/// Whether there's a network, and which. Android tells the app, and the app calls `report`; on Linux, `LinuxPaths` watches
/// the system and reports. As on Apple's systems, the handler hears of it on the queue the monitor was started on.
public final class NWPathMonitor: Sendable {
  private static let shared = Mutex<(path: NWPath, watching: [ObjectIdentifier: NWPathMonitor])>((NWPath(status: .satisfied), [:]))
  private let handler = Mutex<(@Sendable (NWPath) -> Void)?>(nil)
  private let queue = Mutex<DispatchQueue?>(nil)
  /// Only interfaces of this kind, as Apple's monitor for one kind has.
  private let required: NWInterface.InterfaceType?

  public init() { required = nil }

  public init(requiredInterfaceType type: NWInterface.InterfaceType) { required = type }

  public var pathUpdateHandler: (@Sendable (NWPath) -> Void)? {
    get { handler.withLock { $0 } }
    set { handler.withLock { $0 = newValue } }
  }

  public func start(queue: DispatchQueue) {
    self.queue.withLock { $0 = queue }
    let path = Self.shared.withLock { shared in
      shared.watching[ObjectIdentifier(self)] = self
      return shared.path
    }
    queue.async { self.tell(path) }
    #if os(Linux)
    LinuxPaths.shared.start()
    #endif
  }

  public func cancel() { Self.shared.withLock { _ = $0.watching.removeValue(forKey: ObjectIdentifier(self)) } }

  /// Only whether there's a network, without saying which.
  public static func report(isAvailable: Bool) { report(NWPath(status: isAvailable ? .satisfied : .unsatisfied)) }

  /// The network in use now. Every report counts, also one of the same kind: another network can have other addresses.
  public static func report(_ path: NWPath) {
    let watching = shared.withLock { shared in
      shared.path = path
      return Array(shared.watching.values)
    }
    for monitor in watching {
      if let queue = monitor.queue.withLock({ $0 }) { queue.async { monitor.tell(path) } } else { monitor.tell(path) }
    }
  }

  private func tell(_ path: NWPath) {
    var path = path
    if let required {
      let interfaces = path.availableInterfaces.filter { $0.type == required }
      path = NWPath(
        status: interfaces.isEmpty ? .unsatisfied : path.status, availableInterfaces: interfaces, isExpensive: path.isExpensive,
        isConstrained: path.isConstrained, gateways: path.gateways)
    }
    handler.withLock { $0 }?(path)
  }
}
