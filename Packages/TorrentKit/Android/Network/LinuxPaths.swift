#if os(Linux)
import CLinux
import Dispatch
import Foundation
import Glibc

/// Watches Linux's networks for `NWPathMonitor`, as Apple's systems and Android's app do themselves: netlink says when an
/// interface, an address or a route changes, and then the path is read anew from the interfaces and the routing tables.
/// Without netlink, which some containers don't allow, it looks every few seconds instead. Everything happens on its queue.
final class LinuxPaths: @unchecked Sendable {
  static let shared = LinuxPaths()

  private let queue = DispatchQueue(label: "Swirl.paths", qos: .utility)
  private var isStarted = false, isPending = false
  private var source: (any DispatchSourceRead)?
  private var timer: (any DispatchSourceTimer)?
  private var last: Snapshot?

  /// Starts watching, once, and reports what there is at once.
  func start() {
    queue.async { [self] in
      guard !isStarted else { return }
      isStarted = true
      let fd = swirl_netlink_open()
      if fd >= 0 {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.drain(fd) }
        source.setCancelHandler { close(fd) }
        self.source = source
        source.resume()
      }
      check()
      // Netlink drops messages when too many come at once, so it also looks now and then.
      let every = DispatchTimeInterval.seconds(fd >= 0 ? 30 : 5)
      let timer = DispatchSource.makeTimerSource(queue: queue)
      timer.schedule(deadline: .now() + every, repeating: every, leeway: .seconds(1))
      timer.setEventHandler { [weak self] in self?.check() }
      self.timer = timer
      timer.resume()
    }
  }

  /// What changed doesn't matter, only that something did: it's all read anew.
  private func drain(_ fd: Int32) {
    var buffer = [UInt8](repeating: 0, count: 16_384)
    while buffer.withUnsafeMutableBytes({ recv(fd, $0.baseAddress, $0.count, 0) }) > 0 {}
    guard !isPending else { return }
    isPending = true
    // Changes come in groups, such as an address and then its routes: a look a moment later sees them all.
    queue.asyncAfter(deadline: .now() + .milliseconds(300)) { [weak self] in
      self?.isPending = false
      self?.check()
    }
  }

  private func check() {
    let snapshot = Snapshot.read()
    guard snapshot != last else { return }
    last = snapshot
    NWPathMonitor.report(snapshot.path)
  }

  /// What the path is made of. Another address on the same interface counts as a change too.
  struct Snapshot: Equatable {
    struct Link: Equatable {
      var name: String
      var index: Int
      var type: NWInterface.InterfaceType
      var addresses: [String]
    }

    /// Up, with an address, and not the loopback.
    var links: [Link] = []
    /// The interfaces with a default route, the one with the lowest metric first.
    var defaults: [String] = []
    var gateways: [String] = []

    var path: NWPath {
      let ordered = defaults.compactMap { name in links.first { $0.name == name } } + links.filter { !defaults.contains($0.name) }
      let interfaces = ordered.map { NWInterface(name: $0.name, index: $0.index, type: $0.type, networkHandle: 0) }
      // Link-local addresses alone reach nothing beyond the cable.
      let isUsable = links.contains { $0.addresses.contains { !$0.hasPrefix("fe80:") && !$0.hasPrefix("169.254.") } }
      return NWPath(
        status: isUsable ? .satisfied : .unsatisfied, availableInterfaces: interfaces, isExpensive: interfaces.first?.type == .cellular,
        gateways: gateways.map { .hostPort(host: NWEndpoint.Host($0), port: .any) })
    }

    static func read() -> Snapshot {
      var snapshot = Snapshot()
      snapshot.links = readLinks()
      let four = routes("/proc/net/route", Self.ipv4Route), six = routes("/proc/net/ipv6_route", Self.ipv6Route)
      let known = Set(snapshot.links.map(\.name))
      for route in (four + six).sorted(by: { $0.metric < $1.metric }) where known.contains(route.interface) {
        if !snapshot.defaults.contains(route.interface) { snapshot.defaults.append(route.interface) }
        if let gateway = route.gateway, !snapshot.gateways.contains(gateway) { snapshot.gateways.append(gateway) }
      }
      snapshot.gateways = Array(snapshot.gateways.prefix(8))
      return snapshot
    }

    private static func readLinks() -> [Link] {
      var list: UnsafeMutablePointer<ifaddrs>?
      guard getifaddrs(&list) == 0, let first = list else { return [] }
      defer { freeifaddrs(first) }
      var found: [Link] = []
      var cursor: UnsafeMutablePointer<ifaddrs>? = first
      // IFF_UP, IFF_RUNNING and IFF_LOOPBACK.
      let up: UInt32 = 0x1, running: UInt32 = 0x40, loopback: UInt32 = 0x8
      while let entry = cursor, found.count < 256 {
        cursor = entry.pointee.ifa_next
        let flags = entry.pointee.ifa_flags
        guard let raw = entry.pointee.ifa_name, flags & up != 0, flags & running != 0, flags & loopback == 0,
          let address = entry.pointee.ifa_addr, let text = Self.text(address)
        else { continue }
        let name = String(cString: raw)
        if let index = found.firstIndex(where: { $0.name == name }) {
          if found[index].addresses.count < 32 { found[index].addresses.append(text) }
        } else {
          found.append(Link(name: name, index: Int(if_nametoindex(name)), type: kind(of: name), addresses: [text]))
        }
      }
      return found.sorted { $0.name < $1.name }
    }

    private static func text(_ address: UnsafeMutablePointer<sockaddr>) -> String? {
      var buffer = [CChar](repeating: 0, count: 64)
      let family = Int32(address.pointee.sa_family)
      let written: UnsafePointer<CChar>? =
        switch family {
        case AF_INET: address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { inet_ntop(AF_INET, &$0.pointee.sin_addr, &buffer, 64) }
        case AF_INET6: address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { inet_ntop(AF_INET6, &$0.pointee.sin6_addr, &buffer, 64) }
        default: nil
        }
      return written == nil ? nil : String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// What the system says the interface is. Tunnels, bridges and containers' own interfaces are all `other`.
    private static func kind(of name: String) -> NWInterface.InterfaceType {
      let folder = "/sys/class/net/\(name)"
      if FileManager.default.fileExists(atPath: folder + "/wireless") || FileManager.default.fileExists(atPath: folder + "/phy80211") { return .wifi }
      if ["wwan", "rmnet", "ccmni"].contains(where: { name.hasPrefix($0) }) { return .cellular }
      let kind = (try? String(contentsOfFile: folder + "/type", encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
      // ARPHRD_ETHER with hardware behind it.
      if kind == "1", FileManager.default.fileExists(atPath: folder + "/device") { return .wiredEthernet }
      return .other
    }

    private struct Route {
      var interface: String
      var gateway: String?
      var metric: UInt32
    }

    private static func routes(_ path: String, _ parse: ([Substring]) -> Route?) -> [Route] {
      guard let file = FileHandle(forReadingAtPath: path) else { return [] }
      defer { try? file.close() }
      let text = String(decoding: (try? file.read(upToCount: 1 << 20)) ?? Data(), as: UTF8.self)
      return text.split(whereSeparator: \.isNewline).prefix(10_000).compactMap { parse($0.split { $0 == " " || $0 == "\t" }) }
    }

    /// A line of /proc/net/route: Iface, Destination, Gateway, Flags, RefCnt, Use, Metric, Mask, and so on, in hexadecimal and
    /// in the machine's byte order. A default route goes to 0 with the mask 0.
    private static func ipv4Route(_ fields: [Substring]) -> Route? {
      guard fields.count >= 8, let destination = UInt32(fields[1], radix: 16), let gateway = UInt32(fields[2], radix: 16),
        let flags = UInt32(fields[3], radix: 16), let metric = UInt32(fields[6]), let mask = UInt32(fields[7], radix: 16),
        destination == 0, mask == 0, flags & 0x1 != 0
      else { return nil }
      let bytes = withUnsafeBytes(of: gateway) { Array($0) }
      return Route(interface: String(fields[0]), gateway: flags & 0x2 != 0 ? bytes.map(String.init).joined(separator: ".") : nil, metric: metric)
    }

    /// A line of /proc/net/ipv6_route: destination and its length, source and its length, next hop, metric, references, use,
    /// flags and interface. Unreachable routes, as the loopback has, don't count.
    private static func ipv6Route(_ fields: [Substring]) -> Route? {
      guard fields.count >= 10, fields[0].allSatisfy({ $0 == "0" }), fields[1] == "00", let metric = UInt32(fields[5], radix: 16),
        let flags = UInt32(fields[8], radix: 16), flags & 0x1 != 0, flags & 0x0200 == 0, fields[9] != "lo", fields[4].count == 32
      else { return nil }
      let hop = fields[4]
      let gateway = hop.allSatisfy({ $0 == "0" }) ? nil : stride(from: 0, to: 32, by: 4).map { start in
        String(hop.dropFirst(start).prefix(4))
      }.joined(separator: ":")
      return Route(interface: String(fields[9]), gateway: gateway, metric: metric)
    }
  }
}
#endif
