import CloudStorage
import Foundation
import NetworkRoute
import Observation
import OSLog
#if canImport(UserNotifications)
import UserNotifications
#endif

/// The route as every app keeps it: what the person chose goes to `NetworkRouter.shared` as soon as the app starts and
/// whenever it changes, with the proxy's password from an encrypted store of its own. It shows what the route does now, runs
/// the Test when asked, and tells the person when a way that was in use went away, such as the VPN (the emergency stop).
@Observable
@MainActor
final class RouteStore {
  /// What the privacy settings show, made again whenever the route changes.
  private(set) var overview = RouteOverview()
  /// Whether a password is saved for the proxy. It's never shown again.
  private(set) var hasPassword = false
  /// Set while the saved password can't be opened, such as on another device.
  private(set) var passwordProblem: CloudError?
  /// The last Test, and which kind of traffic it went the way of.
  private(set) var report: RouteProbe.Report?
  private(set) var testedKind: TrafficKind?
  private(set) var isTesting = false
  /// Set while everything waits because a way that was in use went away: why, in words. It goes on by itself once it's back.
  private(set) var emergency: String?

  @ObservationIgnored let router: NetworkRouter
  @ObservationIgnored private let settings: AppSettings
  @ObservationIgnored private let vault: SecretFile<[String: String]>
  /// By the proxy's ID, so that another proxy never gets the password of the one before.
  @ObservationIgnored private var passwords: [String: String] = [:]
  @ObservationIgnored private var isOpen = false
  /// The kinds whose way went away in an emergency, until all of them may go again.
  @ObservationIgnored private var stopped: Set<TrafficKind> = []
  @ObservationIgnored private var following: Task<Void, Never>?
  @ObservationIgnored private var testing: Task<Void, Never>?
  private static let logger = Logger(subsystem: "Swirl", category: "Route")
  private static let notice = "swirl.route.stopped"

  init(settings: AppSettings, vaultURL: URL, router: NetworkRouter = .shared) {
    self.settings = settings
    self.router = router
    vault = SecretFile(url: vaultURL)
    settings.onRouteChange = { [weak self] in self?.apply() }
    // Before anything connects. A proxy that needs its password waits until the store is open.
    apply()
  }

  /// Opens the password store and follows the route from now on.
  func start() {
    guard following == nil else { return }
    let changes = router.changes()
    following = Task { [weak self] in
      for await change in changes { self?.changed(change) }
    }
    Task { await open() }
  }

  private func open() async {
    let result = await Task.detached { [vault] in Swift.Result { try vault.load() ?? [:] } }.value
    switch result {
    case .success(let saved): passwords = saved
    case .failure(let error):
      passwordProblem = error as? CloudError ?? .vaultDamaged
      Self.logger.error("Couldn't open the proxy's password: \(error.kindForLog, privacy: .public) \(String(describing: error), privacy: .private)")
    }
    isOpen = true
    apply()
  }

  /// What the person chose, with the proxy's password, to the router. It applies to what's open at once.
  func apply() {
    router.configure(settings.route.withPassword(password))
    refresh()
  }

  /// The proxy's password: nil while the store isn't open yet, so that what needs it waits; once it's open, an empty one if none
  /// was saved, and then the proxy itself says that it wants one.
  private var password: String? {
    guard let proxy = settings.route.proxy else { return nil }
    if let saved = passwords[proxy.id.uuidString] { return saved }
    return isOpen ? "" : nil
  }

  /// Made again from the router: after every change of the route, and while a page shows the interfaces.
  func refresh() {
    let new = RouteOverview(router: router)
    if new != overview { overview = new }
    let saved = settings.route.proxy.map { passwords[$0.id.uuidString]?.isEmpty == false } ?? false
    if saved != hasPassword { hasPassword = saved }
    if emergency != nil, !stopped.contains(where: { Self.waits($0, in: new) }) { ended() }
  }

  /// While a page is open: the interfaces, also those the route doesn't use yet. Apple's systems are read by the router itself;
  /// on Android, Kotlin reports them (`route.networks`).
  func followInterfaces() async {
    router.watchInterfaces()
    while !Task.isCancelled {
      refresh()
      try? await Task.sleep(for: .seconds(2))
    }
  }

