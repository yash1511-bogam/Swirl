#if os(Linux)
import Foundation
import CLinux
import Glibc
import Synchronization

/// Announces Swirl Server in the home network as `_swirl._tcp` (Docs/REMOTE.md, "Finding servers"), with a small Multicast DNS
/// responder of its own (RFC 6762, RFC 6763) rather than Avahi's, which a container rarely has: it probes for its names, announces
/// them, answers questions about them, defends them, takes another name when one is taken, and says goodbye when it stops. With
/// Avahi on the same computer both answer, each for its own names, as the standard allows.
///
/// It only speaks on interfaces with an address of a home network (10/8, 172.16/12, 192.168/16, 169.254/16), only answers
/// questions from addresses on the same link, gives the addresses of the interface that asked, and sends nothing more than
/// once a second for the same question. What it reads has the limits of `DNS.parse`.
public final class ServiceAnnouncer: @unchecked Sendable {
  private enum Phase {
    case probing(sent: Int), announced, stopped
  }

  private enum Outgoing {
    case probe(first: Bool), announcement, goodbye
  }

  /// One interface it speaks on.
  private struct Interface: Equatable {
    var name: String
    var index: UInt32
    var four: [(address: [UInt8], mask: [UInt8])]
    var six: [[UInt8]]

    static func == (lhs: Interface, rhs: Interface) -> Bool {
      lhs.name == rhs.name && lhs.index == rhs.index && lhs.four.map(\.address) == rhs.four.map(\.address) && lhs.four.map(\.mask) == rhs.four.map(\.mask)
        && lhs.six == rhs.six
    }

    var addresses: [[UInt8]] { four.map(\.address) + six }
  }

  // Everything below is only used on `queue`.
  private let queue = DispatchQueue(label: "Swirl.remote.mdns", qos: .utility)
  private var service: MulticastService
  /// The names it began with, which every later try counts from.
  private let original: MulticastService
  private let renamed: @Sendable (String) -> Void
  private var four: (descriptor: SocketDescriptor, source: any DispatchSourceRead)?
  private var six: (descriptor: SocketDescriptor, source: any DispatchSourceRead)?
  private var interfaces: [Interface] = []
  private var phase = Phase.probing(sent: 0)
  private var attempt = 1
  private var conflicts = 0
  private var timer: DispatchWorkItem?
  private var isStarted = false
  /// When each answer last went to the group, by interface and question, to send it at most once a second.
  private var sent: [String: Date] = [:]
  private var buffer = [UInt8](repeating: 0, count: DNS.maximumPacket + 1)

  /// The name people see, as a DNS label: at most 63 bytes, without dots.
  public static func instanceName(_ name: String) -> String { MulticastService.instance(name) }

  /// - Parameters:
  ///   - name: What `instanceName` made of the server's name.
  ///   - key: The SHA-256 of the server's key, whose beginning names its host and is its TXT record's `id`.
  ///   - renamed: Told the new name after the home network had this one already.
  public init(name: String, port: UInt16, key: Data, renamed: @escaping @Sendable (String) -> Void) throws {
    let id = String(key.hex.prefix(16))
    let service = MulticastService(
      instance: Self.instanceName(name), host: "swirl-" + String(id.prefix(8)), port: port,
      text: [("v", RemoteProtocol.versions.map { String($0) }.joined(separator: ",")), ("id", id)])
    self.service = service
    original = service
    self.renamed = renamed
    var failure: (any Error)?
    do { four = try Self.open(family: AF_INET, queue: queue) } catch { failure = error }
    do { six = try Self.open(family: AF_INET6, queue: queue) } catch { failure = failure ?? error }
    guard four != nil || six != nil else { throw failure ?? SocketFailure("mDNS") }
  }

  deinit { closeSockets() }

  public func start() {
    queue.async { [self] in
      guard !isStarted, four != nil || six != nil else { return }
      isStarted = true
      for socket in [four, six].compactMap({ $0 }) {
        let descriptor = socket.descriptor.value
        socket.source.setEventHandler { [weak self] in self?.readable(descriptor) }
        socket.source.resume()
      }
      refreshInterfaces()
      // Probing begins after a moment of chance, so that several computers that start together don't collide (RFC 6762, 8.1).
      schedule(after: Double.random(in: 0...0.25)) { $0.probe() }
    }
  }

  /// Says goodbye, so that devices forget the service at once, and stops.
  public func stop() {
    queue.sync {
      if case .announced = phase { sendEverywhere(.goodbye) }
      phase = .stopped
      timer?.cancel()
      closeSockets()
    }
  }

  // MARK: Sockets

