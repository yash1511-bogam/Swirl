import Foundation
import NetworkRoute

/// HTTP trackers over one kind of address by itself (BEP 7), on the engine's own connections. The system's loading of web
/// addresses can't be told which kind to use, on Apple's systems or on Android, so announcements and scrapes that need one go
/// this way: the tracker's name is looked up the route's way, and the connection goes to one of its addresses of that kind,
/// straight there or bound to the route's interface, with TLS whose certificate the system checks. Through a proxy, which
/// looks the name up and connects itself, there's no kind to choose, and `HTTPTrackerClient` loads the usual way.
///
/// A small, strict HTTP/1.1 client: one GET with the announcement's query, an answer with a size and a time limit, chunks,
/// gzip, and redirects only to the same scheme or from HTTP to HTTPS, and never from a tracker on the internet to this device
/// or the local network. The connection is Network.framework's on Apple's systems (TrackerHTTP+Connection.swift), and curl's on
/// Android and Linux, whose stand-ins have no TLS (TrackerHTTP+Curl.swift).
enum TrackerHTTP {
  /// What LimitedLoader's sessions say too.
  static let userAgent = "Swirl/1.0"
  static let redirectLimit = 5
  /// Addresses of one kind that are tried, as for UDP trackers.
  static let addressLimit = 4
  /// How long one connection may take to open, within the whole time.
  static let connectLimit: Duration = .seconds(15)

  struct Request: Sendable {
    var url: URL
    var family: AddressFamily
    var userAgent = TrackerHTTP.userAgent
    /// "Basic …" for the tracker's login, which only goes to the server it was given for.
    var authorization: String?
    var limit = LimitedLoader.trackerLimit
    /// For everything, redirects included.
    var timeout: Duration = .seconds(45)
    /// Only addresses on the internet, also after redirects: see TrackerHTTP+Internet.swift.
    var keepsToTheInternet = false
  }

  /// What one server answered. The body is still packed, if it is.
  struct Fetched: Sendable {
    var head: HTTPResponseHead
    var body: Data
  }

  /// The route goes through a proxy now, which chooses the kind of address itself: then it's loaded the usual way.
  struct Proxied: Error {}

  /// The connection to one address failed before anything was asked, so the next one may work.
  struct Unreachable: Error {
    let failure: TrackerError
  }

  static var refusedRedirect: String { String(localized: "The tracker sent Swirl on to an address it doesn’t follow.") }

  /// Where one request goes.
  struct Target: Sendable {
    let url: URL
    /// A name, or an address in numbers without brackets.
    let host: String
    let port: UInt16
    let isSecure: Bool
    /// The path and query, as the request line has them.
    let path: String
    /// What the Host field says.
    let authority: String

    init(_ url: URL) throws(TrackerError) {
      guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
        let components = URLComponents(url: url, resolvingAgainstBaseURL: true), var host = components.host, !host.isEmpty
      else { throw .badAddress }
      if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
      guard RouteHost(host) != nil, (components.port ?? 80) > 0, (components.port ?? 80) <= 65535 else { throw .badAddress }
      let path = (components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath) + (components.percentEncodedQuery.map { "?" + $0 } ?? "")
      // Nothing on the request line may end it or start another one.
      guard path.hasPrefix("/"), path.utf8.count <= 8192, path.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else { throw .badAddress }
      self.url = url
      self.host = host
      isSecure = scheme == "https"
      port = UInt16(components.port ?? (isSecure ? 443 : 80))
      self.path = path
      let shown = host.contains(":") ? "[\(host)]" : host
      authority = components.port.map { "\(shown):\($0)" } ?? shown
    }
  }

  // MARK: Which kinds of address

  /// The kinds of address to announce to `url` over, each by itself: both, where the tracker and this device have both and
  /// the route lets this device choose. Otherwise `[nil]`, which is once, the usual way.
  static func families(of url: URL, factory: NetworkFactory) async -> [AddressFamily?] {
    let both = await sharedFamilies(of: url, factory: factory)
    // With one kind only, the usual way goes over it too, as it always did.
    return both.count == AddressFamily.allCases.count ? both : [nil]
  }

  /// The kind of address the usual way takes to `url` where only one can: that of an address in numbers, or the only kind
  /// that the tracker and this device both have. Nil where it can't be told, such as through a proxy. An announcement says
  /// the port of that kind (`AnnounceRequest.port(over:)`).
  static func usualFamily(of url: URL, factory: NetworkFactory) async -> AddressFamily? {
    guard let target = try? Target(url) else { return nil }
    if let numeric = PeerAddress.numericHost(target.host) { return PeerAddress(host: numeric, port: target.port).family }
    let shared = await sharedFamilies(of: url, factory: factory)
    return shared.count == 1 ? shared.first : nil
  }

