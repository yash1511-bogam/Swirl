import CLinux
import Foundation
import Glibc
import ServerCore
import Synchronization

/// The few system calls the server makes itself: processes, pipes, sockets and signals.
enum Posix {
  struct Failure: Error, CustomStringConvertible {
    let what: String
    let code: Int32

    var description: String { "\(what): \(String(cString: strerror(code)))" }
  }

  static func pipe() throws -> (read: Int32, write: Int32) {
    var ends: [Int32] = [0, 0]
    guard Glibc.pipe(&ends) == 0 else { throw Failure(what: "pipe", code: errno) }
    closeOnExec(ends[0])
    closeOnExec(ends[1])
    return (ends[0], ends[1])
  }

  static func closeOnExec(_ descriptor: Int32) { _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC) }

  /// Writes everything, or says it couldn't.
  @discardableResult
  static func writeAll(_ descriptor: Int32, _ data: Data) -> Bool {
    data.withUnsafeBytes { buffer -> Bool in
      guard let base = buffer.baseAddress else { return true }
      var done = 0
      while done < buffer.count {
        let count = Glibc.write(descriptor, base + done, buffer.count - done)
        if count > 0 {
          done += count
        } else if count < 0, errno == EINTR {
          continue
        } else {
          return false
        }
      }
      return true
    }
  }

  /// What's there to read, up to `limit` bytes: nil at the end, or when reading failed or timed out.
  static func read(_ descriptor: Int32, limit: Int = 64 << 10) -> Data? {
    var buffer = [UInt8](repeating: 0, count: limit)
    while true {
      let count = buffer.withUnsafeMutableBytes { Glibc.read(descriptor, $0.baseAddress!, limit) }
      if count > 0 { return Data(buffer[..<count]) }
      if count < 0, errno == EINTR { continue }
      return nil
    }
  }

  /// Starts a program with only the descriptors it's given, as `child` numbers, and the signals at their defaults.
  static func spawn(_ path: String, _ arguments: [String], environment: [String], descriptors: [(child: Int32, parent: Int32)], folder: String? = nil) throws -> pid_t {
    // Above everything the child gets, so that putting one in place never overwrites another.
    var moved: [(child: Int32, parent: Int32)] = []
    defer { for each in moved { close(each.parent) } }
    for each in descriptors {
      let copy = fcntl(each.parent, F_DUPFD_CLOEXEC, 16)
      guard copy >= 0 else { throw Failure(what: "dup", code: errno) }
      moved.append((each.child, copy))
    }
    var actions = posix_spawn_file_actions_t()
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    for each in moved { posix_spawn_file_actions_adddup2(&actions, each.parent, each.child) }
    let highest = descriptors.map(\.child).max() ?? 2
    _ = swirl_spawn_close_from(&actions, max(highest, 2) + 1)
    if let folder { _ = swirl_spawn_change_folder(&actions, folder) }
    var attributes = posix_spawnattr_t()
    posix_spawnattr_init(&attributes)
    defer { posix_spawnattr_destroy(&attributes) }
    var defaults = sigset_t()
    sigemptyset(&defaults)
    for signal in [SIGTERM, SIGINT, SIGHUP, SIGPIPE, SIGCHLD, SIGQUIT] { sigaddset(&defaults, signal) }
    posix_spawnattr_setsigdefault(&attributes, &defaults)
    var mask = sigset_t()
    sigemptyset(&mask)
    posix_spawnattr_setsigmask(&attributes, &mask)
    posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
    let argv: [UnsafeMutablePointer<CChar>?] = ([path] + arguments).map { strdup($0) } + [nil]
    let envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup($0) } + [nil]
    defer {
      for each in argv { free(each) }
      for each in envp { free(each) }
    }
    var pid = pid_t()
    let result = posix_spawn(&pid, path, &actions, &attributes, argv, envp)
    guard result == 0 else { throw Failure(what: "starting \((path as NSString).lastPathComponent)", code: result) }
    return pid
  }

  /// This program, to start it again for each person's engine.
  static func executable() -> String {
    var buffer = [CChar](repeating: 0, count: 4097)
    let count = readlink("/proc/self/exe", &buffer, 4096)
    guard count > 0 else { return CommandLine.arguments[0] }
    return String(decoding: buffer[..<count].map { UInt8(bitPattern: $0) }, as: UTF8.self)
  }

  /// Memory this process has in RAM, from /proc/self/statm.
  static func residentBytes() -> Int {
    guard let text = try? String(contentsOfFile: "/proc/self/statm", encoding: .utf8) else { return 0 }
    let fields = text.split(separator: " ")
    guard fields.count > 1, let pages = Int(fields[1]) else { return 0 }
    return pages * Int(sysconf(Int32(_SC_PAGESIZE)))
  }

  /// The environment of the current process.
  static var environment: [String: String] { ProcessInfo.processInfo.environment }

  static func timeouts(_ descriptor: Int32, receive: Int, send: Int) {
    var receiving = timeval(tv_sec: receive, tv_usec: 0)
    var sending = timeval(tv_sec: send, tv_usec: 0)
    _ = setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &receiving, socklen_t(MemoryLayout<timeval>.size))
    _ = setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &sending, socklen_t(MemoryLayout<timeval>.size))
  }

  /// A listening TCP socket on an address.
  static func listen(on address: ServerSettings.Address) throws -> Int32 {
    let family = address.isIPv6 ? AF_INET6 : AF_INET
    let descriptor = socket(family, Int32(SOCK_STREAM.rawValue) | Int32(SOCK_CLOEXEC.rawValue), 0)
    guard descriptor >= 0 else { throw Failure(what: "socket", code: errno) }
    var yes: Int32 = 1
    _ = setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
    let result: Int32
    if address.isIPv6 {
      _ = setsockopt(descriptor, Int32(IPPROTO_IPV6), IPV6_V6ONLY, &yes, socklen_t(MemoryLayout<Int32>.size))
      var socketAddress = sockaddr_in6()
      socketAddress.sin6_family = sa_family_t(AF_INET6)
      socketAddress.sin6_port = address.port.bigEndian
      inet_pton(AF_INET6, address.host, &socketAddress.sin6_addr)
      result = withUnsafePointer(to: &socketAddress) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
      }
    } else {
      var socketAddress = sockaddr_in()
      socketAddress.sin_family = sa_family_t(AF_INET)
      socketAddress.sin_port = address.port.bigEndian
      inet_pton(AF_INET, address.host, &socketAddress.sin_addr)
      result = withUnsafePointer(to: &socketAddress) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
      }
    }
    guard result == 0, Glibc.listen(descriptor, 64) == 0 else {
      let code = errno
      close(descriptor)
      throw Failure(what: "listening on \(address)", code: code)
    }
    return descriptor
  }

  /// Connects to the engine's address on this computer, with limits for how long reading and writing may take.
  static func connect(to address: ServerSettings.Address, timeout: Int) throws -> Int32 {
    let family = address.isIPv6 ? AF_INET6 : AF_INET
    let descriptor = socket(family, Int32(SOCK_STREAM.rawValue) | Int32(SOCK_CLOEXEC.rawValue), 0)
    guard descriptor >= 0 else { throw Failure(what: "socket", code: errno) }
    timeouts(descriptor, receive: timeout, send: timeout)
    let result: Int32
    if address.isIPv6 {
      var socketAddress = sockaddr_in6()
      socketAddress.sin6_family = sa_family_t(AF_INET6)
      socketAddress.sin6_port = address.port.bigEndian
      inet_pton(AF_INET6, address.host, &socketAddress.sin6_addr)
      result = withUnsafePointer(to: &socketAddress) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Glibc.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
      }
    } else {
      var socketAddress = sockaddr_in()
      socketAddress.sin_family = sa_family_t(AF_INET)
      socketAddress.sin_port = address.port.bigEndian
      inet_pton(AF_INET, address.host, &socketAddress.sin_addr)
      result = withUnsafePointer(to: &socketAddress) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Glibc.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
      }
    }
    guard result == 0 else {
      let code = errno
      close(descriptor)
      throw Failure(what: "connecting", code: code)
    }
    return descriptor
  }

  /// Accepts a connection, closed on exec from the start. Also returns the other side's address, only to count wrong
  /// guesses: it's never written anywhere.
  static func accept(_ listener: Int32) -> (descriptor: Int32, peer: String)? {
    var storage = sockaddr_storage()
    var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
    let descriptor = withUnsafeMutablePointer(to: &storage) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { swirl_accept4(listener, $0, &length, Int32(SOCK_CLOEXEC.rawValue)) }
    }
    guard descriptor >= 0 else { return nil }
    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
    let named = withUnsafePointer(to: &storage) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getnameinfo($0, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) }
    }
    let peer = named == 0 ? String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) : "?"
    return (descriptor, peer)
  }
}

