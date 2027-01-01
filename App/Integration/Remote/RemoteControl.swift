import AppKit
import NetworkRoute
import Observation
import RemoteKit
import SystemConfiguration
import TorrentEngine

/// Remote control on the Mac (Docs/REMOTE.md). The app and its background part answer paired devices with the engine they
/// run, so whichever of them holds the library is the server, with the same key, devices and choices. It's off until the person
/// turns it on, and then reaches only the home network: TLS 1.3 with the Mac's key in the keychain, announced with Bonjour.
/// Calls go to the Android bridge's dispatcher, which the Mac compiles too, so a device gets exactly what Android's app and Swirl
/// Server answer. Pairing only opens in the app, where its code can be shown.
///
/// It listens the way the route says for remote control: it waits while that way isn't there, and starts again the new way
/// whenever it changes. The connections of the way before end at once (`RemoteListener`).
@MainActor
@Observable
final class RemoteControl: HostedService {
  /// The one of this process: the app's or the background part's.
  static let shared = RemoteControl()

  enum Status: Equatable {
    case off
    case starting
    case listening
    case failed(String)
    /// On, but remote control's way doesn't let it listen now, such as while the VPN isn't there. It starts by itself once it may.
    case waiting(String)
  }

  /// The person's choices. Both processes read them, since only one of them runs at a time.
  private(set) var isOn: Bool
  private(set) var reach: RemoteReach
  private(set) var port: Int

  private(set) var status = Status.off
  /// Where devices reach this Mac now.
  private(set) var addresses: [RemoteAddress] = []
  private(set) var devices: [RemoteDevice] = []
  private(set) var connected: Set<UUID> = []
  /// The open chance to pair, while the app shows it.
  private(set) var invitation: PairingInvitation?
  /// The device that paired last, which the pairing sheet greets.
  private(set) var newlyPaired: RemoteDevice?
  /// Why the list of paired devices couldn't be read.
  private(set) var listProblem: RemoteStoreError?

  @ObservationIgnored private weak var host: SwirlHost?
  @ObservationIgnored private var running: Running?
  /// Changes are made one after the other, each to what the choices ask for then.
  @ObservationIgnored private var transition: Task<Void, Never>?
  @ObservationIgnored private var lastUpdate: SessionUpdate?
  /// Goes up whenever the folders are watched again, so that only the newest watch carries on after turning off and on.
  @ObservationIgnored private var folderWatch = 0
  /// Follows remote control's way in the route while a host runs.
  @ObservationIgnored private var following: Task<Void, Never>?
  private let defaults = UserDefaults.standard

  private struct Running {
    let server: RemoteServer
    let listener: RemoteListener
    let engine: RemoteEngine
    let notices: Task<Void, Never>
    let port: Int
  }

  private enum Key {
    static let on = "remoteControl"
    static let reach = "remoteControlReach"
    static let port = "remoteControlPort"
  }

  private init() {
    isOn = defaults.bool(forKey: Key.on)
    reach = defaults.string(forKey: Key.reach).flatMap(RemoteReach.init(rawValue:)) ?? .homeNetwork
    let saved = defaults.integer(forKey: Key.port)
    port = (1_024...65_535).contains(saved) ? saved : Int(RemoteProtocol.defaultPort)
  }

  // MARK: HostedService

  func start(in host: SwirlHost) {
    self.host = host
    followRoute()
    apply()
  }

  func stop() async {
    host = nil
    following?.cancel()
    following = nil
    apply()
    await transition?.value
  }

  func observe(_ event: HostEvent) {
    if case .update(let update) = event { lastUpdate = update }
    // Events only go to devices that are connected, so without one there's nothing to make.
    guard running != nil, !connected.isEmpty else { return }
    Engine.current?.tell(event)
  }

  // MARK: What the person does

  func setOn(_ on: Bool) {
    guard on != isOn else { return }
    isOn = on
    defaults.set(on, forKey: Key.on)
    apply()
  }

  func setReach(_ reach: RemoteReach) {
    guard reach != self.reach else { return }
    self.reach = reach
    defaults.set(reach.rawValue, forKey: Key.reach)
    // Who may no longer connect is let go at once.
    reconfigure()
  }

  func setPort(_ port: Int) {
    let port = min(max(port, 1_024), 65_535)
    guard port != self.port else { return }
    self.port = port
    defaults.set(port, forKey: Key.port)
    apply()
  }

  /// Opens a chance to pair, with a new QR code and typed code. Only the app does: the background part has nobody to show them to.
  func openPairing(rights: RemoteRight) {
    guard let running, host?.role == .app else { return }
    newlyPaired = nil
    Task { invitation = await running.server.openPairing(rights: rights) }
  }

  func closePairing() {
    invitation = nil
    newlyPaired = nil
    guard let running else { return }
    Task { await running.server.closePairing() }
  }

