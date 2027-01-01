import DownloadKit
import Foundation
import InteropKit
import NetworkRoute
import TorrentEngine

/// Swirl's engine, driven by the interop driver through standard input and output (`NodeProtocol`). When the driver goes
/// away, standard input closes, and the engine shuts down with it.
@main
struct SwirlNodeMain {
  static func main() async {
    // readLine blocks, so it gets a thread of its own.
    let (lines, continuation) = AsyncStream<String>.makeStream(bufferingPolicy: .unbounded)
    let reader = Thread {
      while let line = readLine(strippingNewline: true) { continuation.yield(line) }
      continuation.finish()
    }
    reader.start()

    let node = Node()
    for await line in lines {
      let request: NodeRequest
      do {
        guard let decoded = try NodeProtocol.decode(NodeRequest.self, from: line) else { continue }
        request = decoded
      } catch {
        send(NodeResponse(id: -1, error: "Unreadable request: \(error)"))
        continue
      }
      send(await node.handle(request))
      if request.command == .shutdown { break }
    }
    await node.stop()
    exit(0)
  }

  static func send(_ response: NodeResponse) {
    guard let line = try? NodeProtocol.encode(response) else { return }
    try? FileHandle.standardOutput.write(contentsOf: Data((line + "\n").utf8))
  }
}

