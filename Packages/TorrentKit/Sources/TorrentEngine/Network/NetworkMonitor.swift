#if os(Android)
import Android
#elseif os(Linux)
import CLinux
import Glibc
#else
import Darwin
#endif
import Foundation
import Network
import Synchronization

/// An address of this device on one of its networks.
public struct LocalAddress: Sendable, Hashable {
  /// The interface's name, such as `en0`.
  public var interface: String
  public var host: String

  public init(interface: String, host: String) {
    self.interface = interface
    self.host = host
  }

  public var family: AddressFamily { PeerAddress(host: host, port: 0).family }
}

/// This device's networks at one moment, as far as the engine cares.
public struct NetworkState: Sendable, Hashable {
  /// Whether there's a network at all. On Android, also whether the person lets transfers use this one.
  public var isAvailable = true
  /// Mobile data, or a hotspot that uses it.
  public var isExpensive = false
  /// The system is asked to save data.
  public var isConstrained = false
  /// The interfaces the system would use, the one it prefers first.
  public var interfaces: [NetworkInterface] = []
  /// The routers that traffic leaves through. Another one is another network, even when this device's address stayed.
  public var gateways: [String] = []
  /// The address that traffic to the internet leaves from now, for each kind of address there's a way for.
  public var outgoing: [AddressFamily: String] = [:]
  /// Every address of this device on a network, without the ones it only talks to itself with.
  public var addresses: Set<LocalAddress> = []

  public init() {}
}

/// The device's network or the policy changed.
public struct NetworkChange: Sendable {
  public enum Cause: Sendable, Hashable {
    /// Another network, other addresses, a VPN that went on or off, or no network.
    case device
    /// The policy's answers could be different now.
    case policy
  }

  public var cause: Cause
  public var old: NetworkState
  public var new: NetworkState

  public init(cause: Cause, old: NetworkState, new: NetworkState) {
    self.cause = cause
    self.old = old
    self.new = new
  }

  /// There was no network, and now there is.
  public var isRestored: Bool { !old.isAvailable && new.isAvailable }
  /// Others reach this device at another address now, or it's on another network: what trackers, DHT nodes and routers
  /// were told is out of date. What wasn't known before, such as the routers before Android first said which, isn't a move.
  public var hasMoved: Bool {
    guard old.isAvailable, new.isAvailable else { return false }
    if old.outgoing != new.outgoing { return true }
    if !old.gateways.isEmpty, old.gateways != new.gateways { return true }
    return !old.interfaces.isEmpty && old.interfaces.first?.name != new.interfaces.first?.name
  }
}

/// Watches this device's networks and tells when they change: another network, another address, a VPN, or none.
///
/// The system says when its path changes. Addresses can change without that, such as when a new one is handed out on
/// the same network, so they're also read again every minute.
final class NetworkMonitor: Sendable {
  static let recheck: DispatchTimeInterval = .seconds(60)

  private struct State {
    var current = NetworkState()
    /// The system's own descriptions of the interfaces, which a connection is bound with.
    var interfaces: [NWInterface] = []
    /// Tunnels that don't carry everything, such as some VPNs': they only show up when they're asked for.
    var tunnelInterfaces: [NWInterface] = []
    var monitor: NWPathMonitor?
    var tunnels: NWPathMonitor?
    var timer: (any DispatchSourceTimer)?
    var onChange: (@Sendable (NetworkState, NetworkState) -> Void)?
    var hasPath = false
  }

  private let state = Mutex(State())
  private let queue = DispatchQueue(label: "Swirl.path", qos: .utility)

  /// How things are now. Before the system first said anything, that there's a network.
  var current: NetworkState { state.withLock { $0.current } }

  /// Starts watching. `onChange` hears about every change after the first answer, which is how things are, not a change.
  /// Only if there's no network at the start is that said.
  func start(_ onChange: @escaping @Sendable (_ old: NetworkState, _ new: NetworkState) -> Void) {
    state.withLock { state in
      guard state.monitor == nil else { return }
      let monitor = NWPathMonitor()
      monitor.pathUpdateHandler = { [weak self] path in self?.update(path) }
      let timer = DispatchSource.makeTimerSource(queue: queue)
      timer.setEventHandler { [weak self] in self?.readAgain() }
      timer.schedule(deadline: .now() + Self.recheck, repeating: Self.recheck, leeway: .seconds(10))
      state.onChange = onChange
      state.monitor = monitor
      state.timer = timer
      monitor.start(queue: queue)
      timer.resume()
      #if !os(Android)
      // Only so that a policy can bind to one of them: what they change for everyone else, the main path says.
      let tunnels = NWPathMonitor(requiredInterfaceType: .other)
      tunnels.pathUpdateHandler = { [weak self] path in
        let interfaces = path.availableInterfaces
        self?.state.withLock { $0.tunnelInterfaces = interfaces }
      }
      state.tunnels = tunnels
      tunnels.start(queue: queue)
      #endif
    }
  }

