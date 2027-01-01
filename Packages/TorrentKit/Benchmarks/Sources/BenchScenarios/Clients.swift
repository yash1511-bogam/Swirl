import BenchKit
import BenchSwarm
import Foundation
import Synchronization

/// Another client, run as a program on the same Mac as Swirl, against the same simulated peers on the same line. They're
/// set up like in the network of the interoperability tests (Packages/TorrentKit/Interop): no DHT, peer exchange or local discovery, TCP only,
/// several connections from one address allowed, no queue, and the same connection limits as Swirl gets. Those tests run them in
/// containers; here they must share the machine with Swirl, so that their numbers can be put beside each other.
protocol OtherClient: Sendable {
  var name: String { get }
  /// Starts it with a profile of its own in `folder`, which nothing else uses.
  func start(in folder: URL, peerPort: UInt16, limits: ClientLimits) async throws -> ChildProcess
  func describe() async throws -> ClientInfo
  /// Its name for the torrent.
  func add(_ torrent: Data, hash: String, saveTo folder: URL, isSeeding: Bool) async throws
  func status(_ hash: String) async throws -> OtherStatus
  func shutdown() async
}

struct ClientLimits: Sendable {
  var connections: Int
  var connectionsPerTorrent: Int
}

struct OtherStatus: Sendable {
  var progress: Double
  var isComplete: Bool
  var problem: String?
}

struct ClientProblem: Error, CustomStringConvertible {
  var description: String
}

/// Requests to another client's interface on this Mac, with a time limit and a size limit on what comes back.
struct LocalHTTP: Sendable {
  static let limit = 8 << 20
  let session: URLSession

  init(timeout: TimeInterval = 15) {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = timeout
    configuration.timeoutIntervalForResource = timeout * 4
    configuration.httpShouldSetCookies = false
    configuration.urlCache = nil
    configuration.connectionProxyDictionary = [:]
    session = URLSession(configuration: configuration)
  }

  func send(_ url: URL, method: String = "GET", headers: [String: String] = [:], body: Data? = nil) async throws -> (status: Int, headers: [String: String], body: Data) {
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
    request.httpMethod = method
    for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
    request.httpBody = body
    let (data, response) = try await session.data(for: request)
    guard let http = response as? HTTPURLResponse else { throw ClientProblem(description: "\(url.path) didn't answer with HTTP") }
    guard data.count <= Self.limit else { throw ClientProblem(description: "\(url.path) answered with \(data.count) bytes") }
    var fields: [String: String] = [:]
    for (name, value) in http.allHeaderFields {
      if let name = name as? String, let value = value as? String { fields[name.lowercased()] = value }
    }
    return (http.statusCode, fields, data)
  }

  static func form(_ fields: [(String, String)]) -> Data {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._~")
    let pairs = fields.map { name, value in
      "\(name.addingPercentEncoding(withAllowedCharacters: allowed) ?? name)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")"
    }
    return Data(pairs.joined(separator: "&").utf8)
  }

  static func object(_ data: Data) throws -> [String: Any] {
    guard let object = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? [String: Any] else {
      throw ClientProblem(description: "Not a JSON object: \(String(decoding: data.prefix(200), as: UTF8.self))")
    }
    return object
  }

  static func number(_ value: Any?) -> Double? {
    if let number = value as? NSNumber { return number.doubleValue }
    if let text = value as? String { return Double(text) }
    return nil
  }

  static func text(_ value: Any?) -> String? {
    if let text = value as? String { return text }
    if let number = value as? NSNumber { return number.stringValue }
    return nil
  }
}

/// A free port on the loopback interface, for a client's interface or its peers.
func freePort() throws -> UInt16 {
  let (socket, port) = try Socket.listen()
  socket.close()
  return port
}

/// A value behind a lock, for structs that can't carry a lock themselves.
final class Shared<Value: Sendable>: Sendable {
  private let mutex: Mutex<Value>
  init(_ value: Value) { mutex = Mutex(value) }
  var value: Value { mutex.withLock { $0 } }
  func set(_ value: Value) { mutex.withLock { $0 = value } }
}

