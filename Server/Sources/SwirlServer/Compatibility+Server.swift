import Compatibility
import Foundation
import Glibc
import OSLog
import RemoteKit
import ServerCore
import Synchronization

/// Who hears the engines' events besides remote control: the interfaces of Transmission and qBittorrent and the command
/// line (Docs/SERVER.md), which need the states `update`, `settings`, `categories` and `feeds` of a person while they're used.
/// The engine sends what both want together; remote control gets only what it watches. Events come on the threads that read
/// the engines' messages, so this is a lock rather than the supervisor's own state.
final class EventTaps: Sendable {
  struct Choice: Sendable, Equatable {
    var events: Set<String> = []
    var all = false
  }

  private struct State {
    /// What remote control watches, by person.
    var remote: [Int: Choice] = [:]
    /// When the interfaces or the command line last needed a person's states.
    var local: [Int: Double] = [:]
    /// The newest of those states, by person.
    var latest: [Int: [String: Data]] = [:]
  }

  static let localStates: Set<String> = ["update", "settings", "categories", "feeds"]
  /// A person whose states nobody asked for in this long stops sending them.
  static let idleTime: Double = 600

  private let state = Mutex(State())

  func setRemote(_ user: Int, _ choice: Choice?) { state.withLock { $0.remote[user] = choice } }

  /// What the engine has to send: remote control's choice and, while they're used, the local states.
  func union(_ user: Int) -> Choice {
    state.withLock { state in
      var choice = state.remote[user] ?? Choice()
      if state.local[user] != nil { choice.events.formUnion(Self.localStates) }
      return choice
    }
  }

  /// Keeps what the interfaces need, and says whether remote control hears the event.
  func take(_ user: Int, _ name: String, _ json: Data) -> Bool {
    state.withLock { state in
      if state.local[user] != nil, Self.localStates.contains(name) { state.latest[user, default: [:]][name] = json }
      guard let choice = state.remote[user] else { return false }
      return choice.all || choice.events.contains(name)
    }
  }

  /// Notes a use of a person's states: true when they weren't watched until now.
  func use(_ user: Int, now: Double) -> Bool {
    state.withLock { state in
      defer { state.local[user] = now }
      return state.local[user] == nil
    }
  }

  func latest(_ user: Int, _ topic: String) -> Data? { state.withLock { $0.latest[user]?[topic] } }

  /// The people whose states nobody asked for in a while, who are forgotten.
  func idle(now: Double) -> [Int] {
    state.withLock { state in
      let idle = state.local.filter { now - $0.value > Self.idleTime }.map(\.key)
      for user in idle {
        state.local[user] = nil
        state.latest[user] = nil
      }
      return idle
    }
  }
}

extension Supervisor {
  /// A person's state for the interfaces and the command line. The first time, the engine is asked to send it, which it does
  /// at once (EventRelay); after ten minutes without anybody asking, it stops again.
  func localState(_ user: Int, _ topic: String) async -> Data? {
    if taps.use(user, now: Date().timeIntervalSince1970) { applyWatch(user) }
    for _ in 0..<40 {
      if let data = taps.latest(user, topic) { return data }
      try? await Task.sleep(for: .milliseconds(50))
    }
    return taps.latest(user, topic)
  }

  /// Stops the states that nobody asked for in a while.
  func forgetIdleStates() {
    for user in taps.idle(now: Date().timeIntervalSince1970) { applyWatch(user) }
  }

  /// Where the interfaces' calls go: the person's engine, as remote control's do.
  nonisolated func compatibilityCall(user: Int, method: String, arguments: JSONValue) async -> JSONValue {
    let answer = await call(user: user, method: method, arguments: arguments.serialized)
    return (try? JSONValue(parsing: answer)) ?? ["error": ["message": "The engine’s answer can’t be read.", "code": "invalid"]]
  }
}

/// A person's engine as an interface sees it.
struct PersonForCompatibility: CompatibilityEngine {
  let supervisor: Supervisor
  let user: Int
  let folders: [String]