/// The only one who collects ended processes, so that nothing stays a zombie, also what a tool left behind when the server is
/// a container's first process. Others say which ones they want to hear about.
enum Reaper {
  private struct State {
    var watched: [pid_t: @Sendable (Int32) -> Void] = [:]
    /// Ended before anyone asked about them, such as an engine that failed at once: kept for a while for whoever asks next.
    var unclaimed: [pid_t: Int32] = [:]
    var order: [pid_t] = []
  }

  private static let state = Mutex(State())
  private static let source = Mutex<(any DispatchSourceSignal)?>(nil)

  static func start() {
    source.withLock { current in
      guard current == nil else { return }
      let signals = DispatchSource.makeSignalSource(signal: SIGCHLD, queue: DispatchQueue(label: "Swirl.reaper"))
      signals.setEventHandler { collect() }
      signals.resume()
      current = signals
    }
    // Whatever ended before the source was there.
    collect()
  }

  static func watch(_ pid: pid_t, _ ended: @escaping @Sendable (Int32) -> Void) {
    let status = state.withLock { state -> Int32? in
      if let status = state.unclaimed.removeValue(forKey: pid) { return status }
      state.watched[pid] = ended
      return nil
    }
    if let status { ended(status) }
  }

  static func collect() {
    while true {
      var status: Int32 = 0
      let pid = waitpid(-1, &status, WNOHANG)
      guard pid > 0 else { return }
      let ended = state.withLock { state -> (@Sendable (Int32) -> Void)? in
        if let ended = state.watched.removeValue(forKey: pid) { return ended }
        state.unclaimed[pid] = status
        state.order.append(pid)
        // Orphans that a tool left behind are never asked about.
        while state.order.count > 256 { state.unclaimed[state.order.removeFirst()] = nil }
        return nil
      }
      ended?(status)
    }
  }

