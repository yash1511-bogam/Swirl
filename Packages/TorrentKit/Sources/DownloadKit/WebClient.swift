import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Scheme, host and port: what a sign-in belongs to (RFC 6454).
struct WebOrigin: Hashable, Sendable {
  var scheme: String
  var host: String
  var port: Int

  init?(_ url: URL) {
    guard let scheme = url.scheme?.lowercased(), let host = AddressRules.host(of: url) else { return nil }
    self.scheme = scheme
    self.host = host
    port = url.port ?? (scheme == "https" ? 443 : scheme == "http" ? 80 : -1)
  }

  func matches(host: String, port: Int, scheme: String?) -> Bool {
    var other = host.lowercased()
    if other.hasPrefix("["), other.hasSuffix("]") { other = String(other.dropFirst().dropLast()) }
    return other == self.host && port == self.port && (scheme?.lowercased() ?? self.scheme) == self.scheme
  }

  /// Written as the start of an address, with brackets around IPv6.
  var text: String {
    let name = host.contains(":") ? "[\(host)]" : host
    let usual = scheme == "https" ? 443 : 80
    return "\(scheme)://\(name)\(port == usual ? "" : ":\(port)")"
  }
}

/// What browsers send as `Referer` (strict-origin-when-cross-origin): the whole page to its own server, only the server's
/// name to others, and nothing from an encrypted page to an unencrypted one.
enum Referrer {
  static func value(_ page: URL, to url: URL) -> String? {
    guard let from = WebOrigin(page), let to = WebOrigin(url), from.scheme == "http" || from.scheme == "https" else { return nil }
    if from.scheme == "https", to.scheme == "http" { return nil }
    guard from == to else { return from.text + "/" }
    guard var parts = URLComponents(url: page, resolvingAgainstBaseURL: true) else { return nil }
    parts.user = nil
    parts.password = nil
    parts.fragment = nil
    return parts.url?.absoluteString
  }
}

/// A redirect to something that isn't a web address, such as a magnet link, which whoever asked may know what to do with.
struct RedirectedElsewhere: Error, Sendable {
  var url: URL
}

extension DownloadError {
  /// What an answer that isn't a success means for a download.
  static func answer(_ status: Int, host: String, signedIn: Bool) -> DownloadError {
    switch status {
    case 401: signedIn ? .signInRefused(host: host) : .needsSignIn(host: host)
    case 403: .forbidden
    case 404, 410: .notFound
    case 407: .needsSignIn(host: host)
    case 408, 504: .timedOut
    case 416: .wrongAnswer
    case 429, 503: .busy
    case 300..<400: .tooManyRedirects
    default: .server(status: status)
    }
  }
}

/// Sends requests: checks every address first, follows redirects itself so that each new address is checked too, and only
/// sends a sign-in to the origin it's for.
struct WebClient: Sendable {
  let network: any DownloadNetwork
  var userAgent = "Swirl/1.0"
  var timeout: TimeInterval = 30
  /// Servers that said they have HTTP/3, which the next connections to them ask for at once.
  var http3 = HTTP3Servers.shared

  var addresses: AddressGuard { AddressGuard(network: network) }

  struct Request: Sendable {
    var url: URL
    var method = "GET"
    /// Such as `Range` and `If-Range`.
    var headers: [String: String] = [:]
    var signIn: DownloadSignIn?
    /// Where the sign-in belongs. It goes nowhere else, not even after a redirect.
    var signInOrigin: WebOrigin?
    var referrer: URL?
    /// The person typed the first address, so it may be in the same network.
    var allowsLocal = false
    var redirectLimit = 10

    init(url: URL) { self.url = url }
  }

  struct Answer: Sendable {
    let exchange: Exchange
    let facts: ResponseFacts
    /// Where the answer came from, after redirects.
    let url: URL
    let host: String
    /// Every redirect on the way was permanent, so `url` can be asked directly next time.
    let isPermanent: Bool
    let wasRedirected: Bool
    /// Whether the last address was in the same network, which only an address the person typed may be.
    let isLocal: Bool
  }

  func makeConnection(perHost: Int = 1) -> Connection { Connection(network: network, userAgent: userAgent, timeout: timeout, perHost: perHost) }

