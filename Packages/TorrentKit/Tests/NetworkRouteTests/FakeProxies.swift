import Foundation
import Network
@testable import NetworkRoute

/// A SOCKS5 proxy that behaves as a test wants, well or badly. After a CONNECT it sends back what comes, and it notes where
/// it was asked to connect, so that a test sees whether a name was looked up before.
struct FakeSOCKS: Sendable {
  enum Behavior: Sendable {
    case works
    /// Answers the request with this code.
    case refuses(UInt8)
    /// Says nothing at all.
    case silent
    /// Hangs up after the greeting.
    case hangsUp
    /// Answers like something else.
    case garbage
  }

  var behavior = Behavior.works
  var login: ProxyLogin?
  /// For UDP ASSOCIATE: the UDP port it says to send to, or nil to refuse UDP.
  var udpPort: UInt16?

  func start(noting requests: Notes<SOCKS5.Bound>) async throws -> LoopbackServer {
    try await LoopbackServer.start { stream in
      do { try await serve(stream, requests) } catch {}
    }
  }

  private func serve(_ stream: NWStream, _ requests: Notes<SOCKS5.Bound>) async throws {
    if case .silent = behavior {
      // It says nothing until the client gives up and hangs up.
      while (try? await stream.receive(upTo: 1_024)) != nil {}
      return
    }
    if case .garbage = behavior {
      _ = try await stream.receive(upTo: 1_024)
      try await stream.send(Data("HTTP/1.1 400 Bad Request\r\n\r\n".utf8))
      return
    }
    let hello = [UInt8](try await stream.receive(exactly: 2))
    let methods = [UInt8](try await stream.receive(exactly: Int(hello[1])))
    if case .hangsUp = behavior { return }
    if let login {
      guard methods.contains(2) else { return try await stream.send(Data([5, 0xFF])) }
      try await stream.send(Data([5, 2]))
      let head = [UInt8](try await stream.receive(exactly: 2))
      let name = String(decoding: try await stream.receive(exactly: Int(head[1])), as: UTF8.self)
      let length = Int([UInt8](try await stream.receive(exactly: 1))[0])
      let password = String(decoding: try await stream.receive(exactly: length), as: UTF8.self)
      guard name == login.username, password == login.password else { return try await stream.send(Data([1, 1])) }
      try await stream.send(Data([1, 0]))
    } else {
      try await stream.send(Data([5, 0]))
    }
    let request = [UInt8](try await stream.receive(exactly: 4))
    let target = try await SOCKS5.readAddress(type: request[3], from: stream)
    requests.add(target)
    if case .refuses(let code) = behavior { return try await stream.send(SOCKS5.reply(code)) }
    if request[1] == SOCKS5.Command.associate.rawValue {
      guard let udpPort else { return try await stream.send(SOCKS5.reply(7)) }
      try await stream.send(Data([5, 0, 0, 1, 127, 0, 0, 1, UInt8(udpPort >> 8), UInt8(udpPort & 0xFF)]))
      // The association lasts as long as this connection.
      while (try? await stream.receive(upTo: 1_024)) != nil {}
      return
    }
    try await stream.send(SOCKS5.reply(0))
    await LocalRelay.copy(from: stream, to: stream)
  }
}

/// An HTTP proxy for CONNECT that behaves as a test wants. After a 200 it sends `extra` at once, then back what comes.
struct FakeHTTPProxy: Sendable {
  var login: ProxyLogin?
  /// The answer instead of the usual one, such as a 403 or one that's far too long.
  var answer: Data?
  var extra = Data()
  var isSilent = false

  func start(noting requests: Notes<String>) async throws -> LoopbackServer {
    try await LoopbackServer.start { stream in
      guard let request = try? await HTTPHead.read(from: stream, limit: 65_536) else { return }
      let head = request.head
      requests.add(head.start.joined(separator: " "))
      if isSilent {
        // It says nothing until the client gives up and hangs up.
        while (try? await stream.receive(upTo: 1_024)) != nil {}
        return
      }
      if let answer {
        _ = try? await stream.send(answer)
        return
      }
      if let login, head.value("Proxy-Authorization") != "Basic \(HTTPConnect.basic(login))" {
        _ = try? await stream.send(Data("HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm=\"x\"\r\n\r\n".utf8))
        return
      }
      guard (try? await stream.send(Data("HTTP/1.1 200 Connection established\r\n\r\n".utf8) + extra)) != nil else { return }
      await LocalRelay.copy(from: stream, to: stream)
    }
  }
}
