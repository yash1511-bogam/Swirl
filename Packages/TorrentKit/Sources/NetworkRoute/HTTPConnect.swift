import Foundation

/// The client's side of an HTTP proxy's CONNECT (RFC 9110, section 9.3.6), with Basic sign-in (RFC 7617).
enum HTTPConnect {
  /// More than any proxy's answer needs.
  static let answerLimit = 16_384

  static func request(to host: RouteHost, port: UInt16, login: ProxyLogin?) -> Data {
    let authority = host.authority(port)
    var text = "CONNECT \(authority) HTTP/1.1\r\nHost: \(authority)\r\n"
    if let login { text += "Proxy-Authorization: Basic \(basic(login))\r\n" }
    return Data((text + "\r\n").utf8)
  }

  static func basic(_ login: ProxyLogin) -> String { Data("\(login.username):\(login.password)".utf8).base64EncodedString() }

  /// A tunnel to `host`, whose name the proxy looks up. Returns what the proxy sent after its answer: that's the tunnel's
  /// already, such as an SSH server's greeting.
  static func connect(_ stream: any ByteStream, to host: RouteHost, port: UInt16, login: ProxyLogin?) async throws -> Data {
    try await stream.send(request(to: host, port: port, login: login))
    let answer: (head: HTTPHead, rest: Data)
    do {
      answer = try await HTTPHead.read(from: stream, limit: answerLimit)
    } catch is HTTPProblem {
      throw ProxyError.notAProxy
    }
    guard let status = answer.head.status else { throw ProxyError.notAProxy }
    switch status {
    case 200..<300:
      return answer.rest
    case 407:
      // Basic is the only kind there is here: no Digest, NTLM or Negotiate.
      let offers = answer.head.values("Proxy-Authenticate").map { $0.lowercased() }
      if !offers.isEmpty, !offers.contains(where: { $0.hasPrefix("basic") }) { throw ProxyError.unsupportedLogin }
      throw login == nil ? ProxyError.needsLogin : ProxyError.wrongLogin
    case 403: throw ProxyError.refused
    case 502, 504: throw ProxyError.destinationUnreachable
    default: throw ProxyError.failed(status)
    }
  }
}
