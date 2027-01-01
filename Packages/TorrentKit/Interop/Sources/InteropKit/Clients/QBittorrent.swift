import Foundation

/// qBittorrent's WebUI API (version 2). Its configuration in the network lets the gateway in without a password.
public struct QBittorrent: ClientDriver {
  public let kind = ClientKind.qbittorrent
  let endpoint: ClientEndpoint
  let http: HTTPClient

  init(endpoint: ClientEndpoint, http: HTTPClient) {
    self.endpoint = endpoint
    self.http = http
  }

  func url(_ path: String, _ query: [(String, String)] = []) -> URL {
    var components = URLComponents(url: endpoint.apiBase.appending(path: "api/v2/\(path)"), resolvingAgainstBaseURL: false)!
    if !query.isEmpty { components.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) } }
    return components.url!
  }

  /// Newer versions only take some requests with POST, older ones with GET; a 405 tries the other way.
  func call(_ path: String, _ fields: [(String, String)] = [], post: Bool = true) async throws -> HTTPResponse {
    var response = try await send(path, fields, post: post)
    if response.status == 405 { response = try await send(path, fields, post: !post) }
    guard (200..<300).contains(response.status) else {
      throw InteropError.client("qBittorrent \(path): HTTP \(response.status) \(String(decoding: response.body.prefix(200), as: UTF8.self))")
    }
    return response
  }

  func send(_ path: String, _ fields: [(String, String)], post: Bool) async throws -> HTTPResponse {
    if post {
      return try await http.send(
        url(path), method: "POST", headers: ["Content-Type": "application/x-www-form-urlencoded"], body: formEncoded(fields))
    }
    return try await http.send(url(path, fields))
  }

  public func waitUntilReady(timeout: Duration) async throws {
    try await poll("interface", timeout: timeout) { try await call("app/version", post: false).status == 200 }
  }

  public func version() async throws -> String {
    let version = String(decoding: try await call("app/version", post: false).body, as: UTF8.self)
    let build = try? JSON.object(try await call("app/buildInfo", post: false).body)
    let library = JSON.string(build?["libtorrent"]).map { " (libtorrent \($0))" } ?? ""
    return "qBittorrent \(version.trimmingCharacters(in: .whitespacesAndNewlines))\(library)"
  }

  public func apply(_ settings: ClientSettings) async throws {
    let preferences: [String: Any] = [
      "encryption": settings.encryption == .required ? 1 : settings.encryption == .off ? 2 : 0,
      "dht": settings.dht, "pex": settings.pex, "lsd": settings.lpd,
      "bittorrent_protocol": settings.utp ? 0 : 1,
      "listen_port": Int(endpoint.peerPort), "random_port": false, "upnp": false,
      // Every connection from Swirl comes from the gateway's address.
      "enable_multi_connections_from_same_ip": true,
      "queueing_enabled": false, "max_ratio_enabled": false, "max_seeding_time_enabled": false, "max_inactive_seeding_time_enabled": false,
      "ssrf_mitigation": false, "block_peers_on_privileged_ports": false, "ip_filter_enabled": false, "anonymous_mode": false,
      "announce_to_all_tiers": true, "announce_to_all_trackers": true, "add_trackers_enabled": false,
      "dl_limit": 0, "up_limit": 0, "max_connec": -1, "max_connec_per_torrent": -1, "max_uploads": -1, "max_uploads_per_torrent": -1,
    ]
    let json = String(decoding: try JSON.data(preferences), as: UTF8.self)
    _ = try await call("app/setPreferences", [("json", json)])
  }

  public func add(_ source: TorrentSource, id: TorrentKey, savePath: String, paused: Bool) async throws {
    var form = MultipartForm()
    switch source {
    case .file(let data): form.add("torrents", file: data, filename: "\(id.hex).torrent")
    case .magnet(let link): form.add("urls", link)
    }
    form.add("savepath", savePath)
    // Before version 5 it was "paused".
    form.add("stopped", paused ? "true" : "false")
    form.add("paused", paused ? "true" : "false")
    form.add("skip_checking", "false")
    form.add("contentLayout", "Original")
    form.add("autoTMM", "false")
    let response = try await http.send(url("torrents/add"), method: "POST", headers: ["Content-Type": form.contentType], body: form.body)
    let text = String(decoding: response.body, as: UTF8.self)
    guard response.status == 200, !text.contains("Fails") else { throw InteropError.client("qBittorrent didn't add the torrent: \(text)") }
  }

  public func status(_ id: TorrentKey) async throws -> ClientTorrent? {
    let body = try await call("torrents/info", [("hashes", hashes(id))], post: false).body
    guard let list = try JSONSerialization.jsonObject(with: body) as? [[String: Any]], let torrent = list.first else { return nil }
    let state = JSON.string(torrent["state"]) ?? "unknown"
    let progress = JSON.double(torrent["progress"]) ?? 0
    let left = JSON.int(torrent["amount_left"]) ?? 1
    let seeding = ["uploading", "stalledUP", "pausedUP", "stoppedUP", "queuedUP", "forcedUP"].contains(state)
    let connected = try await peers(JSON.string(torrent["hash"]) ?? id.libtorrentHex)
    return ClientTorrent(
      progress: progress, isComplete: seeding && left == 0 && progress >= 1,
      isChecking: state.hasPrefix("checking") || state == "moving", isPaused: state.hasPrefix("paused") || state.hasPrefix("stopped"),
      error: state == "error" || state == "missingFiles" ? "qBittorrent: \(state)" : nil, peers: connected, state: state)
  }

  /// The torrent for the lists that take several: qBittorrent goes by libtorrent's name (`TorrentKey.libtorrentHex`), and
  /// asking by both costs nothing.
  func hashes(_ id: TorrentKey) -> String { id.names.joined(separator: "|") }

  func peers(_ hash: String) async throws -> [ClientPeer] {
    let object = try JSON.object(try await call("sync/torrentPeers", [("hash", hash), ("rid", "0")], post: false).body)
    guard let peers = object["peers"] as? [String: Any] else { return [] }
    return peers.compactMap { address, value in
      guard let peer = value as? [String: Any] else { return nil }
      let flags = JSON.string(peer["flags"]) ?? ""
      let connection = JSON.string(peer["connection"]) ?? ""
      return ClientPeer(
        address: address, client: JSON.string(peer["client"]), isEncrypted: flags.contains("E") || flags.contains("e"),
        isUTP: connection.contains("TP") && connection != "BT")
    }
  }

  public func pause(_ id: TorrentKey) async throws {
    if (try? await call("torrents/stop", [("hashes", hashes(id))])) == nil { _ = try await call("torrents/pause", [("hashes", hashes(id))]) }
  }

  public func resume(_ id: TorrentKey) async throws {
    if (try? await call("torrents/start", [("hashes", hashes(id))])) == nil { _ = try await call("torrents/resume", [("hashes", hashes(id))]) }
  }

  public func connect(_ id: TorrentKey, to address: String) async throws {
    _ = try await call("torrents/addPeers", [("hashes", hashes(id)), ("peers", address)])
  }

  public func verify(_ id: TorrentKey) async throws { _ = try await call("torrents/recheck", [("hashes", hashes(id))]) }

  public func reannounce(_ id: TorrentKey) async throws { _ = try await call("torrents/reannounce", [("hashes", hashes(id))]) }

  public func removeAll() async throws {
    _ = try await call("torrents/delete", [("hashes", "all"), ("deleteFiles", "false")])
  }

  /// Removes one torrent, for the helper that several lanes share.
  public func remove(_ id: TorrentKey) async throws {
    _ = try await call("torrents/delete", [("hashes", hashes(id)), ("deleteFiles", "false")])
  }

  /// Limits for everything, in bytes per second.
  public func setLimits(download: Int, upload: Int) async throws {
    let json = String(decoding: try JSON.data(["dl_limit": download, "up_limit": upload]), as: UTF8.self)
    _ = try await call("app/setPreferences", [("json", json)])
  }

  /// Makes a torrent with libtorrent, so that what Swirl receives wasn't made by Swirl. `sourcePath` is inside the container.
  /// `source` goes into the info dictionary, which makes the torrent's hash that of this cell alone.
  public func createTorrent(
    sourcePath: String, format: TorrentFormat, pieceLength: Int, trackers: [String], webSeeds: [String], source: String,
    isPrivate: Bool = false
  ) async throws -> Data {
    let added = try JSON.object(
      try await call(
        "torrentcreator/addTask",
        [
          ("sourcePath", sourcePath), ("format", format.rawValue), ("pieceSize", String(pieceLength)), ("private", isPrivate ? "true" : "false"),
          ("startSeeding", "false"), ("optimizeAlignment", format == .v1 ? "false" : "true"),
          ("trackers", trackers.joined(separator: "|")), ("urlSeeds", webSeeds.joined(separator: "|")), ("source", source),
        ]
      ).body)
    guard let task = JSON.string(added["taskID"]) else { throw InteropError.client("qBittorrent didn't start making a torrent") }
    defer { Task { [self] in _ = try? await call("torrentcreator/deleteTask", [("taskID", task)]) } }
    let deadline = ContinuousClock.now + .seconds(600)
    while ContinuousClock.now < deadline {
      let body = try await call("torrentcreator/status", [("taskID", task)], post: false).body
      let list = try JSONSerialization.jsonObject(with: body) as? [[String: Any]]
      switch JSON.string(list?.first?["status"]) {
      case "Finished":
        let file = try await call("torrentcreator/torrentFile", [("taskID", task)], post: false).body
        guard file.first == UInt8(ascii: "d") else { throw InteropError.client("qBittorrent made something that isn't a torrent") }
        return file
      case "Failed":
        throw InteropError.client("qBittorrent couldn't make the torrent: \(JSON.string(list?.first?["errorMessage"]) ?? "")")
      default:
        try await Task.sleep(for: .milliseconds(500))
      }
    }
    throw InteropError.timedOut("qBittorrent making a torrent")
  }
}
