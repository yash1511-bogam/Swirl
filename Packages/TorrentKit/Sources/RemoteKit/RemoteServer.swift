import Foundation
import Synchronization

/// One call from a paired device, for the server's engine.
public struct RemoteCall: Sendable {
  public let method: String
  /// The arguments, with every path checked against the allowed folders and written the way the server should use it.
  public let arguments: JSONValue
  public let device: RemoteDevice
}

/// What the engine does with a call. It's the same dispatcher that the Android bridge has, so it answers the same JSON.
public typealias RemoteHandler = @Sendable (RemoteCall) async throws -> JSONValue

/// The rules that apply before the server sees a connection: whose address may start a handshake, and whose key may finish it.
/// The TLS listener asks on its own queue, so they're behind a lock and not in the server's actor.
public final class RemoteGate: Sendable {
  private struct State: Sendable {
    var reach: RemoteReach
    var interfaces: [LocalNetwork.Interface]
    var keys: Set<Data> = []
    var isPairing = false
    var attempts = AttemptLimiter()
    var handshakes: [String: Int] = [:]
  }

  private let state: Mutex<State>
  private let limits: RemoteLimits
  private let now: @Sendable () -> Date

  init(reach: RemoteReach, limits: RemoteLimits, now: @escaping @Sendable () -> Date) {
    state = Mutex(State(reach: reach, interfaces: LocalNetwork.interfaces()))
    self.limits = limits
    self.now = now
  }

  /// Whether a connection from this address may start its handshake. When it may, `finished` has to follow.
  public func admits(_ address: RemoteAddress) -> Bool {
    let time = now()
    return state.withLock { state in
      guard Self.reaches(address, state), state.attempts.waiting(address.host, now: time) == nil else { return false }
      let all = state.handshakes.values.reduce(0, +)
      guard all < limits.strangers, state.handshakes[address.host, default: 0] < limits.strangersPerAddress else { return false }
      state.handshakes[address.host, default: 0] += 1
      return true
    }
  }

  /// A handshake that `admits` let start is over. One that failed makes the next try from there wait longer.
  public func finished(_ address: RemoteAddress, succeeded: Bool) {
    let time = now()
    state.withLock { state in
      if let count = state.handshakes[address.host] { state.handshakes[address.host] = count > 1 ? count - 1 : nil }
      if !succeeded { state.attempts.failed(address.host, now: time) }
    }
  }

  /// Whether a device with this key may finish its TLS handshake: it's paired, or someone is pairing right now.
  public func accepts(key: Data) -> Bool { state.withLock { $0.isPairing || $0.keys.contains(key) } }

  /// The same checks as `admits`, for a link that's already there, and for connections that don't count as handshakes of
  /// strangers, such as a web page's.
  public func allows(_ address: RemoteAddress?) -> Bool {
    guard let address else { return true }
    let time = now()
    return state.withLock { Self.reaches(address, $0) && $0.attempts.waiting(address.host, now: time) == nil }
  }

  func failed(_ address: RemoteAddress?) {
    guard let address else { return }
    let time = now()
    state.withLock { $0.attempts.failed(address.host, now: time) }
  }

  func succeeded(_ address: RemoteAddress?) {
    guard let address else { return }
    state.withLock { $0.attempts.succeeded(address.host) }
  }

  func update(keys: Set<Data>, isPairing: Bool) {
    state.withLock { state in
      state.keys = keys
      state.isPairing = isPairing
    }
  }

  func update(reach: RemoteReach) { state.withLock { $0.reach = reach } }

  func refreshInterfaces() {
    let interfaces = LocalNetwork.interfaces()
    state.withLock { $0.interfaces = interfaces }
  }

  var interfaces: [LocalNetwork.Interface] { state.withLock { $0.interfaces } }

  private static func reaches(_ address: RemoteAddress, _ state: State) -> Bool {
    // Connections always come from an address, never from a name.
    guard let bytes = address.bytes else { return false }
    return LocalNetwork.allows(bytes, reach: state.reach, interfaces: state.interfaces)
  }
}

