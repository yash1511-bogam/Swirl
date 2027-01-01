import Foundation

/// A server as a device keeps it after pairing.
public struct PairedServer: Sendable, Hashable, Codable, Identifiable {
  /// The SHA-256 of the server's public key, which every connection checks.
  public let key: Data
  public var name: String
  public var version: String
  /// Where it was reached, newest first.
  public var endpoints: [RemoteEndpoint]
  /// This device, as the server knows it, with its rights there.
  public var device: RemoteDeviceSummary
  public let paired: Date
  public var lastConnected: Date?

  public var id: String { key.hex }

  public init(
    key: Data, name: String, version: String, endpoints: [RemoteEndpoint], device: RemoteDeviceSummary, paired: Date, lastConnected: Date?
  ) {
    self.key = key
    self.name = name
    self.version = version
    self.endpoints = endpoints
    self.device = device
    self.paired = paired
    self.lastConnected = lastConnected
  }

  /// The server's own addresses first, then where it was found before.
  mutating func learn(_ info: RemoteServerInfo) {
    if !info.name.isEmpty { name = info.name }
    version = info.version
    var seen = Set<RemoteEndpoint>()
    endpoints = (info.addresses.map(RemoteEndpoint.address) + endpoints).filter { seen.insert($0).inserted }.prefix(PairingLink.maximumAddresses * 2).map { $0 }
  }
}

