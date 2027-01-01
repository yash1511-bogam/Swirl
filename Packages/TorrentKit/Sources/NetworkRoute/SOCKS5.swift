import Foundation

/// SOCKS version 5 (RFC 1928) with a name and password (RFC 1929): the client's side, and the parts that the relay's server
/// side shares. Everything the proxy sends is checked before it's used, and nothing it sends is longer than its fields allow.
enum SOCKS5 {
  enum Command: UInt8 {
    case connect = 1
    case associate = 3
  }

  /// Where the proxy is bound for a request: for UDP, where to send datagrams.
  struct Bound: Sendable, Hashable {
    /// Nil for a name that can't be one.
    var host: RouteHost?
    var port: UInt16
  }

  static func greeting(hasLogin: Bool) -> Data { Data(hasLogin ? [5, 2, 0, 2] : [5, 1, 0]) }

  static func login(_ login: ProxyLogin) throws -> Data {
    let name = Array(login.username.utf8), password = Array(login.password.utf8)
    guard (1...255).contains(name.count), password.count <= 255 else { throw ProxyError.unsupportedLogin }
    return Data([1, UInt8(name.count)] + name + [UInt8(password.count)] + password)
  }

  static func request(_ command: Command, to host: RouteHost, port: UInt16) -> Data {
    Data([5, command.rawValue, 0]) + address(host, port)
  }

  /// A reply with nothing bound: Swirl's relay doesn't say where it connects from.
  static func reply(_ code: UInt8) -> Data { Data([5, code, 0, 1, 0, 0, 0, 0, 0, 0]) }

  /// ATYP, the address and the port, as requests, replies and UDP headers have them.
  static func address(_ host: RouteHost, _ port: UInt16) -> Data {
    var data = Data()
    switch host {
    case .address(let address):
      data.append(address.family == .ipv4 ? 1 : 4)
      data.append(contentsOf: address.bytes)
    case .name(let name):
      // Names are at most 253 bytes long (`RouteHost`), so they fit.
      data.append(3)
      data.append(UInt8(name.utf8.count))
      data.append(contentsOf: name.utf8)
    }
    data.append(UInt8(port >> 8))
    data.append(UInt8(port & 0xFF))
    return data
  }

  /// Says hello and signs in, if the proxy wants that.
  static func negotiate(_ stream: any ByteStream, login: ProxyLogin?) async throws {
    try await stream.send(greeting(hasLogin: login != nil))
    let choice = [UInt8](try await stream.receive(exactly: 2))
    guard choice[0] == 5 else { throw ProxyError.notAProxy }
    switch choice[1] {
    case 0:
      return
    case 2:
      guard let login else { throw ProxyError.needsLogin }
      let signIn = try Self.login(login)
      try await stream.send(signIn)
      let answer = [UInt8](try await stream.receive(exactly: 2))
      // RFC 1929 says version 1, and some proxies answer with SOCKS's own 5.
      guard answer[0] == 1 || answer[0] == 5 else { throw ProxyError.notAProxy }
      guard answer[1] == 0 else { throw ProxyError.wrongLogin }
    case 0xFF:
      throw login == nil ? ProxyError.needsLogin : ProxyError.unsupportedLogin
    default:
      // One that was never offered, such as GSSAPI.
      throw ProxyError.unsupportedLogin
    }
  }

  /// A tunnel to `host`, whose name the proxy looks up. Afterwards the stream carries the tunnel's bytes.
  static func connect(_ stream: any ByteStream, to host: RouteHost, port: UInt16, login: ProxyLogin?) async throws {
    try await negotiate(stream, login: login)
    try await stream.send(request(.connect, to: host, port: port))
    _ = try await readReply(from: stream, for: .connect)
  }

  /// Asks for UDP, and returns where to send datagrams. Where they'll come from isn't known before they're sent, which
  /// RFC 1928 lets a client say with zeros.
  static func associate(_ stream: any ByteStream, login: ProxyLogin?) async throws -> Bound {
    try await negotiate(stream, login: login)
    try await stream.send(request(.associate, to: .address(.anyIPv4), port: 0))
    return try await readReply(from: stream, for: .associate)
  }

  /// VER REP RSV ATYP BND.ADDR BND.PORT.
  static func readReply(from stream: any ByteStream, for command: Command) async throws -> Bound {
    let head = [UInt8](try await stream.receive(exactly: 4))
    guard head[0] == 5 else { throw ProxyError.notAProxy }
    guard head[1] == 0 else { throw failure(head[1], for: command) }
    guard head[2] == 0 else { throw ProxyError.notAProxy }
    return try await readAddress(type: head[3], from: stream)
  }

  static func readAddress(type: UInt8, from stream: any ByteStream) async throws -> Bound {
    let host: RouteHost?
    switch type {
    case 1, 4:
      let bytes = [UInt8](try await stream.receive(exactly: type == 1 ? 4 : 16))
      host = NumericAddress(bytes: bytes).map(RouteHost.address)
    case 3:
      let length = Int([UInt8](try await stream.receive(exactly: 1))[0])
      guard length > 0 else { throw ProxyError.notAProxy }
      let name = try await stream.receive(exactly: length)
      host = RouteHost(String(decoding: name, as: UTF8.self))
    default:
      throw ProxyError.notAProxy
    }
    let port = [UInt8](try await stream.receive(exactly: 2))
    return Bound(host: host, port: UInt16(port[0]) << 8 | UInt16(port[1]))
  }

  /// What a reply's code means (RFC 1928, section 6).
  static func failure(_ code: UInt8, for command: Command) -> ProxyError {
    // Not allowed, or not known: either way there's no UDP.
    if command == .associate, code == 2 || code == 7 { return .udpRefused }
    return switch code {
    case 2: .refused
    case 3, 4, 6: .destinationUnreachable
    case 5: .destinationRefused
    default: .failed(Int(code))
    }
  }

  /// RSV RSV FRAG ATYP DST.ADDR DST.PORT, and then the datagram (RFC 1928, section 7).
  static func datagram(_ payload: Data, to host: RouteHost, port: UInt16) -> Data {
    Data([0, 0, 0]) + address(host, port) + payload
  }

  /// Where a datagram from the proxy came from, and what it holds. Nil for one that's damaged, and for a fragment: Swirl
  /// doesn't put fragments together, and RFC 1928 says to drop them then.
  static func parseDatagram(_ data: Data) -> (host: RouteHost, port: UInt16, payload: Data)? {
    let bytes = [UInt8](data)
    guard bytes.count >= 4, bytes[0] == 0, bytes[1] == 0, bytes[2] == 0 else { return nil }
    var offset = 4
    let host: RouteHost
    switch bytes[3] {
    case 1, 4:
      let size = bytes[3] == 1 ? 4 : 16
      guard bytes.count >= offset + size, let address = NumericAddress(bytes: Array(bytes[offset..<offset + size])) else { return nil }
      host = .address(address)
      offset += size
    case 3:
      guard bytes.count > offset else { return nil }
      let length = Int(bytes[offset])
      offset += 1
      guard length > 0, bytes.count >= offset + length, let name = RouteHost(String(decoding: bytes[offset..<offset + length], as: UTF8.self))
      else { return nil }
      host = name
      offset += length
    default:
      return nil
    }
    guard bytes.count >= offset + 2 else { return nil }
    let port = UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
    return (host, port, Data(bytes[(offset + 2)...]))
  }
}
