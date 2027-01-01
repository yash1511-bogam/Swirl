import Foundation
import Glibc
import OSLog
import ServerCore
import Synchronization

/// Accepts connections on an address and gives each one a thread of its own, up to a limit. Reading and writing have time
/// limits, so nobody keeps a thread by sending nothing.
final class Listener: Sendable {
  private let descriptor: Int32
  private let open = Mutex(0)
  private let isStopped = Mutex(false)

  init(_ address: ServerSettings.Address, limit: Int, handle: @escaping @Sendable (_ client: Int32, _ peer: String) -> Void) throws {
    descriptor = try Posix.listen(on: address)
    let thread = Thread { [self] in accept(limit: limit, handle: handle) }
    thread.name = "Swirl.listener"
    thread.start()
  }

  private func accept(limit: Int, handle: @escaping @Sendable (_ client: Int32, _ peer: String) -> Void) {
    while !isStopped.withLock({ $0 }) {
      guard let accepted = Posix.accept(descriptor) else {
        let code = errno
        guard code == EINTR || code == ECONNABORTED || code == EMFILE || code == ENFILE else { return }
        // Out of descriptors: wait a little rather than spin.
        if code == EMFILE || code == ENFILE { usleep(100_000) }
        continue
      }
      let (client, peer) = accepted
      let isAllowed = open.withLock { count -> Bool in
        guard count < limit else { return false }
        count += 1
        return true
      }
      guard isAllowed else {
        close(client)
        continue
      }
      Posix.timeouts(client, receive: 10, send: 30)
      let worker = Thread { [self] in
        handle(client, peer)
        close(client)
        open.withLock { $0 -= 1 }
      }
      worker.stackSize = 512 << 10
      worker.start()
    }
  }

  func stop() {
    isStopped.withLock { $0 = true }
    shutdown(descriptor, Int32(SHUT_RDWR))
    close(descriptor)
  }

  /// The head of a request, read with the limits of `HTTPRequestHead`, all of it within ten seconds, so that nobody keeps a
  /// thread by sending a byte now and then.
  static func head(_ client: Int32) -> (HTTPRequestHead?, Int) {
    var bytes: [UInt8] = []
    let deadline = DispatchTime.now().uptimeNanoseconds + 10_000_000_000
    while DispatchTime.now().uptimeNanoseconds < deadline {
      guard let data = Posix.read(client, limit: 4096) else { return (nil, 0) }
      bytes.append(contentsOf: data)
      do {
        if let parsed = try HTTPRequestHead.parse(bytes) { return (parsed.head, 200) }
      } catch HTTPRequestHead.Problem.tooLarge {
        return (nil, 431)
      } catch HTTPRequestHead.Problem.version {
        return (nil, 505)
      } catch {
        return (nil, 400)
      }
    }
    return (nil, 408)
  }

  static func refuse(_ client: Int32, _ status: Int) {
    let reason =
      switch status {
      case 400: "Bad Request"
      case 404: "Not Found"
      case 405: "Method Not Allowed"
      case 408: "Request Timeout"
      case 431: "Request Header Fields Too Large"
      case 503: "Service Unavailable"
      case 505: "HTTP Version Not Supported"
      default: "Error"
      }
    Posix.writeAll(client, HTTPRequestHead.response(status, reason, body: Data("\(reason)\n".utf8)))
  }
}

/// Runs async work from a thread of a listener and waits for it, at most `timeout` seconds.
func waiting<T: Sendable>(_ timeout: Double, _ work: @escaping @Sendable () async -> T) -> T? {
  let result = Box<T>()
  let done = DispatchSemaphore(value: 0)
  Task {
    result.set(await work())
    done.signal()
  }
  guard done.wait(timeout: .now() + timeout) == .success else { return nil }
  return result.value
}

/// The status address (`[status] listen`, 127.0.0.1:8471 unless the file says otherwise): `/health` for whoever watches
/// the service, `/status` with the version and uptime, and `/metrics` in Prometheus's format. None of it has names,
/// addresses or passwords.
enum StatusServer {
  static func serve(_ client: Int32, supervisor: Supervisor) {
    let (head, problem) = Listener.head(client)
    guard let head else { return Listener.refuse(client, problem) }
    guard head.method == "GET" || head.method == "HEAD" else { return Listener.refuse(client, 405) }
    let isHead = head.method == "HEAD"
    switch head.path {
    case "/health", "/healthz":
      let (isHealthy, text) = waiting(5) { await supervisor.health() } ?? (false, "busy")
      Posix.writeAll(client, HTTPRequestHead.response(isHealthy ? 200 : 503, isHealthy ? "OK" : "Service Unavailable", body: Data("\(text)\n".utf8), isHead: isHead))
    case "/status":
      let body = waiting(5) { await supervisor.status() } ?? Data("{}".utf8)
      Posix.writeAll(client, HTTPRequestHead.response(200, "OK", type: "application/json", body: body, isHead: isHead))
    case "/metrics":
      guard let numbers = waiting(10, { await supervisor.numbers() }) else { return Listener.refuse(client, 503) }
      Posix.writeAll(client, HTTPRequestHead.response(200, "OK", type: MetricsText.contentType, body: Data(MetricsText.render(numbers).utf8), isHead: isHead))
    default: Listener.refuse(client, 404)
    }
  }
}

/// Watching from the server: files play on any device while they still download. `/play/<secret>/<name>` passes the
/// player's requests, with their ranges, to the engine's own address for the file, which only works on the server. With
/// `?convert=720p` (or 1080p, 480p, audio) and `&start=<seconds>`, FFmpeg makes it a fragmented MP4 that suits the device
/// and its line. Each secret is 256 random bits, works for one file and only for a while (`PlayLinks`).
enum PlayServer {
  /// The same qualities as the apps' conversions (RemoteConverting.swift), from ServerCore, where they're tested.
  typealias Profile = ConversionProfile

