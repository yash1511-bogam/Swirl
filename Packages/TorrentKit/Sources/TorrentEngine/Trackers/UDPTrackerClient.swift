import Foundation
import Network
import NetworkRoute
import Synchronization

/// BEP 15 UDP tracker protocol, on the session's shared UDP sockets, so that trackers see the listening port. It's announced
/// to over IPv4 and over IPv6, each by itself and through the socket of that kind (BEP 7), and asked for the numbers of up
/// to 64 torrents in one question.
final class UDPTrackerClient: TrackerClient {
  let host: String
  let port: UInt16
  /// What the address has after its host and port, such as "/announce?passkey=…", which goes with every announcement (BEP 41).
  let requestString: String
  private let network: SessionNetwork?
  /// By the tracker's address, which differs for each kind of address. A connection ID is good for a minute.
  private let connectionIDs = Mutex<[PeerAddress: (id: UInt64, expires: ContinuousClock.Instant)]>([:])
  /// The tracker's addresses for a minute, so that many transfers don't look its name up each. Nil inside: the proxy looks it up.
  private let resolved = Mutex<(addresses: [PeerAddress]?, until: ContinuousClock.Instant)?>(nil)
  private static let protocolID: UInt64 = 0x417_2710_1980
  /// Addresses of one tracker that are tried.
  private static let addressLimit = 4
  /// What one scrape asks about at most. BEP 15 allows about 74, which fill a datagram.
  static let scrapeBatch = 64
  /// The longest request string that goes along, so that an announcement still fits a datagram that gets through everywhere.
  static let requestStringLimit = 1_020

  /// There's no way to the tracker's address from here: the next one may work.
  private struct Unreachable: Error {}

  /// - Parameter network: The session's sockets. Without them, each announcement has a socket of its own.
  init?(url: URL, network: SessionNetwork? = nil) {
    guard var host = url.host, let port = url.port, (1...65535).contains(port) else { return nil }
    if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
    guard !host.isEmpty else { return nil }
    self.host = host
    self.port = UInt16(port)
    let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
    requestString = (components?.percentEncodedPath ?? "") + (components?.percentEncodedQuery.map { "?" + $0 } ?? "")
    self.network = network
  }

  /// BEP 41's options for the request string: its type and length, then up to 255 bytes of it, as often as it takes. None
  /// for an address without a path, or for one too long to go along.
  static func urlData(_ requestString: String) -> Data {
    let bytes = Data(requestString.utf8)
    guard !bytes.isEmpty, bytes.count <= requestStringLimit else { return Data() }
    var options = Data()
    var start = bytes.startIndex
    while start < bytes.endIndex {
      let end = min(start + 255, bytes.endIndex)
      options.append(2)
      options.append(UInt8(end - start))
      options.append(bytes[start..<end])
      start = end
    }
    return options
  }

  var scrapeLimit: Int { Self.scrapeBatch }

  /// Each kind of address the tracker has and this device can reach. With a proxy, which looks the name up itself, once.
  func families() async -> [AddressFamily?] {
    let looked: [PeerAddress]?
    // A name that can't be found is tried once, which says why.
    do { looked = try await addresses(network?.factory ?? .standalone) } catch { return [nil] }
    guard let found = looked else { return [nil] }
    // Unknown before the network is watched, as in a test: then both are tried.
    let reachable = network?.factory.monitor.current.outgoing.keys.map { $0 } ?? []
    let families = AddressFamily.allCases.filter { family in
      found.contains { $0.family == family } && (reachable.isEmpty || reachable.contains(family))
    }
    return families.isEmpty ? [nil] : families
  }

  func announce(_ request: AnnounceRequest) async throws -> AnnounceResponse {
    try await overAddresses(request.family, keepingToTheInternet: request.keepsToTheInternet) { tracker, link in
      try await self.announce(request, to: tracker, via: link)
    }
  }

