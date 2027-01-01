import Foundation

/// Swirl through the network's proxies: Dante for SOCKS5, tinyproxy for HTTP CONNECT and Squid for HTTPS. The other
/// client knows nothing of them. Swirl names its address, which only the proxy reaches from the Mac, and inside the network a
/// connection that went around the proxy would work, which the cell with the proxy stopped looks for.
extension Lane {
  /// How long nothing may happen with the proxy stopped: many tries to connect, far less than the transfer would take.
  static let proxyStoppedWatch = Duration.seconds(45)

  /// The proxy as Swirl reaches it: at the gateway's port on the Mac, at its own address inside the network.
  func nodeProxy(_ cell: Cell) -> NodeProxy? {
    guard let choice = cell.proxy else { return nil }
    let proxy = Addresses.proxy(choice), isHost = options.placement == .host
    let authorities = isHost ? options.work.appending(path: Addresses.proxyAuthority).path : "/work/\(Addresses.proxyAuthority)"
    return NodeProxy(
      kind: proxy.kind, host: isHost ? "127.0.0.1" : proxy.v4, port: isHost ? proxy.doorPort : proxy.port,
      username: proxy.signsIn ? Addresses.proxyLogin.username : nil, password: proxy.signsIn ? Addresses.proxyLogin.password : nil,
      authorities: proxy.kind == "https" ? authorities : nil)
  }

  /// The HTTPS proxy makes its authority as it starts, in the work folder.
  func waitForProxyAuthority() async throws {
    let file = options.work.appending(path: Addresses.proxyAuthority)
    let deadline = ContinuousClock.now + .seconds(120)
    while !FileManager.default.fileExists(atPath: file.path) {
      guard ContinuousClock.now < deadline else { throw Failure("The HTTPS proxy didn't leave its authority at \(file.path)") }
      try await Task.sleep(for: .seconds(1))
    }
  }

  /// With the proxy stopped, Swirl is given the other client's address, which it could reach itself. In all that time it may
  /// connect to nobody and receive nothing; the proxy starts again either way.
  func expectNothingAroundTheProxy(_ node: SwirlNodeClient, swirlID: String, swirlConnects: PeerEndpoint, observation: inout Observation) async throws {
    let service = Addresses.proxy(.stopped).service
    try await docker.compose(["--profile", "proxy", "stop", service], timeout: .seconds(120))
    do {
      try await addPeer(node, swirlID, swirlConnects)
      let deadline = ContinuousClock.now + Self.proxyStoppedWatch
      var status = try await swirlStatus(node, swirlID)
      while true {
        if !status.peers.isEmpty || status.downloaded > 0 {
          let peers = status.peers.map(\.address).joined(separator: ", ")
          throw Failure("With its proxy stopped, Swirl was connected to \(peers.isEmpty ? "nobody" : peers) and received \(status.downloaded) bytes: something went around the proxy")
        }
        guard ContinuousClock.now < deadline else { break }
        try await Task.sleep(for: .seconds(1))
        status = try await swirlStatus(node, swirlID)
      }
      observation.notes.append("With the proxy stopped, Swirl was connected to nobody for \(Self.proxyStoppedWatch.components.seconds) s, and nothing arrived.")
      if let words = status.errorMessage ?? status.events.first { observation.notes.append("Swirl said: \(words)") }
    } catch {
      _ = try? await docker.compose(["--profile", "proxy", "start", service], timeout: .seconds(120))
      throw error
    }
    try await docker.compose(["--profile", "proxy", "start", service], timeout: .seconds(120))
  }

  /// A web download through the same proxy, as the app makes one (DownloadKit): the file that was shared, from the network's
  /// web server, compared with the original byte for byte.
  func downloadThroughProxy(_ cell: Cell, node: SwirlNodeClient, folder: URL, dataset: Dataset, observation: inout Observation) async throws {
    let original = folder.appending(path: "seed").appending(path: dataset.payloadName)
    guard FileManager.default.fileExists(atPath: original.path) else { throw Failure("There's no \(dataset.payloadName) for the web download") }
    let name = dataset.payloadName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? dataset.payloadName
    var request = NodeRequest(id: 0, command: .download)
    request.url = "http://\(Addresses.webSeedV4)/work/\(cell.id)/seed/\(name)"
    request.savePath = swirlPath(cell, "web")
    let answer = try await node.send(request, timeout: .seconds(300))
    guard let file = answer.file else { throw Failure("The web download through the proxy named no file") }
    let arrived = folder.appending(path: "web").appending(path: URL(filePath: file).lastPathComponent)
    guard FileManager.default.contentsEqual(atPath: arrived.path, andPath: original.path) else {
      throw Failure("The web download through the proxy differs from the original")
    }
    observation.notes.append("A web download of \(dataset.payloadName) through the proxy arrived whole.")
  }
}