  func send(_ request: Request, on connection: Connection) async throws -> Answer {
    var url = DownloadSignIn.split(request.url).url
    var allowsLocal = request.allowsLocal
    var isPermanent = true, wasRedirected = false, triedBasic = false
    var hops = 0
    while true {
      try Task.checkCancellation()
      let checked = try await addresses.check(url, allowsLocal: allowsLocal)
      network.willConnect(to: checked.host, port: url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80), isLocal: checked.isLocal)
      let isTheirs = request.signInOrigin != nil && WebOrigin(url) == request.signInOrigin
      var urlRequest = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
      urlRequest.httpMethod = request.method
      urlRequest.httpShouldHandleCookies = false
      // Byte positions only mean something without compression.
      urlRequest.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
      for (name, value) in request.headers { urlRequest.setValue(value, forHTTPHeaderField: name) }
      if let page = request.referrer, let value = Referrer.value(page, to: url) { urlRequest.setValue(value, forHTTPHeaderField: "Referer") }
      http3.prepare(&urlRequest, for: url, host: checked.host, network: network)
      var scope: SignInScope?
      if isTheirs, let signIn = request.signIn, let origin = request.signInOrigin {
        if let cookies = signIn.usableCookies { urlRequest.setValue(cookies, forHTTPHeaderField: "Cookie") }
        for header in signIn.usableHeaders { urlRequest.setValue(header.value, forHTTPHeaderField: header.name) }
        if signIn.hasPassword, let user = signIn.user {
          scope = SignInScope(origin: origin, user: user, password: signIn.password ?? "")
          if triedBasic {
            let token = Data("\(user):\(signIn.password ?? "")".utf8).base64EncodedString()
            urlRequest.setValue("Basic \(token)", forHTTPHeaderField: "Authorization")
          }
        }
      }
      let exchange: Exchange
      do {
        exchange = try await connection.send(urlRequest, signIn: scope)
      } catch {
        throw DownloadError.from(error, host: checked.host)
      }
      let facts: ResponseFacts
      do {
        facts = try await exchange.response()
      } catch {
        exchange.cancel()
        throw DownloadError.from(error, host: checked.host)
      }
      http3.note(facts.alternatives, from: url)
      if facts.isRedirect, let location = facts.location {
        await exchange.drain()
        hops += 1
        guard hops <= request.redirectLimit else { throw DownloadError.tooManyRedirects }
        guard let next = URL(string: location.trimmingCharacters(in: .whitespaces), relativeTo: url)?.absoluteURL else {
          throw DownloadError.wrongAnswer
        }
        if let scheme = next.scheme?.lowercased(), scheme != "http", scheme != "https" { throw RedirectedElsewhere(url: next) }
        if facts.status != 301 && facts.status != 308 { isPermanent = false }
        wasRedirected = true
        // Only an address in the same network that the person typed may lead on to another one there.
        allowsLocal = allowsLocal && checked.isLocal
        // A name and password that a redirect puts into the address are never sent.
        url = DownloadSignIn.split(next).url
        continue
      }
      if facts.status == 401, isTheirs, request.signIn?.hasPassword == true, facts.asksForBasic, !triedBasic {
        // The system didn't answer the server's question itself, so the name and password go along this time.
        await exchange.drain()
        triedBasic = true
        continue
      }
      return Answer(
        exchange: exchange, facts: facts, url: url, host: checked.host, isPermanent: isPermanent && wasRedirected, wasRedirected: wasRedirected,
        isLocal: checked.isLocal)
    }
  }

  /// Loads a small answer as a whole, such as a page, a Metalink file or a list of checksums. Larger ones are stopped, or with
  /// `cutsOff` only read as far as `limit`.
  func load(_ request: Request, limit: Int, cutsOff: Bool = false, timeout: Duration = .seconds(60)) async throws -> (data: Data, answer: Answer) {
    let connection = makeConnection()
    defer { connection.close() }
    return try await withDeadline(timeout) {
      let answer = try await send(request, on: connection)
      if let length = answer.facts.length, length > Int64(limit), !cutsOff {
        answer.exchange.cancel()
        throw DownloadError.tooMuch
      }
      var data = Data()
      while let chunk = try await answer.exchange.next() {
        guard data.count + chunk.count <= limit else {
          answer.exchange.cancel()
          guard cutsOff else { throw DownloadError.tooMuch }
          data.append(chunk.prefix(limit - data.count))
          break
        }
        data.append(chunk)
      }
      await answer.exchange.waitForDetails()
      try addresses.checkPeer(answer.exchange.details.peer, of: answer.host, allowsLocal: answer.isLocal)
      return (data, answer)
    }
  }
}

/// Runs `work`, and stops it with `DownloadError.timedOut` if it takes longer than `limit`.
func withDeadline<Value: Sendable>(_ limit: Duration, _ work: @escaping @Sendable () async throws -> Value) async throws -> Value {
  try await withThrowingTaskGroup(of: Value?.self) { group in
    group.addTask { try await work() }
    group.addTask {
      try await Task.sleep(for: limit)
      return nil
    }
    defer { group.cancelAll() }
    guard let first = try await group.next(), let value = first else { throw DownloadError.timedOut }
    return value
  }
}