  func setRights(_ rights: RemoteRight, for id: UUID) {
    guard let running else { return }
    Task { await running.server.setRights(rights, for: id) }
  }

  /// Removes a device: its connections end at once, and its key no longer gets through.
  func remove(_ id: UUID) {
    guard let running else { return }
    Task { await running.server.remove(id) }
  }

  /// When devices were last used is only told when the list changes otherwise, so the page asks again while it's open.
  func refresh() async {
    guard let running else { return }
    devices = await running.server.pairedDevices
    addresses = Self.reachable(await running.server.listeningAddresses, through: running.listener)
  }

  // MARK: Running

  /// Starts or stops the server to match the choices, after whatever change came before.
  private func apply() {
    let previous = transition
    transition = Task { [weak self] in
      await previous?.value
      await self?.converge()
    }
  }

  private func converge() async {
    let wanted = isOn && host != nil
    // Remote control goes another way now: what listened the way before stopped already, and starts again the new way.
    if let running, !wanted || running.port != port || !running.listener.isCurrent { await close(running) }
    if wanted, running == nil { await open() }
    if !wanted, running == nil, case .waiting = status { status = .off }
  }

  /// Every change of remote control's way, for as long as a host runs.
  private func followRoute() {
    guard following == nil else { return }
    let changes = NetworkRouter.shared.changes()
    following = Task { [weak self] in
      for await change in changes where change.kinds.contains(.remoteControl) { self?.apply() }
    }
  }

  private func open() async {
    guard let host else { return }
    // Nothing is made while remote control's way doesn't let it listen. It's asked again when the way changes.
    if let why = Self.held(NetworkRouter.shared.decide(for: .remoteControl)) {
      status = .waiting(why)
      return
    }
    status = .starting
    let port = port
    do {
      let identity = try await Task.detached(priority: .userInitiated) { try RemoteIdentity.load() }.value
      // The person may have changed their mind while the keychain answered.
      guard isOn, self.host === host, port == self.port else {
        status = .off
        return
      }
      // Converting for devices while they play goes through the media service, as for this Mac's own player (MacConverter.swift).
      let engine = RemoteEngine(dispatcher: { method, arguments in await Engine.answer(method, arguments) }, converter: MacConverter(media: host.media))
      // Before the engine gets the stores: its watches send every state once as they start, and devices need those first values.
      HostedEvents.listen { name, json in engine.event(name, json) }
      Engine.host(Self.stores(of: host))
      let server = RemoteServer(
        configuration: configuration(host, port: port), key: identity.key, store: RemoteDeviceFile(url: Self.devicesFile), handler: engine.handler)
      engine.attach(server)
      await server.start()
      let listener: RemoteListener
      do {
        listener = try await listen(server, identity, port: port)
      } catch {
        engine.detach()
        HostedEvents.listen(nil)
        await server.stop()
        Engine.release()
        throw error
      }
      let notices = Task { [weak self] in
        for await notice in server.notices { self?.handle(notice) }
      }
      running = Running(server: server, listener: listener, engine: engine, notices: notices, port: port)
      devices = await server.pairedDevices
      listProblem = await server.problem
      addresses = Self.reachable(await server.listeningAddresses, through: listener)
      status = .listening
      observeFolders()
    } catch let error as RouteError {
      // The way changed while it started: it waits, and listens once the way lets it.
      status = .waiting(Self.held(error))
    } catch {
      status = .failed(Self.words(for: error, port: port))
    }
  }

  private func close(_ running: Running) async {
    self.running = nil
    running.listener.stop()
    // Nobody can read them any more, and the engine still lets go of what they converted.
    await running.engine.endConversions()
    HostedEvents.listen(nil)
    running.engine.detach()
    // Every device is told goodbye, and the list of devices is saved.
    await running.server.stop()
    running.notices.cancel()
    Engine.release()
    status = .off
    addresses = []
    connected = []
    invitation = nil
    newlyPaired = nil
  }

  /// Listens on the port. Right after a hand-over, the other process may still be letting go of it for a moment. When remote
  /// control's way doesn't let it listen, trying again wouldn't help.
  private func listen(_ server: RemoteServer, _ identity: RemoteIdentity, port: Int) async throws -> RemoteListener {
    var last: any Error = RemoteError.closed
    for wait in [0, 1, 2, 4] {
      if wait > 0 { try await Task.sleep(for: .seconds(wait)) }
      let listener = RemoteListener(server: server, identity: identity, port: UInt16(port), service: Self.computerName)
      do {
        try await listener.start()
        return listener
      } catch let error as RouteError {
        listener.stop()
        throw error
      } catch {
        listener.stop()
        last = error
      }
    }
    throw last
  }