// MARK: qBittorrent

/// qBittorrent through its WebUI API (version 2), the way the interoperability tests' driver does it. `qbittorrent-nox`, or the app's own program
/// with its interface switched on.
struct QBittorrentClient: OtherClient {
  let name = "qbittorrent"
  let executable: URL
  private let http = LocalHTTP()
  private let api = Shared<URL?>(nil)

  init(executable: URL) { self.executable = executable }

  /// The interoperability tests' settings, if they're there, so that both measure the same qBittorrent. Otherwise the same, written here.
  static func baseSettings() -> String {
    let interop = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../Interop/Network/clients/qbittorrent/qBittorrent.conf")
      .standardized
    if let text = try? String(contentsOf: interop, encoding: .utf8), text.contains("[BitTorrent]") { return text }
    return """
      [BitTorrent]
      Session\\QueueingSystemEnabled=false
      Session\\DHTEnabled=false
      Session\\PeXEnabled=false
      Session\\LSDEnabled=false
      Session\\MultiConnectionsPerIp=true
      Session\\SSRFMitigation=false
      Session\\AnonymousModeEnabled=false

      [LegalNotice]
      Accepted=true

      [Network]
      PortForwardingEnabled=false

      [WebUI]
      LocalHostAuth=false
      HostHeaderValidation=false
      CSRFProtection=false
      """
  }

  /// Replaces or adds `key=value` in a section of an INI file.
  static func setting(_ key: String, _ value: String, section: String, in text: String) -> String {
    var lines = text.components(separatedBy: "\n")
    guard let header = lines.firstIndex(of: "[\(section)]") else { return text + "\n[\(section)]\n\(key)=\(value)\n" }
    var index = header + 1
    while index < lines.count, !lines[index].hasPrefix("[") {
      if lines[index].hasPrefix(key + "=") {
        lines[index] = "\(key)=\(value)"
        return lines.joined(separator: "\n")
      }
      index += 1
    }
    lines.insert("\(key)=\(value)", at: header + 1)
    return lines.joined(separator: "\n")
  }

  func start(in folder: URL, peerPort: UInt16, limits: ClientLimits) async throws -> ChildProcess {
    let port = try freePort()
    var text = Self.baseSettings()
    let settings: [(key: String, value: String, section: String)] = [
      ("Port", String(port), "WebUI"), ("Address", "127.0.0.1", "WebUI"), ("Enabled", "true", "WebUI"),
      ("Session\\Port", String(peerPort), "BitTorrent"), ("Session\\DefaultSavePath", folder.appending(path: "downloads").path, "BitTorrent"),
      ("Session\\TempPathEnabled", "false", "BitTorrent"),
      // The interface's settings under Preferences as well, where qBittorrent has kept them. And nothing from the internet:
      // without these it fetches a database of the peers' countries, and the app looks for a newer version of itself.
      ("WebUI\\Port", String(port), "Preferences"), ("WebUI\\Address", "127.0.0.1", "Preferences"), ("WebUI\\Enabled", "true", "Preferences"),
      ("WebUI\\LocalHostAuth", "false", "Preferences"), ("WebUI\\HostHeaderValidation", "false", "Preferences"),
      ("WebUI\\CSRFProtection", "false", "Preferences"), ("Connection\\ResolvePeerCountries", "false", "Preferences"),
      ("Advanced\\updateCheck", "false", "Preferences"),
    ]
    for (key, value, section) in settings {
      text = Self.setting(key, value, section: section, in: text)
    }
    let config = folder.appending(path: "qBittorrent/config/qBittorrent.conf")
    try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
    try text.write(to: config, atomically: true, encoding: .utf8)
    let process = try ChildProcess(
      "qbittorrent", executable: executable, arguments: ["--profile=\(folder.path)", "--webui-port=\(port)"],
      log: folder.appending(path: "qbittorrent.log"), readsOutput: false)
    let base = URL(string: "http://127.0.0.1:\(port)/api/v2/")!
    api.set(base)
    try await waitUntilReady(timeout: 60)
    // The same as the interoperability tests set, with Swirl's limits on connections.
    let preferences: [String: Any] = [
      "encryption": 0, "dht": false, "pex": false, "lsd": false, "bittorrent_protocol": 1, "listen_port": Int(peerPort), "random_port": false,
      "upnp": false, "enable_multi_connections_from_same_ip": true, "queueing_enabled": false, "max_ratio_enabled": false,
      "max_seeding_time_enabled": false, "ssrf_mitigation": false, "block_peers_on_privileged_ports": false, "ip_filter_enabled": false,
      "anonymous_mode": false, "add_trackers_enabled": false, "resolve_peer_countries": false, "dl_limit": 0, "up_limit": 0,
      "max_connec": limits.connections, "max_connec_per_torrent": limits.connectionsPerTorrent, "save_path": folder.appending(path: "downloads").path,
    ]
    let json = String(decoding: try JSONSerialization.data(withJSONObject: preferences, options: [.sortedKeys]), as: UTF8.self)
    _ = try await call("app/setPreferences", [("json", json)])
    return process
  }