  /// The exit code, or 128 and the signal that ended it.
  static func code(_ status: Int32) -> Int32 {
    let signal = status & 0x7F
    return signal == 0 ? (status >> 8) & 0xFF : 128 + signal
  }
}

/// Tells systemd how the service is (sd_notify(3)): ready, stopping, what it does, and that it's alive.
enum SystemNotify {
  static func send(_ text: String) {
    guard var path = Posix.environment["NOTIFY_SOCKET"], !path.isEmpty, path.utf8.count < 108 else { return }
    let descriptor = socket(AF_UNIX, Int32(SOCK_DGRAM.rawValue) | Int32(SOCK_CLOEXEC.rawValue), 0)
    guard descriptor >= 0 else { return }
    defer { close(descriptor) }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    // "@" names an abstract socket, which starts with a zero.
    let isAbstract = path.hasPrefix("@")
    if isAbstract { path.removeFirst() }
    let bytes = Array(path.utf8)
    let offset = isAbstract ? 1 : 0
    withUnsafeMutableBytes(of: &address.sun_path) { buffer in
      for (index, byte) in bytes.enumerated() where index + offset < buffer.count { buffer[index + offset] = byte }
    }
    let length = socklen_t(MemoryLayout<sa_family_t>.size + bytes.count + offset + (isAbstract ? 0 : 1))
    let message = Array(text.utf8)
    _ = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(descriptor, message, message.count, Int32(MSG_NOSIGNAL), $0, length) }
    }
  }

  /// How often systemd wants to hear that the service is alive, or nil.
  static var watchdogInterval: Duration? {
    guard let text = Posix.environment["WATCHDOG_USEC"], let microseconds = Int(text), microseconds > 0 else { return nil }
    if let owner = Posix.environment["WATCHDOG_PID"], owner != "\(getpid())" { return nil }
    return .microseconds(microseconds / 2)
  }
}

/// A value that's set on one thread and read on another.
final class Box<Value: Sendable>: Sendable {
  private let state = Mutex<Value?>(nil)

  var value: Value? { state.withLock { $0 } }
  func set(_ value: Value) { state.withLock { $0 = value } }
}
