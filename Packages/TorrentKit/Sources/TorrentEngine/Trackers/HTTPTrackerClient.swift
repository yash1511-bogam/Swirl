import Foundation
import NetworkRoute

/// BEP 3 HTTP tracker, with compact peers (BEP 23), IPv6 peers (BEP 7), the address it saw (BEP 24) and numbers only
/// (scrape, BEP 48). It loads the way the route says for trackers. A login in the address goes to the tracker in a header,
/// never in the address, and never on to another server.
///
/// Where the tracker and this device both have IPv4 and IPv6, it's announced to over each by itself (BEP 7), on the engine's
/// own connections (TrackerHTTP.swift), because the system's loading of web addresses can't be told which kind to use.
/// Otherwise it loads once, the system's way (LimitedLoader): through a proxy, which looks the name up and connects itself,
/// with only one kind of address, and without a session. The tracker's answer says which kind that was, if it gives the
/// address it saw.
struct HTTPTrackerClient: TrackerClient {
  let url: URL
  /// The session's network, whose route it follows. Without one, the route the apps configure.
  var network: SessionNetwork?

  /// What one scrape asks about at most, so that the address stays short enough for every server.
  static let scrapeBatch = 40

  static func percentEncode(_ data: Data) -> String {
    var out = ""
    for byte in data {
      let c = Character(UnicodeScalar(byte))
      if c.isASCII, c.isLetter || c.isNumber || "-_.~".contains(c) {
        out.append(c)
      } else {
        out += String(format: "%%%02X", byte)
      }
    }
    return out
  }

  /// At least a minute and at most a day, whatever the tracker says.
  static func interval(_ seconds: Int) -> Int { min(max(seconds, 60), 86_400) }

  var scrapeLimit: Int { Self.scrapeURL(for: url) == nil ? 0 : Self.scrapeBatch }

  func families() async -> [AddressFamily?] {
    guard let network else { return [nil] }
    return await TrackerHTTP.families(of: url, factory: network.factory)
  }

  func announce(_ request: AnnounceRequest) async throws -> AnnounceResponse {
    // The port of the kind of address it goes over. The usual way picks the kind itself, so where the ports differ, it's the
    // one kind it can take, if there's only one.
    var portFamily = request.family
    if portFamily == nil, request.ipv6Port != nil { portFamily = await TrackerHTTP.usualFamily(of: url, factory: network?.factory ?? .standalone) }
    var query = [
      "info_hash=\(Self.percentEncode(request.infoHash))",
      "peer_id=\(Self.percentEncode(request.peerID))",
      "port=\(request.port(over: portFamily))",
      "uploaded=\(request.uploaded)",
      "downloaded=\(request.downloaded)",
      "left=\(request.left)",
      "compact=1",
      "no_peer_id=1",
      "numwant=\(request.numWant)",
      "key=\(String(format: "%08X", request.key))",
      "supportcrypto=1",
    ]
    if request.event != .none { query.append("event=\(request.event.rawValue)") }
    if let id = request.trackerID { query.append("trackerid=\(Self.percentEncode(Data(id.utf8)))") }
    let loaded = try await load(url, adding: query, hidesClient: request.hidesClient, family: request.family, keepingToTheInternet: request.keepsToTheInternet)
    var response = try Self.announceAnswer(loaded.data)
    // Over one kind of address, the connection says which it was, whatever the tracker says it saw.
    if let family = loaded.family { response.family = family }
    return response
  }

  func scrape(_ infoHashes: [Data]) async throws -> ScrapeAnswer {
    guard let address = Self.scrapeURL(for: url) else { throw TrackerError.unsupported }
    let asked = Array(infoHashes.filter { $0.count == 20 }.prefix(Self.scrapeBatch))
    guard !asked.isEmpty else { return ScrapeAnswer(counts: [:]) }
    let query = asked.map { "info_hash=\(Self.percentEncode($0))" }
    // Once, as for UDP trackers: over IPv4, and over IPv6 if that doesn't answer, where both are announced to by themselves.
    let kinds = await self.families()
    for (index, family) in kinds.enumerated() {
      do {
        return try Self.scrapeAnswer(try await load(address, adding: query, hidesClient: false, family: family).data, asked: asked)
      } catch let failure as TrackerError where failure.isSilence && index < kinds.count - 1 {
        continue
      }
    }
    throw TrackerError.timedOut
  }

  /// BEP 48: the announce address with "announce" right after the path's last "/" turned into "scrape". A tracker whose
  /// address doesn't have it there can't be asked for numbers only.
  static func scrapeURL(for announce: URL) -> URL? {
    let address = announce.absoluteString
    let pathEnd = address.firstIndex { $0 == "?" || $0 == "#" } ?? address.endIndex
    guard let scheme = address.range(of: "://"), let slash = address[..<pathEnd].lastIndex(of: "/"), slash >= scheme.upperBound else { return nil }
    let name = address.index(after: slash)
    guard address[name..<pathEnd].hasPrefix("announce") else { return nil }
    return URL(string: String(address[..<name]) + "scrape" + String(address[address.index(name, offsetBy: 8)...]))
  }

