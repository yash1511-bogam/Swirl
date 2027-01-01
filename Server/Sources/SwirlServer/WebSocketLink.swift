import Foundation
import RemoteKit
import ServerWeb
import Synchronization

/// The web page's socket as RemoteKit's link (Docs/REMOTE.md, "Calls and live updates"): each text message of the browser is one
/// message of remote control's language, and each message of the server one text message back, so `RemoteServer` serves it as it
/// serves the apps over TLS. The session takes the place of what TLS proves: the facts say the key of the session's web device,
/// which only this server hands out, so the server greets it as that device, and a page never pairs.
final class WebSocketLink: RemoteLink {
  /// The largest message from the page, as `RemoteLimits.message`, and from the server, as `RemoteLimits.outgoing`.
  static let incomingLimit = 4 << 20
  static let outgoingLimit = 16 << 20
  /// Without a single byte for this long, the socket is closed; the page pings every 30 seconds, and the server ends one that
  /// says nothing for 90.
  static let silence: Double = 120

  private struct State: Sendable {
    var frames = WebSocketReader(limit: WebSocketLink.incomingLimit)
    var outgoing = RemoteKit.FrameReader(limit: WebSocketLink.outgoingLimit)
    /// The page's messages as RemoteKit's frames, until the server reads them.
    var inbound = Data()
    /// What came with the upgrade, read first.
    var leftover: Data
    var isGreeted = false
    var isClosed = false
    var waiters: [CheckedContinuation<Void, Never>] = []
  }

  let facts: LinkFacts
  /// Whose web device it is, by their place in the settings file.
  let person: Int
  /// The SHA-256 of the session's cookie.
  let session: Data
  private let stream: SocketStream
  private let reader: WebReader
  private let state: Mutex<State>

  init(stream: SocketStream, reader: WebReader, leftover: Data, facts: LinkFacts, person: Int, session: Data) {
    self.stream = stream
    self.reader = reader
    self.facts = facts
    self.person = person
    self.session = session
    state = Mutex(State(leftover: leftover))
  }

  // MARK: RemoteLink

  var pendingBytes: Int { stream.pendingBytes }

  /// The server's frames, each as a text message.
  func send(_ bytes: Data) {
    var messages: [Data] = []
    let isBroken = state.withLock { state -> Bool in
      guard !state.isClosed else { return false }
      do {
        try state.outgoing.append(bytes)
        while let payload = try state.outgoing.next() { messages.append(WebSocket.frame(.text, payload)) }
        return false
      } catch {
        return true
      }
    }
    if isBroken { return close() }
    for message in messages { stream.send(message) }
  }

  func receive(maximum: Int) async throws -> Data {
    while true {
      let ready = state.withLock { state -> Ready in
        if !state.inbound.isEmpty {
          let count = min(max(maximum, 1), state.inbound.count)
          let chunk = Data(state.inbound.prefix(count))
          state.inbound = Data(state.inbound.dropFirst(count))
          return .data(chunk)
        }
        if state.isClosed { return .closed }
        if !state.leftover.isEmpty {
          defer { state.leftover = Data() }
          return .bytes(state.leftover)
        }
        return .more
      }
      switch ready {
      case .data(let chunk): return chunk
      case .closed: throw RemoteError.closed
      case .bytes(let bytes): take(bytes)
      case .more:
        guard let bytes = await reader.next(within: Self.silence) else {
          end(with: Data())
          throw RemoteError.closed
        }
        take(bytes)
      }
    }
  }

  private enum Ready: Sendable {
    case data(Data)
    case bytes(Data)
    case closed
    case more
  }

  func close() { end(with: WebSocket.close(.normal)) }

  /// The server's last frames, such as a `bye`, then the socket's own end.
  func finish(with bytes: Data) {
    var messages = Data()
    state.withLock { state in
      guard !state.isClosed, (try? state.outgoing.append(bytes)) != nil else { return }
      while let payload = try? state.outgoing.next() { messages.append(WebSocket.frame(.text, payload)) }
    }
    end(with: messages + WebSocket.close(.normal))
  }

  // MARK: The page's side

  /// Ends the socket with a `bye` that says why, such as when the session ended.
  func end(_ reason: ByeReason) {
    let bye = JSONValue.object(["type": .string("bye"), "reason": .string(reason.rawValue)]).serialized
    end(with: WebSocket.frame(.text, bye) + WebSocket.close(.normal))
  }

  /// Returns once the socket is over.
  func closed() async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let isClosed = state.withLock { state -> Bool in
        if state.isClosed { return true }
        state.waiters.append(continuation)
        return false
      }
      if isClosed { continuation.resume() }
    }
  }

  /// Reads the browser's frames: text messages go to the server, pings are answered, and anything that breaks the protocol,
  /// a binary message or a `hello` that wants to pair ends the socket.
  private func take(_ bytes: Data) {
    var replies: [Data] = []
    let ending = state.withLock { state -> Data? in
      guard !state.isClosed else { return nil }
      do throws(WebSocketReader.Failure) {
        try state.frames.append(bytes)
        while let event = try state.frames.next() {
          switch event {
          case .text(let payload):
            if !state.isGreeted {
              guard Self.isGreeting(payload) else { return Self.bye(.invalid, code: .policy) }
              state.isGreeted = true
            }
            state.inbound.append(RemoteKit.Frame.encode(payload))
          case .binary: return Self.bye(.invalid, code: .unsupported)
          case .ping(let payload): replies.append(WebSocket.frame(.pong, payload))
          case .pong: break
          case .close: return WebSocket.close(.normal)
          }
        }
        return nil
      } catch {
        return WebSocket.close(error.code)
      }
    }
    for reply in replies { stream.send(reply) }
    if let ending { end(with: ending) }
  }

  /// The first message: a `hello` that doesn't ask to pair, which a page never may.
  static func isGreeting(_ payload: Data) -> Bool {
    guard let message = try? JSONValue(parsing: payload, depth: 32), message["type"]?.stringValue == "hello" else { return false }
    return message["intent"]?.stringValue != "pair"
  }

  static func bye(_ reason: ByeReason, code: WebSocket.CloseCode) -> Data {
    WebSocket.frame(.text, JSONValue.object(["type": .string("bye"), "reason": .string(reason.rawValue)]).serialized) + WebSocket.close(code)
  }

  /// Sends the last bytes, closes, and wakes whoever waits for the end. Messages that came before stay for the server.
  private func end(with bytes: Data) {
    let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>]? in
      guard !state.isClosed else { return nil }
      state.isClosed = true
      defer { state.waiters = [] }
      return state.waiters
    }
    guard let waiters else { return }
    stream.finish(with: bytes)
    for waiter in waiters { waiter.resume() }
  }
}