  /// The kinds of address that the tracker, given by name, and this device both have, where the route lets this device
  /// choose. None for an address in numbers, through a proxy, which looks the name up and connects itself, and while the
  /// route may not go, which the usual way says.
  private static func sharedFamilies(of url: URL, factory: NetworkFactory) async -> [AddressFamily] {
    guard let target = try? Target(url), PeerAddress.numericHost(target.host) == nil else { return [] }
    let request = NetworkRequest(
      traffic: .tracker, direction: .outgoing, transport: .tcp, target: .name(target.host, port: target.port), isPrivate: nil)
    let interface: NetworkInterface?
    switch factory.decide(request) {
    case .direct: interface = nil
    case .bound(let bound): interface = bound
    case .proxied, .refused, .wait: return []
    }
    guard let found = try? await factory.resolve(target.host, port: target.port, traffic: .tracker) else { return [] }
    let device = deviceFamilies(factory.monitor.current, boundTo: interface)
    return AddressFamily.allCases.filter { family in device.contains(family) && found.contains { $0.family == family } }
  }

  /// The kinds of address this device reaches the internet with. Bound to one interface, that interface's own. Before the
  /// network is watched, as in a test, both.
  static func deviceFamilies(_ state: NetworkState, boundTo interface: NetworkInterface?) -> Set<AddressFamily> {
    if let interface {
      let own = state.addresses.filter { $0.interface == interface.name }
      if !own.isEmpty { return Set(own.filter { reachesOut($0.host) }.map(\.family)) }
    }
    guard !state.outgoing.isEmpty else { return Set(AddressFamily.allCases) }
    return Set(state.outgoing.filter { reachesOut($0.value) }.keys)
  }

  /// IPv4 counts behind a router too, IPv6 only with a global address (2000::/3): a link-local or unique local one reaches
  /// nothing beyond the home.
  static func reachesOut(_ host: String) -> Bool {
    guard let address = NumericAddress(host), !address.isLoopback, !address.isUnspecified, !address.isLinkLocal else { return false }
    return address.family == .ipv4 || address.bytes[0] & 0xE0 == 0x20
  }

  // MARK: Loading

  /// Loads `request.url` over `request.family` only, following redirects, and returns the body, unpacked. Throws `Proxied`
  /// when the route goes through a proxy now, and a `TrackerError` for everything that went wrong.
  static func load(_ request: Request, factory: NetworkFactory) async throws -> Data {
    let deadline = ContinuousClock.now + request.timeout
    var url = request.url, authorization = request.authorization
    // Whether the tracker is on this device or the local network, which only the person can add. Known after the first hop.
    var isLocalTracker: Bool?
    for hop in 0...redirectLimit {
      let target = try Target(url)
      let found = try await Self.addresses(of: target, family: request.family, factory: factory)
      // One that a device without the right to manage named goes to the internet only, here and after every redirect.
      if request.keepsToTheInternet {
        try refuseNearby(target.host, found, factory: factory)
        isLocalTracker = false
      }
      if let wasLocal = isLocalTracker {
        // A tracker on the internet can't send this device on to itself or to something else in the same home, also not
        // with a name that only looks like one from outside.
        guard wasLocal || !(isLocalName(target.host) || found.contains(where: isLocalAddress)) else {
          throw TrackerError.failure(refusedRedirect)
        }
      } else {
        isLocalTracker = isLocalName(target.host) || found.allSatisfy(isLocalAddress)
      }
      let asked = Self.fields(userAgent: request.userAgent, authorization: authorization)
      let fetched = try await fetch(target, addresses: found, fields: asked, limit: request.limit, deadline: deadline, factory: factory)
      let status = fetched.head.status
      if (200..<300).contains(status) { return try unpacked(fetched.body, head: fetched.head, limit: request.limit) }
      guard [301, 302, 303, 307, 308].contains(status), let location = fetched.head.value("Location") else {
        throw TrackerError.failure("HTTP \(status)")
      }
      guard hop < redirectLimit, let next = redirect(location, from: url, isLocalTracker: isLocalTracker ?? false) else {
        throw TrackerError.failure(refusedRedirect)
      }
      // A login is only for the server it was given for.
      if !isSameServer(url, next) { authorization = nil }
      url = next
    }
    throw TrackerError.failure(refusedRedirect)
  }

  /// The target's addresses of one kind, looked up the route's way. It's the lookup for both kinds, which the factory keeps
  /// for a while, so that `families(of:factory:)` and the announcements over both kinds share it.
  private static func addresses(of target: Target, family: AddressFamily, factory: NetworkFactory) async throws -> [PeerAddress] {
    let found: [PeerAddress]
    do {
      found = try await factory.resolve(target.host, port: target.port, traffic: .tracker)
    } catch NetworkRefusal.namesAtProxy {
      throw Proxied()
    } catch let refusal as NetworkRefusal {
      throw TrackerError.network(refusal.localizedDescription)
    } catch {
      throw TrackerError.network(error.localizedDescription)
    }
    let wanted = found.filter { $0.family == family }
    guard !wanted.isEmpty else {
      throw TrackerError.network(
        found.isEmpty ? String(localized: "The tracker’s address couldn’t be found.") : String(localized: "The tracker has no address of this kind."))
    }
    return Array(wanted.prefix(addressLimit))
  }