  func scrape(_ infoHashes: [Data]) async throws -> ScrapeAnswer {
    let asked = Array(infoHashes.filter { $0.count == 20 }.prefix(Self.scrapeBatch))
    guard !asked.isEmpty else { return ScrapeAnswer(counts: [:]) }
    return try await overAddresses(nil) { (tracker: PeerAddress, link: UDPMultiplexer) async throws -> ScrapeAnswer in
      let connectionID = try await self.obtainConnectionID(tracker, via: link)
      let transaction = UInt32.random(in: .min ... .max)
      var packet = Data()
      packet.appendBE(connectionID)
      packet.appendBE(UInt32(2))
      packet.appendBE(transaction)
      for hash in asked { packet.append(hash) }
      let (reply, _) = try await self.exchange(packet, transaction: transaction, with: tracker, via: link)
      return try Self.scrapeAnswer(reply, asked: asked)
    }
  }

  /// A scrape's answer: for each torrent in the order asked, seeds, finished downloads and leechers. A short answer has
  /// numbers only for those it has room for.
  static func scrapeAnswer(_ reply: Data, asked: [Data]) throws -> ScrapeAnswer {
    guard reply.count >= 8, reply.uint32BE(at: 0) == 2 else { throw TrackerError.invalidResponse }
    let now = Date()
    var counts: [Data: TrackerCounts] = [:]
    for (index, hash) in asked.enumerated() {
      let offset = 8 + index * 12
      guard offset + 12 <= reply.count else { break }
      counts[hash] = TrackerCounts(
        seeders: TrackerText.count(Int(reply.uint32BE(at: offset))), leechers: TrackerText.count(Int(reply.uint32BE(at: offset + 8))),
        downloaded: TrackerText.count(Int(reply.uint32BE(at: offset + 4))), date: now)
    }
    return ScrapeAnswer(counts: counts)
  }

  /// The tracker's addresses, looked up the way the route says. Nil: the proxy looks the name up.
  private func addresses(_ factory: NetworkFactory) async throws -> [PeerAddress]? {
    if let cached = resolved.withLock({ $0 }), cached.until > .now { return cached.addresses }
    let found: [PeerAddress]?
    do {
      found = try await factory.resolve(host, port: port, traffic: .tracker)
    } catch NetworkRefusal.namesAtProxy {
      found = nil
    } catch {
      throw TrackerError.network(error.localizedDescription)
    }
    guard found?.isEmpty != true else { throw TrackerError.network(String(localized: "The tracker’s address couldn’t be found.")) }
    resolved.withLock { $0 = (found, .now + .seconds(60)) }
    return found
  }

  /// Tries the tracker's addresses of one kind, or of both with IPv4 first, until one answers.
  private func overAddresses<T: Sendable>(
    _ family: AddressFamily?, keepingToTheInternet: Bool = false, _ work: @Sendable (PeerAddress, UDPMultiplexer) async throws -> T
  ) async throws -> T {
    let factory = network?.factory ?? .standalone
    // The datagrams go to the name, and the proxy says who answered.
    var candidates = try await addresses(factory) ?? [PeerAddress(host: host, port: port)]
    // One that a device without the right to manage named goes to the internet only (TrackerHTTP+Internet.swift).
    if keepingToTheInternet { try TrackerHTTP.refuseNearby(host, candidates.filter { PeerAddress.numericHost($0.host) != nil }, factory: factory) }
    if let family, candidates.contains(where: { PeerAddress.numericHost($0.host) != nil }) { candidates = candidates.filter { $0.family == family } }
    guard !candidates.isEmpty else { throw TrackerError.network(String(localized: "The tracker has no address of this kind.")) }
    // Most peers have IPv4, and a tracker only hands out peers of the kind of address it was asked with.
    let ordered = Array((candidates.filter { !$0.isIPv6 } + candidates.filter(\.isIPv6)).prefix(Self.addressLimit))
    var failure: any Error = TrackerError.timedOut
    for tracker in ordered {
      let found: (UDPMultiplexer, Bool)
      do { found = try await self.link(to: tracker, factory: factory) } catch {
        failure = error
        continue
      }
      let (link, isOwn) = found
      // A socket of its own was only for this.
      defer { if isOwn { link.close() } }
      do {
        return try await work(tracker, link)
      } catch is Unreachable {
        // No way to this kind of address from here, which looks like a tracker that doesn't answer.
        failure = TrackerError.timedOut
        continue
      }
    }
    // Its addresses may have changed.
    resolved.withLock { $0 = nil }
    throw failure
  }