  // MARK: Choices that need more than the settings

  /// Sets up the proxy, or removes it with nil. Its password goes into the encrypted store and only there: nil keeps the saved
  /// one, an empty one removes it. A proxy with another ID never keeps the one before's.
  func setProxy(_ proxy: ProxyServer?, password: String?) async throws {
    var all: [String: String] = [:]
    if let proxy {
      let id = proxy.id.uuidString
      all[id] = password.map { $0.isEmpty ? nil : $0 } ?? passwords[id]
    }
    if all != passwords { try await save(all) }
    var route = settings.route
    route.proxy = proxy?.withPassword("")
    settings.route = route
  }

  private func save(_ all: [String: String]) async throws {
    // Passwords that can't be opened any more aren't worth keeping.
    if passwordProblem != nil { vault.setAside() }
    try await Task.detached { [vault] in if all.isEmpty { try vault.delete() } else { try vault.save(all) } }.value
    passwords = all
    passwordProblem = nil
  }

  /// The person says which interface is the VPN, because it wasn't clear. Nil goes back to finding it.
  func pickVPN(_ interface: DeviceInterface?) {
    settings.route.vpn = interface.map { InterfaceIdentity($0) }
  }

  // MARK: Test

  /// The Test: the delay, the address others see and whether UDP goes through. Only when the person asks, because it asks
  /// servers that aren't Swirl's.
  func test() {
    testing?.cancel()
    report = nil
    isTesting = true
    let router = self.router
    // The way of the torrents, which others see, or else the first that isn't off.
    let kind = [TrafficKind.outgoingPeers, .web, .cloud, .appUpdates].first { kind in
      if case .off = router.decide(for: kind) { return false }
      return true
    } ?? .outgoingPeers
    testedKind = kind
    testing = Task {
      let result = await RouteProbe.run(for: kind, router: router)
      guard !Task.isCancelled else { return }
      report = result
      isTesting = false
    }
  }

  func stopTest() {
    testing?.cancel()
    testing = nil
    isTesting = false
  }

  // MARK: Emergency stop

  private func changed(_ change: RouteChange) {
    refresh()
    let waiting = change.kinds.filter { Self.waits($0, in: overview) }
    guard change.isEmergency, !waiting.isEmpty else { return }
    stopped.formUnion(waiting)
    let why = overview.waitingMessage ?? RouteWait.noVPN.description
    // Once for each time it goes away, however often the networks change meanwhile.
    let isNew = emergency == nil
    emergency = why
    guard isNew else { return }
    Self.logger.notice("A way that was in use went away: everything waits for it")
    notify(why)
  }

  private static func waits(_ kind: TrafficKind, in overview: RouteOverview) -> Bool {
    if case .waiting = overview.decisions[kind] { true } else { false }
  }

  private func ended() {
    emergency = nil
    stopped = []
    Self.logger.info("The way is back")
    notify(nil)
  }

  /// What the message and the notification add to why everything waits.
  static var goesOn: String { String(localized: "Transfers go on by themselves once it’s back.") }

  /// On Apple's systems. Android posts it in Kotlin, from the bridge's `route` event.
  private func notify(_ why: String?) {
    #if canImport(UserNotifications)
    let center = UNUserNotificationCenter.current()
    guard let why else {
      center.removeDeliveredNotifications(withIdentifiers: [Self.notice])
      return
    }
    guard settings.notifyOnErrors else { return }
    let content = UNMutableNotificationContent()
    content.title = String(localized: "Swirl Stopped All Connections")
    content.body = why + " " + Self.goesOn
    center.add(UNNotificationRequest(identifier: Self.notice, content: content, trigger: nil)) { _ in }
    #endif
  }
}

extension AppSettings {
  /// What was saved, or for settings from before there was a route, everything direct, as it always was. What can't be read at
  /// all is off, so that nothing goes another way than the person chose; it stays saved as it was until something is changed.
  static func storedRoute(in defaults: UserDefaults) -> RouteRules {
    guard let data = defaults.data(forKey: "routeRules") else { return RouteRules() }
    guard let rules = try? JSONDecoder().decode(RouteRules.self, from: data) else { return RouteRules(everything: .off) }
    return rules.tidied
  }
}