/// One connection to a paired server: calls with their answers, and the states the device watches, kept up to date with the
/// patches that arrive.
public actor RemoteConnection {
  public enum Event: Sendable {
    /// A state's newest value, in the same form as the bridge's event of that name.
    case state(topic: String, value: JSONValue)
    case event(topic: String, value: JSONValue)
    /// The device's rights changed.
    case device(RemoteDeviceSummary, methods: Set<String>)
    case ended(RemoteError)
  }

  /// The largest message taken from a server: a state of a thousand torrents is about 1.5 MB.
  static let limit = 32 << 20

  public nonisolated let events: AsyncStream<Event>
  public nonisolated let server: RemoteServerInfo
  public nonisolated let version: Int
  public nonisolated let capabilities: Set<String>
  public private(set) var device: RemoteDeviceSummary
  /// The methods this device may call there.
  public private(set) var methods: Set<String>
  public nonisolated let topics: Set<String>

  private let link: any RemoteLink
  private let sink: AsyncStream<Event>.Continuation
  private var frames: FrameReader
  private var nextCall = 1
  private var pending: [Int: CheckedContinuation<JSONValue, any Error>] = [:]
  private var mirrors: [String: (seq: UInt64, value: JSONValue)] = [:]
  private var reader: Task<Void, Never>?
  private var pinger: Task<Void, Never>?
  private var ending: RemoteError?
  private var lastMessage = ContinuousClock.now

  private init(link: any RemoteLink, welcome: Wire.Message, device: RemoteDeviceSummary, frames: FrameReader) {
    self.link = link
    self.frames = frames
    self.device = device
    server = RemoteServerInfo(welcome["server"])
    version = welcome["version"]?.intValue ?? 1
    capabilities = Set(Wire.strings(welcome["capabilities"], limit: 32))
    methods = Set(Wire.strings(welcome["methods"], limit: 512))
    topics = Set(Wire.strings(welcome["topics"], limit: 64))
    let (stream, sink) = AsyncStream.makeStream(of: Event.self, bufferingPolicy: .bufferingNewest(256))
    events = stream
    self.sink = sink
  }

  /// Connects to a paired server, at the first of its addresses that answers.
  public static func open(
    to server: PairedServer, as me: DeviceDescription, using connector: any RemoteConnector, timeout: Duration = .seconds(10)
  ) async throws -> RemoteConnection {
    var last = RemoteError.unreachable("")
    for endpoint in server.endpoints {
      do {
        let link = try await connector.open(endpoint, pin: server.key)
        return try await greet(link, as: me, timeout: timeout)
      } catch let error as RemoteError {
        switch error {
        case .removed, .version, .wrongServer: throw error
        default: last = error
        }
      } catch {
        last = .unreachable(error.localizedDescription)
      }
    }
    throw last
  }

  static func greet(_ link: any RemoteLink, as me: DeviceDescription, timeout: Duration) async throws -> RemoteConnection {
    var exchange = Exchange(link, limit: limit)
    exchange.send(RemotePairing.hello(me))
    let welcome: Wire.Message
    do {
      welcome = try await exchange.receive(within: timeout)
    } catch {
      link.close()
      throw error
    }
    // A welcome without a device only offers pairing: the server no longer knows this one.
    guard welcome.type == "welcome", let device = RemoteDeviceSummary(welcome["device"]) else {
      link.close()
      throw welcome.type == "welcome" ? RemoteError.removed : RemotePairing.reason(welcome)
    }
    let connection = RemoteConnection(link: link, welcome: welcome, device: device, frames: exchange.frames)
    await connection.start()
    return connection
  }

  private func start() {
    reader = Task {
      do {
        while !Task.isCancelled {
          while let payload = try frames.next() { handle(try Wire.parse(payload)) }
          try frames.append(try await link.receive(maximum: 64 << 10))
        }
      } catch let error as RemoteError {
        finish(error)
      } catch {
        finish(error is FrameError || error is JSONValue.ParseError ? .invalidMessage : .closed)
      }
    }
    pinger = Task { [weak self] in
      while !Task.isCancelled {
        guard (try? await Task.sleep(for: .seconds(30))) != nil else { return }
        await self?.ping()
      }
    }
  }

  /// Calls a method of the bridge's language on the server.
  /// - Parameter once: A key of the call's own. When the same call comes again with it, after a lost connection, the server
  ///   gives the first one's answer instead of doing it twice.
  public func call(_ method: String, _ arguments: JSONValue = [:], once: String? = nil) async throws -> JSONValue {
    if let ending { throw ending }
    let id = nextCall
    nextCall += 1
    var members: [String: JSONValue] = ["id": .integer(Int64(id)), "method": .string(method), "arguments": arguments]
    if let once { members["once"] = .string(once) }
    let message = Wire.message("call", members)
    return try await withCheckedThrowingContinuation { continuation in
      pending[id] = continuation
      link.send(Frame.encode(message))
    }
  }

  /// Starts getting these states and events: each state comes whole first, then with every change.
  public func watch(_ topics: [String]) { send("watch", ["topics": .array(topics.map { .string($0) })]) }

  public func unwatch(_ topics: [String]) {
    for topic in topics { mirrors[topic] = nil }
    send("unwatch", ["topics": .array(topics.map { .string($0) })])
  }

  /// Says goodbye and ends the connection.
  public func close() {
    guard ending == nil else { return }
    link.finish(with: Frame.encode(Wire.bye(.leaving)))
    finish(.closed, closing: false)
  }

  private func send(_ type: String, _ members: [String: JSONValue]) {
    guard ending == nil else { return }
    link.send(Frame.encode(Wire.message(type, members)))
  }

  private func handle(_ message: Wire.Message) {
    lastMessage = .now
    switch message.type {
    case "answer":
      guard let id = message["id"]?.intValue, let waiting = pending.removeValue(forKey: id) else { return }
      if let ok = message["ok"] {
        waiting.resume(returning: ok)
      } else {
        waiting.resume(throwing: RemoteError(answer: RemoteFailure(message["error"]) ?? RemoteFailure(code: "failed", message: "")))
      }
    case "state":
      guard let topic = message["topic"]?.stringValue, let shape = RemoteTopics.states[topic], let seq = message["seq"]?.intValue, seq > 0,
        let value = message["value"]
      else { return }
      mirrors[topic] = (UInt64(seq), value)
      sink.yield(.state(topic: topic, value: shape.unflatten(value)))
    case "change":
      guard let topic = message["topic"]?.stringValue, let shape = RemoteTopics.states[topic], let seq = message["seq"]?.intValue,
        let base = message["base"]?.intValue, let patch = message["patch"]
      else { return }
      // A change that doesn't follow the state this device has means something was missed: then the whole state comes again.
      guard let mirror = mirrors[topic], mirror.seq == UInt64(max(base, 0)), seq > base else {
        mirrors[topic] = nil
        send("resync", ["topics": [.string(topic)]])
        return
      }
      let value = MergePatch.apply(patch, to: mirror.value)
      mirrors[topic] = (UInt64(seq), value)
      sink.yield(.state(topic: topic, value: shape.unflatten(value)))
    case "event":
      guard let topic = message["topic"]?.stringValue, RemoteTopics.events.contains(topic), let value = message["value"] else { return }
      sink.yield(.event(topic: topic, value: value))
    case "device":
      guard let device = RemoteDeviceSummary(message["device"]) else { return }
      self.device = device
      methods = Set(Wire.strings(message["methods"], limit: 512))
      sink.yield(.device(device, methods: methods))
    case "ping":
      send("pong", ["n": message["n"] ?? .null])
    case "bye":
      finish(RemoteError(ByeReason(rawValue: message["reason"]?.stringValue ?? "") ?? .shutdown))
    default:
      // What a newer server sends and this version doesn't know is left alone.
      break
    }
  }

  private func ping() {
    guard ending == nil else { return }
    // A connection that says nothing for this long is gone, even if the system hasn't noticed.
    if ContinuousClock.now - lastMessage > .seconds(75) { return finish(.timedOut) }
    send("ping", ["n": .integer(Int64(nextCall))])
  }

  /// - Parameter closing: False when the link is already finishing, with a goodbye that should still go out.
  private func finish(_ error: RemoteError, closing: Bool = true) {
    guard ending == nil else { return }
    ending = error
    let waiting = pending.values
    pending = [:]
    for continuation in waiting { continuation.resume(throwing: error) }
    if closing { link.close() }
    pinger?.cancel()
    sink.yield(.ended(error))
    sink.finish()
  }
}