  func call(_ method: String, _ arguments: JSONValue) async -> JSONValue {
    await supervisor.compatibilityCall(user: user, method: method, arguments: arguments)
  }

  func state(_ topic: String) async -> JSONValue? {
    guard let data = await supervisor.localState(user, topic) else { return nil }
    return try? JSONValue(parsing: data)
  }

  func space(at path: String) -> (free: Int64, total: Int64)? { DiskSpace.of(path) }
}

/// The interfaces of Transmission and qBittorrent on their addresses, and the command line's socket. Each connection has a
/// thread of the listener's; it may carry up to a hundred requests one after another.
enum CompatibilityServer {
  /// Bodies being read, in bytes, for every connection together: what a server with little memory can spare.
  private static let reading = Mutex(0)
  static let readingLimit = 64 << 20

  /// Starts what the settings turn on. Throws when an address can't be listened on.
  static func start(_ settings: ServerSettings, supervisor: Supervisor) throws -> [Listener] {
    let log = Logger(subsystem: "Swirl", category: "Server")
    var listeners: [Listener] = []
    let names = ownNames()
    for interface in settings.compatibility.interfaces {
      guard let person = settings.users.first(where: { $0.number == interface.person }) else { continue }
      let engine = PersonForCompatibility(supervisor: supervisor, user: person.number, folders: [person.downloads])
      let service: any CompatibilityInterface =
        switch interface.kind {
        case .transmission: TransmissionService(settings: interface, engine: engine, ownNames: names, networks: { CompatibilityServer.networks() })
        case .qbittorrent: QBittorrentService(settings: interface, engine: engine, ownNames: names, networks: { CompatibilityServer.networks() })
        }
      for address in interface.addresses {
        listeners.append(try Listener(address, limit: 32) { client, peer in CompatibilityServer.serve(client, peer: peer, service: service) })
      }
      log.notice("The interface for programs made for \(interface.kind.rawValue, privacy: .public) is on, for user \(person.number, privacy: .public)")
    }
    // What the command line and the interfaces watched stops once nobody asked for a while.
    if !settings.compatibility.interfaces.isEmpty || settings.compatibility.socket != nil {
      Task {
        while true {
          try? await Task.sleep(for: .seconds(60))
          await supervisor.forgetIdleStates()
        }
      }
    }
    if let path = settings.compatibility.socket {
      do {
        try CommandLineSocket.start(path, supervisor: supervisor)
      } catch {
        // The server runs without it: the command line then says that it can't reach the server.
        log.error("The command line's socket can't be opened: \(String(describing: type(of: error)), privacy: .public)")
      }
    }
    return listeners
  }