  static let profiles = ConversionProfile.all

  /// From a listener's thread.
  static func serve(_ client: Int32, peer: String, supervisor: Supervisor) {
    let (head, problem) = Listener.head(client)
    guard let head else { return Listener.refuse(client, problem) }
    _ = waiting(24 * 3600) { await supervisor.play(head, peer: peer, to: client) }
  }

  static func serve(_ head: HTTPRequestHead, peer: String, client: Int32, supervisor: Supervisor) async {
    guard head.method == "GET" || head.method == "HEAD" else { return Listener.refuse(client, 405) }
    // "/play/<secret>/<name>": the name, and what's beside it, may have slashes of their own.
    let parts = head.path.split(separator: "/", maxSplits: 3, omittingEmptySubsequences: false)
    guard parts.count == 3 || parts.count == 4, parts[0].isEmpty, parts[1] == "play" else { return Listener.refuse(client, 404) }
    let tail = parts.count == 4 ? String(parts[3]) : ""
    guard let link = await supervisor.open(String(parts[2]), peer: peer), let target = URL(string: link.target),
      let port = target.port.flatMap({ UInt16(exactly: $0) }), target.host == "127.0.0.1", let upstream = path(of: target, for: tail)
    else { return Listener.refuse(client, 404) }
    let profile = head.query["convert"].flatMap { name in profiles.first { $0.name == name } }
    if head.query["convert"] != nil, profile == nil { return Listener.refuse(client, 404) }
    guard await supervisor.beginStream(converting: profile != nil) else { return Listener.refuse(client, 503) }
    let threads = supervisor.settings.conversionThreads
    let tools = supervisor.settings.tools
    // The bytes go on a thread of their own, as they may for hours.
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let thread = Thread {
        if let profile {
          convert(head, client: client, source: "http://127.0.0.1:\(port)\(upstream)", profile: profile, threads: threads, tools: tools)
        } else {
          pass(head, client: client, port: port, path: upstream)
        }
        continuation.resume()
      }
      thread.start()
    }
    await supervisor.endStream(converting: profile != nil)
  }

  /// The engine's path for what the player asks: the file itself, or something next to it, such as a playlist's parts.
  static func path(of target: URL, for tail: String) -> String? {
    let own = target.path(percentEncoded: true)
    guard !tail.isEmpty else { return own }
    // Names keep their escapes, such as %20, but dots, slashes and NUL written as escapes would get past these checks once the
    // engine reads the path. A part that's only "." or "..", or empty, would leave the folder; a name with two dots in it, such
    // as "Film..mkv", is a name like any other.
    let lowered = tail.lowercased()
    guard tail.utf8.count <= 1024, !tail.utf8.contains(0), !tail.contains("\\"), !["%2e", "%2f", "%5c", "%00"].contains(where: { lowered.contains($0) }),
      tail.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
    else { return nil }
    // An address without a path of its own has its files at the root.
    let folder = own.hasSuffix("/") ? own : own.lastIndex(of: "/").map { String(own[...$0]) } ?? "/"
    return folder + tail
  }

  /// Passes the request to the engine and its answer back, with nothing but the range from the player.
  static func pass(_ head: HTTPRequestHead, client: Int32, port: UInt16, path: String) {
    // The engine waits up to two minutes for the pieces under the read head.
    guard let engine = try? Posix.connect(to: ServerSettings.Address(host: "127.0.0.1", port: port, isIPv6: false), timeout: 150) else {
      return Listener.refuse(client, 503)
    }
    defer { close(engine) }
    var request = "\(head.method) \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n"
    if let range = head.headers["range"], range.utf8.count <= 128, range.wholeMatch(of: /bytes=[0-9]*-[0-9]*/) != nil { request += "Range: \(range)\r\n" }
    guard Posix.writeAll(engine, Data((request + "\r\n").utf8)) else { return }
    while let data = Posix.read(engine, limit: 256 << 10) {
      guard Posix.writeAll(client, data) else { return }
    }
  }

  /// FFmpeg reads from the engine's address on the server, and its output goes to the player as it comes. Its own messages
  /// would name the file, so they go nowhere. Swirl's guard starts it (ToolGuard.c) with that one address and nothing else:
  /// the input may only be a kind of file that holds a film, and lead nowhere further, and no file may be read or written.
  static func convert(_ head: HTTPRequestHead, client: Int32, source: String, profile: Profile, threads: Int, tools: String?) {
    let start = ConversionProfile.start(head.query["start"].flatMap(Double.init))
    // The same FFmpeg as for the apps' conversions (RemoteConverting.swift).
    guard let process = ConverterProcess.start(source: source, profile: profile, start: start, threads: threads, tools: tools) else {
      return Listener.refuse(client, 503)
    }
    defer {
      process.terminate()
      process.closeOutput()
    }
    let response = "HTTP/1.1 200 OK\r\nContent-Type: \(profile.type)\r\nCache-Control: no-store\r\nAccept-Ranges: none\r\nConnection: close\r\n\r\n"
    guard Posix.writeAll(client, Data(response.utf8)), head.method == "GET" else { return }
    while let data = process.read() {
      // A player that's gone ends FFmpeg too.
      guard Posix.writeAll(client, data) else { return }
    }
  }

  /// Swirl's guard among the tools, which starts the system's FFmpeg. Never the system's by itself, which would have the
  /// server's rights.
  static func ffmpeg(_ tools: String?) -> String? {
    let candidates = [tools.map { $0 + "/ffmpeg" }, Defaults.tools + "/ffmpeg"].compactMap { $0 }
    return candidates.first { access($0, X_OK) == 0 }
  }
}