  /// The socket to send through: the shared one, if the policy lets the tracker's datagrams go the way it was made, or
  /// otherwise one of their own, made the way the policy says.
  private func link(to tracker: PeerAddress, factory: NetworkFactory) async throws -> (UDPMultiplexer, Bool) {
    let request = NetworkRequest(traffic: .tracker, direction: .outgoing, transport: .udp, target: .address(tracker), isPrivate: nil)
    let decision: NetworkDecision
    do { decision = try await factory.decision(for: request, waitingAtMost: .seconds(10)) } catch {
      throw TrackerError.network(error.localizedDescription)
    }
    if let shared = network?.multiplexer(tracker.family), shared.carries(decision.route) { return (shared, false) }
    do {
      return (try await factory.openMultiplexer(port: 0, family: tracker.family, traffic: .tracker), true)
    } catch let refusal as NetworkRefusal {
      throw TrackerError.network(refusal.localizedDescription)
    } catch {
      throw TrackerError.network(ChannelError.refused(String(describing: error)).description)
    }
  }

  private func announce(_ request: AnnounceRequest, to tracker: PeerAddress, via link: UDPMultiplexer) async throws -> AnnounceResponse {
    let connectionID = try await obtainConnectionID(tracker, via: link)
    let transaction = UInt32.random(in: .min ... .max)
    var packet = Data()
    packet.appendBE(connectionID)
    packet.appendBE(UInt32(1))
    packet.appendBE(transaction)
    packet.append(request.infoHash)
    packet.append(request.peerID)
    packet.appendBE(UInt64(max(request.downloaded, 0)))
    packet.appendBE(UInt64(max(request.left, 0)))
    packet.appendBE(UInt64(max(request.uploaded, 0)))
    packet.appendBE(request.event.udpCode)
    packet.appendBE(UInt32(0))
    packet.appendBE(request.key)
    packet.appendBE(UInt32(bitPattern: Int32(request.numWant)))
    // The port of the kind of address it goes to: the router may forward another one over IPv4, never over IPv6. Through a
    // proxy, which has only the name, it's the request's.
    let family = PeerAddress.numericHost(tracker.host).map { PeerAddress(host: $0, port: 0).family } ?? request.family
    packet.appendBE(request.port(over: family))
    packet.append(Self.urlData(requestString))

    let (reply, sender) = try await exchange(packet, transaction: transaction, with: tracker, via: link)
    guard reply.count >= 20, reply.uint32BE(at: 0) == 1 else { throw TrackerError.invalidResponse }
    let peerData = Data(reply.dropFirst(20))
    // A tracker hands out peers of the kind of address it was asked from, which through a proxy only its answer tells.
    let peers = sender.isIPv6 ? PeerAddress.parseCompact6(peerData) : PeerAddress.parseCompact(peerData)
    return AnnounceResponse(
      interval: HTTPTrackerClient.interval(Int(reply.uint32BE(at: 8))), minInterval: nil, peers: peers.filter(\.isValidPeer),
      seeders: TrackerText.count(Int(reply.uint32BE(at: 16))), leechers: TrackerText.count(Int(reply.uint32BE(at: 12))), warning: nil,
      family: PeerAddress.numericHost(sender.host) != nil ? sender.family : request.family)
  }

  private func obtainConnectionID(_ tracker: PeerAddress, via link: UDPMultiplexer) async throws -> UInt64 {
    let now = ContinuousClock.now
    if let cached = connectionIDs.withLock({ $0[tracker] }), cached.expires > now { return cached.id }
    let transaction = UInt32.random(in: .min ... .max)
    var packet = Data()
    packet.appendBE(Self.protocolID)
    packet.appendBE(UInt32(0))
    packet.appendBE(transaction)
    let (reply, _) = try await exchange(packet, transaction: transaction, with: tracker, via: link)
    guard reply.count >= 16, reply.uint32BE(at: 0) == 0 else { throw TrackerError.invalidResponse }
    let id = reply.uint64BE(at: 8)
    connectionIDs.withLock { ids in
      ids = ids.filter { $0.value.expires > now }
      if ids.count < 8 { ids[tracker] = (id, now + .seconds(55)) }
    }
    return id
  }