/// Pairing, from the device's side.
public enum RemotePairing {
  /// Pairs with the server of a scanned QR code. Its key is checked from the first byte on.
  public static func pair(
    _ invitation: PairingLink, as me: DeviceDescription, using connector: any RemoteConnector, timeout: Duration = .seconds(20)
  ) async throws -> PairedServer {
    var endpoints = invitation.addresses.map(RemoteEndpoint.address)
    if let service = invitation.service { endpoints.append(.service(name: service, domain: "local.")) }
    var last = RemoteError.unreachable("")
    for endpoint in endpoints {
      let link: any RemoteLink
      do {
        link = try await connector.open(endpoint, pin: invitation.server)
      } catch let error as RemoteError {
        if error == .wrongServer { throw error }
        last = error
        continue
      } catch {
        last = .unreachable(error.localizedDescription)
        continue
      }
      defer { link.finish(with: Frame.encode(Wire.bye(.leaving))) }
      var exchange = Exchange(link, limit: RemoteConnection.limit)
      exchange.send(hello(me, intent: "pair"))
      let welcome = try await exchange.receive(within: timeout)
      try offers("secret", welcome)
      let facts = link.facts
      let proof = PairingLink.proof(secret: invitation.secret, client: facts.ownKey, server: facts.peerKey, binding: facts.binding)
      exchange.send(Wire.message("pair", ["method": "secret", "proof": JSONValue(bytes: proof)]))
      let answer = try await exchange.receive(within: timeout)
      return try paired(answer, key: facts.peerKey, endpoints: endpoints)
    }
    throw last
  }

