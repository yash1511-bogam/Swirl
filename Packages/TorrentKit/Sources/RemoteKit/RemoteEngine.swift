import Foundation
import Synchronization

/// How remote control reaches a server's engine: the Android bridge's dispatcher, which every host has (Docs/MOBILE.md). It
/// takes a method and its arguments as a JSON object, and answers `{"ok": …}` or `{"error": {"message", "code", "detail"}}`,
/// as `EngineHost.call` does on Linux and the bridge's `Engine.answer` on the Mac.
public typealias EngineDispatcher = @Sendable (_ method: String, _ arguments: Data) async -> Data

/// Joins a `RemoteServer` to an engine, the same way on every host that answers paired devices: the Mac's app and its
/// background part, and Swirl Server. Calls go to the dispatcher; the engine's events become the devices' states and events;
/// and an answer with an address that only works on the server becomes a stream through the connection (`RemoteStreams`).
///
/// ```swift
/// let engine = RemoteEngine(dispatcher: { method, arguments in await EngineHost.call(method, arguments: arguments) })
/// let server = RemoteServer(configuration: …, key: identity.key, store: devices, handler: engine.handler)
/// engine.attach(server)
/// // For every event of the engine, and whenever the devices that are connected change:
/// engine.event(name, json)
/// engine.setActive(!connected.isEmpty)
/// ```
public final class RemoteEngine: Sendable {
  /// What the engine answers with an address of the server's own.
  static let playing: Set<String> = ["torrent.streamURL", "media.playURL", "cloud.playURL"]
  /// One-time events that wait while the server is busy; more are dropped, since a device that's that far behind gets the
  /// states whole anyway.
  static let eventLimit = 256

  public let streams: RemoteStreams
  /// What the host converts with, if it does, and the conversions it runs (RemoteEngine+Converting.swift).
  let converter: (any RemoteConverter)?
  let conversions = RemoteConversions()
  /// Internal, for converting (RemoteEngine+Converting.swift).
  let dispatcher: EngineDispatcher
  private let queue = Mutex(Queue())
  private let wake: AsyncStream<Void>.Continuation
  private let woken: AsyncStream<Void>
  private let consumer = Mutex<Task<Void, Never>?>(nil)

  private struct Queue: Sendable {
    /// The newest value of each state, as the engine sent it. They wait unread while no device is connected.
    var states: [String: Data] = [:]
    var events: [Event] = []
    var isActive = false
    var server: RemoteServer?
  }

  private struct Event: Sendable {
    let topic: String
    let json: Data
  }

  public init(dispatcher: @escaping EngineDispatcher, streams: RemoteStreams = RemoteStreams(), converter: (any RemoteConverter)? = nil) {
    self.dispatcher = dispatcher
    self.streams = streams
    self.converter = converter
    let (woken, wake) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    self.woken = woken
    self.wake = wake
  }

  /// The handler for the server's calls. The server keeps the engine through it, until `detach()` lets go of the server.
  public var handler: RemoteHandler {
    { [self] call in try await self.handle(call) }
  }

  /// Starts passing the engine's states and events to the server's devices.
  public func attach(_ server: RemoteServer) {
    queue.withLock { $0.server = server }
    let woken = woken
    let task = Task { [weak self] in
      for await _ in woken {
        guard let self else { return }
        await self.drain()
      }
    }
    consumer.withLock { running in
      running?.cancel()
      running = task
    }
  }

  /// Lets go of the server: nothing is passed on any more.
  public func detach() {
    consumer.withLock { running in
      running?.cancel()
      running = nil
    }
    queue.withLock { $0 = Queue() }
    wake.finish()
  }

  /// An event of the engine, by its name and JSON, as the bridge sends it. Any thread may call it, and it returns at once.
  public func event(_ name: String, _ json: Data) {
    let isState = RemoteTopics.states[name] != nil
    guard isState || RemoteTopics.events.contains(name) else { return }
    let isActive = queue.withLock { queue -> Bool in
      if isState {
        queue.states[name] = json
      } else if queue.isActive, queue.events.count < Self.eventLimit {
        // Something that happened while nobody was connected is of no use later.
        queue.events.append(Event(topic: name, json: json))
      }
      return queue.isActive
    }
    if isActive { wake.yield() }
  }

  /// Whether any device is connected. Without one, the states are only kept as they came, and read once one connects.
  public func setActive(_ isActive: Bool) {
    let isNew = queue.withLock { queue -> Bool in
      defer { queue.isActive = isActive }
      return isActive && !queue.isActive
    }
    if isNew { wake.yield() }
  }

  /// The paired devices changed: the streams and conversions of those that are gone end at once, and so do those of a device
  /// whose rights don't let it read them any more (`stream.read`), which would otherwise go on until nobody read them for a while.
  public func devicesChanged(_ devices: [RemoteDevice]) async {
    let reading = RemoteMethods.all["stream.read"]?.right ?? .control
    let playing = Set(devices.filter { $0.rights >= reading }.map(\.id))
    for closed in await streams.keep(only: playing) {
      // As `stream.close` does: a file from the cloud is let go of on the server too.
      guard case .loopback = closed.source.kind else { continue }
      await letGo(closed.source.address, opener: closed.opener)
    }
    for entry in await conversions.entries(notOf: playing) { await entry.conversion.stop() }
  }

