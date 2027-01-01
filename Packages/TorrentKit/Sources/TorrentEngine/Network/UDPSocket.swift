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

/// The system's `close`, for places where a method has the same name.
private func closeFile(_ fd: Int32) { _ = close(fd) }

/// A non-blocking UDP socket driven by a dispatch read source, for IPv4 or for IPv6.
///
/// The DHT, UDP trackers and Local Peer Discovery exchange datagrams with many endpoints from one bound
/// port, which maps directly onto a BSD datagram socket. Reads are event-driven, so an idle
/// socket costs no CPU. `NetworkFactory` makes them, and `UDPMultiplexer` shares one between several users.
final class UDPSocket: @unchecked Sendable {
  /// What became of a datagram that was to be sent.
  enum Outcome: Sendable, Equatable {
    /// The system took it.
    case sent
    /// It's gone, as if it had been lost on the way: no room right now, a closed socket, an address that isn't one.
    case dropped
    /// There's no way to that address from here: no network of its kind, or no route.
    case unreachable
  }

  private let fd: Int32
  private let source: DispatchSourceRead
  /// Also held while sending, so that nothing is sent once the descriptor may belong to something else.
  private let closed = Mutex(false)
  /// Empty once the system has let go of the socket and its port.
  private let finished: DispatchGroup
  let family: AddressFamily
  let localPort: UInt16
  /// Which of this device's addresses each sender last wrote to, for an IPv6 socket on all of them, so that answers leave
  /// from it (`PacketInfo`). Nil where the system doesn't say, or the socket has one address only.
  private let arrivals: Locked<PacketArrivals>?

  enum SocketError: Error, CustomStringConvertible {
    case system(String, Int32)
    var description: String {
      switch self {
      case .system(let call, let code): "\(call) failed: \(String(cString: strerror(code)))"
      }
    }
  }

  /// - Parameters:
  ///   - port: Port to bind, or 0 for an ephemeral port.
  ///   - address: One of this device's addresses to bind to, such as for PCP over IPv6, or nil for all of them.
  ///   - reuse: Allow other sockets to bind the same port (required for multicast listeners).
  ///   - family: The kind of address. An IPv6 socket never takes IPv4, which has a socket of its own.
  ///   - largest: Datagrams with more bytes than this are dropped before anyone sees them.
  ///   - interface: The only interface the socket may use. If it can't be bound to it, there's no socket.
  ///   - oversized: Called for each datagram that was dropped for being too large.
  init(
    port: UInt16, address: String? = nil, reuse: Bool = false, family: AddressFamily = .ipv4, largest: Int = 65_535, interface: NWInterface? = nil,
    queue: DispatchQueue, oversized: (@Sendable () -> Void)? = nil, handler: @escaping @Sendable (Data, PeerAddress) -> Void
  ) throws {
    let fd = socket(family == .ipv6 ? AF_INET6 : AF_INET, Int32(SOCK_DGRAM), Int32(IPPROTO_UDP))
    guard fd >= 0 else { throw SocketError.system("socket", errno) }
    var yes: Int32 = 1
    if reuse {
      setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
      setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
    }
    if family == .ipv6 {
      setsockopt(fd, Int32(IPPROTO_IPV6), IPV6_V6ONLY, &yes, socklen_t(MemoryLayout<Int32>.size))
    }
    // The system says which address each datagram came to, so that the answer leaves from it rather than from its choice.
    var learnsAddresses = false
    if family == .ipv6, address == nil {
      learnsAddresses = setsockopt(fd, Int32(IPPROTO_IPV6), PacketInfo.receiveOption, &yes, socklen_t(MemoryLayout<Int32>.size)) == 0
    }
    var bufferSize: Int32 = 1 << 20
    setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &bufferSize, socklen_t(MemoryLayout<Int32>.size))
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
    if let interface {
      let code = Self.keep(fd, to: interface, family: family)
      guard code == 0 else {
        closeFile(fd)
        throw SocketError.system("bind to \(interface.name)", code)
      }
    }

