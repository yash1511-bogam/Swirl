#if !os(Android)
#if os(Linux)
import Glibc
#else
import Darwin
#endif
import Foundation
import Network
import Synchronization

/// Tells the router which interfaces there are, whenever that changes, on Apple's systems and on Linux. They call VPNs' tunnels `.other`,
/// like other virtual interfaces and without saying more, so what counts is what an interface looks like: a tunnel with an
/// address beyond its own link. The person can pick one where that leaves it unclear.
final class InterfaceWatcher: Sendable {
  typealias Report = @Sendable ([DeviceInterface], [String: NWInterface]) -> Void

  private let queue = DispatchQueue(label: "Swirl.route.interfaces", qos: .utility)
  private let general = NWPathMonitor()
  /// Tunnels that don't carry everything only show up when they're asked for.
  private let tunnels = NWPathMonitor(requiredInterfaceType: .other)
  private let latest = Mutex<(general: NWPath?, tunnels: NWPath?)>((nil, nil))
  private let report: Report

  init(report: @escaping Report) { self.report = report }

  func start() {
    general.pathUpdateHandler = { [weak self] path in self?.update { $0.general = path } }
    tunnels.pathUpdateHandler = { [weak self] path in self?.update { $0.tunnels = path } }
    general.start(queue: queue)
    tunnels.start(queue: queue)
  }

  func stop() {
    general.cancel()
    tunnels.cancel()
  }

  private func update(_ change: (inout (general: NWPath?, tunnels: NWPath?)) -> Void) {
    let paths = latest.withLock { latest in
      change(&latest)
      return latest
    }
    guard let general = paths.general else { return }
    var known: [String: NWInterface] = [:]
    for interface in (paths.tunnels?.availableInterfaces ?? []) + general.availableInterfaces { known[interface.name] = interface }
    report(Self.read(known, primary: general.availableInterfaces.first?.name), known)
  }

  /// The interfaces with their addresses and flags, as the system lists them.
  static func read(_ known: [String: NWInterface], primary: String?) -> [DeviceInterface] {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0, let first = list else { return [] }
    defer { freeifaddrs(list) }
    var found: [String: DeviceInterface] = [:]
    var next: UnsafeMutablePointer<ifaddrs>? = first
    while let entry = next {
      next = entry.pointee.ifa_next
      guard let raw = entry.pointee.ifa_name else { continue }
      let name = String(cString: raw), flags = Int32(bitPattern: entry.pointee.ifa_flags)
      var interface =
        found[name]
        ?? DeviceInterface(
          name: name, index: Int(if_nametoindex(name)), medium: medium(name, flags, known[name]?.type),
          isUp: flags & Flags.up != 0 && flags & Flags.running != 0, isPointToPoint: flags & Flags.pointToPoint != 0, addresses: [],
          isDefault: name == primary)
      if let address = entry.pointee.ifa_addr, let ip = NumericAddress(socketAddress: address) { interface.addresses.append(ip) }
      found[name] = interface
    }
    return found.values.sorted { $0.name < $1.name }
  }

  static func medium(_ name: String, _ flags: Int32, _ type: NWInterface.InterfaceType?) -> DeviceInterface.Medium {
    switch type {
    case .wifi?: return .wifi
    case .wiredEthernet?: return .wired
    case .cellular?: return .cellular
    case .loopback?: return .loopback
    default:
      if flags & Flags.loopback != 0 { return .loopback }
      let prefix = String(name.prefix { $0.isLetter })
      return flags & Flags.pointToPoint != 0 || DeviceInterface.tunnelNames.contains(prefix) ? .tunnel : .other
    }
  }

  /// IFF_UP, IFF_LOOPBACK, IFF_POINTOPOINT and IFF_RUNNING of <net/if.h>, which have these values on every system but aren't
  /// imported as numbers everywhere.
  enum Flags {
    static let up: Int32 = 0x1, loopback: Int32 = 0x8, pointToPoint: Int32 = 0x10, running: Int32 = 0x40
  }
}
#endif