  private func drain() async {
    let (server, states, events) = queue.withLock { queue -> (RemoteServer?, [String: Data], [Event]) in
      guard queue.isActive else { return (nil, [:], []) }
      defer {
        queue.states = [:]
        queue.events = []
      }
      return (queue.server, queue.states, queue.events)
    }
    guard let server else { return }
    // A state that can't be read is left out; the next one replaces it.
    for (topic, json) in states {
      if let value = try? JSONValue(parsing: json) { await server.publish(topic, value) }
    }
    for event in events {
      if let value = try? JSONValue(parsing: event.json) { await server.announce(event.topic, value) }
    }
  }

  // MARK: Calls

  func handle(_ call: RemoteCall) async throws -> JSONValue {
    let device = call.device.id, arguments = call.arguments
    switch call.method {
    case "stream.read":
      guard let id = arguments["id"]?.stringValue else { throw RemoteError.invalidArgument("id") }
      guard let offset = Self.whole(arguments["offset"], or: 0) else { throw RemoteError.invalidArgument("offset") }
      guard let length = Self.whole(arguments["length"], or: Int64(streams.limits.chunk)), let count = Int(exactly: min(length, Int64(Int32.max))) else {
        throw RemoteError.invalidArgument("length")
      }
      if let chunk = try await conversions.read(id, part: arguments["part"]?.stringValue, offset: offset, length: count, for: device) { return chunk.json }
      return try await streams.read(id, part: arguments["part"]?.stringValue, offset: offset, length: count, for: device).json
    case "stream.close":
      if let id = arguments["id"]?.stringValue, !(await endConversion(id, of: device)) { await endStream(id, of: device) }
      return .null
    case RemoteConversionRequest.offers:
      return await conversionOffers()
    case "cloud.stopPlaying":
      // What the device was given is a stream: the engine stops the address that it stands for.
      if let link = arguments["url"]?.stringValue, let id = RemoteStream.id(in: link) {
        if !(await endConversion(id, of: device)) { await endStream(id, of: device) }
        return .null
      }
    case "cloud.connect":
      // What a device sends for a connection is checked before the engine reads any of it (ConnectionForm.swift).
      try RemoteConnectionForm.check(arguments)
    default:
      break
    }
    // Converting while it plays (RemoteEngine+Converting.swift).
    if Self.playing.contains(call.method), let request = try RemoteConversionRequest(arguments) { return try await convert(call, request) }
    let value = try Self.unwrap(await dispatcher(call.method, arguments.serialized))
    // The server's report about itself, without any address that a line of it might have (FromAfar.swift).
    if call.method == "diagnostics.report" { return Redaction.withoutAddresses(in: value) }
    guard Self.playing.contains(call.method) else { return value }
    return await playable(value, opener: call.method, for: device)
  }

  /// The answer's value, or the error it carries, with the engine's own code.
  static func unwrap(_ answer: Data) throws -> JSONValue {
    guard let envelope = try? JSONValue(parsing: answer), envelope.objectValue != nil else {
      throw RemoteFailure(code: "failed", message: RemoteError.invalidMessage.localizedDescription)
    }
    if let error = envelope["error"] { throw RemoteFailure(error) ?? RemoteFailure(code: "failed", message: RemoteError.invalidMessage.localizedDescription) }
    return envelope["ok"] ?? .null
  }

  /// An answer to play from, with a stream in place of an address that only works on the server.
  private func playable(_ value: JSONValue, opener: String, for device: UUID) async -> JSONValue {
    guard case .object(var members) = value, let address = members["url"]?.stringValue, let source = RemoteStreamSource(address) else {
      // A website's address works on the device as well.
      return value
    }
    if case .file(let path) = source.kind {
      // Only a file that's there is one: Swirl Server answers with paths of its own streaming address (`/play/…`), which devices use as they are.
      var isFolder: ObjCBool = false
      guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), !isFolder.boolValue else { return value }
    }
    let stream = await streams.open(source, name: source.name, type: members["type"]?.stringValue, opener: opener, for: device)
    members["url"] = .string(stream.link)
    members["stream"] = stream.json
    return .object(members)
  }

  /// Ends a stream. A file from the cloud is also let go of on the server, as the app does when its own player closes.
  private func endStream(_ id: String, of device: UUID) async {
    guard let found = await streams.source(of: id, for: device) else { return }
    await streams.close(id, for: device)
    guard case .loopback = found.source.kind, found.opener != "torrent.streamURL" else { return }
    _ = await dispatcher("cloud.stopPlaying", JSONValue.object(["url": .string(found.source.address)]).serialized)
  }

  /// A whole number that isn't negative, or the usual one when there's none.
  private static func whole(_ value: JSONValue?, or usual: Int64) -> Int64? {
    guard let value, value != .null else { return usual }
    guard let number = value.intValue, number >= 0 else { return nil }
    return Int64(number)
  }
}