  func stop() {
    state.withLock { state in
      state.monitor?.cancel()
      state.monitor = nil
      state.tunnels?.cancel()
      state.tunnels = nil
      state.timer?.cancel()
      state.timer = nil
      state.onChange = nil
    }
  }

  /// The system's interface for one the policy chose, if it's there now.
  func systemInterface(for interface: NetworkInterface) -> NWInterface? {
    state.withLock { state in (state.interfaces + state.tunnelInterfaces).first { $0.name == interface.name } }
  }

  private func update(_ path: NWPath) {
    let interfaces = path.availableInterfaces
    var new = NetworkState()
    new.isAvailable = path.status == .satisfied
    new.isExpensive = path.isExpensive
    new.isConstrained = path.isConstrained
    new.interfaces = interfaces.map { NetworkInterface($0) }
    new.gateways = path.gateways.compactMap { PeerAddress(endpoint: $0)?.host }
    new.readAddresses()
    publish(new, interfaces: interfaces)
  }

  private func readAgain() {
    guard var new = state.withLock({ $0.hasPath ? $0.current : nil }) else { return }
    new.readAddresses()
    publish(new, interfaces: nil)
  }

  private func publish(_ new: NetworkState, interfaces: [NWInterface]?) {
    let (old, onChange) = state.withLock { state -> (NetworkState?, (@Sendable (NetworkState, NetworkState) -> Void)?) in
      if let interfaces { state.interfaces = interfaces }
      let old = state.hasPath ? state.current : nil
      state.hasPath = true
      state.current = new
      return (old, state.onChange)
    }
    if let old {
      if old != new { onChange?(old, new) }
    } else if !new.isAvailable {
      onChange?(NetworkState(), new)
    }
  }
}

extension NetworkInterface {
  init(_ interface: NWInterface) {
    let kind: Kind =
      switch interface.type {
      case .wifi: .wifi
      case .cellular: .cellular
      case .wiredEthernet: .wired
      case .loopback: .loopback
      default: .other
      }
    self.init(name: interface.name, index: interface.index, kind: kind)
  }
}

extension NetworkState {
  /// Reads this device's addresses as they are now.
  mutating func readAddresses() {
    addresses = Set(LocalAddresses.all())
    outgoing = [:]
    for family in AddressFamily.allCases {
      if let host = LocalAddresses.outgoing(family) { outgoing[family] = host }
    }
  }
}

/// This device's addresses, from the system.
enum LocalAddresses {
  /// Every address of an interface that's up, without loopback.
  static func all() -> [LocalAddress] {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0 else { return [] }
    defer { freeifaddrs(list) }
    // IFF_UP and IFF_LOOPBACK, which have these values on every system.
    let up: UInt32 = 0x1, loopback: UInt32 = 0x8
    var found: [LocalAddress] = []
    var cursor = list
    while let entry = cursor, found.count < 256 {
      cursor = entry.pointee.ifa_next
      let flags = UInt32(entry.pointee.ifa_flags)
      guard flags & up != 0, flags & loopback == 0, let raw = entry.pointee.ifa_addr, let name = entry.pointee.ifa_name,
        let address = PeerAddress(socketAddress: raw)
      else { continue }
      found.append(LocalAddress(interface: String(cString: name), host: address.host))
    }
    return found
  }

  /// The address that traffic to the internet would leave from, for one kind of address, or nil if there's no way.
  ///
  /// The system is asked for the route to an address that's only for examples. Connecting a datagram socket sends
  /// nothing, so nothing ever goes there.
  static func outgoing(_ family: AddressFamily) -> String? {
    let fd = socket(family == .ipv6 ? AF_INET6 : AF_INET, Int32(SOCK_DGRAM), Int32(IPPROTO_UDP))
    guard fd >= 0 else { return nil }
    defer { _ = close(fd) }
    guard let (target, length) = UDPSocket.socketAddress(family, host: family == .ipv6 ? "2001:db8::1" : "192.0.2.1", port: 9) else {
      return nil
    }
    let connected = withUnsafePointer(to: target) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, length) } }
    guard connected == 0 else { return nil }
    var local = sockaddr_storage()
    var size = socklen_t(MemoryLayout<sockaddr_storage>.size)
    return withUnsafeMutablePointer(to: &local) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) == 0 ? PeerAddress(socketAddress: $0)?.host : nil }
    }
  }
}
