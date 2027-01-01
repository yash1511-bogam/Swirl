#if os(Android)
import Android
#else
import CLinux
import Glibc
#endif
import Foundation

public struct IPv4Address: Hashable, Sendable {
  public let rawValue: Data
  public init?(_ data: Data) {
    guard data.count == 4 else { return nil }
    rawValue = Data(data)
  }
  public static let loopback = IPv4Address(Data([127, 0, 0, 1]))!
}

public struct IPv6Address: Hashable, Sendable {
  public let rawValue: Data
  public init?(_ data: Data) {
    guard data.count == 16 else { return nil }
    rawValue = Data(data)
  }
  /// The IPv4 address inside one such as ::ffff:192.0.2.1, which is how a socket for both sees IPv4.
  public var asIPv4: IPv4Address? {
    rawValue.prefix(10).allSatisfy { $0 == 0 } && rawValue[10] == 0xFF && rawValue[11] == 0xFF ? IPv4Address(Data(rawValue.suffix(4))) : nil
  }
}

public enum NWEndpoint: Hashable, Sendable {
  case hostPort(host: Host, port: Port)

  public enum Host: Hashable, Sendable, ExpressibleByStringLiteral {
    case ipv4(IPv4Address)
    case ipv6(IPv6Address)
    case name(String, NWInterface?)

    public init(_ text: String) {
      var four = in_addr(), six = in6_addr()
      if inet_pton(AF_INET, text, &four) == 1 {
        self = .ipv4(IPv4Address(withUnsafeBytes(of: &four) { Data($0) })!)
      } else if inet_pton(AF_INET6, text, &six) == 1 {
        self = .ipv6(IPv6Address(withUnsafeBytes(of: &six) { Data($0) })!)
      } else {
        self = .name(text, nil)
      }
    }
    public init(stringLiteral text: String) { self.init(text) }
  }

  public struct Port: Hashable, Sendable, ExpressibleByIntegerLiteral {
    public let rawValue: UInt16
    public init?(rawValue: UInt16) { self.rawValue = rawValue }
    public init(integerLiteral value: UInt16) { rawValue = value }
    public static let any = Port(rawValue: 0)!
  }
}

public enum NWError: Error, LocalizedError, Equatable, Sendable {
  case posix(Int32)
  case dns(Int32)

  public var errorDescription: String? {
    switch self {
    case .posix(let code): String(cString: strerror(code))
    case .dns(let code): String(cString: gai_strerror(code))
    }
  }
}

public enum NWProtocolTCP {
  public final class Options {
    public var noDelay = false
    /// Seconds, or 0 for the system's own limit.
    public var connectionTimeout = 0
    public var enableKeepalive = false
    public var keepaliveIdle = 0
    public init() {}
  }
}

public final class NWParameters {
  let isDatagram: Bool
  let options: NWProtocolTCP.Options
  public var requiredLocalEndpoint: NWEndpoint?
  /// The only network a connection may use, names included. See `AndroidNetwork` and `LinuxNetwork`.
  public var requiredInterface: NWInterface?

  /// - Parameter tls: Always nil. The engine's own connections aren't TLS.
  public init(tls: Never?, tcp: NWProtocolTCP.Options) {
    isDatagram = false
    options = tcp
  }
  private init(isDatagram: Bool) {
    self.isDatagram = isDatagram
    options = .init()
  }
  public static var tcp: NWParameters { NWParameters(isDatagram: false) }
  public static var udp: NWParameters { NWParameters(isDatagram: true) }
}

/// A socket address of either kind.
struct SocketAddress: Sendable {
  var storage = sockaddr_storage()
  var length = socklen_t(MemoryLayout<sockaddr_storage>.size)

  init() {}

  init(_ four: IPv4Address, _ port: UInt16) {
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    withUnsafeMutableBytes(of: &address.sin_addr) { $0.copyBytes(from: four.rawValue) }
    set(address)
  }

