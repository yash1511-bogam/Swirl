import Foundation
import Network

/// The relay's HTTP side: a proxy with Basic sign-in for programs that take one (CONNECT, and plain HTTP in absolute form),
/// and addresses for players that only open a URL.
extension LocalRelay {
  static let headLimit = 32_768

  /// A player's request for something the relay loads for it: `/token/scheme/authority/path`.
  struct PlayerRequest: Sendable {
    let kind: TrafficKind
    let token: String
    let method: String
    /// What it really is.
    let url: URL
    let host: RouteHost
    let port: UInt16
    let authority: String
    let isSecure: Bool
    /// Path and query, for the request line.
    let path: String
    let fields: [HTTPHead.Field]
  }

  func serveHTTP(_ client: NWStream, after start: Data) async throws -> Next {
    var (head, rest) = try await Self.readRequest(client, after: start)
    for attempt in 1...3 {
      guard !head.isResponse, head.start.count == 3 else {
        try? await client.send(Self.response(400, "Bad Request"))
        return .done
      }
      let method = head.start[0], target = head.start[1]
      // Whoever keeps trying passwords or tokens waits.
      await guesses.pause()
      if target.hasPrefix("/") {
        guard method == "GET" || method == "HEAD", let request = playerRequest(head) else {
          try? await client.send(Self.response(404, "Not Found"))
          return .done
        }
        return .player(request)
      }
      guard let access = proxyAccess(head) else {
        try await client.send(Self.loginNeeded)
        guard attempt < 3 else { return .done }
        // Some programs ask again on the same connection, with the password this time.
        (head, rest) = try await Self.readRequest(client, after: rest)
        continue
      }
      if method == "CONNECT" { return try await connect(client, target: target, rest: rest, access: access) }
      return try await forward(client, head: head, target: target, rest: rest, access: access)
    }
    return .done
  }

  private static func readRequest(_ client: NWStream, after start: Data) async throws -> (head: HTTPHead, rest: Data) {
    do {
      return try await HTTPHead.read(from: client, limit: headLimit, after: start)
    } catch is HTTPProblem {
      try? await client.send(response(400, "Bad Request"))
      throw RouteError.closed
    }
  }

  /// The name and password of a proxy request, if they're the relay's.
  func proxyAccess(_ head: HTTPHead) -> Access? {
    guard let value = head.value("Proxy-Authorization") else { return nil }
    let parts = value.split(separator: " ", maxSplits: 1)
    guard parts.count == 2, parts[0].lowercased() == "basic", let data = Data(base64Encoded: String(parts[1]).trimmingCharacters(in: .whitespaces))
    else { return nil }
    let text = String(decoding: data, as: UTF8.self)
    guard let colon = text.firstIndex(of: ":") else { return nil }
    return access(user: String(text[..<colon]), password: String(text[text.index(after: colon)...]))
  }

  private func connect(_ client: NWStream, target: String, rest: Data, access: Access) async throws -> Next {
    guard let destination = Self.authority(target) else {
      try? await client.send(Self.response(400, "Bad Request"))
      return .done
    }
    do {
      let server = try await open(access, to: destination.host, port: destination.port)
      try await client.send(Data("HTTP/1.1 200 Connection established\r\n\r\n".utf8))
      return .pipe(rest.isEmpty ? client : PrefixedStream(client, prefix: rest), server)
    } catch {
      try? await client.send(Self.failure(error))
      return .done
    }
  }

