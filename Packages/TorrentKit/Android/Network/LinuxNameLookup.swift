#if os(Linux)
import CLinux
import Foundation
import Glibc

/// Looks a name up through one interface only, for connections that may use no other: Linux's own lookup can't be bound,
/// so this asks the system's name servers itself, over a socket bound to the interface. `/etc/hosts` comes first, as with the
/// system. A name server on this computer itself, such as systemd-resolved's 127.0.0.53, can't be reached through another
/// interface: then the ones that systemd-resolved says it uses are asked instead, and without any, nothing is.
enum LinuxNameLookup {
  /// How long one name server has for one answer, and the whole lookup.
  static let perAnswer = Duration.seconds(2), total = Duration.seconds(8)
  /// The files it reads are the system's own, but a damaged one doesn't get to fill the memory.
  static let fileLimit = 1 << 20

  static func addresses(of name: String, port: UInt16, on interface: NWInterface) -> Result<[SocketAddress], NWError> {
    guard NameQuery.normalized(name) != nil else { return .failure(.dns(EAI_NONAME)) }
    let listed = NameQuery.hostsAddresses(of: name, in: read("/etc/hosts")).compactMap { address($0, port: port) }
    if !listed.isEmpty { return .success(ordered(listed)) }
    let servers = nameServers()
    guard !servers.isEmpty else { return .failure(.dns(EAI_FAIL)) }
    let deadline = ContinuousClock.now + total
    for server in servers where ContinuousClock.now < deadline {
      switch ask(server, name, port: port, on: interface, until: deadline) {
      case .found(let found): return found.isEmpty ? .failure(.dns(EAI_NONAME)) : .success(ordered(found))
      case .noSuchName: return .failure(.dns(EAI_NONAME))
      // Not bound means not asked: never another way.
      case .cantBind(let code): return .failure(.posix(code))
      case .tryNext: continue
      }
    }
    return .failure(.dns(EAI_AGAIN))
  }

  private enum Outcome {
    case found([SocketAddress])
    case noSuchName
    case cantBind(Int32)
    /// No answer in time, or not one that counts.
    case tryNext
  }

  /// IPv4 first, as the system's lookup does here: most peers and trackers are there.
  private static func ordered(_ addresses: [SocketAddress]) -> [SocketAddress] {
    addresses.filter { $0.family == AF_INET } + addresses.filter { $0.family == AF_INET6 }
  }

  /// Both kinds of address from one name server.
  private static func ask(_ server: SocketAddress, _ name: String, port: UInt16, on interface: NWInterface, until deadline: ContinuousClock.Instant) -> Outcome {
    let fd = socket(server.family, Int32(SOCK_DGRAM) | Int32(SOCK_CLOEXEC), 0)
    guard fd >= 0 else { return .tryNext }
    defer { close(fd) }
    let bound = interface.bind(socket: fd)
    guard bound == 0 else { return .cantBind(bound) }
    // Connected, the socket only takes datagrams from the server itself.
    guard server.use({ connect(fd, $0, $1) }) == 0 else { return .tryNext }
    var found: [SocketAddress] = []
    for kind in [NameQuery.Kind.ipv4, .ipv6] {
      guard let query = NameQuery(id: UInt16.random(in: .min ... .max), name: name, kind: kind) else { return .noSuchName }
      switch exchange(query, on: fd, until: min(deadline, ContinuousClock.now + perAnswer)) {
      case .addresses(let addresses)?:
        found += addresses.compactMap { bytes in
          kind == .ipv4 ? IPv4Address(Data(bytes)).map { SocketAddress($0, port) } : IPv6Address(Data(bytes)).map { SocketAddress($0, port) }
        }
      case .noSuchName?: return .noSuchName
      // One kind answered is enough: some servers never say anything about IPv6.
      case .failed?, nil: if found.isEmpty { return .tryNext }
      }
    }
    return .found(found)
  }

  /// Sends the question, and waits for its answer. What isn't the answer, such as a late one to an earlier question, is skipped.
  private static func exchange(_ query: NameQuery, on fd: Int32, until deadline: ContinuousClock.Instant) -> NameQuery.Answer? {
    let message = query.message
    let sent = message.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
    guard sent == message.count else { return nil }
    var buffer = [UInt8](repeating: 0, count: Int(NameQuery.payloadSize) * 2)
    while true {
      let left = deadline - ContinuousClock.now
      guard left > .zero else { return nil }
      let milliseconds = Int32(clamping: left.components.seconds * 1_000 + left.components.attoseconds / 1_000_000_000_000_000 + 1)
      var waiting = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
      let ready = poll(&waiting, 1, milliseconds)
      if ready < 0, errno == EINTR { continue }
      guard ready > 0 else { return nil }
      let count = buffer.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
      if count < 0 {
        if errno == EINTR || errno == EAGAIN { continue }
        return nil
      }
      if let answer = query.read(Array(buffer.prefix(count))) { return answer }
    }
  }

  /// The system's name servers that a socket bound to another interface can reach, at most four.
  static func nameServers() -> [SocketAddress] {
    var listed = NameQuery.nameServers(in: read("/etc/resolv.conf"))
    if listed.allSatisfy(isOnThisComputer) { listed = NameQuery.nameServers(in: read("/run/systemd/resolve/resolv.conf")) }
    return listed.filter { !isOnThisComputer($0) }.compactMap { address($0, port: 53) }.prefix(4).map(\.self)
  }

  private static func isOnThisComputer(_ address: String) -> Bool {
    address.hasPrefix("127.") || address == "::1" || address == "0.0.0.0" || address == "::" || address.hasPrefix("::ffff:127.")
  }

  private static func address(_ text: String, port: UInt16) -> SocketAddress? {
    switch NWEndpoint.Host(text) {
    case .ipv4(let four): SocketAddress(four, port)
    case .ipv6(let six): SocketAddress(six, port)
    case .name: nil
    }
  }

  private static func read(_ path: String) -> String {
    guard let file = FileHandle(forReadingAtPath: path) else { return "" }
    defer { try? file.close() }
    return String(decoding: (try? file.read(upToCount: fileLimit)) ?? Data(), as: UTF8.self)
  }
}
#endif
