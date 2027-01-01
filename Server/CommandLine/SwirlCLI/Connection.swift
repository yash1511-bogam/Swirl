#if canImport(Glibc)
import CLinux
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import Foundation
import RemoteKit
import ServerCore
import Synchronization

/// Why a command didn't get through, with the exit code it ends with.
public struct Failure: Error, Sendable, Equatable, CustomStringConvertible {
  public var description: String
  public var code: Int32
  /// The server's own code for it, such as `needsPassword`, when it said one.
  public var reason: String?
  /// What the server added to it, such as the fingerprint of an SFTP server's key that waits for the person's yes.
  public var detail: String?

  public init(_ description: String, code: Int32) {
    self.description = description
    self.code = code
  }

  public static func refused(_ text: String) -> Failure { Failure(text, code: 1) }
  public static func usage(_ text: String) -> Failure { Failure(text, code: 64) }
  public static func input(_ text: String) -> Failure { Failure(text, code: 65) }
  public static func unreachable(_ text: String) -> Failure { Failure(text, code: 69) }
  public static func busy(_ text: String) -> Failure { Failure(text, code: 75) }
  public static func notAllowed(_ text: String) -> Failure { Failure(text, code: 77) }

  /// A failure from an answer's `error` {message, code}, by the bridge's and RemoteKit's codes. The server's words may hold a
  /// name, which loses what a terminal would follow.
  init(answer error: JSONValue) {
    let message = TerminalText.clean(error["message"]?.stringValue ?? "The server refused.")
    switch error["code"]?.stringValue {
    case "forbidden", "forbiddenFolder": self = .notAllowed(message)
    case "busy", "timedOut": self = .busy(message)
    case "notRunning": self = .unreachable(message)
    case "missing", "invalid", "invalidTorrent", "badURL", "notWebAddress", "unknownMethod": self = .input(message)
    default: self = .refused(message)
    }
    reason = error["code"]?.stringValue
    detail = error["detail"]?.stringValue
  }

  init(_ error: RemoteError) {
    switch error {
    case .unreachable, .closed, .timedOut, .removed, .version, .wrongServer: self = .unreachable(error.localizedDescription)
    case .busy: self = .busy(error.localizedDescription)
    case .forbidden, .forbiddenFolder: self = .notAllowed(error.localizedDescription)
    case .unknownMethod, .invalidArgument, .malformedCode, .invalidInvitation: self = .input(error.localizedDescription)
    // What the engine there said, by the same codes as the socket on the server.
    case .failed(let failure):
      var answer: [String: JSONValue] = ["message": .string(failure.message.isEmpty ? "The server refused." : failure.message), "code": .string(failure.code)]
      if let detail = failure.detail { answer["detail"] = .string(detail) }
      self = Failure(answer: .object(answer))
    default: self = .refused(error.localizedDescription)
    }
  }
}

/// A server that commands go to: Swirl Server on this computer through its socket, or a paired one through remote control.
protocol ServerConnection: Sendable {
  /// A call of the Android bridge's dispatcher (Docs/MOBILE.md): the answer's `ok`.
  func call(_ method: String, _ arguments: JSONValue) async throws(Failure) -> JSONValue
  /// The newest value of a state: `update`, `settings`, `categories` or `feeds`.
  func state(_ topic: String) async throws(Failure) -> JSONValue
  /// The server's name, version and health.
  func status() async throws(Failure) -> JSONValue
  func close() async
}

/// Bytes on a Unix socket, in frames (ServerCore's `Frame`), with time limits.
final class SocketChannel: Sendable {
  let descriptor: Int32
  private let closed = Mutex(false)

  /// Whether the other side ended the connection, rather than only being quiet for a while.
  var isClosed: Bool { closed.withLock { $0 } }

