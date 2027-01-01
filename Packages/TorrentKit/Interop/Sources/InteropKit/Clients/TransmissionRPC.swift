import Foundation
import Synchronization

/// Transmission's RPC. BiglyBT speaks it too, through its Web Remote plugin (xmwebui), so one driver serves both.
public struct TransmissionRPC: ClientDriver {
  public let kind: ClientKind
  let endpoint: ClientEndpoint
  let http: HTTPClient
  let session = SessionToken()

  final class SessionToken: Sendable {
    let value = Mutex<String?>(nil)
  }

  init(kind: ClientKind, endpoint: ClientEndpoint, http: HTTPClient) {
    self.kind = kind
    self.endpoint = endpoint
    self.http = http
  }

  /// One call. A 409 brings the session's token, which every request has to carry.
  func call(_ method: String, _ arguments: [String: Any] = [:]) async throws -> [String: Any] {
    let body = try JSON.data(["method": method, "arguments": arguments] as [String: Any])
    let url = endpoint.apiBase.appending(path: "transmission/rpc")
    for _ in 0..<3 {
      var headers = ["Content-Type": "application/json"]
      if let token = session.value.withLock({ $0 }) { headers["X-Transmission-Session-Id"] = token }
      let response = try await http.send(url, method: "POST", headers: headers, body: body)
      if response.status == 409, let token = response.header("x-transmission-session-id") {
        session.value.withLock { $0 = token }
        continue
      }
      guard response.status == 200 else { throw InteropError.client("\(kind.displayName) \(method): HTTP \(response.status)") }
      let object = try JSON.object(response.body)
      guard JSON.string(object["result"]) == "success" else {
        throw InteropError.client("\(kind.displayName) \(method): \(JSON.string(object["result"]) ?? "no result")")
      }
      return object["arguments"] as? [String: Any] ?? [:]
    }
    throw InteropError.client("\(kind.displayName) keeps asking for a new session")
  }

  public func waitUntilReady(timeout: Duration) async throws {
    try await poll("interface", timeout: timeout) { try await call("session-get")["version"] != nil }
  }

  public func version() async throws -> String {
    let arguments = try await call("session-get")
    let version = JSON.string(arguments["version"]) ?? "?"
    return kind == .transmission ? "Transmission \(version)" : version.contains("BiglyBT") ? version : "BiglyBT (Web Remote \(version))"
  }

  public func apply(_ settings: ClientSettings) async throws {
    let encryption =
      switch settings.encryption {
      case .off: "tolerated"
      case .preferred: "preferred"
      case .required: "required"
      }
    _ = try await call(
      "session-set",
      [
        "encryption": encryption, "dht-enabled": settings.dht, "pex-enabled": settings.pex, "lpd-enabled": settings.lpd,
        "utp-enabled": settings.utp, "peer-port": Int(endpoint.peerPort), "peer-port-random-on-start": false,
        "port-forwarding-enabled": false, "download-queue-enabled": false, "seed-queue-enabled": false, "queue-stalled-enabled": false,
        "seedRatioLimited": false, "idle-seeding-limit-enabled": false, "rename-partial-files": false, "start-added-torrents": true,
        "incomplete-dir-enabled": false, "speed-limit-down-enabled": false, "speed-limit-up-enabled": false, "alt-speed-enabled": false,
        "blocklist-enabled": false, "peer-limit-per-torrent": 500, "peer-limit-global": 2000,
      ])
    // BiglyBT's plugin may leave out what it doesn't know. A cell that doesn't get what it asks for would test something else.
    let current = try await call("session-get")
    if let applied = JSON.string(current["encryption"]), applied != encryption {
      throw InteropError.client("\(kind.displayName) uses encryption “\(applied)” instead of “\(encryption)”")
    }
  }

  public func add(_ source: TorrentSource, id: TorrentKey, savePath: String, paused: Bool) async throws {
    var arguments: [String: Any] = ["download-dir": savePath, "paused": paused]
    switch source {
    case .file(let data): arguments["metainfo"] = data.base64EncodedString()
    case .magnet(let link): arguments["filename"] = link
    }
    let answer = try await call("torrent-add", arguments)
    guard answer["torrent-added"] != nil || answer["torrent-duplicate"] != nil else {
      throw InteropError.client("\(kind.displayName) didn't add the torrent")
    }
  }

