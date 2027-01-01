import Foundation
import CLinux
import Glibc
import ServerCore
import Synchronization

/// The socket of `swirl-server pair` and `swirl-server devices` while the server runs: `<data>/remote/control.sock`, in a folder
/// that only the server's user can enter. Pairing hands out control of the server, so only that user and root may talk to it,
/// which the kernel says for each connection (SO_PEERCRED). Each connection has a thread of its own, at most four at a time.
final class ControlSocket: Sendable {
  static func path(_ settings: ServerSettings) -> String { settings.data + "/remote/control.sock" }

  private let descriptor: Int32
  private let path: String
  private let open = Mutex(0)
  private let isStopped = Mutex(false)

  init(path: String, handle: @escaping @Sendable (ControlConnection) -> Void) throws {
    guard path.utf8.count <= 107 else { throw ServerKey.Problem(description: "\(path) is too long for a socket: give [server] data a shorter path.") }
    let folder = (path as NSString).deletingLastPathComponent
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    _ = chmod(folder, 0o700)
    // One that an earlier run left behind.
    unlink(path)
    let descriptor = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue) | Int32(SOCK_CLOEXEC.rawValue), 0)
    guard descriptor >= 0 else { throw Posix.Failure(what: "socket", code: errno) }
    var address = ControlSocket.address(path)
    let bound = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard bound == 0, chmod(path, 0o600) == 0, Glibc.listen(descriptor, 8) == 0 else {
      let code = errno
      close(descriptor)
      throw Posix.Failure(what: "the control socket", code: code)
    }
    self.descriptor = descriptor
    self.path = path
    let thread = Thread { [self] in accept(handle) }
    thread.name = "Swirl.remote.control"
    thread.start()
  }

  static func address(_ path: String) -> sockaddr_un {
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    withUnsafeMutableBytes(of: &address.sun_path) { buffer in
      for (index, byte) in bytes.enumerated() where index < buffer.count - 1 { buffer[index] = byte }
    }
    return address
  }

  private func accept(_ handle: @escaping @Sendable (ControlConnection) -> Void) {
    while !isStopped.withLock({ $0 }) {
      let client = swirlAccept(descriptor)
      guard client >= 0 else {
        if errno == EINTR || errno == ECONNABORTED { continue }
        if errno == EMFILE || errno == ENFILE {
          usleep(100_000)
          continue
        }
        return
      }
      guard Self.isAllowed(client), open.withLock({ count -> Bool in
        guard count < 4 else { return false }
        count += 1
        return true
      })
      else {
        close(client)
        continue
      }
      let worker = Thread { [self] in
        let connection = ControlConnection(client)
        handle(connection)
        connection.close()
        open.withLock { $0 -= 1 }
      }
      worker.stackSize = 512 << 10
      worker.start()
    }
  }

  private func swirlAccept(_ listener: Int32) -> Int32 {
    var address = sockaddr_un()
    var length = socklen_t(MemoryLayout<sockaddr_un>.size)
    return withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Glibc.accept(listener, $0, &length) } }
  }

  /// Only the server's own user, and root.
  private static func isAllowed(_ client: Int32) -> Bool {
    var credentials = [Int32](repeating: -1, count: 3)
    var length = socklen_t(MemoryLayout<Int32>.size * 3)
    // struct ucred: the process, the user and the group.
    guard getsockopt(client, SOL_SOCKET, SO_PEERCRED, &credentials, &length) == 0, length == socklen_t(MemoryLayout<Int32>.size * 3) else { return false }
    let user = UInt32(bitPattern: credentials[1])
    return user == geteuid() || user == 0
  }

  func stop() {
    let wasStopped = isStopped.withLock { stopped in
      defer { stopped = true }
      return stopped
    }
    guard !wasStopped else { return }
    shutdown(descriptor, Int32(SHUT_RDWR))
    close(descriptor)
    unlink(path)
  }
}

/// One connection of the control socket: messages as between the server and its engines (`Frame`), with time limits for
/// reading and writing, and at most 1 MB each.
final class ControlConnection: Sendable {
  enum Received {
    case message([String: Any])
    case timeout
    case closed
  }

  static let maximumMessage = 1 << 20

  let descriptor: Int32
  private let writing = Mutex(false)
  private let finished = Mutex(false)
  private let closed = Mutex(false)

  init(_ descriptor: Int32) {
    self.descriptor = descriptor
    Posix.timeouts(descriptor, receive: 1, send: 10)
  }

  /// Whether the server said all it had to say, such as that a device paired.
  var isFinished: Bool { finished.withLock { $0 } }
  func finish() { finished.withLock { $0 = true } }

  static func frame(_ type: String, _ members: [String: Any]) -> Data { Frame.message(type, members) }

  @discardableResult
  func send(_ type: String, _ members: [String: Any]) -> Bool { write(Self.frame(type, members)) }

  /// Whole frames only, one at a time, so that two never mix.
  @discardableResult
  func write(_ frame: Data) -> Bool {
    writing.withLock { _ in closed.withLock { $0 } ? false : Posix.writeAll(descriptor, frame) }
  }

  /// The next message, waiting at most `seconds`.
  func receive(within seconds: Int) -> Received {
    var reader = FrameReader()
    var waited = 0
    while true {
      do {
        if let payload = try reader.next() {
          guard let message = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any] else { return .closed }
          return .message(message)
        }
      } catch {
        return .closed
      }
      guard reader.pendingBytes <= Self.maximumMessage else { return .closed }
      var buffer = [UInt8](repeating: 0, count: 16 << 10)
      let count = buffer.withUnsafeMutableBytes { Glibc.read(descriptor, $0.baseAddress, $0.count) }
      if count > 0 {
        reader.append(Data(buffer[..<count]))
        continue
      }
      if count == 0 { return .closed }
      let code = errno
      if code == EINTR { continue }
      guard code == EAGAIN || code == EWOULDBLOCK else { return .closed }
      // Reading waits a second at a time.
      waited += 1
      if waited >= seconds { return reader.pendingBytes == 0 ? .timeout : .closed }
    }
  }

  func close() {
    let wasClosed = closed.withLock { isClosed in
      defer { isClosed = true }
      return isClosed
    }
    guard !wasClosed else { return }
    // Nobody writes any more: whatever writes waits for the lock and then sees it's closed.
    writing.withLock { _ in _ = Glibc.close(descriptor) }
  }
}

/// The other end, for the commands: connects to the running server's control socket.
enum ControlClient {
  static func connect(_ path: String) -> ControlConnection? {
    let descriptor = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue) | Int32(SOCK_CLOEXEC.rawValue), 0)
    guard descriptor >= 0 else { return nil }
    var address = ControlSocket.address(path)
    let connected = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Glibc.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard connected == 0 else {
      close(descriptor)
      return nil
    }
    return ControlConnection(descriptor)
  }
}