  /// Plain HTTP in absolute form, as FFmpeg and yt-dlp send it: the request goes on in origin form, for this one answer only.
  private func forward(_ client: NWStream, head: HTTPHead, target: String, rest: Data, access: Access) async throws -> Next {
    // HTTPS comes as CONNECT.
    guard target.lowercased().hasPrefix("http://") else {
      try? await client.send(Self.response(400, "Bad Request"))
      return .done
    }
    let remainder = target.dropFirst("http://".count)
    let cut = remainder.firstIndex { $0 == "/" || $0 == "?" } ?? remainder.endIndex
    let authority = String(remainder[..<cut])
    let after = remainder[cut...]
    let path = after.isEmpty ? "/" : after.hasPrefix("?") ? "/" + after : String(after)
    guard !authority.contains("@"), let destination = Self.authority(Self.withPort(authority, 80)) else {
      try? await client.send(Self.response(400, "Bad Request"))
      return .done
    }
    let server: RoutedStream
    do {
      server = try await open(access, to: destination.host, port: destination.port)
    } catch {
      try? await client.send(Self.failure(error))
      return .done
    }
    let dropped = Self.hopByHop(head)
    var lines = ["\(head.start[0]) \(path) \(head.start[2])"]
    for field in head.fields where !dropped.contains(field.name.lowercased()) { lines.append("\(field.name): \(field.value)") }
    if head.value("Host") == nil { lines.append("Host: \(authority)") }
    lines.append("Connection: close")
    try await server.send(Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8) + rest)
    return .pipe(client, server)
  }

  /// Fields only for the next one on the way, and the proxy's own (RFC 9110, section 7.6.1).
  static func hopByHop(_ head: HTTPHead) -> Set<String> {
    var names: Set<String> = ["connection", "keep-alive", "proxy-authorization", "proxy-authenticate", "proxy-connection", "te", "trailer", "upgrade"]
    for value in head.values("Connection") {
      for name in value.split(separator: ",") { names.insert(name.trimmingCharacters(in: .whitespaces).lowercased()) }
    }
    return names
  }

  /// `host:port` or `[v6]:port`, with a port.
  static func authority(_ text: String) -> (host: RouteHost, port: UInt16)? {
    let host: Substring, port: Substring
    if text.hasPrefix("[") {
      guard let close = text.firstIndex(of: "]") else { return nil }
      host = text[text.index(after: text.startIndex)..<close]
      let after = text[text.index(after: close)...]
      guard after.hasPrefix(":") else { return nil }
      port = after.dropFirst()
    } else {
      guard let colon = text.lastIndex(of: ":"), !text[..<colon].contains(":") else { return nil }
      host = text[..<colon]
      port = text[text.index(after: colon)...]
    }
    guard (1...5).contains(port.count), port.allSatisfy(\.isASCII), let number = UInt16(port), number != 0, let parsed = RouteHost(String(host))
    else { return nil }
    return (parsed, number)
  }

  /// The authority with its port, or with `port` if it has none.
  static func withPort(_ authority: String, _ port: UInt16) -> String {
    let hasPort = authority.hasPrefix("[") ? authority.contains("]:") : authority.contains(":")
    return hasPort ? authority : "\(authority):\(port)"
  }

  /// What a player asks for, from an address that `RelayAccess.playerURL` made.
  func playerRequest(_ head: HTTPHead) -> PlayerRequest? {
    let parts = head.start[1].dropFirst().split(separator: "/", maxSplits: 3, omittingEmptySubsequences: false)
    guard parts.count >= 3, let kind = player(token: String(parts[0])) else { return nil }
    let scheme = parts[1].lowercased()
    guard scheme == "http" || scheme == "https", let authority = String(parts[2]).removingPercentEncoding, !authority.contains("@"),
      let destination = Self.authority(Self.withPort(authority, scheme == "https" ? 443 : 80))
    else { return nil }
    let path = parts.count == 4 ? "/" + parts[3] : "/"
    guard let url = URL(string: "\(scheme)://\(authority)\(path)") else { return nil }
    let fields = head.fields.filter { Self.forwarded.contains($0.name.lowercased()) }
    return PlayerRequest(
      kind: kind, token: String(parts[0]), method: head.start[0], url: url, host: destination.host, port: destination.port, authority: authority,
      isSecure: scheme == "https", path: path, fields: fields)
  }

  /// What a player's request may say to the server. Cookies, sign-ins and the like stay out: they'd be for this device.
  private static let forwarded: Set<String> = [
    "range", "if-range", "if-none-match", "if-modified-since", "accept", "accept-language", "user-agent", "x-playback-session-id",
  ]

  /// Loads what a player asked for, the way the route says, and hands it on as it comes. In a playlist every address is made
  /// one of the relay's, so that nothing a player loads goes around it.
  func servePlayer(_ client: NWStream, _ request: PlayerRequest) async {
    do {
      let upstream = try await playerUpstream(request)
      defer { upstream.close() }
      var lines = ["\(request.method) \(request.path) HTTP/1.1", "Host: \(request.authority)"]
      lines += request.fields.map { "\($0.name): \($0.value)" }
      lines += ["Accept-Encoding: identity", "Connection: close"]
      try await upstream.send(Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8))
      let answer = try await withDeadline(.seconds(30), closing: upstream, timeout: RouteError.timedOut) {
        try await HTTPHead.read(from: upstream, limit: 65_536)
      }
      guard let status = answer.head.status else { throw HTTPProblem.malformed }
      let port = self.port ?? 0, token = request.token
      let map: (URL) -> URL? = { RelayAccess.playerURL(for: $0, port: port, token: token) }
      if request.method == "GET", (200..<300).contains(status), let format = Playlist.format(of: request.url, type: answer.head.value("Content-Type")) {
        // A playlist that can't be read can't be checked either, so it isn't handed on.
        guard (answer.head.value("Content-Encoding") ?? "identity").lowercased() == "identity" else { throw HTTPProblem.malformed }
        // A server that sends it ever so slowly would otherwise hold the player and one of the relay's connections for good.
        let body = try await withDeadline(.seconds(60), closing: upstream, timeout: RouteError.timedOut) {
          try await HTTPHead.readBody(answer.head, after: answer.rest, from: upstream, limit: Playlist.limit)
        }
        let text = Data(Playlist.rewrite(String(decoding: body, as: UTF8.self), format: format, base: request.url, map: map).utf8)
        let type = answer.head.value("Content-Type") ?? format.contentType
        let head = "HTTP/1.1 \(status) OK\r\nContent-Type: \(type)\r\nContent-Length: \(text.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        try await client.send(Data(head.utf8) + text)
        return
      }
      var out = ["HTTP/1.1 \(status) " + (answer.head.start.count > 2 ? answer.head.start[2] : "")]
      for field in answer.head.fields where !Self.notPassedOn.contains(field.name.lowercased()) {
        guard field.name.lowercased() == "location" else {
          out.append("\(field.name): \(field.value)")
          continue
        }
        // A redirect leads here too, or nowhere.
        let target = (URL(string: field.value, relativeTo: request.url)?.absoluteURL).flatMap(map)
        out.append("Location: \(target?.absoluteString ?? "/")")
      }
      out.append("Connection: close")
      try await client.send(Data((out.joined(separator: "\r\n") + "\r\n\r\n").utf8) + (request.method == "HEAD" ? Data() : answer.rest))
      guard request.method != "HEAD" else { return }
      // A player that hangs up shouldn't leave the server's side open.
      let watcher = Task {
        while (try? await client.receive(upTo: 1_024)) != nil {}
        upstream.close()
      }
      defer { watcher.cancel() }
      await Self.copy(from: upstream, to: client)
    } catch {
      try? await client.send(Self.failure(error))
    }
  }

  private static let notPassedOn: Set<String> = [
    "connection", "keep-alive", "proxy-authenticate", "proxy-connection", "te", "trailer", "upgrade", "alt-svc", "strict-transport-security",
  ]

  private func playerUpstream(_ request: PlayerRequest) async throws -> any ByteStream {
    guard request.isSecure else { return try await open(.kind(request.kind), to: request.host, port: request.port) }
    #if os(Android) || os(Linux)
    // The stand-in's connections have no TLS, so it comes on top of the route's connection, checked for the server's name.
    let stream = try await open(.kind(request.kind), to: request.host, port: request.port)
    do {
      return try await withDeadline(.seconds(20), closing: stream, timeout: RouteError.timedOut) { () async throws -> any ByteStream in
        try await TLSStream.client(over: stream, host: request.host)
      }
    } catch {
      stream.close()
      throw error
    }
    #else
    // TLS needs Network.framework, so the connection goes through the relay's own CONNECT, which applies the route.
    let relayPort = try await start()
    let tcp = NWProtocolTCP.Options()
    tcp.connectionTimeout = 20
    let parameters = NWParameters(tls: NWProtocolTLS.Options(), tcp: tcp)
    let context = NWParameters.PrivacyContext(description: "Swirl relay")
    var proxy = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: relayPort) ?? .any))
    proxy.applyCredential(username: request.kind.rawValue, password: secret)
    proxy.allowFailover = false
    context.proxyConfigurations = [proxy]
    parameters.setPrivacyContext(context)
    let stream = NWStream.outgoing(to: request.host, port: request.port, using: parameters)
    do {
      try await stream.open(timeout: .seconds(40))
    } catch {
      stream.close()
      throw error
    }
    return stream
    #endif
  }

  static let loginNeeded = Data(
    "HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm=\"Swirl\"\r\nContent-Length: 0\r\n\r\n".utf8)

  static func response(_ status: Int, _ reason: String, _ text: String = "") -> Data {
    let body = Data(text.utf8)
    let head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
    return Data(head.utf8) + body
  }

  /// An answer that says what went wrong, in the person's words, for a program that shows it.
  static func failure(_ error: any Error) -> Data {
    let text = (error as? any LocalizedError)?.errorDescription ?? ""
    switch error as? RouteError {
    case .off?, .localDestination?: return response(403, "Forbidden", text)
    case .notReady?: return response(503, "Service Unavailable", text)
    case .timedOut?, .proxy(.timedOut)?: return response(504, "Gateway Timeout", text)
    default: return response(502, "Bad Gateway", text)
    }
  }
}