  private func url(_ path: String, _ query: [(String, String)] = []) throws -> URL {
    guard let base = api.value, var components = URLComponents(url: base.appending(path: path), resolvingAgainstBaseURL: false) else {
      throw ClientProblem(description: "qBittorrent isn't running")
    }
    if !query.isEmpty { components.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) } }
    guard let url = components.url else { throw ClientProblem(description: "No address for \(path)") }
    return url
  }

  /// Newer versions only take some requests with POST, older ones with GET; a 405 tries the other way.
  private func call(_ path: String, _ fields: [(String, String)] = [], post: Bool = true) async throws -> Data {
    func send(_ post: Bool) async throws -> (status: Int, headers: [String: String], body: Data) {
      if post {
        return try await http.send(try url(path), method: "POST", headers: ["Content-Type": "application/x-www-form-urlencoded"], body: LocalHTTP.form(fields))
      }
      return try await http.send(try url(path, fields))
    }
    var response = try await send(post)
    if response.status == 405 { response = try await send(!post) }
    guard (200..<300).contains(response.status) else {
      throw ClientProblem(description: "qBittorrent \(path): HTTP \(response.status) \(String(decoding: response.body.prefix(200), as: UTF8.self))")
    }
    return response.body
  }

  private func waitUntilReady(timeout: Double) async throws {
    let deadline = Monotonic.now + UInt64(timeout * 1e9)
    var last = "no answer"
    while Monotonic.now < deadline {
      do {
        _ = try await call("app/version", post: false)
        return
      } catch {
        last = String(describing: error)
      }
      try await Task.sleep(for: .milliseconds(250))
    }
    throw ClientProblem(description: "qBittorrent's interface didn't answer within \(Int(timeout)) seconds: \(last)")
  }

  func describe() async throws -> ClientInfo {
    let version = String(decoding: try await call("app/version", post: false), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    let build = try? LocalHTTP.object(try await call("app/buildInfo", post: false))
    let preferences = (try? LocalHTTP.object(try await call("app/preferences", post: false))) ?? [:]
    var settings: [String: String] = [:]
    for key in [
      "encryption", "bittorrent_protocol", "max_connec", "max_connec_per_torrent", "max_uploads", "max_uploads_per_torrent", "disk_cache",
      "disk_io_type", "async_io_threads", "hashing_threads", "send_buffer_watermark", "enable_multi_connections_from_same_ip",
    ] {
      if let value = LocalHTTP.text(preferences[key]) { settings[key] = value }
    }
    return ClientInfo(
      name: "qBittorrent", version: version, engine: LocalHTTP.text(build?["libtorrent"]).map { "libtorrent \($0)" }, path: executable.path,
      settings: settings)
  }

  func add(_ torrent: Data, hash: String, saveTo folder: URL, isSeeding: Bool) async throws {
    let boundary = "swirl-bench-\(UUID().uuidString)"
    var body = Data()
    func field(_ name: String, _ value: String) {
      body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
    }
    body.append(
      Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"torrents\"; filename=\"\(hash).torrent\"\r\nContent-Type: application/x-bittorrent\r\n\r\n".utf8))
    body.append(torrent)
    body.append(Data("\r\n".utf8))
    field("savepath", folder.path)
    // Before version 5 it was "paused".
    field("stopped", "false")
    field("paused", "false")
    // Its data was checked when it was made; Swirl doesn't check it again either.
    field("skip_checking", isSeeding ? "true" : "false")
    field("contentLayout", "Original")
    field("autoTMM", "false")
    body.append(Data("--\(boundary)--\r\n".utf8))
    let response = try await http.send(try url("torrents/add"), method: "POST", headers: ["Content-Type": "multipart/form-data; boundary=\(boundary)"], body: body)
    let text = String(decoding: response.body, as: UTF8.self)
    guard response.status == 200, !text.contains("Fails") else { throw ClientProblem(description: "qBittorrent didn't add the torrent: \(text)") }
  }

  func status(_ hash: String) async throws -> OtherStatus {
    let body = try await call("torrents/info", [("hashes", hash)], post: false)
    guard let list = try JSONSerialization.jsonObject(with: body) as? [[String: Any]], let torrent = list.first else {
      return OtherStatus(progress: 0, isComplete: false)
    }
    let state = LocalHTTP.text(torrent["state"]) ?? ""
    let progress = LocalHTTP.number(torrent["progress"]) ?? 0
    let left = LocalHTTP.number(torrent["amount_left"]) ?? 1
    let seeding = ["uploading", "stalledUP", "pausedUP", "stoppedUP", "queuedUP", "forcedUP"].contains(state)
    return OtherStatus(
      progress: progress, isComplete: seeding && left == 0 && progress >= 1,
      problem: state == "error" || state == "missingFiles" ? "qBittorrent: \(state)" : nil)
  }

  func shutdown() async { _ = try? await call("app/shutdown") }
}