  /// Asks one server, over the first of its addresses that can be reached, each the way the route says.
  private static func fetch(
    _ target: Target, addresses: [PeerAddress], fields: [(String, String)], limit: Int, deadline: ContinuousClock.Instant, factory: NetworkFactory
  ) async throws -> Fetched {
    var ways: [(address: PeerAddress, decision: NetworkDecision, request: NetworkRequest)] = []
    // Every address first: as for the usual way, one that the blocklists refuse refuses the tracker.
    for address in addresses {
      let request = NetworkRequest(traffic: .tracker, direction: .outgoing, transport: .tcp, target: .address(address), isPrivate: nil)
      let decision: NetworkDecision
      do {
        decision = try await factory.decision(for: request, waitingAtMost: min(.seconds(10), max(deadline - .now, .zero)))
      } catch let refusal as NetworkRefusal {
        throw TrackerError.network(refusal.localizedDescription)
      }
      if case .proxied = decision { throw Proxied() }
      ways.append((address, decision, request))
    }
    var failure = TrackerError.timedOut
    for way in ways {
      guard deadline > .now else { throw TrackerError.timedOut }
      do {
        return try await exchange(
          target, at: way.address, decision: way.decision, request: way.request, fields: fields, limit: limit, deadline: deadline, factory: factory)
      } catch let unreachable as Unreachable {
        failure = unreachable.failure
      }
    }
    throw failure
  }

  /// The request's fields besides Host, the same on every system.
  static func fields(userAgent: String, authorization: String?) -> [(String, String)] {
    var list = [("User-Agent", userAgent), ("Accept-Encoding", "gzip"), ("Connection", "close")]
    if let authorization { list.append(("Authorization", authorization)) }
    return list
  }

  /// The request as it goes over the connection.
  static func requestHead(_ target: Target, fields: [(String, String)]) -> Data {
    var text = "GET \(target.path) HTTP/1.1\r\nHost: \(target.authority)\r\n"
    for (name, value) in fields { text += "\(name): \(value)\r\n" }
    return Data((text + "\r\n").utf8)
  }

  /// The body as the tracker meant it: unpacked if it came with gzip, the only packing that was asked for, and never larger
  /// than `limit` however small it was packed.
  static func unpacked(_ body: Data, head: HTTPResponseHead, limit: Int) throws -> Data {
    let codings = head.values("Content-Encoding").flatMap { $0.lowercased().split(separator: ",") }
      .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \t")) }.filter { !$0.isEmpty && $0 != "identity" }
    guard !codings.isEmpty else { return body }
    guard codings == ["gzip"] || codings == ["x-gzip"] else { throw TrackerError.invalidResponse }
    var out = Data()
    do {
      try Gzip.decode(ByteReader(data: body)) { part in
        guard out.count + part.count <= limit else { throw HTTPResponseProblem.tooLarge }
        out.append(contentsOf: part)
      }
    } catch HTTPResponseProblem.tooLarge {
      throw HTTPResponseProblem.tooLarge.trackerError
    } catch {
      throw TrackerError.invalidResponse
    }
    return out
  }

  // MARK: Redirects

  /// Where a redirect leads, if it's followed: the same scheme or from HTTP to HTTPS, without a login of its own, and from a
  /// tracker on the internet not to this device or the local network by name. Its addresses are checked once they're known.
  static func redirect(_ location: String, from current: URL, isLocalTracker: Bool) -> URL? {
    guard location.utf8.count <= 4096, let next = URL(string: location, relativeTo: current)?.absoluteURL, let scheme = next.scheme?.lowercased(),
      let from = current.scheme?.lowercased(), scheme == from || (from == "http" && scheme == "https"), next.user == nil, next.password == nil,
      let target = try? Target(next)
    else { return nil }
    if !isLocalTracker, isLocalName(target.host) || !TrackerURL.isPublic(next.absoluteString) { return nil }
    return next
  }

  /// The same host, and the same port unless it became HTTPS on the way, as for LimitedLoader's logins.
  static func isSameServer(_ a: URL, _ b: URL) -> Bool {
    guard let first = try? Target(a), let second = try? Target(b), first.host.lowercased() == second.host.lowercased() else { return false }
    return first.isSecure == second.isSecure ? first.port == second.port : second.isSecure
  }

  /// This device or the local network, by a name or by an address in numbers.
  static func isLocalName(_ host: String) -> Bool {
    guard let route = RouteHost(host) else { return true }
    if let address = route.numeric { return isLocal(address) }
    return route.isLoopback || route.isLocalNetwork
  }

  static func isLocalAddress(_ address: PeerAddress) -> Bool { NumericAddress(address.host).map(isLocal) ?? true }

  private static func isLocal(_ address: NumericAddress) -> Bool {
    address.isPrivate || address.isLoopback || address.isUnspecified || address.isLinkLocal || address.isMulticast
  }
}

extension HTTPResponseProblem {
  var trackerError: TrackerError {
    switch self {
    case .tooLarge: .network(LimitedLoader.Problem.tooLarge.localizedDescription)
    case .malformed, .truncated: .invalidResponse
    }
  }
}