  /// Pairs by the code that the server shows, for a device without a camera. The server's key isn't known before, so CPace
  /// proves it: only a server that knows the code gets through.
  public static func pair(
    code typed: String, at endpoint: RemoteEndpoint, as me: DeviceDescription, using connector: any RemoteConnector, timeout: Duration = .seconds(20)
  ) async throws -> PairedServer {
    guard let code = PairingInvitation.normalize(typed) else { throw RemoteError.malformedCode }
    let link: any RemoteLink
    do {
      link = try await connector.open(endpoint, pin: nil)
    } catch let error as RemoteError {
      throw error
    } catch {
      throw RemoteError.unreachable(error.localizedDescription)
    }
    defer { link.finish(with: Frame.encode(Wire.bye(.leaving))) }
    var exchange = Exchange(link, limit: RemoteConnection.limit)
    exchange.send(hello(me, intent: "pair"))
    let welcome = try await exchange.receive(within: timeout)
    try offers("code", welcome)
    let facts = link.facts
    guard let initiator = CodePairing.Initiator(code: code, client: facts.ownKey, server: facts.peerKey, session: facts.binding) else {
      throw RemoteError.pairingRefused
    }
    exchange.send(Wire.message("pair", ["method": "code", "share": JSONValue(bytes: initiator.share)]))
    let step = try await exchange.receive(within: timeout)
    guard step.type == "pairStep" else { throw reason(step) }
    guard let share = step["share"]?.bytesValue, share.count == 32, let confirmation = step["confirm"]?.bytesValue,
      let own = initiator.finish(serverShare: share, serverConfirmation: confirmation)
    else { throw RemoteError.wrongCode }
    exchange.send(Wire.message("pairConfirm", ["confirm": JSONValue(bytes: own)]))
    let answer = try await exchange.receive(within: timeout)
    return try paired(answer, key: facts.peerKey, endpoints: [endpoint])
  }

  static func hello(_ me: DeviceDescription, intent: String? = nil) -> JSONValue {
    var members: [String: JSONValue] = [
      "versions": .array(RemoteProtocol.versions.map { .integer(Int64($0)) }),
      "capabilities": .array(RemoteProtocol.capabilities.sorted().map { .string($0) }), "device": me.json,
    ]
    if let intent { members["intent"] = .string(intent) }
    return Wire.message("hello", members)
  }

  /// Whether the server's welcome offers this way of pairing.
  private static func offers(_ method: String, _ welcome: Wire.Message) throws {
    guard welcome.type == "welcome" else { throw reason(welcome) }
    guard Wire.strings(welcome["pairing"], limit: 8).contains(method) else { throw RemoteError.pairingRefused }
  }

  private static func paired(_ message: Wire.Message, key: Data, endpoints: [RemoteEndpoint]) throws -> PairedServer {
    guard message.type == "paired", let device = RemoteDeviceSummary(message["device"]) else { throw reason(message) }
    let info = RemoteServerInfo(message["server"])
    // The server says which key it has; it has to be the one that TLS saw.
    guard info.id == key.hex else { throw RemoteError.wrongServer }
    let time = Date()
    var server = PairedServer(key: key, name: info.name, version: info.version, endpoints: endpoints, device: device, paired: time, lastConnected: time)
    server.learn(info)
    return server
  }

  /// Why the server said goodbye, or that it said something else than expected.
  static func reason(_ message: Wire.Message) -> RemoteError {
    guard message.type == "bye" else { return .invalidMessage }
    return RemoteError(ByeReason(rawValue: message["reason"]?.stringValue ?? "") ?? .pairing)
  }
}

