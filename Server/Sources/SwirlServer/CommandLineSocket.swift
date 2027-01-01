import Foundation
import CLinux
import Glibc
import OSLog
import RemoteKit
import ServerCore
import Synchronization

/// The socket of the command line `swirl` on this computer (`[control] socket`, `<data>/control.sock` unless the file says
/// otherwise). Its file permissions are the check: only the server's user and its group can open it, so whoever can is the
/// server's owner and may do everything, for every person. Pairing devices isn't here: that's remote control's own socket
/// (RemoteControlSocket.swift), which only the server's user and root may use. Messages are frames as between the server and
/// its engines: four bytes of length, then JSON, `{"id", "type", …}`, answered `{"id", …}`.
final class CommandLineSocket: Sendable {
  private static let current = Mutex<CommandLineSocket?>(nil)
  private let descriptor: Int32
  private let open = Mutex(0)
  static let largestMessage = 16 << 20

  struct Failure: Error, CustomStringConvertible {
    let description: String
  }

  static func start(_ path: String, supervisor: Supervisor) throws {
    let socket = try CommandLineSocket(path, supervisor: supervisor)
    current.withLock { $0 = socket }
  }

  private init(_ path: String, supervisor: Supervisor) throws {
    var facts = stat()
    if lstat(path, &facts) == 0 {
      // One that an earlier run left behind goes; anything else stays, and the socket isn't opened.
      guard facts.st_mode & 0o170000 == 0o140000 else { throw Failure(description: "\(path) is there and isn't a socket") }
      unlink(path)
    }
    let folder = (path as NSString).deletingLastPathComponent
    try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o750])
    descriptor = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue) | Int32(SOCK_CLOEXEC.rawValue), 0)
    guard descriptor >= 0 else { throw Posix.Failure(what: "socket", code: errno) }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
      close(descriptor)
      throw Failure(description: "\(path) is too long for a socket")
    }
    withUnsafeMutableBytes(of: &address.sun_path) { buffer in
      for (index, byte) in bytes.enumerated() { buffer[index] = byte }
    }
    // Only the server's user and group may connect. The folder only lets them in, and the socket gets its mode before it
    // listens. The umask isn't changed for this: it's the whole process's, and other threads make files and folders meanwhile.
    let result = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard result == 0, chmod(path, 0o660) == 0, listen(descriptor, 16) == 0 else {
      let code = errno
      close(descriptor)
      throw Posix.Failure(what: "listening on the command line's socket", code: code)
    }
    let thread = Thread { [self] in accept(supervisor) }
    thread.name = "Swirl.control"
    thread.start()
  }

  private func accept(_ supervisor: Supervisor) {
    while true {
      let client = Glibc.accept(descriptor, nil, nil)
      guard client >= 0 else {
        if errno == EINTR || errno == ECONNABORTED { continue }
        if errno == EMFILE || errno == ENFILE {
          usleep(100_000)
          continue
        }
        return
      }
      Posix.closeOnExec(client)
      let isAllowed = open.withLock { count -> Bool in
        guard count < 8 else { return false }
        count += 1
        return true
      }
      guard isAllowed else {
        close(client)
        continue
      }
      // Long enough for a person to read what was answered before the next command of a script.
      Posix.timeouts(client, receive: 300, send: 30)
      let worker = Thread { [self] in
        Self.serve(client, supervisor: supervisor)
        close(client)
        open.withLock { $0 -= 1 }
      }
      worker.stackSize = 512 << 10
      worker.start()
    }
  }

  private static func serve(_ client: Int32, supervisor: Supervisor) {
    // ServerCore's frames, as the command line sends them: RemoteKit has others of the same name.
    var reader = ServerCore.FrameReader()
    var count = 0
    while count < 100_000, let data = Posix.read(client) {
      reader.append(data)
      guard reader.pendingBytes <= largestMessage + 4 else { return }
      do {
        while let frame = try reader.next() {
          count += 1
          let response =
            waiting(600, { await answer(frame, supervisor: supervisor) })
            ?? Data(#"{"error":{"message":"The server took too long to answer.","code":"timedOut"}}"#.utf8)
          guard Posix.writeAll(client, ServerCore.Frame.encode(response)) else { return }
        }
      } catch {
        return
      }
    }
  }

  /// One message: `call` {user?, method, arguments}, `state` {user?, topic}, `status` or `people`.
  static func answer(_ frame: Data, supervisor: Supervisor) async -> Data {
    guard let message = try? JSONValue(parsing: frame), case .object(let members) = message else {
      return failure(nil, "The message isn’t JSON.", "invalid")
    }
    let id = members["id"] ?? .null
    let people = supervisor.people
    var person = people.first
    if let user = members["user"]?.stringValue {
      guard let found = people.first(where: { $0.name == user }) else { return failure(id, "There’s no user \(user.prefix(40)) on this server.", "unknownUser") }
      person = found
    }
    switch members["type"]?.stringValue {
    case "call":
      guard let person, let method = members["method"]?.stringValue, !method.isEmpty, method.utf8.count <= 128 else {
        return failure(id, "Which method?", "invalid")
      }
      let arguments = members["arguments"] ?? [:]
      let result = await supervisor.call(user: person.number, method: method, arguments: arguments.serialized)
      return reply(id, ["answer": (try? JSONValue(parsing: result)) ?? .null])
    case "state":
      guard let person, let topic = members["topic"]?.stringValue, EventTaps.localStates.contains(topic) else {
        return failure(id, "Which state? update, settings, categories or feeds.", "invalid")
      }
      let state = await supervisor.localState(person.number, topic).flatMap { try? JSONValue(parsing: $0) } ?? .null
      return reply(id, ["state": state])
    case "status":
      let status = (try? JSONValue(parsing: await supervisor.status())) ?? [:]
      let (isHealthy, text) = await supervisor.health()
      return reply(id, ["status": status, "healthy": .bool(isHealthy), "health": .string(text), "name": .string(supervisor.settings.name)])
    case "people":
      let list = people.map { JSONValue.object(["name": .string($0.name), "number": JSONValue($0.number), "downloads": .string($0.folders.first ?? "")]) }
      return reply(id, ["people": .array(list)])
    default:
      return failure(id, "The server doesn’t know this message.", "invalid")
    }
  }

  private static func reply(_ id: JSONValue?, _ members: [String: JSONValue]) -> Data {
    var object = members
    object["id"] = id ?? .null
    return JSONValue.object(object).serialized
  }

  private static func failure(_ id: JSONValue?, _ message: String, _ code: String) -> Data {
    reply(id, ["error": ["message": .string(message), "code": .string(code)]])
  }
}
