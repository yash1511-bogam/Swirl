import Foundation
import Synchronization

/// Deluge through the JSON-RPC of its web interface, which passes calls on to the daemon.
public struct Deluge: ClientDriver {
  public let kind = ClientKind.deluge
  let endpoint: ClientEndpoint
  let http: HTTPClient
  let state = State()
  /// The web interface's password in the network's configuration.
  static let password = "deluge"

  final class State: Sendable {
    let cookie = Mutex<String?>(nil)
    let nextID = Mutex(1)
  }

  init(endpoint: ClientEndpoint, http: HTTPClient) {
    self.endpoint = endpoint
    self.http = http
  }

  func call(_ method: String, _ parameters: [Any] = []) async throws -> Any? {
    if state.cookie.withLock({ $0 }) == nil, method != "auth.login" { try await logIn() }
    let id = state.nextID.withLock { value -> Int in
      defer { value += 1 }
      return value
    }
    var headers = ["Content-Type": "application/json", "Accept": "application/json"]
    if let cookie = state.cookie.withLock({ $0 }) { headers["Cookie"] = "_session_id=\(cookie)" }
    let response = try await http.send(
      endpoint.apiBase.appending(path: "json"), method: "POST", headers: headers,
      body: try JSON.data(["method": method, "params": parameters, "id": id] as [String: Any]))
    guard response.status == 200 else { throw InteropError.client("Deluge \(method): HTTP \(response.status)") }
    if let session = cookie(named: "_session_id", in: response) { state.cookie.withLock { $0 = session } }
    let object = try JSON.object(response.body)
    if let error = object["error"] as? [String: Any] {
      // An expired session is "Not authenticated"; logging in again helps.
      if JSON.int(error["code"]) == 1, method != "auth.login" {
        state.cookie.withLock { $0 = nil }
      }
      throw InteropError.client("Deluge \(method): \(JSON.string(error["message"]) ?? "error")")
    }
    return object["result"]
  }

  func logIn() async throws {
    guard JSON.bool(try await call("auth.login", [Self.password])) == true else {
      throw InteropError.client("Deluge didn't accept the password")
    }
    guard state.cookie.withLock({ $0 }) != nil else { throw InteropError.client("Deluge gave no session") }
    // The web interface has to be connected to the daemon before core calls work.
    if JSON.bool(try await call("web.connected")) != true {
      let hosts = try await call("web.get_hosts") as? [[Any]] ?? []
      guard let host = JSON.string(hosts.first?.first) else { throw InteropError.client("Deluge's web interface knows no daemon") }
      _ = try await call("web.connect", [host])
    }
  }

  public func waitUntilReady(timeout: Duration) async throws {
    try await poll("interface", timeout: timeout) {
      state.cookie.withLock { $0 = nil }
      try await logIn()
      return JSON.bool(try await call("web.connected")) == true
    }
  }

  public func version() async throws -> String {
    let version = JSON.string(try await call("daemon.info")) ?? "?"
    let library = JSON.string(try? await call("core.get_libtorrent_version")).map { " (libtorrent \($0))" } ?? ""
    return "Deluge \(version)\(library)"
  }

  public func apply(_ settings: ClientSettings) async throws {
    // 0 forced, 1 enabled, 2 disabled; levels: 0 handshake only, 1 the whole stream, 2 either.
    let policy = settings.encryption == .required ? 0 : settings.encryption == .off ? 2 : 1
    let config: [String: Any] = [
      "enc_in_policy": policy, "enc_out_policy": policy, "enc_level": settings.encryption == .required ? 1 : 2,
      "dht": settings.dht, "utpex": settings.pex, "lsd": settings.lpd, "upnp": false, "natpmp": false,
      "random_port": false, "listen_ports": [Int(endpoint.peerPort), Int(endpoint.peerPort)],
      "max_connections_global": -1, "max_connections_per_torrent": -1, "max_upload_slots_global": -1,
      "max_active_downloading": -1, "max_active_seeding": -1, "max_active_limit": -1, "dont_count_slow_torrents": true,
      "stop_seed_at_ratio": false, "share_ratio_limit": -1.0, "seed_time_limit": -1, "max_download_speed": -1.0,
      "max_upload_speed": -1.0, "pre_allocate_storage": false, "new_release_check": false,
    ]
    _ = try await call("core.set_config", [config])
  }