  /// Sends a request and waits for the matching reply, retransmitting with backoff. Returns it with who sent it.
  private func exchange(_ packet: Data, transaction: UInt32, with tracker: PeerAddress, via link: UDPMultiplexer) async throws -> (Data, PeerAddress) {
    let mailbox = DatagramMailbox()
    guard link.expectTrackerAnswer(transaction: transaction, from: tracker, answered: { mailbox.deliver($0, from: $1) }, end: { mailbox.close() })
    else {
      throw TrackerError.timedOut
    }
    defer {
      link.stopExpecting(transaction: transaction, from: tracker)
      mailbox.close()
    }
    for attempt in 0..<3 {
      switch link.send(packet, to: tracker, traffic: .tracker) {
      case .sent, .dropped: break
      case .unreachable: throw Unreachable()
      case .refused(let why): throw TrackerError.network(why)
      }
      let deadline = ContinuousClock.now + .seconds(4 * (attempt + 1))
      while ContinuousClock.now < deadline {
        guard let (data, sender) = await mailbox.next(timeout: deadline - .now) else { break }
        guard data.count >= 8, data.uint32BE(at: 4) == transaction else { continue }
        if data.uint32BE(at: 0) == 3 { throw TrackerError.failure(Self.message(data.dropFirst(8))) }
        return (data, sender)
      }
      if mailbox.isClosed || Task.isCancelled { break }
    }
    _ = connectionIDs.withLock { $0.removeValue(forKey: tracker) }
    throw TrackerError.timedOut
  }

  /// What a tracker says went wrong. It's shown as it is, but only so much of it, and without control characters.
  static func message(_ data: Data) -> String { TrackerText.clean(String(decoding: data.prefix(1024), as: UTF8.self)) }
}

/// A queue of received datagrams, with who sent each, and a timed, cancellation-safe wait.
final class DatagramMailbox: Sendable {
  typealias Datagram = (data: Data, from: PeerAddress)

  private struct State {
    var queue: [Datagram] = []
    var waiter: (id: UInt64, continuation: CheckedContinuation<Datagram?, Never>)?
    var nextID: UInt64 = 0
    var expiredThrough: UInt64 = 0
    var closed = false
  }
  private let state = Mutex(State())

  var isClosed: Bool { state.withLock { $0.closed } }

  func deliver(_ data: Data, from sender: PeerAddress) {
    let waiter = state.withLock { s -> CheckedContinuation<Datagram?, Never>? in
      if let waiter = s.waiter {
        s.waiter = nil
        return waiter.continuation
      }
      if s.queue.count < 64 { s.queue.append((data, sender)) }
      return nil
    }
    waiter?.resume(returning: (data, sender))
  }

  func close() {
    let waiter = state.withLock { s -> CheckedContinuation<Datagram?, Never>? in
      s.closed = true
      defer { s.waiter = nil }
      return s.waiter?.continuation
    }
    waiter?.resume(returning: nil)
  }

  func next(timeout: Duration) async -> Datagram? {
    let id = state.withLock { s -> UInt64 in
      s.nextID += 1
      return s.nextID
    }
    let timer = Task { [weak self] in
      try? await Task.sleep(for: timeout)
      self?.expire(id)
    }
    defer { timer.cancel() }
    return await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: CheckedContinuation<Datagram?, Never>) in
        let immediate = state.withLock { s -> Datagram?? in
          if !s.queue.isEmpty { return .some(s.queue.removeFirst()) }
          if s.closed || id <= s.expiredThrough { return .some(nil) }
          s.waiter = (id, continuation)
          return .none
        }
        if let immediate { continuation.resume(returning: immediate) }
      }
    } onCancel: {
      expire(id)
    }
  }

  private func expire(_ id: UInt64) {
    let waiter = state.withLock { s -> CheckedContinuation<Datagram?, Never>? in
      s.expiredThrough = max(s.expiredThrough, id)
      guard let w = s.waiter, w.id == id else { return nil }
      s.waiter = nil
      return w.continuation
    }
    waiter?.resume(returning: nil)
  }
}
