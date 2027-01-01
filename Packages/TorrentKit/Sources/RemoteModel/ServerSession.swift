import Foundation
import RemoteKit
import TorrentCore
import TorrentEngine

/// One paired server's engine, as the apps use it instead of their own: kept connected by `RemoteClient`, its states read into
/// the engine's types, this device's changes shown before the server confirms them and taken back if it refuses, and its last
/// states kept on this device for the next start.
///
/// Every call goes once: it has a key of its own, and when the connection drops before the answer, the call is sent again with
/// the same key, which the server answers from the first time (Docs/REMOTE.md, "Calls").
public actor ServerSession {
  /// What the screens show of the server.
  public struct View: Sendable {
    public var server: PairedServer
    public var status: RemoteClient.Status
    /// The server's transfers with this device's changes on top, or nil before anything is known of them.
    public var transfers: TransferList?
    /// The last value of every state, in the bridge's form, for the screens that read them themselves.
    public var states: [String: JSONValue]
    /// Whether the states came on the connection that's open now. Otherwise they're as old as `asOf`.
    public var isCurrent: Bool
    /// When the states were last known to be the server's.
    public var asOf: Date?
    /// Changes that the server hasn't shown yet.
    public var pending: Int
  }

  /// Something that happened once on the server, such as a finished transfer: one of the bridge's events, by its name.
  public struct Event: Sendable {
    public let topic: String
    public let value: JSONValue
  }

  public nonisolated let views: AsyncStream<View>
  public nonisolated let events: AsyncStream<Event>

  private let client: RemoteClient
  private let cache: StateCache?
  private let now: @Sendable () -> Date
  private let viewSink: AsyncStream<View>.Continuation
  private let eventSink: AsyncStream<Event>.Continuation
  private var server: PairedServer
  private var status = RemoteClient.Status.stopped
  private var states: [String: JSONValue] = [:]
  private var base: TransferList?
  private var isCurrent = false
  private var asOf: Date?
  private var pending = PendingChanges()
  private var detailCache: [TorrentID: (time: Date, value: TorrentDetails)] = [:]
  private var listener: Task<Void, Never>?
  private var settler: Task<Void, Never>?
  private var saver: Task<Void, Never>?
  private var lastSave = Date.distantPast
  private var isStopped = false
  /// False while the cache is a newer version's, which is left as it is.
  private var keepsCache = true

  /// How often the states are written to the cache while they change.
  static let savingPause: TimeInterval = 20
  /// The details of one transfer are asked again at most this often, however often a screen asks.
  static let detailsPause: TimeInterval = 1.5

  /// - Parameters:
  ///   - topics: What to watch. Without any, the connection only says whether the server can be reached, and with what rights.
  ///   - cache: Where its states are kept between starts, or nil for nowhere.
  public init(
    server: PairedServer, as me: DeviceDescription, using connector: any RemoteConnector, topics: [String] = RemoteTopics.all.sorted(),
    cache: StateCache? = nil, now: @escaping @Sendable () -> Date = { Date() }
  ) {
    self.server = server
    self.cache = cache
    self.now = now
    client = RemoteClient(server: server, as: me, using: connector, topics: topics)
    // Only the newest view counts; events each count, up to a point.
    let (views, viewSink) = AsyncStream.makeStream(of: View.self, bufferingPolicy: .bufferingNewest(1))
    let (events, eventSink) = AsyncStream.makeStream(of: Event.self, bufferingPolicy: .bufferingNewest(64))
    self.views = views
    self.viewSink = viewSink
    self.events = events
    self.eventSink = eventSink
  }

  /// Shows what the cache has, then connects and keeps connecting.
  public func start() {
    guard listener == nil, !isStopped else { return }
    let cache = self.cache, client = self.client
    listener = Task {
      if let cache {
        switch await Task.detached(priority: .userInitiated, operation: { cache.find() }).value {
        case .states(let contents): restore(contents)
        case .newer: keepsCache = false
        case .nothing: break
        }
      }
      await client.start()
      for await update in client.updates {
        guard !Task.isCancelled else { break }
        handle(update)
      }
    }
  }

  /// Ends the connection, and keeps the states for the next start.
  public func stop() async {
    isStopped = true
    listener?.cancel()
    listener = nil
    settler?.cancel()
    saver?.cancel()
    await client.stop()
    await save()
    viewSink.finish()
    eventSink.finish()
  }

  /// Forgets the states this device kept of the server, such as when it's removed.
  public func forget() {
    states = [:]
    base = nil
    cache?.remove()
  }

  // MARK: Calls

  /// Calls one of the bridge's methods (Docs/MOBILE.md) on the server. With a change, the transfers look changed at once,
  /// and as before again if the server refuses.
  @discardableResult
  public func call(_ method: String, _ arguments: JSONValue = [:], change: TransferChange? = nil, on ids: [TorrentID] = []) async throws -> JSONValue {
    // What the server would refuse anyway isn't sent.
    guard server.allows(method, arguments) else { throw RemoteMethods.all[method] == nil ? RemoteError.unknownMethod(method) : RemoteError.forbidden }
    let number = change.map { pending.add($0, on: ids, at: now()) }
    if number != nil { publish() }
    do {
      let answer = try await send(method, arguments)
      if let number {
        pending.confirm(number, at: now(), server: base?.torrents)
        for id in ids { detailCache[id] = nil }
        publish()
        scheduleSettling()
      }
      return answer
    } catch {
      if let number {
        pending.refuse(number)
        publish()
      }
      throw error
    }
  }

  /// One key for all tries: a call that was cut off, or that waited too long for a connection, is answered from the first
  /// time when it gets through after all.
  private func send(_ method: String, _ arguments: JSONValue) async throws -> JSONValue {
    let key = UUID().uuidString
    var tries = 0
    while true {
      do {
        return try await client.call(method, arguments, once: key)
      } catch let error as RemoteError where tries < 1 && (error == .closed || error == .timedOut) {
        tries += 1
      }
    }
  }

  /// A transfer's details, with this device's changes on top.
  public func details(of id: TorrentID) async throws -> TorrentDetails {
    let time = now()
    if let cached = detailCache[id], time.timeIntervalSince(cached.time) < Self.detailsPause { return withChanges(cached.value) }
    let value = try RemoteDecoding.details(try await call("torrent.details", ["id": .string(id.rawValue)]))
    // Only the few that screens show at once.
    if detailCache.count >= 8 { detailCache = detailCache.filter { time.timeIntervalSince($0.value.time) < Self.detailsPause } }
    detailCache[id] = (time, value)
    return withChanges(value)
  }

  private func withChanges(_ details: TorrentDetails) -> TorrentDetails {
    guard let snapshot = pending.applied(to: details.snapshot) else { return details }
    var changed = details
    changed.snapshot = snapshot
    return changed
  }

  /// Adds a torrent file on the server: it's looked at there first (`torrent.inspect`, as base64), then added with its options.
  public func add(torrentFile data: Data, options: RemoteAddOptions) async throws -> TorrentID {
    guard data.count <= RemoteAddOptions.maximumTorrentFile else { throw RemoteError.tooLarge }
    let inspected = try await call("torrent.inspect", ["base64": JSONValue(bytes: data)])
    guard let token = inspected["token"]?.stringValue, !token.isEmpty, token.utf8.count <= 128 else { throw RemoteError.invalidMessage }
    var arguments = options.arguments
    arguments["token"] = .string(token)
    return try Self.transfer(in: try await call("torrent.add", .object(arguments)))
  }

  public func add(magnet: String, options: RemoteAddOptions) async throws -> TorrentID {
    var arguments = options.arguments
    arguments["uri"] = .string(magnet)
    return try Self.transfer(in: try await call("torrent.addMagnet", .object(arguments)))
  }

  /// The server's usual place for new transfers, and its categories.
  public func addingChoices() async throws -> AddingChoices {
    let settings = try await call("settings.get")
    // A server whose rights table doesn't have them yet simply has none to offer.
    var categories: JSONValue?
    if server.allows("category.list") { categories = try? await call("category.list") }
    return AddingChoices.read(settings: settings, categories: categories)
  }

  static func transfer(in answer: JSONValue) throws -> TorrentID {
    guard let id = answer["id"]?.stringValue, RemoteDecoding.isTransferID(id) else { throw RemoteError.invalidMessage }
    return TorrentID(rawValue: id)
  }

  /// Reads a piece of a stream that a playing method opened there (`swirl-stream://…`), for this device's player, or of a part
  /// that its playlist names next to it. Pieces aren't sent again after a lost connection: the player asks once more.
  public func read(stream id: String, part: String? = nil, offset: Int64, length: Int) async throws -> RemoteStreamChunk {
    guard server.allows("stream.read") else { throw RemoteError.forbidden }
    return try await client.read(stream: id, part: part, offset: offset, length: length)
  }

  // MARK: States

  private func restore(_ contents: StateCache.Contents) {
    // The server may have answered meanwhile: what it said is newer.
    guard states.isEmpty else { return }
    states = contents.states
    asOf = contents.saved
    if let update = states["update"] { base = try? RemoteDecoding.transfers(update) }
    publish()
  }

  private func handle(_ update: RemoteClient.Update) {
    switch update {
    case .status(let status):
      if self.status == .connected, status != .connected, isCurrent { asOf = now() }
      self.status = status
      if status != .connected { isCurrent = false }
      publish()
    case .state(let topic, let value):
      states[topic] = value
      isCurrent = true
      asOf = now()
      if topic == "update" {
        // A state that can't be read leaves the last one shown.
        if let list = try? RemoteDecoding.transfers(value) {
          base = list
          pending.settle(with: list.torrents, at: now())
        }
      }
      publish()
      scheduleSaving()
    case .event(let topic, let value):
      eventSink.yield(Event(topic: topic, value: value))
    case .server(let server):
      self.server = server
      publish()
    }
  }

  private func publish() {
    let shown = base.map { TransferList(torrents: pending.applied(to: $0.torrents), statistics: $0.statistics, unreadable: $0.unreadable) }
    viewSink.yield(View(server: server, status: status, transfers: shown, states: states, isCurrent: isCurrent, asOf: asOf, pending: pending.changes.count))
  }

  /// Settles once more when a change's time is up, even if the server sends nothing new meanwhile.
  private func scheduleSettling() {
    settler?.cancel()
    guard let next = pending.nextSettlement else { return }
    let delay = max(next.timeIntervalSince(now()), 0) + 0.05
    settler = Task { [weak self] in
      guard (try? await Task.sleep(for: .seconds(delay))) != nil else { return }
      await self?.settle()
    }
  }

  func settle() {
    pending.settle(with: base?.torrents ?? [], at: now())
    publish()
    scheduleSettling()
  }

  private func scheduleSaving() {
    guard cache != nil, keepsCache, saver == nil else { return }
    let wait = max(Self.savingPause - now().timeIntervalSince(lastSave), 1)
    saver = Task { [weak self] in
      guard (try? await Task.sleep(for: .seconds(wait))) != nil else { return }
      await self?.saveSoon()
    }
  }

  private func saveSoon() async {
    saver = nil
    await save()
  }

  private func save() async {
    guard let cache, keepsCache, !states.isEmpty else { return }
    lastSave = now()
    let contents = StateCache.Contents(saved: isCurrent ? now() : (asOf ?? now()), states: states)
    // Writing a large state takes a moment, which the actor doesn't wait for.
    _ = await Task.detached(priority: .utility) { try? cache.save(contents) }.value
  }
}
