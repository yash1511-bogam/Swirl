import Foundation
import Synchronization

/// The connection check service's protocol, version 1, which Docs/ARCHITECTURE.md describes for whoever runs one.
///
/// Swirl asks the service over plain HTTP to connect back to the address the question came from, on the listening port, and
/// the service answers what it found. What counts as reached is only what Swirl's own listener saw: the service's handshake
/// with this question's token. So the answer needs no TLS to be trusted, and a service that lies can make Swirl say less, never
/// more.
enum ConnectionCheckProtocol {
  static let version = 1
  static let headLimit = 16 * 1024
  static let bodyLimit = 4 * 1024
  /// From connecting to the last byte of the answer. The service takes up to about ten seconds for its tries.
  static let answerTime: Duration = .seconds(30)
  static let connectTime: Duration = .seconds(10)

  /// The service's address from the build configuration, such as `http://check.example.org` or `http://[2001:db8::1]:8080/swirl`.
  struct Service: Sendable, Hashable {
    var host: String
    var port: UInt16
    /// Where the question goes, ending in `/v1/check`.
    var path: String

    /// Nil for anything but a plain HTTP address with a host: no user, password, query or fragment.
    init?(_ address: String?) {
      guard let text = address?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty, text.utf8.count <= 512,
        let components = URLComponents(string: text), components.scheme?.lowercased() == "http", let host = components.host, !host.isEmpty,
        host.utf8.count <= 253, components.user == nil, components.password == nil, components.query == nil, components.fragment == nil
      else { return nil }
      guard components.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
      let name = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
      // Names are made of letters, digits, hyphens and dots; numeric addresses of digits, dots and colons.
      guard name.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "-.:".unicodeScalars.contains($0)) }) else {
        return nil
      }
      self.host = name
      self.port = UInt16(components.port ?? 80)
      var base = components.percentEncodedPath
      while base.hasSuffix("/") { base.removeLast() }
      path = base + "/v1/check"
    }

    /// What the `Host` header says: the name, an IPv6 address in brackets, and the port unless it's 80.
    var authority: String {
      let name = host.contains(":") ? "[\(host)]" : host
      return port == 80 ? name : "\(name):\(port)"
    }
  }

  /// What the service says it found for one try.
  enum Said: String, Sendable, Hashable {
    case reached, noAnswer, refused, wrongAnswer, failed, notTested
  }

  struct Answer: Sendable, Hashable {
    /// The address the question came from, as the service saw it.
    var address: String?
    var tcp: Said = .notTested
    var utp: Said = .notTested
    var dht: Said = .notTested
  }

  enum Failure: Error, Sendable, Equatable {
    /// It asks to come back later: 429 or 503, with the seconds it said, if it did.
    case busy(retryAfter: Int?)
    /// Another status than 200.
    case status(Int)
    /// The answer is broken, too large, or of another version.
    case unusable

    var message: String {
      switch self {
      case .busy: String(localized: "The connection check service is busy. Try again in a few minutes.")
      case .status, .unusable: String(localized: "The connection check service gave an answer Swirl can’t use.")
      }
    }
  }

  /// The question: which ports to try and how, and the token that the service's handshakes carry as their info hash.
  static func request(_ service: Service, token: Data, tcpPort: UInt16, udpPort: UInt16, tests: [String]) -> Data {
    let body: [String: Any] = [
      "version": version, "token": token.map { String(format: "%02x", $0) }.joined(), "tcp": Int(tcpPort), "udp": Int(udpPort), "tests": tests,
    ]
    let json = (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data("{}".utf8)
    let head =
      "POST \(service.path) HTTP/1.1\r\nHost: \(service.authority)\r\nContent-Type: application/json\r\nAccept: application/json\r\n"
      + "Content-Length: \(json.count)\r\nConnection: close\r\n\r\n"
    return Data(head.utf8) + json
  }

  /// Reads the answer from `channel` within the limits: the head up to its empty line, then the body by its length, or until
  /// the service closes. Throws `Failure` for an answer that can't be used, and whatever the connection throws.
  static func read(from channel: any PeerChannel) async throws -> Answer {
    var received = Data()
    var emptyReads = 0
    var headEnd: Range<Data.Index>?
    while headEnd == nil {
      guard received.count <= headLimit else { throw Failure.unusable }
      let chunk = try await channel.receive(upTo: 4096)
      if chunk.isEmpty {
        emptyReads += 1
        guard emptyReads < 64 else { throw Failure.unusable }
        continue
      }
      received.append(chunk)
      headEnd = received.range(of: Data("\r\n\r\n".utf8))
    }
    guard let headEnd, headEnd.lowerBound <= headLimit else { throw Failure.unusable }
    let head = try Head(received[received.startIndex..<headEnd.lowerBound])
    var body = Data(received[headEnd.upperBound...])
    if let length = head.contentLength {
      guard length <= bodyLimit, body.count <= length else { throw Failure.unusable }
      while body.count < length { body.append(try await channel.receive(exactly: length - body.count)) }
    } else {
      // Without a length the body ends where the service closes.
      do {
        while body.count <= bodyLimit {
          let chunk = try await channel.receive(upTo: 4096)
          if chunk.isEmpty {
            emptyReads += 1
            guard emptyReads < 64 else { throw Failure.unusable }
          }
          body.append(chunk)
        }
        throw Failure.unusable
      } catch ChannelError.closed {}
    }
    return try answer(head, body: body)
  }

  /// The status line and the headers that matter.
  struct Head: Sendable, Hashable {
    var status: Int
    var contentLength: Int?
    var retryAfter: Int?

    init(_ data: Data) throws {
      guard let text = String(data: data, encoding: .utf8) else { throw Failure.unusable }
      var lines = text.components(separatedBy: "\r\n")
      let statusLine = lines.removeFirst().split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
      guard statusLine.count >= 2, statusLine[0].hasPrefix("HTTP/1."), statusLine[1].count == 3, let status = Int(statusLine[1]) else {
        throw Failure.unusable
      }
      self.status = status
      guard lines.count <= 64 else { throw Failure.unusable }
      for line in lines {
        guard let colon = line.firstIndex(of: ":") else { throw Failure.unusable }
        let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
        let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        switch name {
        case "content-length":
          guard value.count <= 9, let length = Int(value), length >= 0, contentLength == nil || contentLength == length else { throw Failure.unusable }
          contentLength = length
        // The service answers with a length. A body in pieces is refused rather than read.
        case "transfer-encoding": throw Failure.unusable
        case "retry-after": retryAfter = value.count <= 6 ? Int(value).map { min(max($0, 0), 3600) } : nil
        default: continue
        }
      }
    }
  }

  /// The answer's JSON, checked: version 1, a numeric address, and results that are known words, or else "failed".
  static func answer(_ head: Head, body: Data) throws -> Answer {
    switch head.status {
    case 200: break
    case 429, 503: throw Failure.busy(retryAfter: head.retryAfter)
    default: throw Failure.status(head.status)
    }
    struct Body: Decodable {
      var version: Int
      var address: String?
      var tcp: String?
      var utp: String?
      var dht: String?
    }
    guard body.count <= bodyLimit, let decoded = try? JSONDecoder().decode(Body.self, from: body), decoded.version == version else {
      throw Failure.unusable
    }
    var answer = Answer()
    if let address = decoded.address, address.utf8.count <= 64 { answer.address = PeerAddress.numericHost(address) }
    // A word that this version doesn't know is a try that failed.
    func said(_ text: String?) -> Said {
      guard let text else { return .notTested }
      return text.utf8.count <= 32 ? Said(rawValue: text) ?? .failed : .failed
    }
    answer.tcp = said(decoded.tcp)
    answer.utp = said(decoded.utp)
    answer.dht = said(decoded.dht)
    return answer
  }
}