/// The server side of remote control: it greets connections, pairs devices, checks every call against the device's rights and
/// the allowed folders, answers through the engine, and sends what changes. Docs/REMOTE.md describes all of it.
///
/// It doesn't know TLS: links come from `RemoteListener` on Apple's systems, and from whatever Linux builds to the same rules.
public actor RemoteServer {
  public struct Configuration: Sendable, Hashable {
    /// Shown to devices, such as "Mac mini".
    public var name: String
    /// Swirl's version.
    public var version: String
    public var port: UInt16
    /// The name it has in the home network (Bonjour).
    public var service: String?
    public var reach: RemoteReach
    /// The folders that devices may name, such as for saving or moving.
    public var folders: [String]
    /// Addresses from outside, such as a forwarded port or a VPN's name, which go into the welcome and the QR code too.
    public var extraAddresses: [RemoteAddress]
    /// The methods the engine has, or nil for all of `RemoteMethods`.
    public var methods: Set<String>?
    public var limits: RemoteLimits
    /// The addresses the listener is bound to, each with its port, such as 0.0.0.0:7443 for every IPv4 interface or one
    /// interface's own address: then the welcome and the QR code name only those of this device's addresses. Nil for every
    /// interface on `port`.
    public var listening: [RemoteAddress]?

    public init(
      name: String, version: String, port: UInt16 = RemoteProtocol.defaultPort, service: String? = nil, reach: RemoteReach = .homeNetwork,
      folders: [String] = [], extraAddresses: [RemoteAddress] = [], methods: Set<String>? = nil, limits: RemoteLimits = RemoteLimits(),
      listening: [RemoteAddress]? = nil
    ) {
      self.name = name
      self.version = version
      self.port = port
      self.service = service
      self.reach = reach
      self.folders = folders
      self.extraAddresses = extraAddresses
      self.methods = methods
      self.limits = limits
      self.listening = listening
    }
  }

  /// What the app around it shows.
  public enum Notice: Sendable, Hashable {
    /// The paired devices, after any change.
    case devices([RemoteDevice])
    /// The devices that are connected now.
    case connected(Set<UUID>)
    /// A pairing that opened, worked, or ended without a device.
    case pairingOpened(PairingInvitation)
    case paired(RemoteDevice)
    case pairingEnded
    /// The list of devices couldn't be read.
    case problem(RemoteStoreError)
  }

  /// One answer, before it's sent.
  enum Answer: Sendable {
    case ok(JSONValue)
    case failure(RemoteFailure)
  }

  private struct Window {
    let invitation: PairingInvitation
    var codeTries = 0
    var failures = 0
  }

  private struct TopicState {
    var seq: UInt64
    var value: JSONValue
  }

  private struct Once {
    let method: String
    let task: Task<Answer, Never>
    let started: Date
  }

  private final class Session {
    enum Phase {
      case greeting
      case pairing(Step)
      case ready(UUID)
    }

    enum Step {
      case waiting
      /// The code's share was answered; this is what the device has to send back.
      case code(Data)
    }

    struct Subscription {
      var seq: UInt64
      var value: JSONValue
    }

    let id: Int
    let link: any RemoteLink
    let facts: LinkFacts
    var phase = Phase.greeting
    var version = 0
    var capabilities: Set<String> = []
    var hello = DeviceDescription(name: "", system: "", app: "")
    var lastCall = 0
    var inFlight = 0
    var subscriptions: [String: Subscription] = [:]
    var events: Set<String> = []
    var lastMessage: Date
    var deadline: Date
    var isBehind = false
    var reader: Task<Void, Never>?

    init(id: Int, link: any RemoteLink, now: Date, deadline: Date) {
      self.id = id
      self.link = link
      facts = link.facts
      lastMessage = now
      self.deadline = deadline
    }

    var device: UUID? { if case .ready(let id) = phase { id } else { nil } }
    var isPairing: Bool { if case .pairing = phase { true } else { false } }
  }

  public nonisolated let key: Data
  public nonisolated let gate: RemoteGate
  public nonisolated let notices: AsyncStream<Notice>
  private let sink: AsyncStream<Notice>.Continuation
  private let handler: RemoteHandler
  private let store: (any RemoteDeviceStore)?
  private let now: @Sendable () -> Date
  private var configuration: Configuration
  private var folders: FolderRule
  private var devices: [UUID: RemoteDevice]
  private var canSave: Bool
  private var saving: Task<Void, Never>?
  private var isUseUnsaved = false
  private var lastSave: Date
  public private(set) var problem: RemoteStoreError?
  private var sessions: [Int: Session] = [:]
  private var nextSession = 1
  private var window: Window?
  /// The secret of the QR code that was used last, so a second try can be told why it can't work.
  private var usedSecret: (secret: Data, until: Date)?
  private var topics: [String: TopicState] = [:]
  /// Answers kept for `once`, by device and key.
  private var onces: [UUID: [String: Once]] = [:]
  private var budgets: [UUID: CallBudget] = [:]
  private var sweeper: Task<Void, Never>?
  private var lastRefresh: Date
  private var isStopped = false

  private var limits: RemoteLimits { configuration.limits }

  /// - Parameters:
  ///   - key: The SHA-256 of the server's public key, which its TLS identity has.
  ///   - store: Where the paired devices are kept, or nil for nowhere.
  ///   - now: The clock, which tests set.
  public init(
    configuration: Configuration, key: Data, store: (any RemoteDeviceStore)?, handler: @escaping RemoteHandler,
    now: @escaping @Sendable () -> Date = { Date() }
  ) {
    self.configuration = configuration
    self.key = key
    self.store = store
    self.handler = handler
    self.now = now
    folders = FolderRule(configuration.folders)
    var loaded: [RemoteDevice] = []
    var problem: RemoteStoreError?
    var canSave = true
    if let store {
      do {
        loaded = try store.load()
      } catch let error as RemoteStoreError {
        problem = error
        // An unreadable list was put aside, so a new one can be written; a newer one has to stay as it is.
        canSave = error == .unreadable
      } catch {
        problem = .unreadable
        canSave = false
      }
    }
    devices = Dictionary(loaded.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    self.problem = problem
    self.canSave = canSave
    let time = now()
    lastSave = time
    lastRefresh = time
    let (stream, sink) = AsyncStream.makeStream(of: Notice.self, bufferingPolicy: .bufferingNewest(64))
    notices = stream
    self.sink = sink
    gate = RemoteGate(reach: configuration.reach, limits: configuration.limits, now: now)
    gate.update(keys: Set(loaded.map(\.key)), isPairing: false)
    if let problem { sink.yield(.problem(problem)) }
  }

  /// Starts the clock that ends what took too long and closes old pairing codes.
  public func start() {
    guard sweeper == nil, !isStopped else { return }
    sweeper = Task { [weak self] in
      while !Task.isCancelled {
        guard (try? await Task.sleep(for: .seconds(2))) != nil else { return }
        await self?.sweep()
      }
    }
  }

  /// Says goodbye to every device and waits until the list of devices is saved.
  public func stop() async {
    isStopped = true
    sweeper?.cancel()
    sweeper = nil
    for session in Array(sessions.values) { end(session, .shutdown) }
    if isUseUnsaved { save() }
    await saving?.value
    sink.finish()
  }

  public func update(_ configuration: Configuration) {
    self.configuration = configuration
    folders = FolderRule(configuration.folders)
    gate.update(reach: configuration.reach)
    // Who may no longer connect is let go at once.
    for session in Array(sessions.values) where !gate.allows(session.facts.address) { end(session, .shutdown) }
  }

  // MARK: Devices

  public var pairedDevices: [RemoteDevice] { devices.values.sorted { $0.paired < $1.paired } }
  public var connectedDevices: Set<UUID> { Set(sessions.values.compactMap(\.device)) }

  /// Removes a device: its connections end at once, and it can't connect again.
  public func remove(_ id: UUID) {
    guard devices.removeValue(forKey: id) != nil else { return }
    for session in Array(sessions.values) where session.device == id { end(session, .removed) }
    onces[id] = nil
    budgets[id] = nil
    devicesChanged()
  }

  public func setRights(_ rights: RemoteRight, for id: UUID) {
    guard var device = devices[id], device.rights != rights else { return }
    device.rights = rights
    devices[id] = device
    devicesChanged()
    for session in sessions.values where session.device == id {
      send(Wire.message("device", ["device": device.summary.json, "methods": methods(for: rights)]), to: session)
    }
  }

  public func rename(_ id: UUID, to name: String) {
    let name = Text.clean(name, limit: DeviceDescription.limit)
    guard var device = devices[id], !name.isEmpty, device.name != name else { return }
    device.name = name
    devices[id] = device
    devicesChanged()
  }

  /// Adds a device that proved who it is another way, such as a browser that signed in to Swirl Server's web page (Docs/REMOTE.md,
  /// "The web page"). Its key is random, so no TLS handshake can show one with its hash: it only connects through the host that
  /// made it, whose links say that key.
  public func addDevice(id: UUID, name: String, system: String, app: String, rights: RemoteRight) -> RemoteDevice {
    let time = now()
    let cleaned = Text.clean(name, limit: DeviceDescription.limit)
    let device = RemoteDevice(
      id: id, name: cleaned.isEmpty ? system : cleaned, system: Text.clean(system, limit: DeviceDescription.limit),
      app: Text.clean(app, limit: DeviceDescription.limit), key: .random(32), rights: rights, paired: time, lastUsed: time)
    devices[id] = device
    devicesChanged()
    return device
  }

  private func devicesChanged() {
    updateGate()
    save()
    sink.yield(.devices(pairedDevices))
  }

  /// Unknown keys may finish their handshake only while someone pairs, and shortly after, to be told that a code was used.
  private func updateGate() {
    gate.update(keys: Set(devices.values.map(\.key)), isPairing: window != nil || usedSecret != nil)
  }

  private func save() {
    isUseUnsaved = false
    lastSave = now()
    guard canSave, let store else { return }
    let snapshot = pairedDevices, previous = saving
    saving = Task.detached {
      await previous?.value
      try? store.save(snapshot)
    }
  }

  // MARK: Pairing

  /// Opens a new chance to pair, which replaces any earlier one.
  public func openPairing(rights: RemoteRight = .control) -> PairingInvitation {
    let invitation = PairingInvitation(
      server: key, addresses: addresses(), service: configuration.service, name: configuration.name, rights: rights, now: now())
    // Who was pairing with the earlier code has to start again.
    for session in Array(sessions.values) where session.isPairing { end(session, .expired) }
    window = Window(invitation: invitation)
    updateGate()
    sink.yield(.pairingOpened(invitation))
    return invitation
  }

  public func closePairing() {
    guard window != nil else { return }
    closeWindow()
  }

  private func closeWindow() {
    window = nil
    updateGate()
    for session in Array(sessions.values) where session.isPairing { end(session, .expired) }
    sink.yield(.pairingEnded)
  }

  private var openWindow: Window? {
    guard let window, window.invitation.expires > now() else { return nil }
    return window
  }

  // MARK: Connections

  /// Takes a link whose TLS handshake is done. The server greets it, pairs it or serves it until it ends.
  public func accept(_ link: any RemoteLink) {
    let facts = link.facts
    let strangers = sessions.values.filter { $0.device == nil }
    guard !isStopped, gate.allows(facts.address), sessions.count < limits.connections, strangers.count < limits.strangers,
      strangers.filter({ $0.facts.address?.host == facts.address?.host }).count < limits.strangersPerAddress
    else { return link.close() }
    let time = now()
    let session = Session(id: nextSession, link: link, now: time, deadline: time.addingTimeInterval(limits.greetingTime.timeInterval))
    nextSession += 1
    sessions[session.id] = session
    session.reader = read(session.id, link)
  }

  private func read(_ id: Int, _ link: any RemoteLink) -> Task<Void, Never> {
    let limit = limits.greeting
    return Task {
      var frames = FrameReader(limit: limit)
      do {
        while !Task.isCancelled {
          try frames.append(try await link.receive(maximum: 64 << 10))
          while let payload = try frames.next() {
            guard let limit = self.received(payload, on: id) else { return }
            frames.limit = limit
          }
        }
      } catch {
        self.readerEnded(id, error)
      }
    }
  }

  private func readerEnded(_ id: Int, _ error: any Error) {
    guard let session = sessions[id] else { return }
    if case .pairing(.code) = session.phase { return failed(session, .wrongCode) }
    let isBroken = error is FrameError || error is JSONValue.ParseError
    end(session, isBroken ? .invalid : nil, failure: isBroken)
  }

  /// Handles one message, and gives back how large the next one may be, or nil once the connection is over.
  private func received(_ payload: Data, on id: Int) -> Int? {
    guard let session = sessions[id] else { return nil }
    session.lastMessage = now()
    guard let message = try? Wire.parse(payload) else {
      end(session, .invalid, failure: true)
      return nil
    }
    switch session.phase {
    case .greeting: greet(session, message)
    case .pairing(let step): pair(session, step, message)
    case .ready(let device): serve(session, device, message)
    }
    guard sessions[id] != nil else { return nil }
    return session.device == nil ? limits.greeting : limits.message
  }

  private func greet(_ session: Session, _ message: Wire.Message) {
    guard message.type == "hello" else { return end(session, .invalid, failure: true) }
    let offered = (message["versions"]?.arrayValue ?? []).prefix(16).compactMap(\.intValue)
    guard let version = RemoteProtocol.choose(offered) else { return end(session, .version) }
    session.version = version
    session.capabilities = Set(Wire.strings(message["capabilities"], limit: 32)).intersection(RemoteProtocol.capabilities)
    session.hello = DeviceDescription(message["device"])
    // A device that's known but asks to pair again, such as after it lost what it knew about the server, gets to pair.
    let wantsPairing = message["intent"]?.stringValue == "pair"
    if let device = devices.values.first(where: { $0.key == session.facts.peerKey }), !wantsPairing || !session.link.provesKey {
      welcome(session, device)
    } else if !session.link.provesKey {
      // Only TLS proves a key: a link that just says one, such as a web page's socket whose device was removed since, never pairs.
      end(session, .removed)
    } else if openWindow != nil || (wantsPairing && usedSecret != nil) {
      // Without an open window, the device still gets to show its proof, so it can be told that its code was already used.
      session.phase = .pairing(.waiting)
      session.deadline = now().addingTimeInterval(limits.pairingStepTime.timeInterval)
      send(greeting(session, ["pairing": ["secret", "code"]]), to: session)
    } else {
      end(session, wantsPairing ? .expired : .unknown, failure: true)
    }
  }

  private func greeting(_ session: Session, _ extra: [String: JSONValue]) -> JSONValue {
    var members: [String: JSONValue] = [
      "version": .integer(Int64(session.version)), "capabilities": .array(session.capabilities.sorted().map { .string($0) }),
      "server": info.json, "limits": ["message": .integer(Int64(limits.message)), "calls": .integer(Int64(limits.callsInFlight))],
    ]
    members.merge(extra) { _, new in new }
    return Wire.message("welcome", members)
  }

  private func welcome(_ session: Session, _ device: RemoteDevice) {
    guard sessions.values.filter({ $0.device == device.id }).count < limits.connectionsPerDevice else { return end(session, .limits) }
    session.phase = .ready(device.id)
    gate.succeeded(session.facts.address)
    touch(device.id)
    send(greeting(session, ready(device)), to: session)
    sink.yield(.connected(connectedDevices))
  }

  private func ready(_ device: RemoteDevice) -> [String: JSONValue] {
    ["device": device.summary.json, "methods": methods(for: device.rights), "topics": .array(RemoteTopics.all.sorted().map { .string($0) })]
  }

  private func touch(_ id: UUID) {
    guard var device = devices[id] else { return }
    device.lastUsed = now()
    devices[id] = device
    isUseUnsaved = true
  }

  private func pair(_ session: Session, _ step: Session.Step, _ message: Wire.Message) {
    let facts = session.facts
    switch (message.type, step) {
    case ("pair", .waiting):
      guard var window = openWindow else {
        return end(session, wasUsed(message, facts) ? .used : .expired)
      }
      switch message["method"]?.stringValue {
      case "secret":
        guard let proof = message["proof"]?.bytesValue, proof.count == 32 else { return end(session, .invalid, failure: true) }
        let expected = PairingLink.proof(secret: window.invitation.link.secret, client: facts.peerKey, server: facts.ownKey, binding: facts.binding)
        guard proof.matches(expected) else {
          if wasUsed(message, facts) { return end(session, .used) }
          return failed(session, .pairing)
        }
        paired(session, window.invitation)
      case "code":
        // Each share is one guess, whether or not its answer is confirmed, so it counts now.
        guard window.codeTries < limits.codeAttempts else {
          closeWindow()
          return
        }
        window.codeTries += 1
        self.window = window
        guard let share = message["share"]?.bytesValue, share.count == 32,
          let responder = CodePairing.Responder(
            code: window.invitation.code, client: facts.peerKey, server: facts.ownKey, session: facts.binding, clientShare: share)
        else { return failed(session, .wrongCode) }
        session.phase = .pairing(.code(responder.expected))
        session.deadline = now().addingTimeInterval(limits.pairingStepTime.timeInterval)
        send(Wire.message("pairStep", ["share": JSONValue(bytes: responder.share), "confirm": JSONValue(bytes: responder.confirmation)]), to: session)
      default:
        end(session, .invalid, failure: true)
      }
    case ("pairConfirm", .code(let expected)):
      guard let confirm = message["confirm"]?.bytesValue, confirm.matches(expected) else { return failed(session, .wrongCode) }
      guard let window = openWindow else { return end(session, .expired) }
      paired(session, window.invitation)
    case ("ping", _):
      send(Wire.message("pong", ["n": message["n"] ?? .null]), to: session)
    case ("bye", .code):
      // Leaving after the server's answer is what a wrong code looks like from here.
      failed(session, .wrongCode)
    case ("bye", _):
      end(session, nil)
    default:
      end(session, .invalid, failure: true)
    }
  }

  private func wasUsed(_ message: Wire.Message, _ facts: LinkFacts) -> Bool {
    guard let usedSecret, usedSecret.until > now(), let proof = message["proof"]?.bytesValue else { return false }
    return proof.matches(PairingLink.proof(secret: usedSecret.secret, client: facts.peerKey, server: facts.ownKey, binding: facts.binding))
  }

  /// A wrong secret or code: the address waits longer, and after a few the code no longer works.
  private func failed(_ session: Session, _ reason: ByeReason) {
    end(session, reason, failure: true)
    guard var window else { return }
    window.failures += 1
    self.window = window
    if window.failures >= limits.codeAttempts || window.codeTries >= limits.codeAttempts { closeWindow() }
  }

  private func paired(_ session: Session, _ invitation: PairingInvitation) {
    let time = now(), facts = session.facts
    let name = session.hello.name.isEmpty ? String(facts.peerKey.hex.prefix(8)) : session.hello.name
    // A device that pairs again keeps its place, with what it says about itself now and the rights of the new code.
    let earlier = devices.values.first { $0.key == facts.peerKey }
    let device = RemoteDevice(
      id: earlier?.id ?? UUID(), name: name, system: session.hello.system, app: session.hello.app, key: facts.peerKey, rights: invitation.rights,
      paired: earlier?.paired ?? time, lastUsed: time)
    devices[device.id] = device
    usedSecret = (invitation.link.secret, time.addingTimeInterval(PairingInvitation.lifetime))
    window = nil
    session.phase = .ready(device.id)
    gate.succeeded(facts.address)
    devicesChanged()
    sink.yield(.paired(device))
    sink.yield(.pairingEnded)
    send(Wire.message("paired", ready(device).merging(["server": info.json]) { _, new in new }), to: session)
    for other in sessions.values where other.device == device.id && other !== session {
      send(Wire.message("device", ["device": device.summary.json, "methods": methods(for: device.rights)]), to: other)
    }
    sink.yield(.connected(connectedDevices))
    // Others who were pairing at the same time have nothing left to pair with.
    for other in Array(sessions.values) where other.isPairing { end(other, .expired) }
  }

  // MARK: Serving

  private func serve(_ session: Session, _ id: UUID, _ message: Wire.Message) {
    guard let device = devices[id] else { return end(session, .removed) }
    switch message.type {
    case "call": call(session, device, message)
    case "watch":
      for topic in Wire.strings(message["topics"], limit: 32) { watch(topic, session) }
    case "unwatch":
      for topic in Wire.strings(message["topics"], limit: 32) {
        session.subscriptions[topic] = nil
        session.events.remove(topic)
      }
    case "resync":
      for topic in Wire.strings(message["topics"], limit: 32) where session.subscriptions[topic] != nil {
        session.subscriptions[topic] = Session.Subscription(seq: 0, value: .null)
        deliver(topic, to: session)
      }
    case "ping": send(Wire.message("pong", ["n": message["n"] ?? .null]), to: session)
    case "bye": end(session, nil)
    // What a later version sends and this one doesn't know is left alone.
    default: break
    }
  }

  private func call(_ session: Session, _ device: RemoteDevice, _ message: Wire.Message) {
    // Every call has a number above the one before, so nothing can be sent twice on one connection.
    guard let id = message["id"]?.intValue, id > session.lastCall else { return end(session, .invalid, failure: true) }
    session.lastCall = id
    let method = message["method"]?.stringValue ?? ""
    let arguments = message["arguments"] ?? .object([:])
    guard arguments.objectValue != nil else { return answer(id, .failure(RemoteFailure(RemoteError.invalidArgument("arguments"))), to: session) }
    guard session.inFlight < limits.callsInFlight else { return answer(id, .failure(RemoteFailure(RemoteError.busy)), to: session) }
    let time = now()
    var budget = budgets[device.id] ?? CallBudget(limits, now: time)
    let isAllowed = budget.take(now: time)
    budgets[device.id] = budget
    guard isAllowed else { return answer(id, .failure(RemoteFailure(RemoteError.busy)), to: session) }
    guard let rule = RemoteMethods.all[method], isOffered(method) else {
      return answer(id, .failure(RemoteFailure(RemoteError.unknownMethod(String(method.prefix(64))))), to: session)
    }
    guard device.rights >= rule.needs(arguments) else { return answer(id, .failure(RemoteFailure(RemoteError.forbidden)), to: session) }
    guard let checked = folders.check(arguments, rule.paths) else { return answer(id, .failure(RemoteFailure(RemoteError.forbiddenFolder)), to: session) }
    // What no right allows from afar, such as a backup that wouldn't be encrypted (FromAfar.swift).
    if let refusal = RemoteMethods.refusal(method, checked) { return answer(id, .failure(RemoteFailure(refusal)), to: session) }
    touch(device.id)
    if method.hasPrefix(RemoteMethods.ownPrefix), !RemoteMethods.hosted.contains(method) { return own(method, checked, device, id, session) }

    // Pieces of a stream are large and asked for again anyway, and what only looks can be looked at again, so their answers
    // aren't kept: only calls that change something must not be done twice.
    let once =
      RemoteStreams.methods.contains(method) || rule.right == .look
      ? nil : message["once"]?.stringValue.flatMap { $0.isEmpty || $0.utf8.count > 64 ? nil : $0 }
    if let once, let earlier = onces[device.id]?[once] {
      // The same call again, after a connection was lost: it gets the first one's answer and isn't done twice.
      guard earlier.method == method else { return answer(id, .failure(RemoteFailure(RemoteError.invalidArgument("once"))), to: session) }
      return later(earlier.task, id, session)
    }
    // A device that doesn't manage can't have the server visit its own network: what names addresses says so (Rights.swift). It may
    // name itself as a transfer's peer all the same, at the address its connection comes from (OwnPeer.swift).
    let isItself = RemoteMethods.namesItself(method, checked, from: session.facts.address, own: gate.interfaces)
    // A call that brings back what a file names keeps to the allowed folders, which only the server says (FromAfar.swift).
    let given = RemoteMethods.fromAfar(method, isItself ? checked : rule.limited(checked, for: device.rights), folders: folders)
    let request = RemoteCall(method: method, arguments: given, device: device), handler = handler
    let task = Task<Answer, Never>.detached { await Self.perform(handler, request) }
    if let once {
      onces[device.id, default: [:]][once] = Once(method: method, task: task, started: time)
      if (onces[device.id]?.count ?? 0) > limits.onceKeys { dropOldestOnces(of: device.id) }
    }
    later(task, id, session)
  }

  private static func perform(_ handler: RemoteHandler, _ call: RemoteCall) async -> Answer {
    do {
      return .ok(try await handler(call))
    } catch {
      return .failure(RemoteFailure(error))
    }
  }

  private func later(_ task: Task<Answer, Never>, _ call: Int, _ session: Session) {
    session.inFlight += 1
    let id = session.id
    Task {
      let answer = await task.value
      guard let session = self.sessions[id] else { return }
      session.inFlight -= 1
      self.answer(call, answer, to: session)
    }
  }

  /// Each device keeps at most `onceKeys` answers, so one that sends very many can't push out another's.
  private func dropOldestOnces(of device: UUID) {
    guard let kept = onces[device] else { return }
    for (name, _) in kept.sorted(by: { $0.value.started < $1.value.started }).prefix(kept.count / 4) { onces[device]?[name] = nil }
  }

  private func answer(_ call: Int, _ answer: Answer, to session: Session) {
    var members: [String: JSONValue] = ["id": .integer(Int64(call))]
    switch answer {
    case .ok(let value): members["ok"] = Redaction.scrub(value)
    case .failure(let failure): members["error"] = Redaction.scrub(failure.json)
    }
    let message = Wire.message("answer", members).serialized
    if message.count > limits.outgoing {
      send(Wire.message("answer", ["id": .integer(Int64(call)), "error": RemoteFailure(RemoteError.tooLarge).json]), to: session)
    } else {
      send(serialized: message, to: session)
    }
  }

  /// The methods about the paired devices, which RemoteKit answers itself.
  private func own(_ method: String, _ arguments: JSONValue, _ device: RemoteDevice, _ call: Int, _ session: Session) {
    func target() -> UUID? { arguments["id"]?.stringValue.flatMap(UUID.init(uuidString:)) }
    switch method {
    case "remote.devices":
      let connected = connectedDevices
      let list = pairedDevices.map { other -> JSONValue in
        [
          "id": .string(other.id.uuidString), "name": .string(other.name), "system": .string(other.system), "app": .string(other.app),
          "rights": .string(other.rights.rawValue), "paired": JSONValue(other.paired.timeIntervalSince1970),
          // Never the key: a device names others by their id, and what proves who they are stays on the server.
          "lastUsed": JSONValue(other.lastUsed.timeIntervalSince1970), "isConnected": .bool(connected.contains(other.id)), "isThis": .bool(other.id == device.id),
        ]
      }
      answer(call, .ok(.array(list)), to: session)
    case "remote.removeDevice":
      guard let id = target(), devices[id] != nil else { return answer(call, .failure(RemoteFailure(RemoteError.invalidArgument("id"))), to: session) }
      answer(call, .ok(.null), to: session)
      remove(id)
    case "remote.setRights":
      guard let id = target(), devices[id] != nil, let rights = arguments["rights"]?.stringValue.flatMap(RemoteRight.init(rawValue:)) else {
        return answer(call, .failure(RemoteFailure(RemoteError.invalidArgument("rights"))), to: session)
      }
      answer(call, .ok(.null), to: session)
      setRights(rights, for: id)
    case "remote.leave":
      answer(call, .ok(.null), to: session)
      remove(device.id)
    default:
      answer(call, .failure(RemoteFailure(RemoteError.unknownMethod(method))), to: session)
    }
  }

  private func isOffered(_ method: String) -> Bool {
    // Only a host that names them has them.
    if RemoteMethods.hosted.contains(method) { return configuration.methods?.contains(method) ?? false }
    return method.hasPrefix(RemoteMethods.ownPrefix) || configuration.methods?.contains(method) ?? true
  }

  private func methods(for rights: RemoteRight) -> JSONValue {
    .array(RemoteMethods.all.filter { name, rule in rule.right <= rights && isOffered(name) }.keys.sorted().map { .string($0) })
  }

  // MARK: States and events

  private func watch(_ topic: String, _ session: Session) {
    if RemoteTopics.events.contains(topic) {
      session.events.insert(topic)
    } else if RemoteTopics.states[topic] != nil, session.subscriptions[topic] == nil {
      session.subscriptions[topic] = Session.Subscription(seq: 0, value: .null)
      deliver(topic, to: session)
    }
  }

  /// The newest value of a state, such as the bridge's `update` event. Devices that watch it get what changed.
  public func publish(_ topic: String, _ value: JSONValue) {
    guard let shape = RemoteTopics.states[topic] else { return }
    let flat = shape.flatten(Redaction.scrub(value).withoutNulls)
    let previous = topics[topic]
    guard previous?.value != flat else { return }
    let state = TopicState(seq: (previous?.seq ?? 0) + 1, value: flat)
    topics[topic] = state
    // Most devices are up to date, so the patch is made once for all of them.
    let patch = previous.flatMap { MergePatch.diff(from: $0.value, to: flat) }
    for session in sessions.values where session.device != nil {
      guard let subscription = session.subscriptions[topic] else { continue }
      deliver(topic, to: session, patch: previous != nil && subscription.seq == previous?.seq ? patch : nil)
    }
  }

  /// Something that happened once, such as the bridge's `completed` event.
  public func announce(_ topic: String, _ value: JSONValue) {
    guard RemoteTopics.events.contains(topic) else { return }
    let message = Wire.message("event", ["topic": .string(topic), "value": Redaction.scrub(value)])
    for session in sessions.values where session.device != nil && session.events.contains(topic) { send(message, to: session) }
  }

  private func deliver(_ topic: String, to session: Session, patch: JSONValue? = nil) {
    guard let state = topics[topic], let subscription = session.subscriptions[topic], subscription.seq != state.seq else { return }
    // A device that doesn't take what it gets is sent the sum of the changes later.
    guard session.link.pendingBytes <= limits.congested else {
      session.isBehind = true
      return
    }
    if subscription.seq == 0 {
      send(Wire.message("state", ["topic": .string(topic), "seq": .integer(Int64(state.seq)), "value": state.value]), to: session)
    } else if let change = patch ?? MergePatch.diff(from: subscription.value, to: state.value) {
      send(
        Wire.message(
          "change", ["topic": .string(topic), "seq": .integer(Int64(state.seq)), "base": .integer(Int64(subscription.seq)), "patch": change]),
        to: session)
    } else {
      return
    }
    session.subscriptions[topic] = Session.Subscription(seq: state.seq, value: state.value)
  }

  private func send(_ message: JSONValue, to session: Session) { send(serialized: message.serialized, to: session) }

  private func send(serialized data: Data, to session: Session) {
    guard data.count <= limits.outgoing, sessions[session.id] != nil else { return }
    session.link.send(Frame.encode(data))
    if session.link.pendingBytes > limits.pending { end(session, .limits) }
  }

  /// Ends a connection, with a goodbye that says why. One that failed makes the next try from its address wait longer.
  private func end(_ session: Session, _ reason: ByeReason?, failure: Bool = false) {
    guard sessions.removeValue(forKey: session.id) != nil else { return }
    if let reason { session.link.finish(with: Frame.encode(Wire.bye(reason))) } else { session.link.close() }
    // Its reader ends by itself once the link is closed, after the goodbye went out.
    if failure { gate.failed(session.facts.address) }
    if session.device != nil { sink.yield(.connected(connectedDevices)) }
  }

  // MARK: Time

  /// Ends what took too long, closes an old pairing code and catches up devices that fell behind.
  func sweep() {
    let time = now()
    if let window, window.invitation.expires <= time { closeWindow() }
    if let usedSecret, usedSecret.until <= time {
      self.usedSecret = nil
      updateGate()
    }
    for session in Array(sessions.values) {
      switch session.phase {
      case .greeting, .pairing:
        if session.isPairing && window == nil && usedSecret == nil {
          end(session, .expired)
        } else if time > session.deadline {
          end(session, .timeout, failure: true)
        }
      case .ready:
        if time.timeIntervalSince(session.lastMessage) > limits.idleTime.timeInterval {
          end(session, .timeout)
        } else if session.isBehind, session.link.pendingBytes <= limits.congested {
          session.isBehind = false
          for topic in session.subscriptions.keys { deliver(topic, to: session) }
        }
      }
    }
    let lifetime = limits.onceTime.timeInterval
    onces = onces.compactMapValues { kept -> [String: Once]? in
      let fresh = kept.filter { time.timeIntervalSince($0.value.started) < lifetime }
      return fresh.isEmpty ? nil : fresh
    }
    if time.timeIntervalSince(lastRefresh) > 30 {
      lastRefresh = time
      gate.refreshInterfaces()
    }
    // When devices were last used only needs to be right to the minute.
    if isUseUnsaved, time.timeIntervalSince(lastSave) > 60 { save() }
  }

  /// Where devices can reach the server now, as its QR code names it.
  public var listeningAddresses: [RemoteAddress] { addresses() }

  private var info: RemoteServerInfo {
    RemoteServerInfo(id: key.hex, name: configuration.name, version: configuration.version, addresses: addresses())
  }

  private func addresses() -> [RemoteAddress] {
    var seen = Set<RemoteAddress>()
    let reach = configuration.reach, interfaces = gate.interfaces
    let own =
      configuration.listening.map { LocalNetwork.addresses(listening: $0, reach: reach, interfaces: interfaces) }
      ?? LocalNetwork.addresses(port: configuration.port, reach: reach, interfaces: interfaces)
    let all = configuration.extraAddresses + own
    return Array(all.filter { seen.insert($0).inserted }.prefix(PairingLink.maximumAddresses))
  }
}