// MARK: Transmission

/// `transmission-daemon` through its RPC, with the settings of the interoperability tests' network.
struct TransmissionClient: OtherClient {
  let name = "transmission"
  let executable: URL
  private let http = LocalHTTP()
  private let address = Shared<URL?>(nil)
  private let token = Shared<String?>(nil)

  init(executable: URL) { self.executable = executable }

  func start(in folder: URL, peerPort: UInt16, limits: ClientLimits) async throws -> ChildProcess {
    let port = try freePort()
    let downloads = folder.appending(path: "downloads")
    let settings: [String: Any] = [
      "dht-enabled": false, "lpd-enabled": false, "pex-enabled": false, "utp-enabled": false, "port-forwarding-enabled": false,
      "peer-port": Int(peerPort), "peer-port-random-on-start": false, "rpc-enabled": true, "rpc-port": Int(port), "rpc-bind-address": "127.0.0.1",
      "rpc-authentication-required": false, "rpc-whitelist-enabled": true, "rpc-whitelist": "127.0.0.1", "rpc-host-whitelist-enabled": false,
      "download-dir": downloads.path, "incomplete-dir-enabled": false, "encryption": 1, "peer-limit-global": limits.connections,
      "peer-limit-per-torrent": limits.connectionsPerTorrent, "download-queue-enabled": false, "seed-queue-enabled": false,
      "queue-stalled-enabled": false, "start-added-torrents": true, "speed-limit-down-enabled": false, "speed-limit-up-enabled": false,
      "alt-speed-enabled": false, "ratio-limit-enabled": false, "idle-seeding-limit-enabled": false, "blocklist-enabled": false,
      "rename-partial-files": false, "message-level": 2,
    ]
    try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
    try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys]).write(to: folder.appending(path: "settings.json"))
    let process = try ChildProcess(
      "transmission", executable: executable, arguments: ["--foreground", "--config-dir", folder.path],
      log: folder.appending(path: "transmission.log"), readsOutput: false)
    address.set(URL(string: "http://127.0.0.1:\(port)/transmission/rpc"))
    let deadline = Monotonic.now + 60_000_000_000
    while true {
      do {
        _ = try await call("session-get")
        return process
      } catch {
        guard Monotonic.now < deadline, process.isRunning else { throw ClientProblem(description: "Transmission didn't start: \(error)") }
        try await Task.sleep(for: .milliseconds(250))
      }
    }
  }

  /// One call. A 409 brings the session's token, which every request has to carry.
  private func call(_ method: String, _ arguments: [String: Any] = [:]) async throws -> [String: Any] {
    guard let url = address.value else { throw ClientProblem(description: "Transmission isn't running") }
    let request: [String: Any] = ["method": method, "arguments": arguments]
    let body = try JSONSerialization.data(withJSONObject: request, options: [.sortedKeys])
    for _ in 0..<3 {
      var headers = ["Content-Type": "application/json"]
      if let token = token.value { headers["X-Transmission-Session-Id"] = token }
      let response = try await http.send(url, method: "POST", headers: headers, body: body)
      if response.status == 409, let new = response.headers["x-transmission-session-id"] {
        token.set(new)
        continue
      }
      guard response.status == 200 else { throw ClientProblem(description: "Transmission \(method): HTTP \(response.status)") }
      let object = try LocalHTTP.object(response.body)
      guard LocalHTTP.text(object["result"]) == "success" else {
        throw ClientProblem(description: "Transmission \(method): \(LocalHTTP.text(object["result"]) ?? "no result")")
      }
      return object["arguments"] as? [String: Any] ?? [:]
    }
    throw ClientProblem(description: "Transmission keeps asking for a new session")
  }

  func describe() async throws -> ClientInfo {
    let session = try await call("session-get")
    var settings: [String: String] = [:]
    for key in [
      "encryption", "utp-enabled", "peer-limit-global", "peer-limit-per-torrent", "cache-size-mb", "upload-slots-per-torrent", "rpc-version",
    ] {
      if let value = LocalHTTP.text(session[key]) { settings[key] = value }
    }
    return ClientInfo(name: "Transmission", version: LocalHTTP.text(session["version"]) ?? "?", path: executable.path, settings: settings)
  }

  func add(_ torrent: Data, hash: String, saveTo folder: URL, isSeeding: Bool) async throws {
    // Transmission checks data that's already there before it seeds: it can't be told to trust it.
    let answer = try await call("torrent-add", ["metainfo": torrent.base64EncodedString(), "download-dir": folder.path, "paused": false])
    guard answer["torrent-added"] != nil || answer["torrent-duplicate"] != nil else { throw ClientProblem(description: "Transmission didn't add the torrent") }
  }

  func status(_ hash: String) async throws -> OtherStatus {
    let answer = try await call("torrent-get", ["ids": [hash], "fields": ["hashString", "status", "percentDone", "leftUntilDone", "error", "errorString"]])
    guard let torrents = answer["torrents"] as? [[String: Any]], let torrent = torrents.first(where: { LocalHTTP.text($0["hashString"])?.lowercased() == hash })
    else { return OtherStatus(progress: 0, isComplete: false) }
    let status = Int(LocalHTTP.number(torrent["status"]) ?? -1)
    let percent = LocalHTTP.number(torrent["percentDone"]) ?? 0
    let left = LocalHTTP.number(torrent["leftUntilDone"]) ?? 1
    let error = Int(LocalHTTP.number(torrent["error"]) ?? 0)
    return OtherStatus(
      progress: percent, isComplete: left == 0 && percent >= 1 && [0, 5, 6].contains(status),
      problem: error == 3 ? "Transmission: \(LocalHTTP.text(torrent["errorString"]) ?? "local error")" : nil)
  }

  func shutdown() async { _ = try? await call("session-close") }
}