  init(_ six: IPv6Address, _ port: UInt16) {
    var address = sockaddr_in6()
    address.sin6_family = sa_family_t(AF_INET6)
    address.sin6_port = port.bigEndian
    withUnsafeMutableBytes(of: &address.sin6_addr) { $0.copyBytes(from: six.rawValue) }
    set(address)
  }

  private mutating func set<T>(_ address: T) {
    length = socklen_t(MemoryLayout<T>.size)
    withUnsafeMutableBytes(of: &storage) { target in withUnsafeBytes(of: address) { target.copyMemory(from: $0) } }
  }

  var family: Int32 { Int32(storage.ss_family) }

  var endpoint: NWEndpoint? {
    withUnsafeBytes(of: storage) { raw in
      switch family {
      case AF_INET:
        var address = raw.loadUnaligned(as: sockaddr_in.self)
        guard let host = IPv4Address(withUnsafeBytes(of: &address.sin_addr) { Data($0) }) else { return nil }
        return .hostPort(host: .ipv4(host), port: .init(rawValue: UInt16(bigEndian: address.sin_port))!)
      case AF_INET6:
        var address = raw.loadUnaligned(as: sockaddr_in6.self)
        guard let host = IPv6Address(withUnsafeBytes(of: &address.sin6_addr) { Data($0) }) else { return nil }
        return .hostPort(host: .ipv6(host), port: .init(rawValue: UInt16(bigEndian: address.sin6_port))!)
      default: return nil
      }
    }
  }

  func use<R>(_ body: (UnsafePointer<sockaddr>, socklen_t) -> R) -> R {
    withUnsafePointer(to: storage) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, length) } }
  }
  mutating func fill<R>(_ body: (UnsafeMutablePointer<sockaddr>, UnsafeMutablePointer<socklen_t>) -> R) -> R {
    var size = socklen_t(MemoryLayout<sockaddr_storage>.size)
    defer { length = size }
    return withUnsafeMutablePointer(to: &storage) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, &size) } }
  }

  /// Looks a host up. It can take a while.
  /// - Parameter interface: Whose network's name servers to ask, and no others.
  static func resolve(_ endpoint: NWEndpoint, on interface: NWInterface? = nil) -> Result<[SocketAddress], NWError> {
    guard case .hostPort(let host, let port) = endpoint else { return .success([]) }
    switch host {
    case .ipv4(let four): return .success([SocketAddress(four, port.rawValue)])
    case .ipv6(let six): return .success([SocketAddress(six, port.rawValue)])
    case .name(let name, _):
      var hints = addrinfo()
      hints.ai_family = AF_UNSPEC
      hints.ai_socktype = Int32(SOCK_STREAM)
      hints.ai_flags = AI_ADDRCONFIG
      var list: UnsafeMutablePointer<addrinfo>?
      #if os(Android)
      let code =
        if let interface {
          AndroidNetwork.getaddrinfo(name, String(port.rawValue), &hints, &list, on: interface)
        } else {
          getaddrinfo(name, String(port.rawValue), &hints, &list)
        }
      #else
      // The system's lookup can't be bound to an interface, so a bound one asks the name servers itself.
      if let interface { return LinuxNameLookup.addresses(of: name, port: port.rawValue, on: interface) }
      let code = getaddrinfo(name, String(port.rawValue), &hints, &list)
      #endif
      guard code == 0 else { return .failure(.dns(code)) }
      defer { freeaddrinfo(list) }
      var addresses: [SocketAddress] = []
      var next = list
      while let entry = next {
        if let raw = entry.pointee.ai_addr {
          var address = SocketAddress()
          address.length = entry.pointee.ai_addrlen
          withUnsafeMutableBytes(of: &address.storage) {
            $0.copyMemory(from: UnsafeRawBufferPointer(start: raw, count: min(Int(entry.pointee.ai_addrlen), $0.count)))
          }
          addresses.append(address)
        }
        next = entry.pointee.ai_next
      }
      // Most peers and trackers are on IPv4, and phones often have IPv6 in name only.
      return .success(addresses.filter { $0.family == AF_INET } + addresses.filter { $0.family == AF_INET6 })
    }
  }
}