  private func handle(_ notice: RemoteServer.Notice) {
    switch notice {
    case .devices(let list):
      devices = list
      if let running { Task { await running.engine.devicesChanged(list) } }
    case .connected(let ids):
      let wasIdle = connected.isEmpty
      connected = ids
      running?.engine.setActive(!ids.isEmpty)
      // The first device gets the transfers at once, rather than with the next change.
      if wasIdle, !ids.isEmpty, let lastUpdate { Engine.current?.tell(.update(lastUpdate)) }
    case .pairingOpened(let invitation): self.invitation = invitation
    case .paired(let device):
      newlyPaired = device
      invitation = nil
    case .pairingEnded: invitation = nil
    case .problem(let problem): listProblem = problem
    }
  }

  /// The allowed folders follow the settings: a new download folder may be named from then on.
  private func observeFolders() {
    guard let host, running != nil else { return }
    folderWatch += 1
    let current = folderWatch
    withObservationTracking {
      _ = Self.folders(host.settings)
    } onChange: { [weak self] in
      Task { @MainActor [weak self] in
        guard let self, self.folderWatch == current else { return }
        self.reconfigure()
        self.observeFolders()
      }
    }
  }

  private func reconfigure() {
    guard let running, let host else { return }
    let changed = configuration(host, port: running.port)
    Task {
      await running.server.update(changed)
      addresses = Self.reachable(await running.server.listeningAddresses, through: running.listener)
    }
  }

  private func configuration(_ host: SwirlHost, port: Int) -> RemoteServer.Configuration {
    RemoteServer.Configuration(
      name: Self.computerName, version: Self.version, port: UInt16(port), service: Self.computerName, reach: reach, folders: Self.folders(host.settings))
  }

  // MARK: Facts

  static var devicesFile: URL { AppFolder.library.appending(path: "Remote Devices.json") }

  /// The Mac's name, as devices and the home network see it. Bonjour takes at most 63 bytes of it.
  static var computerName: String {
    let name = (SCDynamicStoreCopyComputerName(nil, nil) as String?)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    var cut = ""
    for character in name {
      guard cut.utf8.count + String(character).utf8.count <= 63 else { break }
      cut.append(character)
    }
    return cut.isEmpty ? "Mac" : cut
  }

  static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "" }

  /// The folders that Swirl uses on this Mac, which devices may name: for downloads and unfinished files, the categories' (with
  /// where they unpack), the watched folders and where they move what they added, and the backups'. Nothing else on the Mac can be named from afar.
  static func folders(_ settings: AppSettings) -> [String] {
    var paths = [settings.downloadFolderPath, settings.backupFolderPath]
    if let unfinished = settings.disk.unfinishedFolder { paths.append(unfinished) }
    for category in settings.categories.categories {
      paths += [category.place?.folder, category.unfinishedFolder].compactMap { $0 }
      if case .folder(let unpacked)? = category.afterwards.unpack { paths.append(unpacked) }
    }
    for folder in settings.watchedFolders.folders { paths += [folder.path, folder.moveTo?.path].compactMap { $0 } }
    var seen = Set<String>()
    return paths.filter { $0.hasPrefix("/") && seen.insert($0).inserted }
  }

  private static func stores(of host: SwirlHost) -> Engine.Stores {
    Engine.Stores(
      settings: host.settings, store: host.store, feeds: host.feeds, media: host.media, web: host.web, cloud: host.cloud, uploads: host.uploads,
      sync: host.sync, route: host.route, backups: host.backups, watched: host.watched)
  }

  private static func words(for error: any Error, port: Int) -> String {
    if error is RemoteIdentityError { return String(localized: "Swirl couldn’t keep its key for remote control in the keychain.") }
    if let remote = error as? RemoteError, case .unreachable = remote {
      return String(localized: "Swirl can’t listen on port \(port). Another program may be using it: choose another port.")
    }
    return error.localizedDescription
  }

  /// Why remote control's way doesn't let this Mac listen, or nil when it does: on every network while it's direct, and only on
  /// its interface while it's bound.
  private static func held(_ decision: RouteDecision) -> String? {
    switch decision {
    case .direct, .interface: nil
    case .proxy: held(RouteError.off(.notThroughProxy))
    case .off(let why): held(RouteError.off(why))
    case .waiting(let why): held(RouteError.notReady(why))
    }
  }

  private static func held(_ error: RouteError) -> String {
    if case .off(.notThroughProxy) = error {
      return String(localized: "Remote control goes through the proxy, which can’t carry connections to this Mac. Choose another way for it in the privacy settings.")
    }
    return error.localizedDescription
  }

  /// The addresses where devices reach this Mac: while it listens on one interface only, those of that interface.
  private static func reachable(_ addresses: [RemoteAddress], through listener: RemoteListener) -> [RemoteAddress] {
    guard let binding = listener.binding else { return addresses }
    let own = Set(binding.interface.addresses)
    return addresses.filter { address in NumericAddress(address.host).map { own.contains($0) } ?? false }
  }
}