    guard let (address, length) = UDPSocket.socketAddress(family, host: address, port: port) else {
      closeFile(fd)
      throw SocketError.system("bind", EINVAL)
    }
    let bound = withUnsafePointer(to: address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) }
    }
    guard bound == 0 else {
      let code = errno
      closeFile(fd)
      throw SocketError.system("bind", code)
    }
    var actual = sockaddr_storage()
    var actualLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
    let named: PeerAddress? = withUnsafeMutablePointer(to: &actual) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &actualLength) == 0 ? PeerAddress(socketAddress: $0) : nil }
    }
    localPort = named?.port ?? port
    self.fd = fd
    self.family = family
    let arrivals = learnsAddresses ? Locked(PacketArrivals()) : nil
    self.arrivals = arrivals
    let finished = DispatchGroup()
    self.finished = finished

    let limit = max(largest, 1)
    source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
    source.setEventHandler {
      // One byte more than anyone may send: a datagram that fills it was too large, and the system cut the rest off.
      var buffer = [UInt8](repeating: 0, count: limit + 1)
      var control = [UInt8](repeating: 0, count: arrivals == nil ? 0 : PacketInfo.receiveSpace)
      while true {
        var from = sockaddr_storage()
        var info: PacketInfo?
        let count: Int
        if arrivals != nil {
          let received = PacketInfo.receive(fd, into: &buffer, from: &from, control: &control)
          count = received.count
          info = received.info
        } else {
          var fromLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
          count = withUnsafeMutablePointer(to: &from) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
              recvfrom(fd, &buffer, buffer.count, 0, $0, &fromLength)
            }
          }
        }
        guard count > 0 else { break }
        guard count <= limit else {
          oversized?()
          continue
        }
        guard let sender = withUnsafePointer(to: from, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { PeerAddress(socketAddress: $0) } })
        else { continue }
        if let info, info.isUnicast { arrivals?.withLock { $0.note(info, from: sender) } }
        handler(Data(buffer[0..<count]), sender)
      }
    }
    finished.enter()
    source.setCancelHandler {
      closeFile(fd)
      finished.leave()
    }
    source.resume()
  }

  /// Keeps the socket to one interface, as the policy asks. Returns the system's error, or 0.
  static func keep(_ fd: Int32, to interface: NWInterface, family: AddressFamily) -> Int32 {
    #if os(Android)
    // Android binds to the network the interface belongs to, as its connections are.
    return AndroidNetwork.bind(fd, to: interface)
    #elseif os(Linux)
    return LinuxNetwork.bind(fd, to: interface)
    #else
    var index = UInt32(clamping: interface.index)
    let result: Int32
    if family == .ipv6 {
      result = setsockopt(fd, Int32(IPPROTO_IPV6), IPV6_BOUND_IF, &index, socklen_t(MemoryLayout<UInt32>.size))
    } else {
      result = setsockopt(fd, Int32(IPPROTO_IP), IP_BOUND_IF, &index, socklen_t(MemoryLayout<UInt32>.size))
    }
    return result == 0 ? 0 : errno
    #endif
  }

  /// A socket address of one kind, for binding (no host) or for sending to.
  static func socketAddress(_ family: AddressFamily, host: String?, port: UInt16) -> (sockaddr_storage, socklen_t)? {
    var storage = sockaddr_storage()
    switch family {
    case .ipv4:
      var address = sockaddr_in()
      #if canImport(Darwin)
      address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
      #endif
      address.sin_family = sa_family_t(AF_INET)
      address.sin_port = port.bigEndian
      if let host {
        guard let bytes = IPv4Bytes(host) else { return nil }
        address.sin_addr = in_addr(
          s_addr: (UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[2]) << 8 | UInt32(bytes[3])).bigEndian)
      }
      withUnsafeMutableBytes(of: &storage) { target in withUnsafeBytes(of: address) { target.copyMemory(from: $0) } }
      return (storage, socklen_t(MemoryLayout<sockaddr_in>.size))
    case .ipv6:
      var address = sockaddr_in6()
      #if canImport(Darwin)
      address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
      #endif
      address.sin6_family = sa_family_t(AF_INET6)
      address.sin6_port = port.bigEndian
      if let host {
        // An address that only counts on one network says which one behind a `%`, as a number or as the interface's name.
        let parts = host.split(separator: "%", maxSplits: 1)
        guard let numbers = parts.first, inet_pton(AF_INET6, String(numbers), &address.sin6_addr) == 1 else { return nil }
        if parts.count == 2 { address.sin6_scope_id = UInt32(parts[1]) ?? if_nametoindex(String(parts[1])) }
      }
      withUnsafeMutableBytes(of: &storage) { target in withUnsafeBytes(of: address) { target.copyMemory(from: $0) } }
      return (storage, socklen_t(MemoryLayout<sockaddr_in6>.size))
    }
  }

  /// - Parameters:
  ///   - interface: For multicast, the interface it leaves through (Local Peer Discovery calls out on each network).
  ///   - dontFragment: For uTP's packet-size probes (RFC 8899): a datagram too large for the way is lost, rather than cut
  ///     into fragments that arrive anyway and make the size look right.
  @discardableResult
  func send(_ data: Data, to destination: PeerAddress, via interface: MulticastInterface? = nil, dontFragment: Bool = false) -> Outcome {
    guard !data.isEmpty else { return .dropped }
    guard destination.isIPv6 == (family == .ipv6) else { return .unreachable }
    guard let (address, length) = Self.socketAddress(family, host: destination.host, port: destination.port) else { return .dropped }
    let fd = self.fd
    let family = self.family
    // An answer leaves from the address it was asked at. What goes to a group leaves as its interface says.
    let arrivals = interface == nil ? self.arrivals : nil
    let source = arrivals?.withLock { $0.info(for: destination) }
    let code: Int32? = closed.withLock { isClosed in
      guard !isClosed else { return nil }
      // Under the same lock as every send, so that no other datagram leaves through the interface chosen for this one.
      if let interface { Self.chooseMulticastInterface(fd, interface, family: family) }
      // The same for the bit: it's set for this datagram alone, and the DHT's messages never leave with it.
      let restore = dontFragment ? Self.forbidFragments(fd, family: family) : nil
      defer { if let restore { Self.restoreFragments(fd, family: family, restore) } }
      return data.withUnsafeBytes { raw -> Int32 in
        if let source {
          let code = source.send(fd, raw, to: address, length: length)
          // The address can be gone by now, such as a temporary one that expired. Then the system picks one after all.
          guard [EADDRNOTAVAIL, EINVAL, ENETUNREACH, EHOSTUNREACH].contains(code) else { return code }
          arrivals?.withLock { $0.forget(destination) }
        }
        return withUnsafePointer(to: address) {
          $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            sendto(fd, raw.baseAddress!, raw.count, 0, $0, length) < 0 ? errno : 0
          }
        }
      }
    }
    guard let code else { return .dropped }
    switch code {
    case 0: return .sent
    case ENETUNREACH, EHOSTUNREACH, ENETDOWN, EHOSTDOWN, EADDRNOTAVAIL, EAFNOSUPPORT: return .unreachable
    // Too large for this device's own link: lost, as a probe that's too large is meant to be.
    default: return .dropped
    }
  }

  // The options' numbers, which the system's headers don't all show to Swift (Darwin's IPV6_DONTFRAG needs
  // __APPLE_USE_RFC_3542). They're the kernels' own and don't change: Darwin's, and Linux's, which Android has too.
  #if canImport(Darwin)
  private static let ipDontFragment: Int32 = 28  // IP_DONTFRAG
  private static let ipv6DontFragment: Int32 = 62  // IPV6_DONTFRAG
  #else
  private static let ipMTUDiscover: Int32 = 10  // IP_MTU_DISCOVER
  private static let ipv6MTUDiscover: Int32 = 23  // IPV6_MTU_DISCOVER
  /// IP_PMTUDISC_PROBE and IPV6_PMTUDISC_PROBE: the bit is set, and the path's size that the system knows doesn't cut it up.
  private static let discoveryProbe: Int32 = 3
  #endif

  /// Sets the don't-fragment bit for what's sent next, and returns what to set back afterwards, or nil if it couldn't be set.
  private static func forbidFragments(_ fd: Int32, family: AddressFamily) -> Int32? {
    let (level, option, on) = fragmentOption(family)
    var previous: Int32 = 0
    var size = socklen_t(MemoryLayout<Int32>.size)
    guard getsockopt(fd, level, option, &previous, &size) == 0 else { return nil }
    var value = on
    guard setsockopt(fd, level, option, &value, socklen_t(MemoryLayout<Int32>.size)) == 0 else { return nil }
    return previous
  }

  private static func restoreFragments(_ fd: Int32, family: AddressFamily, _ previous: Int32) {
    let (level, option, _) = fragmentOption(family)
    var value = previous
    setsockopt(fd, level, option, &value, socklen_t(MemoryLayout<Int32>.size))
  }

  /// The level, the option and its value for "don't fragment" on this kind of socket.
  private static func fragmentOption(_ family: AddressFamily) -> (level: Int32, option: Int32, on: Int32) {
    #if canImport(Darwin)
    return family == .ipv6 ? (Int32(IPPROTO_IPV6), ipv6DontFragment, 1) : (Int32(IPPROTO_IP), ipDontFragment, 1)
    #else
    return family == .ipv6 ? (Int32(IPPROTO_IPV6), ipv6MTUDiscover, discoveryProbe) : (Int32(IPPROTO_IP), ipMTUDiscover, discoveryProbe)
    #endif
  }

  /// Joins `group` on one interface, or on the system's choice of one, for either kind of address. What goes to the group
  /// stays on the local network, and this device doesn't hear its own.
  func joinMulticastGroup(_ group: String, on interface: MulticastInterface? = nil) throws {
    guard family == .ipv4 else { return try joinMulticastGroup6(group, on: interface) }
    guard let bytes = IPv4Bytes(group) else { return }
    var request = ip_mreq()
    request.imr_multiaddr = in_addr(
      s_addr: (UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[2]) << 8 | UInt32(bytes[3])).bigEndian)
    request.imr_interface = Self.ipv4Address(interface?.address)
    guard setsockopt(fd, Int32(IPPROTO_IP), IP_ADD_MEMBERSHIP, &request, socklen_t(MemoryLayout<ip_mreq>.size)) == 0 else {
      throw SocketError.system("IP_ADD_MEMBERSHIP", errno)
    }
    var loop: UInt8 = 0
    setsockopt(fd, Int32(IPPROTO_IP), IP_MULTICAST_LOOP, &loop, socklen_t(MemoryLayout<UInt8>.size))
    var ttl: UInt8 = 1
    setsockopt(fd, Int32(IPPROTO_IP), IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<UInt8>.size))
  }

  private func joinMulticastGroup6(_ group: String, on interface: MulticastInterface?) throws {
    var address = in6_addr()
    guard inet_pton(AF_INET6, group, &address) == 1 else { return }
    // An ipv6_mreq: the group's 16 bytes, then the interface's number, whose field has another name on each system.
    var request = [UInt8](repeating: 0, count: 20)
    withUnsafeBytes(of: address) { request.replaceSubrange(0..<16, with: $0) }
    withUnsafeBytes(of: interface?.index ?? 0) { request.replaceSubrange(16..<20, with: $0) }
    #if os(Android) || os(Linux)
    let join = Int32(IPV6_ADD_MEMBERSHIP)
    #else
    let join = Int32(IPV6_JOIN_GROUP)
    #endif
    let result = request.withUnsafeBytes { setsockopt(fd, Int32(IPPROTO_IPV6), join, $0.baseAddress, socklen_t($0.count)) }
    guard result == 0 else { throw SocketError.system("IPV6_JOIN_GROUP", errno) }
    var loop: UInt32 = 0
    setsockopt(fd, Int32(IPPROTO_IPV6), IPV6_MULTICAST_LOOP, &loop, socklen_t(MemoryLayout<UInt32>.size))
    var hops: Int32 = 1
    setsockopt(fd, Int32(IPPROTO_IPV6), IPV6_MULTICAST_HOPS, &hops, socklen_t(MemoryLayout<Int32>.size))
  }

  /// Which interface multicast leaves through: IPv4 names it by its address, IPv6 by its number.
  private static func chooseMulticastInterface(_ fd: Int32, _ interface: MulticastInterface, family: AddressFamily) {
    switch family {
    case .ipv4:
      var address = ipv4Address(interface.address)
      setsockopt(fd, Int32(IPPROTO_IP), IP_MULTICAST_IF, &address, socklen_t(MemoryLayout<in_addr>.size))
    case .ipv6:
      var index = interface.index
      setsockopt(fd, Int32(IPPROTO_IPV6), IPV6_MULTICAST_IF, &index, socklen_t(MemoryLayout<UInt32>.size))
    }
  }

  private static func ipv4Address(_ host: String?) -> in_addr {
    guard let host, let bytes = IPv4Bytes(host) else { return in_addr(s_addr: 0) }
    return in_addr(s_addr: (UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[2]) << 8 | UInt32(bytes[3])).bigEndian)
  }

  /// The address that answers to `sender` leave from, if the system said which one it wrote to.
  func answerAddress(for sender: PeerAddress) -> String? { arrivals?.withLock { $0.info(for: sender) }?.address }

  func close() {
    let already = closed.withLock { value -> Bool in
      defer { value = true }
      return value
    }
    if !already { source.cancel() }
  }

  /// Closes the socket and returns once the system has let go of its port, so that the port can be taken again.
  func shut() async {
    close()
    let finished = self.finished
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      finished.notify(queue: .global(qos: .utility)) { continuation.resume() }
    }
  }

  deinit { close() }
}