/// What the session keeps for the connection check: since when things are as they are, what DHT nodes, peers and trackers
/// said lately, the check from outside, and the tokens its service's handshakes may carry while it runs. Everything behind
/// one lock, because the listener asks about tokens from any thread.
final class SessionReachability: Sendable {
  /// What the signs depend on. When it changes, what was seen before says nothing about now.
  struct Key: Sendable, Hashable {
    var port: UInt16
    var outgoing: [AddressFamily: String]
    var gateways: [String]
    var interface: String?
    var way: ReachabilitySigns.Way
  }

  /// What DHT nodes, peers and trackers say this device's address is.
  struct Claims: Sendable, Hashable {
    var dht: [AddressFamily: AddressTally] = [:]
    var peers: [AddressFamily: AddressTally] = [:]
    var trackers: [AddressFamily: AddressTally] = [:]
  }

  /// A question to the service that's under way, and what the listener saw of it.
  private struct Pending: Sendable {
    var family: AddressFamily
    /// The handshake that answers the service's: its token, and an ID of this check's own.
    var reply: Data
    var expires: ContinuousClock.Instant
    var tcp: PeerAddress?
    var utp: PeerAddress?
  }

  private struct State {
    var key: Key?
    var since = Date()
    var runningSince: Date?
    var claims = Claims()
    var claimsAt: Date?
    var check = ConnectionCheckStatus()
    /// The key the running check started with: its results only count if that stays.
    var checkKey: Key?
    var pending: [Data: Pending] = [:]
    var service: ConnectionCheckProtocol.Service?
  }