  private static func open(family: Int32, queue: DispatchQueue) throws -> (descriptor: SocketDescriptor, source: any DispatchSourceRead) {
    let descriptor = Glibc.socket(family, Int32(SOCK_DGRAM.rawValue) | Int32(SOCK_CLOEXEC.rawValue) | Int32(SOCK_NONBLOCK.rawValue), 0)
    guard descriptor >= 0 else { throw SocketFailure("mDNS socket", code: errno) }
    func set(_ level: Int32, _ option: Int32, _ value: Int32) {
      var value = value
      setsockopt(descriptor, level, option, &value, socklen_t(MemoryLayout<Int32>.size))
    }
    // Avahi and others listen on the same port.
    set(SOL_SOCKET, SO_REUSEADDR, 1)
    set(SOL_SOCKET, SO_REUSEPORT, 1)
    let result: Int32
    if family == AF_INET {
      var address = sockaddr_in()
      address.sin_family = sa_family_t(AF_INET)
      address.sin_port = MulticastService.port.bigEndian
      result = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
      var ttl: UInt8 = 255, loop: UInt8 = 0
      setsockopt(descriptor, Int32(IPPROTO_IP), IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<UInt8>.size))
      setsockopt(descriptor, Int32(IPPROTO_IP), IP_MULTICAST_LOOP, &loop, socklen_t(MemoryLayout<UInt8>.size))
      set(Int32(IPPROTO_IP), IP_TTL, 255)
    } else {
      set(Int32(IPPROTO_IPV6), IPV6_V6ONLY, 1)
      var address = sockaddr_in6()
      address.sin6_family = sa_family_t(AF_INET6)
      address.sin6_port = MulticastService.port.bigEndian
      result = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } }
      set(Int32(IPPROTO_IPV6), IPV6_MULTICAST_HOPS, 255)
      set(Int32(IPPROTO_IPV6), IPV6_MULTICAST_LOOP, 0)
      set(Int32(IPPROTO_IPV6), IPV6_UNICAST_HOPS, 255)
    }
    guard result == 0 else {
      let code = errno
      close(descriptor)
      throw SocketFailure("mDNS on port 5353", code: code)
    }
    let owned = SocketDescriptor(descriptor, sources: 1)
    let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
    source.setCancelHandler { owned.sourceEnded() }
    return (owned, source)
  }

  private func closeSockets() {
    for socket in [four, six].compactMap({ $0 }) where !socket.source.isCancelled {
      socket.source.cancel()
      // One that never ran has to, to finish its cancellation.
      if !isStarted { socket.source.resume() }
    }
    four = nil
    six = nil
  }

  /// The interfaces with an address of a home network, which join the group; a change is announced again.
  private func refreshInterfaces() {
    let found = Self.homeInterfaces()
    guard found != interfaces else { return }
    let added = found.filter { candidate in !interfaces.contains { $0.index == candidate.index } }
    for interface in added {
      if let four { Self.join(four.descriptor.value, interface: interface) }
      if let six { Self.join6(six.descriptor.value, index: interface.index) }
    }
    interfaces = found
    if case .announced = phase { announce(times: 2) }
  }

  private static func homeInterfaces() -> [Interface] {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0 else { return [] }
    defer { freeifaddrs(list) }
    var byName: [String: Interface] = [:]
    var order: [String] = []
    var next = list
    while let entry = next {
      next = entry.pointee.ifa_next
      // Up and able to send to groups, and not the computer itself (IFF_UP, IFF_LOOPBACK and IFF_MULTICAST of <net/if.h>).
      let flags = entry.pointee.ifa_flags
      guard flags & 0x1 != 0, flags & 0x8 == 0, flags & 0x1000 != 0, let address = entry.pointee.ifa_addr, let namePointer = entry.pointee.ifa_name else { continue }
      let name = String(cString: namePointer)
      var interface = byName[name] ?? Interface(name: name, index: if_nametoindex(namePointer), four: [], six: [])
      switch Int32(address.pointee.sa_family) {
      case AF_INET:
        let bytes = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { pointer in withUnsafeBytes(of: pointer.pointee.sin_addr) { [UInt8]($0) } }
        let mask = entry.pointee.ifa_netmask.map { pointer in
          pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin_addr) { [UInt8]($0) } }
        } ?? [255, 255, 255, 255]
        interface.four.append((bytes, mask))
      case AF_INET6:
        let bytes = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { pointer in withUnsafeBytes(of: pointer.pointee.sin6_addr) { [UInt8]($0) } }
        interface.six.append(bytes)
      default: continue
      }
      if byName[name] == nil { order.append(name) }
      byName[name] = interface
    }
    // Only home networks: a server in a data centre stays quiet towards its neighbours.
    return order.compactMap { byName[$0] }.filter { interface in interface.index > 0 && interface.four.contains { LocalNetwork.isPrivate($0.address) } }
      .map { interface in
        var home = interface
        home.four = interface.four.filter { LocalNetwork.isPrivate($0.address) }
        return home
      }
  }

  private static func join(_ descriptor: Int32, interface: Interface) {
    guard let own = interface.four.first?.address else { return }
    var request = ip_mreq()
    request.imr_multiaddr = in_addr(s_addr: UInt32(224 << 24 | 251).bigEndian)
    withUnsafeMutableBytes(of: &request.imr_interface) { $0.copyBytes(from: own) }
    setsockopt(descriptor, Int32(IPPROTO_IP), IP_ADD_MEMBERSHIP, &request, socklen_t(MemoryLayout<ip_mreq>.size))
  }

  private static func join6(_ descriptor: Int32, index: UInt32) {
    // An ipv6_mreq: ff02::fb, then the interface's number.
    var request = [UInt8](repeating: 0, count: 20)
    request[0] = 0xFF
    request[1] = 0x02
    request[15] = 0xFB
    withUnsafeBytes(of: index) { request.replaceSubrange(16..<20, with: $0) }
    _ = request.withUnsafeBytes { setsockopt(descriptor, Int32(IPPROTO_IPV6), Int32(IPV6_ADD_MEMBERSHIP), $0.baseAddress, socklen_t($0.count)) }
  }

  // MARK: Probing and announcing

  private func schedule(after seconds: Double, _ work: @escaping @Sendable (ServiceAnnouncer) -> Void) {
    timer?.cancel()
    let item = DispatchWorkItem { [weak self] in
      guard let self else { return }
      if case .stopped = self.phase { return }
      work(self)
    }
    timer = item
    queue.asyncAfter(deadline: .now() + seconds, execute: item)
  }

  private func probe() {
    guard case .probing(let sent) = phase else { return }
    guard sent < 3 else {
      phase = .announced
      announce(times: 2)
      return
    }
    sendEverywhere(.probe(first: sent == 0))
    phase = .probing(sent: sent + 1)
    schedule(after: 0.25) { $0.probe() }
  }

  /// Announces everything, `times` times, a second apart (RFC 6762, 8.3), and then looks at the interfaces now and then.
  private func announce(times: Int) {
    guard case .announced = phase else { return }
    sendEverywhere(.announcement)
    if times > 1 {
      schedule(after: 1) { $0.announce(times: times - 1) }
    } else {
      schedule(after: 30) { announcer in
        announcer.refreshInterfaces()
        announcer.keepWatching()
      }
    }
  }

  private func keepWatching() {
    schedule(after: 30) { announcer in
      announcer.refreshInterfaces()
      announcer.keepWatching()
    }
  }

  /// Sends to the group on every interface, each with its own addresses.
  private func sendEverywhere(_ kind: Outgoing) {
    for interface in interfaces {
      let message: DNS.Message
      switch kind {
      case .probe(let first): message = service.probe(interface.addresses, first: first)
      case .announcement: message = service.announcement(interface.addresses)
      case .goodbye: message = service.announcement(interface.addresses, goodbye: true)
      }
      multicast(DNS.encode(message), on: interface)
    }
  }

  private func multicast(_ packet: [UInt8], on interface: Interface) {
    if let four, let own = interface.four.first?.address {
      var chosen = in_addr()
      withUnsafeMutableBytes(of: &chosen) { $0.copyBytes(from: own) }
      setsockopt(four.descriptor.value, Int32(IPPROTO_IP), IP_MULTICAST_IF, &chosen, socklen_t(MemoryLayout<in_addr>.size))
      var group = sockaddr_in()
      group.sin_family = sa_family_t(AF_INET)
      group.sin_port = MulticastService.port.bigEndian
      group.sin_addr = in_addr(s_addr: UInt32(224 << 24 | 251).bigEndian)
      _ = packet.withUnsafeBytes { bytes in
        withUnsafePointer(to: &group) {
          $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            sendto(four.descriptor.value, bytes.baseAddress, bytes.count, Int32(MSG_NOSIGNAL), $0, socklen_t(MemoryLayout<sockaddr_in>.size))
          }
        }
      }
    }
    if let six, !interface.six.isEmpty {
      var index = interface.index
      setsockopt(six.descriptor.value, Int32(IPPROTO_IPV6), IPV6_MULTICAST_IF, &index, socklen_t(MemoryLayout<UInt32>.size))
      var group = sockaddr_in6()
      group.sin6_family = sa_family_t(AF_INET6)
      group.sin6_port = MulticastService.port.bigEndian
      withUnsafeMutableBytes(of: &group.sin6_addr) { $0.copyBytes(from: [0xFF, 0x02, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFB] as [UInt8]) }
      group.sin6_scope_id = interface.index
      _ = packet.withUnsafeBytes { bytes in
        withUnsafePointer(to: &group) {
          $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            sendto(six.descriptor.value, bytes.baseAddress, bytes.count, Int32(MSG_NOSIGNAL), $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
          }
        }
      }
    }
  }

  // MARK: Answering

  private func readable(_ descriptor: Int32) {
    // A burst is read in one go, but never more than a few packets before others get their turn.
    for _ in 0..<32 {
      var storage = sockaddr_storage()
      var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
      let count = buffer.withUnsafeMutableBytes { bytes in
        withUnsafeMutablePointer(to: &storage) {
          $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(descriptor, bytes.baseAddress, bytes.count, 0, $0, &length) }
        }
      }
      guard count >= 0 else { return }
      // Larger than mDNS allows: it was cut, and isn't read.
      guard count <= DNS.maximumPacket, let source = Self.source(storage), let interface = link(of: source) else { continue }
      guard let message = try? DNS.parse(Array(buffer[..<count])) else { continue }
      received(message, from: source, storage: storage, length: length, on: interface)
    }
  }

  /// Where a packet came from: its address and port, and the interface number of an IPv6 link-local address.
  private static func source(_ storage: sockaddr_storage) -> (address: [UInt8], port: UInt16, scope: UInt32)? {
    var storage = storage
    switch Int32(storage.ss_family) {
    case AF_INET:
      return withUnsafeBytes(of: &storage) { raw in
        let address = raw.loadUnaligned(as: sockaddr_in.self)
        return (withUnsafeBytes(of: address.sin_addr) { [UInt8]($0) }, UInt16(bigEndian: address.sin_port), 0)
      }
    case AF_INET6:
      return withUnsafeBytes(of: &storage) { raw in
        let address = raw.loadUnaligned(as: sockaddr_in6.self)
        return (withUnsafeBytes(of: address.sin6_addr) { [UInt8]($0) }, UInt16(bigEndian: address.sin6_port), address.sin6_scope_id)
      }
    default: return nil
    }
  }

  /// The interface whose link the sender is on, or nil for anyone further away, who gets nothing (RFC 6762, section 11), and
  /// for this computer itself.
  private func link(of source: (address: [UInt8], port: UInt16, scope: UInt32)) -> Interface? {
    if interfaces.contains(where: { $0.addresses.contains(source.address) }) { return nil }
    if source.address.count == 4 {
      return interfaces.first { interface in
        interface.four.contains { own in zip(own.address, own.mask).enumerated().allSatisfy { index, pair in source.address[index] & pair.1 == pair.0 & pair.1 } }
      }
    }
    if LocalNetwork.isLinkLocal(source.address) { return interfaces.first { $0.index == source.scope } }
    return interfaces.first { interface in interface.six.contains { LocalNetwork.sharesPrefix($0, source.address, bits: 64) } }
  }

  private func received(
    _ message: DNS.Message, from source: (address: [UInt8], port: UInt16, scope: UInt32), storage: sockaddr_storage, length: socklen_t,
    on interface: Interface
  ) {
    var isProbing = false
    if case .probing = phase { isProbing = true }
    if case .stopped = phase { return }
    if service.conflicts(with: message, isProbing: isProbing) { return rename() }
    // While probing, the names aren't this side's yet.
    guard !message.isResponse, !isProbing, let result = service.answer(message, addresses: interface.addresses, sourcePort: source.port) else { return }
    let packet = DNS.encode(result.message)
    switch result.delivery {
    case .unicast:
      var target = storage
      let sender = descriptor(for: source.address)
      _ = packet.withUnsafeBytes { bytes in
        withUnsafePointer(to: &target) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(sender, bytes.baseAddress, bytes.count, Int32(MSG_NOSIGNAL), $0, length) } }
      }
    case .multicast:
      let key = "\(interface.index) \(result.message.answers.map { "\($0.name) \($0.type)" }.joined(separator: ","))"
      let now = Date()
      if let last = sent[key], now.timeIntervalSince(last) < 1 { return }
      sent[key] = now
      if sent.count > 1_024 { sent = sent.filter { now.timeIntervalSince($0.value) < 1 } }
      // Shared answers wait a little, so that answers from several responders come together (RFC 6762, section 6).
      let delay = Double.random(in: 0.02...0.12)
      queue.asyncAfter(deadline: .now() + delay) { [weak self] in
        guard let self, case .announced = self.phase else { return }
        self.multicast(packet, on: interface)
      }
    }
  }

  private func descriptor(for address: [UInt8]) -> Int32 { (address.count == 4 ? four : six)?.descriptor.value ?? -1 }

  /// Someone else has the name: the next one, probed again. After many, it waits longer between tries (RFC 6762, 8.1).
  private func rename() {
    if case .announced = phase { sendEverywhere(.goodbye) }
    conflicts += 1
    attempt += 1
    service = original.renamed(attempt: attempt)
    phase = .probing(sent: 0)
    let name = service.instance
    renamed(name)
    schedule(after: conflicts > 15 ? 5 : 0.25) { $0.probe() }
  }
}
#endif