  public func add(_ source: TorrentSource, id: TorrentKey, savePath: String, paused: Bool) async throws {
    let options: [String: Any] = ["download_location": savePath, "add_paused": paused, "auto_managed": false]
    let result: Any?
    switch source {
    case .file(let data):
      result = try await call("core.add_torrent_file", ["\(id.hex).torrent", data.base64EncodedString(), options])
    case .magnet(let link):
      result = try await call("core.add_torrent_magnet", [link, options])
    }
    guard let added = JSON.string(result)?.lowercased(), id.names.contains(added) else {
      throw InteropError.client("Deluge added \(JSON.string(result) ?? "nothing") instead of \(id.libtorrentHex)")
    }
  }

  /// Deluge's name for the torrent: libtorrent's (`TorrentKey.libtorrentHex`), or for one that it took from a link the hash
  /// it read there. Nil while it doesn't know the torrent.
  func torrentName(_ id: TorrentKey) async throws -> String? {
    let known = Set((try await call("core.get_session_state") as? [String] ?? []).map { $0.lowercased() })
    return id.names.first { known.contains($0) }
  }

  func knownName(_ id: TorrentKey) async throws -> String {
    guard let name = try await torrentName(id) else { throw InteropError.client("Deluge doesn't know \(id)") }
    return name
  }

  public func status(_ id: TorrentKey) async throws -> ClientTorrent? {
    let keys = ["state", "progress", "is_finished", "total_done", "total_wanted", "message", "peers", "has_metadata"]
    guard let name = try await torrentName(id), let status = try await call("core.get_torrent_status", [name, keys]) as? [String: Any],
      !status.isEmpty
    else { return nil }
    let state = JSON.string(status["state"]) ?? "?"
    let done = JSON.int(status["total_done"]) ?? 0
    let wanted = JSON.int(status["total_wanted"]) ?? 0
    let metadata = JSON.bool(status["has_metadata"]) ?? true
    let peers = (status["peers"] as? [[String: Any]] ?? []).map { peer in
      ClientPeer(address: JSON.string(peer["ip"]) ?? "?", client: JSON.string(peer["client"]))
    }
    let message = JSON.string(status["message"]) ?? ""
    return ClientTorrent(
      progress: (JSON.double(status["progress"]) ?? 0) / 100,
      isComplete: metadata && wanted > 0 && done >= wanted && JSON.bool(status["is_finished"]) == true && state != "Checking",
      isChecking: state == "Checking", isPaused: state == "Paused",
      error: state == "Error" ? "Deluge: \(message)" : nil, peers: peers, state: state)
  }

  public func pause(_ id: TorrentKey) async throws {
    let name = try await knownName(id)
    _ = try await call("core.pause_torrents", [[name]])
  }

  public func verify(_ id: TorrentKey) async throws {
    let name = try await knownName(id)
    _ = try await call("core.force_recheck", [[name]])
  }

  /// libtorrent holds a reannounce back until the tracker's minimum interval, which opentracker sets to a quarter of an hour.
  /// Paused and continued, the torrent announces at once.
  public func reannounce(_ id: TorrentKey) async throws {
    try await pause(id)
    try await poll("pausing", timeout: .seconds(20)) { try await status(id)?.isPaused == true }
    try await resume(id)
  }

  public func resume(_ id: TorrentKey) async throws {
    let name = try await knownName(id)
    _ = try await call("core.resume_torrents", [[name]])
  }

  public func connect(_ id: TorrentKey, to address: String) async throws {
    guard let split = address.lastIndex(of: ":"), let port = Int(address[address.index(after: split)...]) else {
      throw InteropError.client("Not an address: \(address)")
    }
    let host = address[..<split].trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    let name = try await knownName(id)
    _ = try await call("core.connect_peer", [name, host, port])
  }

  public func removeAll() async throws {
    let ids = try await call("core.get_session_state") as? [String] ?? []
    for torrent in ids { _ = try await call("core.remove_torrent", [torrent, false]) }
  }
}