  /// What the client is asked for a torrent by. BiglyBT writes hashes in capitals and only finds them that way; with others, it
  /// answers as if all went well and does nothing.
  func names(of id: TorrentKey) -> [String] { kind == .biglybt ? id.names + id.names.map { $0.uppercased() } : id.names }

  static let fields = [
    "hashString", "status", "percentDone", "leftUntilDone", "sizeWhenDone", "error", "errorString", "metadataPercentComplete", "peers",
  ]

  public func status(_ id: TorrentKey) async throws -> ClientTorrent? {
    // Transmission names a hybrid torrent by its v1 hash; BiglyBT is asked by both names, in case it goes by the other.
    let answer = try await call("torrent-get", ["ids": names(of: id), "fields": Self.fields])
    guard let torrents = answer["torrents"] as? [[String: Any]],
      let torrent = torrents.first(where: { id.names.contains(JSON.string($0["hashString"])?.lowercased() ?? "") })
    else { return nil }
    let status = JSON.int(torrent["status"]) ?? -1
    let percent = JSON.double(torrent["percentDone"]) ?? 0
    let left = JSON.int(torrent["leftUntilDone"]) ?? 1
    let metadata = JSON.double(torrent["metadataPercentComplete"]) ?? 1
    let size = JSON.int(torrent["sizeWhenDone"]) ?? 0
    let error = JSON.int(torrent["error"]) ?? 0
    let peers = (torrent["peers"] as? [[String: Any]] ?? []).map { peer in
      let host = JSON.string(peer["address"]) ?? "?"
      let port = JSON.int(peer["port"]).map(String.init) ?? "?"
      return ClientPeer(
        address: host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)", client: JSON.string(peer["clientName"]),
        isEncrypted: JSON.bool(peer["isEncrypted"]), isUTP: JSON.bool(peer["isUTP"]))
    }
    return ClientTorrent(
      progress: metadata < 1 ? 0 : percent, isComplete: metadata >= 1 && size > 0 && left == 0 && percent >= 1 && [0, 5, 6].contains(status),
      isChecking: status == 1 || status == 2, isPaused: status == 0,
      // 1 and 2 are a tracker's warnings and errors, which a cell without that tracker may well have.
      error: error == 3 ? "\(kind.displayName): \(JSON.string(torrent["errorString"]) ?? "local error")" : nil, peers: peers,
      state: "status \(status)")
  }

  public func pause(_ id: TorrentKey) async throws { _ = try await call("torrent-stop", ["ids": names(of: id)]) }

  public func verify(_ id: TorrentKey) async throws { _ = try await call("torrent-verify", ["ids": names(of: id)]) }

  /// Transmission refuses a reannounce until the tracker's minimum interval has passed, which opentracker sets to a quarter of
  /// an hour. Stopped and started, the torrent announces at once.
  public func reannounce(_ id: TorrentKey) async throws {
    try await pause(id)
    try await poll("stopping", timeout: .seconds(20)) { try await status(id)?.isPaused == true }
    try await resume(id)
  }

  public func resume(_ id: TorrentKey) async throws { _ = try await call("torrent-start", ["ids": names(of: id)]) }

  /// BiglyBT queues what's complete (5) by rules of its own, and lets nobody have it until it's their turn (6).
  public func share(_ id: TorrentKey) async throws {
    guard kind == .biglybt else { return }
    _ = try await call("torrent-start-now", ["ids": names(of: id)])
    try await poll("sharing", timeout: .seconds(30)) { try await status(id)?.state == "status 6" }
  }

  public func connect(_ id: TorrentKey, to address: String) async throws {
    throw InteropError.client("\(kind.displayName) can't be told to connect to a peer")
  }

  public func removeAll() async throws {
    let answer = try await call("torrent-get", ["fields": ["id"]])
    let ids = (answer["torrents"] as? [[String: Any]] ?? []).compactMap { JSON.int($0["id"]) }
    if !ids.isEmpty { _ = try await call("torrent-remove", ["ids": ids, "delete-local-data": false]) }
  }
}