  /// DHT nodes, peers and trackers are asked this often: what they say changes slowly, and asking goes round every transfer.
  static let claimInterval: TimeInterval = 15
  /// The check runs again at the earliest this long after the last, or later if the service asked for that.
  static let cooldown: TimeInterval = 30
  /// A token is answered this long at most.
  static let tokenLifetime: Duration = .seconds(90)

  private let state: Mutex<State>

  init() {
    #if canImport(Darwin)
    // Apple's apps have it in Info.plist, from the build setting CONNECTION_CHECK_SERVICE. Android's hand it over.
    let service = ConnectionCheckProtocol.Service(Bundle.main.object(forInfoDictionaryKey: "ConnectionCheckService") as? String)
    #else
    let service: ConnectionCheckProtocol.Service? = nil
    #endif
    state = Mutex(State(service: service))
  }

  var service: ConnectionCheckProtocol.Service? { state.withLock { $0.service } }

  func useService(_ address: String?) {
    let service = ConnectionCheckProtocol.Service(address)
    state.withLock { $0.service = service }
  }

  // MARK: Signs

  /// Notes how things are now, and hands back what the judge needs from before.
  func observe(_ key: Key, running: Bool, at now: Date) -> (since: Date, runningSince: Date?, claims: Claims, check: ConnectionCheckStatus) {
    state.withLock { state in
      if state.key != key {
        // The first look counts from the session's start, which `since` already is.
        if state.key != nil {
          state.since = now
          state.check.results = []
        }
        state.key = key
      }
      if running {
        if state.runningSince == nil { state.runningSince = now }
      } else {
        state.runningSince = nil
      }
      var check = state.check
      check.isAvailable = state.service != nil
      return (state.since, state.runningSince, state.claims, check)
    }
  }

  func claimsAreDue(at now: Date) -> Bool {
    state.withLock { state in state.claimsAt.map { now.timeIntervalSince($0) >= Self.claimInterval || now < $0 } ?? true }
  }

  func store(_ claims: Claims, at now: Date) {
    state.withLock { state in
      state.claims = claims
      state.claimsAt = now
    }
  }

  // MARK: The check from outside

  /// Starts a check, unless one runs, the last was too recent, or there's no service.
  func begin(at now: Date) -> Bool {
    state.withLock { state in
      guard state.service != nil, !state.check.isRunning else { return false }
      if let next = state.check.nextAllowed, next > now, now.timeIntervalSince(next) > -3600 { return false }
      state.check.isRunning = true
      state.checkKey = state.key
      return true
    }
  }

  func finish(_ results: [ConnectionCheckStatus.Result], retryAfter: Int?, at now: Date) {
    state.withLock { state in
      state.check.isRunning = false
      state.check.finishedAt = now
      state.check.nextAllowed = now.addingTimeInterval(max(Self.cooldown, TimeInterval(retryAfter ?? 0)))
      // Another network or port meanwhile: what the check found is about the one before.
      state.check.results = state.checkKey == state.key ? results : []
      state.checkKey = nil
    }
  }

  /// Answers the service's handshakes with `token` from now on, over this kind of address, for a little while.
  func expect(_ token: Data, family: AddressFamily) {
    var reply = Data([19])
    reply.append(Handshake.protocolString)
    reply.append(Data(count: 8))
    reply.append(token)
    reply.append(Data.random(count: 20))
    let expires = ContinuousClock.now + Self.tokenLifetime
    state.withLock { $0.pending[token] = Pending(family: family, reply: reply, expires: expires) }
  }

  /// The listener got a handshake with `infoHash`: if it's a token of a check that runs, from an address of its kind, this
  /// notes that it reached this device this way and hands back the handshake that answers it.
  func answer(_ infoHash: Data, from address: PeerAddress, over kind: PeerChannelKind) -> Data? {
    let now = ContinuousClock.now
    return state.withLock { state in
      guard !state.pending.isEmpty else { return nil }
      state.pending = state.pending.filter { $0.value.expires > now }
      guard var pending = state.pending[infoHash], address.family == pending.family else { return nil }
      switch kind {
      case .tcp: pending.tcp = address
      case .utp: pending.utp = address
      // Through a proxy nothing listens, so the service can't have come that way.
      case .proxied: return nil
      }
      state.pending[infoHash] = pending
      return pending.reply
    }
  }

  /// What the listener saw of `token`, which then isn't answered anymore.
  func takeSeen(_ token: Data) -> (tcp: PeerAddress?, utp: PeerAddress?) {
    state.withLock { state in
      let pending = state.pending.removeValue(forKey: token)
      return (pending?.tcp, pending?.utp)
    }
  }
}
