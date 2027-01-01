import Darwin
import Foundation
import Synchronization

/// A TCP socket for threads that wait on it. The simulated peers use one thread or two for each connection: simple, and
/// far faster than the engine they're measuring.
public final class Socket: Sendable {
  public let descriptor: Int32
  private let closed = Mutex(false)

  init(descriptor: Int32) {
    self.descriptor = descriptor
    var one: Int32 = 1
    // A peer that's gone mustn't end the whole process.
    setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    setsockopt(descriptor, Int32(IPPROTO_TCP), TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
  }

  // A socket that nobody closed, such as one of a request that failed half way, doesn't stay open.
  deinit { close() }

  public enum Problem: Error, CustomStringConvertible {
    case system(String, Int32)
    public var description: String {
      switch self {
      case .system(let call, let code): "\(call) failed: \(String(cString: strerror(code)))"
      }
    }
  }

  /// Listens on the loopback interface only, so that nothing outside this Mac can reach the simulated peers.
  public static func listen(port: UInt16 = 0, backlog: Int32 = 512) throws -> (Socket, UInt16) {
    let descriptor = socket(AF_INET, SOCK_STREAM, Int32(IPPROTO_TCP))
    guard descriptor >= 0 else { throw Problem.system("socket", errno) }
    var one: Int32 = 1
    setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
    var address = loopback(port: port)
    let bound = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    guard bound == 0, Darwin.listen(descriptor, backlog) == 0 else {
      let code = errno
      Darwin.close(descriptor)
      throw Problem.system("bind", code)
    }
    var actual = sockaddr_in()
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &actual) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) } }
    return (Socket(descriptor: descriptor), UInt16(bigEndian: actual.sin_port))
  }

  /// Connects to a port on this Mac.
  public static func connect(port: UInt16) throws -> Socket {
    let descriptor = socket(AF_INET, SOCK_STREAM, Int32(IPPROTO_TCP))
    guard descriptor >= 0 else { throw Problem.system("socket", errno) }
    var address = loopback(port: port)
    let status = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    guard status == 0 else {
      let code = errno
      Darwin.close(descriptor)
      throw Problem.system("connect", code)
    }
    return Socket(descriptor: descriptor)
  }

  private static func loopback(port: UInt16) -> sockaddr_in {
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian)
    return address
  }

  /// The next connection, or nil once the socket is closed.
  public func accept() -> Socket? {
    while true {
      let descriptor = Darwin.accept(self.descriptor, nil, nil)
      if descriptor >= 0 { return Socket(descriptor: descriptor) }
      if errno == EINTR || errno == ECONNABORTED { continue }
      return nil
    }
  }

  /// Gives up on reads that wait longer, so that a connection that went quiet doesn't keep its thread.
  public func setReadTimeout(seconds: Double) {
    var value = timeval(tv_sec: Int(seconds), tv_usec: Int32((seconds - Double(Int(seconds))) * 1e6))
    setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &value, socklen_t(MemoryLayout<timeval>.size))
  }

  public func setSendBuffer(_ bytes: Int32) {
    var value = bytes
    setsockopt(descriptor, SOL_SOCKET, SO_SNDBUF, &value, socklen_t(MemoryLayout<Int32>.size))
  }

  /// Between 1 and `buffer.count` bytes, 0 at the end, or -1 after an error or a timeout.
  public func receive(into buffer: UnsafeMutableRawBufferPointer) -> Int {
    while true {
      let count = recv(descriptor, buffer.baseAddress, buffer.count, 0)
      if count < 0, errno == EINTR { continue }
      return count
    }
  }

  /// All of it, or false.
  public func send(_ bytes: UnsafeRawBufferPointer) -> Bool {
    guard var base = bytes.baseAddress else { return true }
    var left = bytes.count
    while left > 0 {
      let count = Darwin.send(descriptor, base, left, 0)
      if count < 0, errno == EINTR { continue }
      guard count > 0 else { return false }
      base += count
      left -= count
    }
    return true
  }

  public func send(_ bytes: [UInt8]) -> Bool { bytes.withUnsafeBytes { send($0) } }

  /// Closing also wakes a thread that's waiting in `accept` or `receive`.
  public func close() {
    let isFirst = closed.withLock { value -> Bool in
      defer { value = true }
      return !value
    }
    guard isFirst else { return }
    shutdown(descriptor, SHUT_RDWR)
    Darwin.close(descriptor)
  }

  public var isClosed: Bool { closed.withLock { $0 } }
}
