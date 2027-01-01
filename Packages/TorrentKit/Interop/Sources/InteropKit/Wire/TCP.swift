#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// One request and its answer over a plain TCP connection that the other side closes when it's done, as SCGI does. Blocking
/// sockets in a task of their own, because this has to work on Linux too, where there's no Network framework.
public enum RawTCP {
  public static func exchange(host: String, port: UInt16, request: Data, limit: Int, timeout: TimeInterval) async throws -> Data {
    try await Task.detached(priority: .utility) {
      try RawTCP.blockingExchange(host: host, port: port, request: request, limit: limit, timeout: timeout)
    }.value
  }

  static func blockingExchange(host: String, port: UInt16, request: Data, limit: Int, timeout: TimeInterval) throws -> Data {
    #if canImport(Glibc)
    let streamType = Int32(SOCK_STREAM.rawValue)
    #else
    let streamType = SOCK_STREAM
    #endif
    var hints = addrinfo()
    hints.ai_family = AF_UNSPEC
    hints.ai_socktype = streamType
    var result: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(host, String(port), &hints, &result) == 0, let first = result else {
      throw InteropError.client("Can't resolve \(host)")
    }
    defer { freeaddrinfo(result) }
    let fd = socket(first.pointee.ai_family, first.pointee.ai_socktype, first.pointee.ai_protocol)
    guard fd >= 0 else { throw InteropError.client("No socket: \(errno)") }
    defer { close(fd) }
    var time = timeval(tv_sec: Int(timeout.rounded(.up)), tv_usec: 0)
    _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &time, socklen_t(MemoryLayout<timeval>.size))
    _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &time, socklen_t(MemoryLayout<timeval>.size))
    #if canImport(Darwin)
    var one: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    let flags: Int32 = 0
    #else
    let flags = Int32(MSG_NOSIGNAL)
    #endif
    guard connect(fd, first.pointee.ai_addr, first.pointee.ai_addrlen) == 0 else {
      throw InteropError.client("Can't connect to \(host):\(port): \(String(cString: strerror(errno)))")
    }
    try request.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
      guard let base = raw.baseAddress else { return }
      var sent = 0
      while sent < raw.count {
        let count = send(fd, base + sent, raw.count - sent, flags)
        if count < 0, errno == EINTR { continue }
        guard count > 0 else { throw InteropError.client("Sending to \(host):\(port) failed: \(String(cString: strerror(errno)))") }
        sent += count
      }
    }
    let deadline = Date().addingTimeInterval(timeout)
    var answer = Data()
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    while true {
      let count = recv(fd, &buffer, buffer.count, 0)
      if count == 0 { break }
      if count < 0, errno == EINTR { continue }
      guard count > 0 else { throw InteropError.timedOut("reading from \(host):\(port)") }
      answer.append(contentsOf: buffer[0..<count])
      guard answer.count <= limit else { throw InteropError.client("\(host):\(port) sent more than \(limit) bytes") }
      guard Date() < deadline else { throw InteropError.timedOut("reading from \(host):\(port)") }
    }
    return answer
  }
}