actor Node {
  var session: TorrentSession?

  func handle(_ request: NodeRequest) async -> NodeResponse {
    var response = NodeResponse(id: request.id)
    do {
      switch request.command {
      case .start:
        response.listenPort = try await start(try value(request.configuration, "configuration"))
      case .addTorrent:
        var options = AddTorrentOptions()
        options.saveDirectory = URL(filePath: try value(request.savePath, "savePath"))
        options.startPaused = request.paused ?? false
        response.torrentID = try await running().add(torrentFile: try value(request.torrent, "torrent"), options: options).rawValue
      case .addMagnet:
        var options = AddTorrentOptions()
        options.saveDirectory = URL(filePath: try value(request.savePath, "savePath"))
        options.startPaused = request.paused ?? false
        response.torrentID = try await running().add(magnet: try value(request.magnet, "magnet"), options: options).rawValue
      case .addPeer:
        let address = PeerAddress(host: try value(request.host, "host"), port: try value(request.port, "port"))
        try await running().addPeer(try torrent(request), address: address)
      case .addTracker:
        try await running().addTracker(try torrent(request), url: try value(request.url, "url"))
      case .addWebSeed:
        try await running().addWebSeed(try torrent(request), url: try value(request.url, "url"))
      case .pause:
        try await running().pause([try torrent(request)])
      case .resume:
        try await running().resume([try torrent(request)])
      case .status:
        guard let details = try await running().details(for: try torrent(request)) else {
          throw NodeError("No such transfer")
        }
        response.status = Self.status(details)
      case .shutdown:
        await stop()
      case .download:
        response.file = try await download(try value(request.url, "url"), into: URL(filePath: try value(request.savePath, "savePath")))
      }
    } catch {
      response.error = String(describing: error)
    }
    return response
  }

  func start(_ configuration: NodeConfiguration) async throws -> UInt16 {
    guard session == nil else { throw NodeError("Already started") }
    let directory = URL(filePath: configuration.directory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    if let proxy = configuration.proxy { try route(through: proxy) }
    var settings = SessionConfiguration(downloadDirectory: directory)
    settings.listenPort = configuration.listenPort
    settings.randomizePortOnLaunch = false
    settings.dhtEnabled = configuration.dht
    settings.pexEnabled = configuration.pex
    settings.lpdEnabled = configuration.lpd
    settings.startTorrentsAutomatically = true
    // One kind alone, so that a cell measures what it says.
    settings.transports = PeerTransportSettings(mode: configuration.utp == true ? .onlyUTP : .onlyTCP)
    settings.encryption =
      switch configuration.encryption {
      case .off: .disabled
      case .preferred: .prefer
      case .required: .require
      }
    let session = TorrentSession(configuration: settings, databaseURL: directory.appending(path: "engine.sqlite"))
    await session.start()
    self.session = session
    let port = await session.listeningPort
    // Nothing comes in through a proxy, so the engine may not listen then.
    guard port != 0 || configuration.proxy != nil else { throw NodeError("Swirl couldn't open a listening port") }
    return port
  }

  /// Everything through the proxy, as the privacy settings' "Everything" sets it, before anything connects.
  func route(through proxy: NodeProxy) throws {
    guard let kind = ProxyServer.Kind(rawValue: proxy.kind) else { throw NodeError("No proxy of the kind \(proxy.kind)") }
    // Where Swirl checks an HTTPS proxy's certificate itself, it takes these authorities and no others (TLSAuthorities).
    if let authorities = proxy.authorities { setenv("SSL_CERT_FILE", authorities, 1) }
    let server = ProxyServer(kind: kind, host: proxy.host, port: proxy.port, username: proxy.username ?? "", password: proxy.password ?? "")
    if let problem = server.problems.first { throw NodeError("The proxy can't be used: \(problem)") }
    NetworkRouter.shared.configure(RouteRules(everything: .proxy, proxy: server))
  }

  /// A web download as the app makes one (DownloadKit), the way the route says for web downloads. The path of the file.
  func download(_ address: String, into folder: URL) async throws -> String {
    guard let url = URL(string: address) else { throw NodeError("Not an address: \(address)") }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let engine = DownloadEngine(configuration: DownloadEngine.Configuration(folder: folder.appending(path: ".downloads", directoryHint: .isDirectory)))
    let updates = await engine.updates()
    do {
      // The network's web server is at a private address, which a download reaches only where someone allows it.
      let request = DownloadRequest(url: url, destination: .folder(folder), allowsLocalAddresses: true, looksForChecksumFile: false)
      let id = try await engine.add(request).id
      var file: URL?
      for await event in updates {
        guard case .changed(let status) = event, status.id == id else { continue }
        if status.state == .failed { throw NodeError("The download failed: \(status.error.map { String(describing: $0) } ?? "no reason")") }
        if status.state == .done {
          file = status.file
          break
        }
      }
      await engine.shutdown()
      guard let file else { throw NodeError("The download ended without a file") }
      return file.path
    } catch {
      await engine.shutdown()
      throw error
    }
  }

  func stop() async {
    await session?.shutdown()
    session = nil
  }

  func running() throws -> TorrentSession {
    guard let session else { throw NodeError("Not started") }
    return session
  }

  func torrent(_ request: NodeRequest) throws -> TorrentID { TorrentID(rawValue: try value(request.torrentID, "torrentID")) }

  func value<T>(_ value: T?, _ name: String) throws -> T {
    guard let value else { throw NodeError("Missing \(name)") }
    return value
  }

  static func status(_ details: TorrentDetails) -> NodeStatus {
    let snapshot = details.snapshot
    return NodeStatus(
      activity: snapshot.activity.rawValue, hasMetadata: snapshot.hasMetadata, progress: snapshot.progress,
      isComplete: snapshot.isComplete, errorMessage: snapshot.errorMessage, downloaded: snapshot.downloadedTotal,
      uploaded: snapshot.uploadedTotal, hashFailures: details.hashFailures,
      peers: details.peers.map {
        NodePeer(
          address: $0.address.description, client: $0.client, isEncrypted: $0.isEncrypted, isIncoming: $0.isIncoming,
          source: $0.source.rawValue, progress: $0.progress, isUTP: $0.transport == .utp)
      },
      trackers: details.trackers.map {
        NodeTracker(url: $0.url, state: $0.state.rawValue, message: $0.message, peersReceived: $0.peersReceived)
      },
      events: details.events.prefix(20).map(\.message))
  }
}

struct NodeError: Error, CustomStringConvertible {
  let description: String
  init(_ description: String) { self.description = description }
}