/// Keeps one paired server connected: it connects again after the connection is lost, remembers the last state of each topic,
/// and sends a call that was cut off once more, which the server then answers without doing it twice.
public actor RemoteClient {
  public enum Status: Sendable, Hashable {
    case stopped
    case connecting
    case connected
    /// Waiting this long before the next try.
    case waiting(Duration)
    /// It won't try again, for this reason, such as a device that was removed.
    case ended(RemoteError)
  }

  public enum Update: Sendable {
    case status(Status)
    case state(topic: String, value: JSONValue)
    case event(topic: String, value: JSONValue)
    /// What changed about the server: its name, addresses, or this device's rights.
    case server(PairedServer)
  }

  public nonisolated let updates: AsyncStream<Update>
  public private(set) var server: PairedServer
  public private(set) var status = Status.stopped
  /// The last known value of each state, also while there's no connection.
  public private(set) var states: [String: JSONValue] = [:]

  private let me: DeviceDescription
  private let connector: any RemoteConnector
  private let topics: [String]
  private let sink: AsyncStream<Update>.Continuation
  private var connection: RemoteConnection?
  private var runner: Task<Void, Never>?
  private var waiters: [UUID: CheckedContinuation<RemoteConnection, any Error>] = [:]

  public init(server: PairedServer, as me: DeviceDescription, using connector: any RemoteConnector, topics: [String] = RemoteTopics.all.sorted()) {
    self.server = server
    self.me = me
    self.connector = connector
    self.topics = topics
    let (stream, sink) = AsyncStream.makeStream(of: Update.self, bufferingPolicy: .bufferingNewest(256))
    updates = stream
    self.sink = sink
  }

  public func start() {
    guard runner == nil else { return }
    runner = Task { await self.run() }
  }

  public func stop() async {
    runner?.cancel()
    runner = nil
    await connection?.close()
    connection = nil
    resumeWaiters(throwing: .closed)
    set(.stopped)
  }

  /// Calls a method on the server, and waits for a connection when there's none.
  /// - Parameter once: The call's own key. Calling again with the same key, such as after this gave up waiting for a
  ///   connection, gets the first call's answer instead of doing it twice.
  public func call(_ method: String, _ arguments: JSONValue = [:], once: String = UUID().uuidString) async throws -> JSONValue {
    var tries = 0, ended: RemoteConnection?
    while true {
      let connection = try await connected(after: ended)
      do {
        return try await connection.call(method, arguments, once: once)
      } catch let error as RemoteError where error == .closed && tries < 2 {
        tries += 1
        ended = connection
      }
    }
  }

  /// The connection there is, or the next one, but never `ended`, which a call found closed before this heard of it.
  private func connected(after ended: RemoteConnection? = nil, within time: Duration = .seconds(20)) async throws -> RemoteConnection {
    if let connection, connection !== ended { return connection }
    if case .ended(let error) = status { throw error }
    guard runner != nil else { throw RemoteError.closed }
    let id = UUID()
    return try await withCheckedThrowingContinuation { continuation in
      waiters[id] = continuation
      Task {
        try? await Task.sleep(for: time)
        self.waiters.removeValue(forKey: id)?.resume(throwing: RemoteError.timedOut)
      }
    }
  }

  private func run() async {
    var delay = Duration.seconds(1)
    while !Task.isCancelled {
      set(.connecting)
      do {
        let connection = try await RemoteConnection.open(to: server, as: me, using: connector)
        // Stopped while it connected: nobody wants this connection any more, and nobody else would close it.
        guard !Task.isCancelled else { return await connection.close() }
        self.connection = connection
        delay = .seconds(1)
        server.learn(connection.server)
        server.device = await connection.device
        server.lastConnected = Date()
        sink.yield(.server(server))
        set(.connected)
        for waiter in waiters.values { waiter.resume(returning: connection) }
        waiters = [:]
        await connection.watch(topics)
        for await event in connection.events {
          switch event {
          case .state(let topic, let value):
            states[topic] = value
            sink.yield(.state(topic: topic, value: value))
          case .event(let topic, let value):
            sink.yield(.event(topic: topic, value: value))
          case .device(let device, _):
            server.device = device
            sink.yield(.server(server))
          case .ended(let error):
            if Self.isFinal(error) {
              self.connection = nil
              return end(error)
            }
          }
        }
        self.connection = nil
      } catch let error as RemoteError {
        if Self.isFinal(error) { return end(error) }
      } catch {}
      guard !Task.isCancelled else { return }
      set(.waiting(delay))
      guard (try? await Task.sleep(for: delay)) != nil else { return }
      delay = min(delay * 2, .seconds(60))
    }
  }

  /// Trying again wouldn't help with these.
  private static func isFinal(_ error: RemoteError) -> Bool {
    switch error {
    case .removed, .version, .wrongServer: true
    default: false
    }
  }

  private func end(_ error: RemoteError) {
    resumeWaiters(throwing: error)
    set(.ended(error))
    runner = nil
  }

  private func resumeWaiters(throwing error: RemoteError) {
    let waiting = waiters.values
    waiters = [:]
    for waiter in waiting { waiter.resume(throwing: error) }
  }

  private func set(_ status: Status) {
    guard self.status != status else { return }
    self.status = status
    sink.yield(.status(status))
  }
}