  /// Connects, or nil with errno set.
  init?(path: String, timeout: Int) {
    #if canImport(Glibc)
    let kind = Int32(SOCK_STREAM.rawValue)
    #else
    let kind = SOCK_STREAM
    #endif
    let descriptor = socket(AF_UNIX, kind, 0)
    guard descriptor >= 0 else { return nil }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
      close(descriptor)
      errno = ENAMETOOLONG
      return nil
    }
    withUnsafeMutableBytes(of: &address.sun_path) { buffer in
      for (index, byte) in bytes.enumerated() { buffer[index] = byte }
    }
    var time = timeval(tv_sec: timeout, tv_usec: 0)
    _ = setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &time, socklen_t(MemoryLayout<timeval>.size))
    _ = setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &time, socklen_t(MemoryLayout<timeval>.size))
    #if canImport(Darwin)
    // A server that closes while a message goes out ends the command with an error, not with SIGPIPE.
    var one: Int32 = 1
    _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    #endif
    let result = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard result == 0 else {
      let code = errno
      close(descriptor)
      errno = code
      return nil
    }
    self.descriptor = descriptor
  }

  deinit { close(descriptor) }

  func send(_ payload: Data) -> Bool {
    // ServerCore's, since RemoteKit has a Frame of its own too.
    let frame = ServerCore.Frame.encode(payload)
    return frame.withUnsafeBytes { buffer -> Bool in
      guard let base = buffer.baseAddress else { return true }
      var done = 0
      while done < buffer.count {
        #if canImport(Glibc)
        // A server that closes while a message goes out ends the command with an error, not with SIGPIPE.
        let count = Glibc.send(descriptor, base + done, buffer.count - done, Int32(MSG_NOSIGNAL))
        #else
        let count = write(descriptor, base + done, buffer.count - done)
        #endif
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

  /// The next frame, or nil when the connection ended or took too long.
  func receive(_ reader: inout ServerCore.FrameReader) -> Data? {
    while true {
      do {
        if let payload = try reader.next() { return payload }
      } catch {
        return nil
      }
      guard reader.pendingBytes <= 32 << 20 else { return nil }
      var buffer = [UInt8](repeating: 0, count: 64 << 10)
      let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
      if count > 0 {
        reader.append(Data(buffer[..<count]))
      } else if count < 0, errno == EINTR {
        continue
      } else {
        let code = errno
        if count == 0 || (code != EAGAIN && code != EWOULDBLOCK) { closed.withLock { $0 = true } }
        return nil
      }
    }
  }

  /// Why connecting failed, for people.
  static func problem(_ path: String, code: Int32) -> Failure {
    switch code {
    case EACCES, EPERM:
      return .notAllowed("\(path) is only for the server's user and its group: run swirl as that user (sudo -u swirl swirl …), or join the group.")
    case ENOENT, ECONNREFUSED:
      return .unreachable("Swirl Server doesn't run on this computer (there's nothing at \(path)). Start it, or name a paired server with --server.")
    default:
      return .unreachable("\(path) can't be reached: \(String(cString: strerror(code))).")
    }
  }
}

/// Swirl Server on this computer, through the command line's socket.
final class LocalConnection: ServerConnection {
  private let channel: SocketChannel
  private let user: String?
  private let state = Mutex((next: 1, reader: ServerCore.FrameReader()))

  init(path: String, user: String?) throws(Failure) {
    guard let channel = SocketChannel(path: path, timeout: 600) else { throw SocketChannel.problem(path, code: errno) }
    self.channel = channel
    self.user = user
  }

  /// One message and its answer.
  func exchange(_ type: String, _ members: [String: JSONValue]) throws(Failure) -> [String: JSONValue] {
    var message = members
    message["type"] = .string(type)
    if let user { message["user"] = .string(user) }
    let answer: Data? = state.withLock { state in
      let id = state.next
      state.next += 1
      message["id"] = JSONValue(id)
      guard channel.send(JSONValue.object(message).serialized) else { return nil }
      while let payload = channel.receive(&state.reader) {
        guard let value = try? JSONValue(parsing: payload) else { continue }
        // Answers come in order. One without an id, such as that the server took too long, is the answer to this one.
        if value["id"]?.intValue == id || (value["id"]?.intValue == nil && value["error"] != nil) { return payload }
      }
      return nil
    }
    guard let answer, let object = (try? JSONValue(parsing: answer))?.objectValue else {
      throw .unreachable("The connection to Swirl Server ended before it answered.")
    }
    if let error = object["error"] { throw Failure(answer: error) }
    return object
  }

  func call(_ method: String, _ arguments: JSONValue) async throws(Failure) -> JSONValue {
    let answer = try exchange("call", ["method": .string(method), "arguments": arguments])
    guard let bridge = answer["answer"] else { throw .unreachable("Swirl Server didn't answer.") }
    if let error = bridge["error"] { throw Failure(answer: error) }
    return bridge["ok"] ?? .null
  }

  func state(_ topic: String) async throws(Failure) -> JSONValue { try exchange("state", ["topic": .string(topic)])["state"] ?? .null }

  func status() async throws(Failure) -> JSONValue { .object(try exchange("status", [:])) }

  func close() async {}
}

/// A paired server, through remote control (RemoteKit), with this computer's own key.
final class PairedConnection: ServerConnection {
  let connection: RemoteConnection
  let server: PairedServer

  private init(_ connection: RemoteConnection, server: PairedServer) {
    self.connection = connection
    self.server = server
  }

  static func open(_ server: PairedServer) async throws(Failure) -> PairedConnection {
    let connector = try Identity.connector()
    do {
      return PairedConnection(try await RemoteConnection.open(to: server, as: Identity.device, using: connector), server: server)
    } catch let error as RemoteError {
      throw Failure(error)
    } catch {
      throw .unreachable("\(TerminalText.clean(server.name)) can't be reached: \(error.localizedDescription)")
    }
  }

  func call(_ method: String, _ arguments: JSONValue) async throws(Failure) -> JSONValue {
    do {
      return try await connection.call(method, arguments, once: UUID().uuidString)
    } catch let error as RemoteError {
      throw Failure(error)
    } catch {
      throw .refused(error.localizedDescription)
    }
  }

  /// Watches the topic until its state comes, at most 20 seconds.
  func state(_ topic: String) async throws(Failure) -> JSONValue {
    await connection.watch([topic])
    let events = connection.events
    let found: Result<JSONValue, Failure> = await withTaskGroup(of: Result<JSONValue, Failure>?.self) { group in
      group.addTask {
        for await event in events {
          switch event {
          case .state(let name, let value) where name == topic: return .success(value)
          case .ended(let error): return .failure(Failure(error))
          default: continue
          }
        }
        return .failure(.unreachable("The connection to the server ended."))
      }
      group.addTask {
        try? await Task.sleep(for: .seconds(20))
        return nil
      }
      let first = await group.next() ?? nil
      group.cancelAll()
      return first ?? .failure(.busy("The server didn't send its \(topic) in time."))
    }
    await connection.unwatch([topic])
    return try found.get()
  }

  func status() async throws(Failure) -> JSONValue {
    let info = connection.server
    let device = await connection.device
    return [
      "name": .string(info.name), "version": .string(info.version), "key": .string(RemoteCertificate.shown(server.key)),
      "rights": .string(device.rights.rawValue), "addresses": .array(info.addresses.map { .string($0.description) }),
    ]
  }

  func close() async { await connection.close() }
}

/// This computer as a paired device: its key, its name, and the servers it paired with.
public enum Identity {
  /// `$XDG_CONFIG_HOME/swirl`, or `~/.config/swirl`.
  static var folder: URL {
    let environment = ProcessInfo.processInfo.environment
    if let base = environment["XDG_CONFIG_HOME"], base.hasPrefix("/") { return URL(filePath: base).appending(path: "swirl", directoryHint: .isDirectory) }
    return FileManager.default.homeDirectoryForCurrentUser.appending(path: ".config/swirl", directoryHint: .isDirectory)
  }

  static var device: DeviceDescription {
    var buffer = [CChar](repeating: 0, count: 256)
    let name = gethostname(&buffer, buffer.count) == 0 ? String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) : "swirl"
    #if os(Linux)
    let system = "Linux"
    #else
    let system = "macOS"
    #endif
    return DeviceDescription(name: String(name.prefix(64)), system: system, app: "swirl \(Version.number)")
  }

  /// What opens TLS connections with this computer's key: made the first time, kept in the keychain on a Mac and in a file
  /// only the user can read on Linux.
  static func connector() throws(Failure) -> any RemoteConnector {
    #if os(Linux)
    let file = folder.appending(path: "device.key")
    do {
      let key: SoftwareKey
      if FileManager.default.fileExists(atPath: file.path) {
        // One that can't be read stays as it is: a new key would have to pair with every server again.
        let data = try Data(contentsOf: file)
        guard data.count < 4096 else { throw CocoaError(.fileReadCorruptFile) }
        key = try SoftwareKey(rawRepresentation: data)
      } else {
        key = SoftwareKey()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Also a folder that was there before: the key is written into it before its own mode is set.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        try key.rawRepresentation.write(to: file, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
      }
      return SocketConnector(identity: try SocketIdentity(key))
    } catch {
      throw .refused("This computer's key for remote control can't be kept in \(file.path): \(error.localizedDescription)")
    }
    #elseif canImport(Security)
    do {
      return TLSConnector(identity: try RemoteIdentity.load(label: "app.bitrig.swirl.command-line"))
    } catch {
      throw .refused("This Mac's key for remote control can't be kept in the keychain: \(error.localizedDescription)")
    }
    #else
    throw .refused("Remote control isn't there on this system.")
    #endif
  }
}

/// The servers this computer paired with, in `servers.json` beside its key, readable only by the user.
public enum PairedServers {
  static var file: URL { Identity.folder.appending(path: "servers.json") }

  public static func load() -> [PairedServer] {
    guard let data = try? Data(contentsOf: file), data.count < 4 << 20 else { return [] }
    return (try? JSONDecoder().decode([PairedServer].self, from: data)) ?? []
  }

  public static func save(_ servers: [PairedServer]) throws {
    try FileManager.default.createDirectory(at: Identity.folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: Identity.folder.path)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(servers).write(to: file, options: [.atomic])
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
  }

  /// A server by its name, or by the start of its key's SHA-256 in hexadecimal (at least four digits).
  public static func find(_ given: String, in servers: [PairedServer]) throws(Failure) -> PairedServer {
    let lower = given.lowercased()
    let byName = servers.filter { $0.name.lowercased() == lower }
    if byName.count == 1, let server = byName.first { return server }
    let byKey = lower.count >= 4 ? servers.filter { $0.id.hasPrefix(lower) } : []
    if byKey.count == 1, let server = byKey.first { return server }
    if byName.count + byKey.count > 1 { throw .usage("Several paired servers are called \(given): give the start of the key (swirl servers).") }
    throw .usage("There's no paired server \(given). swirl servers lists them; swirl pair pairs another.")
  }
}

/// Remote control's own socket on the server (`<data>/remote/control.sock`), which only the server's user and root may use,
/// for `swirl pair` and `swirl devices` on the server itself, as `swirl-server pair` and `devices` have it.
final class RemoteControlChannel: Sendable {
  private let channel: SocketChannel
  private let reader = Mutex(ServerCore.FrameReader())
  let path: String

  init(path: String, timeout: Int) throws(Failure) {
    guard let channel = SocketChannel(path: path, timeout: timeout) else {
      let code = errno
      if code == ENOENT || code == ECONNREFUSED {
        throw .unreachable("Remote control doesn't run on this computer ([remote] enabled in the server's settings file).")
      }
      if code == EACCES || code == EPERM { throw .notAllowed("Pairing and devices are for the server's user and root: sudo -u swirl swirl …") }
      throw SocketChannel.problem(path, code: code)
    }
    self.channel = channel
    self.path = path
  }

  func send(_ type: String, _ members: [String: JSONValue]) -> Bool {
    var message = members
    message["type"] = .string(type)
    return channel.send(JSONValue.object(message).serialized)
  }

  /// The next message; nil when the connection ended.
  func receive() -> [String: JSONValue]? {
    reader.withLock { reader in channel.receive(&reader).flatMap { try? JSONValue(parsing: $0) }?.objectValue }
  }

  var isClosed: Bool { channel.isClosed }
}

/// Where the server's sockets are: as given, or as its settings file says, or where they usually are.
public enum ServerPaths {
  public static func load(_ invocation: Invocation) -> (socket: String, remote: String) {
    let environment = ProcessInfo.processInfo.environment
    let path = invocation.config ?? environment["SWIRL_CONFIG"] ?? "/etc/swirl/server.toml"
    let defaults = ServerDefaults.from(environment)
    let settings = (try? Data(contentsOf: URL(filePath: path))).flatMap { try? ServerSettings.read($0, file: path, defaults: defaults) }
    let data = settings?.data ?? defaults.data
    let socket = invocation.socket ?? environment["SWIRL_SOCKET"] ?? settings?.compatibility.socket ?? data + "/control.sock"
    return (socket, data + "/remote/control.sock")
  }
}

/// The version that runs, which Server/package.sh writes beside the programs. On a Mac the program is inside the app
/// (Contents/Helpers/swirl, from Scripts/build-command-line.sh), and has the app's version.
enum Version {
  static let number: String = {
    // The program itself, wherever it was started from: from a shell, the first argument is only "swirl".
    let program = (Bundle.main.executableURL ?? URL(filePath: CommandLine.arguments.first ?? "swirl")).resolvingSymlinksInPath()
    let above = program.deletingLastPathComponent().deletingLastPathComponent()
    var text = (try? String(contentsOf: above.appending(path: "share/swirl/version"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    if text == nil, let data = try? Data(contentsOf: above.appending(path: "Info.plist")), data.count < 1 << 20,
      let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
      text = info["CFBundleShortVersionString"] as? String
    }
    guard let text, !text.isEmpty, text.count <= 32, text.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-+".contains($0)) }) else {
      return "development"
    }
    return text
  }()
}