  /// The computer's own names, which a Host header may have besides addresses.
  static func ownNames() -> [String] {
    var buffer = [CChar](repeating: 0, count: 256)
    guard gethostname(&buffer, buffer.count) == 0 else { return [] }
    let name = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self).lowercased()
    guard !name.isEmpty else { return [] }
    let short = name.split(separator: ".").first.map(String.init) ?? name
    return Array(Set([name, short, short + ".local"]))
  }

  private static let networkCache = Mutex<(time: Double, networks: [Gate.Network])>((0, []))

  /// The server's networks, looked at again at most once a minute.
  static func networks() -> [Gate.Network] {
    let now = Date().timeIntervalSince1970
    if let cached = networkCache.withLock({ now - $0.time < 60 ? $0.networks : nil }) { return cached }
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0 else { return [] }
    defer { freeifaddrs(list) }
    var result: [Gate.Network] = []
    var next = list
    while let entry = next {
      next = entry.pointee.ifa_next
      guard let address = entry.pointee.ifa_addr, Int32(address.pointee.sa_family) == AF_INET6 else { continue }
      let bytes = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { pointer in
        var value = pointer.pointee.sin6_addr
        return withUnsafeBytes(of: &value) { Array($0) }
      }
      var prefix = 64
      if let mask = entry.pointee.ifa_netmask {
        let maskBytes = mask.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { pointer in
          var value = pointer.pointee.sin6_addr
          return withUnsafeBytes(of: &value) { Array($0) }
        }
        prefix = maskBytes.reduce(0) { $0 + $1.nonzeroBitCount }
      }
      result.append(Gate.Network(address: bytes, prefix: prefix))
    }
    networkCache.withLock { $0 = (now, result) }
    return result
  }

  /// One connection: requests one after another while the program keeps it open.
  static func serve(_ client: Int32, peer: String, service: any CompatibilityInterface) {
    var buffer: [UInt8] = []
    for _ in 0..<100 {
      var parsed: (head: HTTPRequestHead, length: Int)?
      while parsed == nil {
        do {
          parsed = try HTTPRequestHead.parse(buffer)
        } catch HTTPRequestHead.Problem.tooLarge {
          return write(client, .text(431, "Request Header Fields Too Large"), keepsOpen: false)
        } catch HTTPRequestHead.Problem.version {
          return write(client, .text(505, "HTTP Version Not Supported"), keepsOpen: false)
        } catch {
          return write(client, .text(400, "Bad Request"), keepsOpen: false)
        }
        if parsed == nil {
          // A connection that's kept open and quiet ends here, after the listener's time.
          guard let data = Posix.read(client, limit: 16 << 10) else { return }
          buffer.append(contentsOf: data)
        }
      }
      guard let parsed else { return }
      let head = parsed.head
      buffer.removeFirst(parsed.length)
      let keepsOpen = head.headers["connection"]?.lowercased().contains("close") != true
      let isHead = head.method == "HEAD"
      guard let opening = waiting(30, { await service.open(head, peer: peer) }) else {
        return write(client, .text(503, "Busy: try again in a moment."), keepsOpen: false)
      }
      switch opening {
      case .answer(let response):
        // A body that wasn't wanted is read and dropped while it's small; otherwise, or with a length below 0 or that isn't one
        // number, the connection ends, so what follows is never read as the next request.
        let unread = head.headers["content-length"].map { Int($0) ?? -1 } ?? 0
        guard (0...(64 << 10)).contains(unread), read(client, into: &buffer, count: unread) else { return write(client, response, keepsOpen: false, isHead: isHead) }
        buffer.removeFirst(unread)
        write(client, response, keepsOpen: keepsOpen, isHead: isHead)
        if !keepsOpen { return }
      case .read(let limit, let admission):
        let isTaken = reading.withLock { bytes -> Bool in
          guard bytes + limit <= readingLimit else { return false }
          bytes += limit
          return true
        }
        guard isTaken else { return write(client, .text(503, "Busy: try again in a moment."), keepsOpen: false) }
        defer { reading.withLock { $0 -= limit } }
        if buffer.count < limit, head.headers["expect"]?.lowercased() == "100-continue" {
          guard Posix.writeAll(client, Data("HTTP/1.1 100 Continue\r\n\r\n".utf8)) else { return }
        }
        guard read(client, into: &buffer, count: limit) else { return }
        let body = Data(buffer[..<limit])
        buffer.removeFirst(limit)
        let request = HTTPRequest(head: head, body: body, peer: peer)
        let response = waiting(150, { await service.handle(request, admission: admission) }) ?? .text(503, "Swirl took too long to answer.")
        write(client, response, keepsOpen: keepsOpen, isHead: isHead)
        if !keepsOpen { return }
      }
    }
  }

  /// Reads until `buffer` has `count` bytes, within the listener's time for each read.
  private static func read(_ client: Int32, into buffer: inout [UInt8], count: Int) -> Bool {
    while buffer.count < count {
      guard let data = Posix.read(client, limit: min(256 << 10, max(count - buffer.count, 1))) else { return false }
      buffer.append(contentsOf: data)
    }
    return true
  }

  private static func write(_ client: Int32, _ response: HTTPResponse, keepsOpen: Bool, isHead: Bool = false) {
    Posix.writeAll(client, response.serialized(isHead: isHead, keepsOpen: keepsOpen))
  }
}