  /// Loads over one kind of address on the engine's own connections, or once, the system's way, and says which kind it was.
  private func load(
    _ address: URL, adding query: [String], hidesClient: Bool, family: AddressFamily?, keepingToTheInternet: Bool = false
  ) async throws -> (data: Data, family: AddressFamily?) {
    let plain = TrackerURL.withoutLogin(address.absoluteString)
    let separator = plain.contains("?") ? "&" : "?"
    guard let full = URL(string: plain + separator + query.joined(separator: "&")) else { throw TrackerError.invalidResponse }
    let authorization = TrackerURL.login(address.absoluteString).map { "Basic " + Data("\($0.name):\($0.password)".utf8).base64EncodedString() }
    // Only on the engine's own connections, which go to addresses that were checked. Through a proxy, the usual way below.
    if keepingToTheInternet,
      let loaded = try await TrackerHTTP.loadKeepingToTheInternet(
        full, family: family, hidesClient: hidesClient, authorization: authorization, factory: network?.factory ?? .standalone)
    {
      return loaded
    }
    if let family, let network {
      let request = TrackerHTTP.Request(
        url: full, family: family, userAgent: hidesClient ? PeerIdentity.neutralAgent : TrackerHTTP.userAgent, authorization: authorization)
      do {
        return (try await TrackerHTTP.load(request, factory: network.factory), family)
      } catch is TrackerHTTP.Proxied {
        // The route goes through a proxy now, which chooses the kind itself. The next round announces once.
      }
    }
    return (try await loadOnce(full, hidesClient: hidesClient, authorization: authorization), nil)
  }

  /// The system's way, which chooses the kind of address itself.
  private func loadOnce(_ full: URL, hidesClient: Bool, authorization: String?) async throws -> Data {
    var loading = URLRequest(url: full)
    if hidesClient { loading.setValue(PeerIdentity.neutralAgent, forHTTPHeaderField: "User-Agent") }
    if let authorization { loading.setValue(authorization, forHTTPHeaderField: "Authorization") }
    let data: Data
    let response: URLResponse
    // A tracker on a blocklist isn't asked, while the lists apply to servers too.
    if let network, let why = await network.addressFilter.refusal(forServer: full, factory: network.factory) { throw TrackerError.network(why) }
    do {
      (data, response) = try await LimitedLoader.load(
        loading, limit: LimitedLoader.trackerLimit, timeout: 45, kind: .trackers, router: network?.router.withLock { $0 } ?? .shared)
    } catch let error as URLError where error.code == .timedOut {
      throw TrackerError.timedOut
    } catch {
      throw TrackerError.network(error.localizedDescription)
    }
    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
      throw TrackerError.failure("HTTP \(http.statusCode)")
    }
    return data
  }

  /// What an announcement's answer says, with everything a stranger could send checked first.
  static func announceAnswer(_ data: Data) throws -> AnnounceResponse {
    guard let value = try? Bencode.decode(data, limits: .message), value.dictionary != nil else { throw TrackerError.invalidResponse }
    if let failure = value["failure reason"]?.string { throw TrackerError.failure(TrackerText.clean(failure)) }
    var peers: [PeerAddress] = []
    if let compact = value["peers"]?.data {
      peers = PeerAddress.parseCompact(compact)
    } else if let list = value["peers"]?.list {
      peers = list.prefix(1000).compactMap { entry in
        guard let ip = entry["ip"]?.string, ip.utf8.count <= 64, let port = entry["port"]?.int, (1...65535).contains(port) else { return nil }
        return PeerAddress(host: ip, port: UInt16(port))
      }
    }
    if let v6 = value["peers6"]?.data { peers += PeerAddress.parseCompact6(v6) }
    let seen = value["external ip"]?.data.flatMap(Self.address)
    return AnnounceResponse(
      interval: Self.interval(value["interval"]?.int ?? 1800),
      minInterval: value["min interval"]?.int.map(Self.interval),
      peers: peers.filter(\.isValidPeer),
      seeders: TrackerText.count(value["complete"]?.int),
      leechers: TrackerText.count(value["incomplete"]?.int),
      warning: value["warning message"]?.string.map(TrackerText.clean).flatMap { $0.isEmpty ? nil : $0 },
      trackerID: TrackerText.trackerID(value["tracker id"]?.data),
      downloaded: TrackerText.count(value["downloaded"]?.int),
      externalAddress: seen,
      family: seen.map { PeerAddress(host: $0, port: 0).family })
  }

  /// A scrape's answer, with only the torrents that were asked about.
  static func scrapeAnswer(_ data: Data, asked: [Data]) throws -> ScrapeAnswer {
    guard let value = try? Bencode.decode(data, limits: .message), value.dictionary != nil else { throw TrackerError.invalidResponse }
    if let failure = value["failure reason"]?.string { throw TrackerError.failure(TrackerText.clean(failure)) }
    guard let files = value["files"]?.dictionary else { throw TrackerError.invalidResponse }
    let wanted = Set(asked), now = Date()
    var counts: [Data: TrackerCounts] = [:]
    for (hash, entry) in files where wanted.contains(hash) && entry.dictionary != nil {
      let found = TrackerCounts(
        seeders: TrackerText.count(entry["complete"]?.int), leechers: TrackerText.count(entry["incomplete"]?.int),
        downloaded: TrackerText.count(entry["downloaded"]?.int), date: now)
      if found.seeders != nil || found.leechers != nil || found.downloaded != nil { counts[hash] = found }
    }
    return ScrapeAnswer(counts: counts, minInterval: value["flags"]?["min_request_interval"]?.int.map { min(max($0, 300), 21_600) })
  }

  /// An address in four or sixteen bytes, as BEP 24 gives it.
  static func address(_ bytes: Data) -> String? {
    switch bytes.count {
    case 4: return bytes.map(String.init).joined(separator: ".")
    case 16: return PeerAddress.parseCompact6(bytes + Data([0, 1])).first?.host
    default: return nil
    }
  }
}
