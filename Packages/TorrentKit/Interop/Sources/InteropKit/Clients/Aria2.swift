import Foundation
import Synchronization

/// aria2's JSON-RPC. Most of its BitTorrent settings belong to each download, so they're kept here and given with every one.
public struct Aria2: ClientDriver {
  public let kind = ClientKind.aria2
  let endpoint: ClientEndpoint
  let http: HTTPClient
  let state = State()
  /// The RPC secret in the network's configuration.
  static let secret = "token:interop"

  final class State: Sendable {
    let options = Mutex<[String: String]>([:])
  }

  init(endpoint: ClientEndpoint, http: HTTPClient) {
    self.endpoint = endpoint
    self.http = http
  }

  func call(_ method: String, _ parameters: [Any] = []) async throws -> Any? {
    let body = try JSON.data(["jsonrpc": "2.0", "id": "interop", "method": method, "params": [Self.secret] + parameters] as [String: Any])
    let response = try await http.send(
      endpoint.apiBase.appending(path: "jsonrpc"), method: "POST", headers: ["Content-Type": "application/json"], body: body)
    let object = try JSON.object(response.body)
    if let error = object["error"] as? [String: Any] {
      throw InteropError.client("aria2 \(method): \(JSON.string(error["message"]) ?? "error \(JSON.int(error["code"]) ?? 0)")")
    }
    guard response.status == 200 else { throw InteropError.client("aria2 \(method): HTTP \(response.status)") }
    return object["result"]
  }

  public func waitUntilReady(timeout: Duration) async throws {
    try await poll("interface", timeout: timeout) { (try await call("aria2.getVersion") as? [String: Any])?["version"] != nil }
  }

  public func version() async throws -> String {
    let answer = try await call("aria2.getVersion") as? [String: Any]
    return "aria2 \(JSON.string(answer?["version"]) ?? "?")"
  }

  public func apply(_ settings: ClientSettings) async throws {
    // aria2 can't refuse encryption; "off" is its default, which takes plain connections.
    let options = [
      "bt-require-crypto": settings.encryption == .required ? "true" : "false",
      "bt-min-crypto-level": settings.encryption == .required ? "arc4" : "plain",
      "enable-peer-exchange": settings.pex ? "true" : "false", "bt-enable-lpd": settings.lpd ? "true" : "false",
    ]
    state.options.withLock { $0 = options }
    _ = try await call("aria2.changeGlobalOption", [options.filter { $0.key.hasPrefix("bt-require") || $0.key.hasPrefix("bt-min") }])
  }

  public func add(_ source: TorrentSource, id: TorrentKey, savePath: String, paused: Bool) async throws {
    var options = state.options.withLock { $0 }
    options["dir"] = savePath
    options["pause"] = paused ? "true" : "false"
    // Seeds what's there after checking it, and seeds for as long as the cell needs.
    options["check-integrity"] = "true"
    options["bt-seed-unverified"] = "false"
    options["seed-ratio"] = "0.0"
    options["auto-file-renaming"] = "false"
    options["allow-overwrite"] = "true"
    options["file-allocation"] = "none"
    switch source {
    case .file(let data): _ = try await call("aria2.addTorrent", [data.base64EncodedString(), [String](), options])
    case .magnet(let link): _ = try await call("aria2.addUri", [[link], options])
    }
  }

  static let keys = [
    "gid", "infoHash", "status", "followedBy", "totalLength", "completedLength", "verifiedLength", "verifyIntegrityPending", "errorMessage",
    "seeder",
  ]

  /// Every download aria2 knows: running, waiting and finished.
  func downloads() async throws -> [[String: Any]] {
    var all: [[String: Any]] = []
    all += try await call("aria2.tellActive", [Self.keys]) as? [[String: Any]] ?? []
    all += try await call("aria2.tellWaiting", [0, 10_000, Self.keys]) as? [[String: Any]] ?? []
    all += try await call("aria2.tellStopped", [0, 10_000, Self.keys]) as? [[String: Any]] ?? []
    return all
  }

  /// A magnet link first makes a download of the metadata, which is followed by the real one with the same hash.
  func download(_ id: TorrentKey) async throws -> [String: Any]? {
    let matching = try await downloads().filter { JSON.string($0["infoHash"])?.lowercased() == id.hex && JSON.string($0["status"]) != "removed" }
    return matching.first { ($0["followedBy"] as? [Any] ?? []).isEmpty } ?? matching.first
  }

  public func status(_ id: TorrentKey) async throws -> ClientTorrent? {
    guard let entry = try await download(id), let gid = JSON.string(entry["gid"]) else { return nil }
    let status = JSON.string(entry["status"]) ?? "?"
    let total = JSON.int(entry["totalLength"]) ?? 0
    let done = JSON.int(entry["completedLength"]) ?? 0
    let checking = entry["verifiedLength"] != nil || JSON.bool(entry["verifyIntegrityPending"]) == true
    let isMetadataOnly = !(entry["followedBy"] as? [Any] ?? []).isEmpty
    var peers: [ClientPeer] = []
    if status == "active", let list = try? await call("aria2.getPeers", [gid]) as? [[String: Any]] {
      peers = list.map { peer in
        let host = JSON.string(peer["ip"]) ?? "?"
        let port = JSON.string(peer["port"]) ?? "?"
        return ClientPeer(address: host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)")
      }
    }
    return ClientTorrent(
      progress: total > 0 && !isMetadataOnly ? Double(done) / Double(total) : 0,
      isComplete: !isMetadataOnly && !checking && total > 0 && done == total && (status == "complete" || JSON.bool(entry["seeder"]) == true),
      isChecking: checking, isPaused: status == "paused",
      error: status == "error" ? "aria2: \(JSON.string(entry["errorMessage"]) ?? "error")" : nil, peers: peers, state: status)
  }

  public func pause(_ id: TorrentKey) async throws {
    guard let gid = try await download(id).flatMap({ JSON.string($0["gid"]) }) else { throw InteropError.client("aria2 doesn't know \(id)") }
    _ = try await call("aria2.forcePause", [gid])
  }

  public func resume(_ id: TorrentKey) async throws {
    guard let gid = try await download(id).flatMap({ JSON.string($0["gid"]) }) else { throw InteropError.client("aria2 doesn't know \(id)") }
    _ = try await call("aria2.unpause", [gid])
  }

  public func connect(_ id: TorrentKey, to address: String) async throws {
    throw InteropError.client("aria2 can't be told to connect to a peer")
  }

  /// aria2 checks every download it's given (check-integrity), and can't be asked again.
  public func verify(_ id: TorrentKey) async throws {}

  /// aria2 has no call for it, but a download that continues announces again.
  public func reannounce(_ id: TorrentKey) async throws {
    try await pause(id)
    try await poll("pausing", timeout: .seconds(20)) { try await status(id)?.isPaused == true }
    try await resume(id)
  }

  public func removeAll() async throws {
    for entry in try await downloads() {
      guard let gid = JSON.string(entry["gid"]) else { continue }
      if ["active", "waiting", "paused"].contains(JSON.string(entry["status"]) ?? "") { _ = try? await call("aria2.forceRemove", [gid]) }
    }
    // Removing takes a moment, and until it's done the same torrent can't be added again.
    try await poll("removing downloads", timeout: .seconds(30)) {
      try await downloads().allSatisfy { ["removed", "complete", "error"].contains(JSON.string($0["status"]) ?? "") }
    }
    _ = try await call("aria2.purgeDownloadResult")
  }
}
