import Foundation

/// rTorrent's XML-RPC, over SCGI on a TCP port.
public struct RTorrent: ClientDriver {
  public let kind = ClientKind.rtorrent
  let endpoint: ClientEndpoint

  init(endpoint: ClientEndpoint) { self.endpoint = endpoint }

  /// Commands without a download take an empty target first.
  func call(_ method: String, _ parameters: [XMLRPCValue] = [.string("")]) async throws -> XMLRPCValue {
    let body = XMLRPC.call(method, parameters)
    var headers = Data()
    for (name, value) in [("CONTENT_LENGTH", String(body.count)), ("SCGI", "1"), ("REQUEST_METHOD", "POST"), ("REQUEST_URI", "/RPC2")] {
      headers.append(Data(name.utf8))
      headers.append(0)
      headers.append(Data(value.utf8))
      headers.append(0)
    }
    var request = Data("\(headers.count):".utf8)
    request.append(headers)
    request.append(Data(",".utf8))
    request.append(body)
    let answer = try await RawTCP.exchange(
      host: endpoint.apiHost, port: endpoint.apiPort, request: request, limit: XMLRPC.maximumSize + 4096, timeout: 30)
    guard let split = answer.range(of: Data("\r\n\r\n".utf8)) else { throw InteropError.client("rTorrent \(method): no headers") }
    let head = String(decoding: answer[..<split.lowerBound], as: UTF8.self)
    if let status = head.split(separator: "\r\n").first(where: { $0.lowercased().hasPrefix("status:") }), !status.contains("200") {
      throw InteropError.client("rTorrent \(method): \(status)")
    }
    return try XMLRPC.parseResponse(Data(answer[split.upperBound...]))
  }

  public func waitUntilReady(timeout: Duration) async throws {
    try await poll("interface", timeout: timeout) { try await call("system.client_version").stringValue != nil }
  }

  public func version() async throws -> String {
    let client = try await call("system.client_version").stringValue ?? "?"
    let library = (try? await call("system.library_version"))?.stringValue.map { " (libtorrent \($0))" } ?? ""
    return "rTorrent \(client)\(library)"
  }

  public func apply(_ settings: ClientSettings) async throws {
    let encryption: [String] =
      switch settings.encryption {
      case .off: ["none"]
      case .preferred: ["allow_incoming", "try_outgoing", "enable_retry"]
      case .required: ["require", "require_RC4", "allow_incoming", "try_outgoing"]
      }
    _ = try await call("protocol.encryption.set", [.string("")] + encryption.map(XMLRPCValue.string))
    _ = try await call("dht.mode.set", [.string(""), .string(settings.dht ? "on" : "disable")])
    // rTorrent's DHT knows no node by itself; the network's router has the well-known name.
    if settings.dht { _ = try await call("dht.add_node", [.string(""), .string("router.bittorrent.com:6881")]) }
    _ = try await call("protocol.pex.set", [.string(""), .int(settings.pex ? 1 : 0)])
  }

  public func add(_ source: TorrentSource, id: TorrentKey, savePath: String, paused: Bool) async throws {
    // A magnet link's download is replaced by another one once the metadata is there; both go to the default folder.
    _ = try await call("directory.default.set", [.string(""), .string(savePath)])
    switch source {
    case .file(let data):
      _ = try await call(paused ? "load.raw_verbose" : "load.raw_start_verbose", [.string(""), .base64(data)])
    case .magnet(let link):
      _ = try await call(paused ? "load.verbose" : "load.start_verbose", [.string(""), .string(link)])
    }
  }

  public func status(_ id: TorrentKey) async throws -> ClientTorrent? {
    let rows =
      try await call(
        "d.multicall2",
        ["", "main", "d.hash=", "d.complete=", "d.completed_bytes=", "d.size_bytes=", "d.message=", "d.hashing=", "d.state=", "d.is_active="].map(
          XMLRPCValue.string)
      ).arrayValue ?? []
    guard let row = rows.compactMap(\.arrayValue).first(where: { $0.first?.stringValue?.lowercased() == id.hex }), row.count >= 8 else {
      return nil
    }
    let complete = row[1].intValue == 1
    let done = row[2].intValue ?? 0
    let size = row[3].intValue ?? 0
    let hashing = (row[5].intValue ?? 0) != 0
    let started = row[6].intValue == 1
    // A paused download is still started, but not active.
    let active = row[7].intValue == 1
    let peerRows =
      (try? await call(
        "p.multicall", [.string(id.hex.uppercased()), .string(""), .string("p.address="), .string("p.port="), .string("p.is_encrypted="), .string("p.client_version=")]
      ))?.arrayValue ?? []
    let peers = peerRows.compactMap(\.arrayValue).compactMap { peer -> ClientPeer? in
      guard peer.count >= 4, let host = peer[0].stringValue else { return nil }
      let port = peer[1].intValue.map(String.init) ?? "?"
      return ClientPeer(address: host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)", client: peer[3].stringValue, isEncrypted: peer[2].intValue == 1)
    }
    return ClientTorrent(
      progress: size > 0 ? Double(done) / Double(size) : 0, isComplete: complete && !hashing && size > 0, isChecking: hashing,
      isPaused: !(started && active), peers: peers, state: "\(started ? "started" : "stopped")\(row[4].stringValue.map { $0.isEmpty ? "" : ", \($0)" } ?? "")")
  }

  public func pause(_ id: TorrentKey) async throws { _ = try await call("d.pause", [.string(id.hex.uppercased())]) }

  public func verify(_ id: TorrentKey) async throws { _ = try await call("d.check_hash", [.string(id.hex.uppercased())]) }

  public func reannounce(_ id: TorrentKey) async throws { _ = try await call("d.tracker_announce", [.string(id.hex.uppercased())]) }

  public func resume(_ id: TorrentKey) async throws {
    _ = try await call("d.start", [.string(id.hex.uppercased())])
    _ = try await call("d.resume", [.string(id.hex.uppercased())])
  }

  public func connect(_ id: TorrentKey, to address: String) async throws {
    throw InteropError.client("rTorrent's interface can't be told to connect to a peer")
  }

  public func removeAll() async throws {
    let hashes = try await call("download_list", [.string("")]).arrayValue?.compactMap(\.stringValue) ?? []
    for hash in hashes { _ = try await call("d.erase", [.string(hash)]) }
  }
}
