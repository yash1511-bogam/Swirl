#if canImport(Security)
import Foundation
import Network
import NetworkRoute
import Synchronization

/// Finds Swirl servers in the home network by themselves (Bonjour, `_swirl._tcp`). iOS asks for the local network permission the
/// first time, and the app's Info.plist has to name the service in NSBonjourServices.
///
/// Looking sends multicast DNS, so it goes the way the route says for remote control, as the connections do: on every
/// network while that's direct, only on the route's interface while it's bound, and not at all through the proxy, which can't
/// carry it, while the way waits or while it's off. It asks before it looks and again whenever the way changes; then the search
/// stops at once, and what it found is forgotten.
public final class RemoteBrowser: Sendable {
  /// A server that the network announced.
  public struct Found: Sendable, Hashable {
    public let name: String
    /// The start of the SHA-256 of its key, in hexadecimal, which tells which paired server it is. Anyone can announce any, so
    /// it's only a hint: the connection checks the whole key.
    public let id: String?
    public let versions: [Int]
    public let endpoint: RemoteEndpoint

    init?(_ result: NWBrowser.Result) {
      guard case .service(let name, _, let domain, _) = result.endpoint, !name.isEmpty, name.utf8.count <= 63 else { return nil }
      var id: String?
      var versions: [Int] = []
      if case .bonjour(let record) = result.metadata {
        let entries = record.dictionary
        id = entries["id"].flatMap { $0.utf8.count <= 64 && Data(hex: $0) != nil ? $0.lowercased() : nil }
        versions = (entries["v"] ?? "").split(separator: ",").prefix(16).compactMap { Int($0) }
      }
      self.name = name
      self.id = id
      self.versions = versions
      endpoint = .service(name: name, domain: domain)
    }

    /// Whether this is the paired server, as far as its announcement says.
    public func isProbably(_ server: PairedServer) -> Bool { id.map { server.key.hex.hasPrefix($0) } ?? false }
  }

  /// Why it doesn't look now: remote control's way doesn't let it.
  public enum Hold: Error, Sendable, Hashable, CustomStringConvertible {
    /// Remote control goes through the proxy, which can't carry multicast DNS, and looking would go around it.
    case throughProxy
    /// Its way isn't there now, such as the VPN.
    case waiting(RouteWait)
    case off(RouteOff)
    /// The interface is there, but the search can't be kept to it.
    case cantBind(String)

    public var description: String {
      switch self {
      case .throughProxy:
        String(localized: "Remote control goes through the proxy, which can’t look for servers nearby. Type the server’s address instead.")
      case .waiting(let why): why.description
      case .off(.chosen): String(localized: "Remote control is turned off in the privacy settings, so Swirl doesn’t look for servers nearby.")
      case .off(let why): why.description
      case .cantBind(let name): RouteError.cantBind(name).localizedDescription
      }
    }
  }

  /// What the search shows now.
  public enum Search: Sendable, Hashable {
    /// The servers it found, sorted by name, while it looks.
    case found([Found])
    case held(Hold)
  }

  public let results: AsyncStream<Search>
  private let sink: AsyncStream<Search>.Continuation
  private let router: NetworkRouter
  private let looking = Mutex<Task<Void, Never>?>(nil)

  public init(router: NetworkRouter = .shared) {
    let (results, sink) = AsyncStream.makeStream(of: Search.self, bufferingPolicy: .bufferingNewest(1))
    self.results = results
    self.sink = sink
    self.router = router
  }

  /// Looks until `stop`, wherever remote control's way lets it.
  public func start() {
    let router = router, sink = sink
    let task = Task {
      // Taken before it asks, so that no change of the way in between is missed.
      var changes = router.changes().makeAsyncIterator()
      while !Task.isCancelled {
        let search = await Self.look(router: router, sink: sink)
        var hasChanged = false
        while let change = await changes.next() {
          if change.kinds.contains(RemoteRoute.kind) {
            hasChanged = true
            break
          }
        }
        search?.end()
        guard hasChanged, !Task.isCancelled else { return }
        // Nothing from the way before stays.
        sink.yield(.found([]))
      }
    }
    let previous = looking.withLock { looking in
      defer { looking = task }
      return looking
    }
    previous?.cancel()
  }

  public func stop() {
    let task = looking.withLock { looking in
      defer { looking = nil }
      return looking
    }
    task?.cancel()
    sink.finish()
  }

  /// One search on the way remote control may go now, or nil when it may not look, which it says.
  private static func look(router: NetworkRouter, sink: AsyncStream<Search>.Continuation) async -> Browse? {
    let route: Route
    switch await RemoteRoute.browsing(router: router) {
    case .success(let found): route = found
    case .failure(let hold):
      sink.yield(.held(hold))
      return nil
    }
    let parameters = NWParameters.tcp
    if let binding = route.binding, !binding.apply(to: parameters) {
      sink.yield(.held(.cantBind(binding.name)))
      return nil
    }
    guard !Task.isCancelled else { return nil }
    let browser = NWBrowser(for: .bonjourWithTXTRecord(type: RemoteProtocol.serviceType, domain: nil), using: parameters)
    let search = Browse(browser)
    browser.browseResultsChangedHandler = { [search] found, _ in
      guard search.isCurrent else { return }
      sink.yield(.found(found.compactMap(Found.init).sorted { $0.name < $1.name }))
    }
    browser.stateUpdateHandler = { [search] state in
      if case .failed = state, search.isCurrent { sink.yield(.found([])) }
    }
    // A way that changes stops it at once, before anything else hears of the change.
    search.watch = router.watch(route) { [search] in search.end() }
    guard router.isCurrent(route) else {
      search.end()
      return nil
    }
    browser.start(queue: DispatchQueue(label: "Swirl.remote.browser", qos: .utility))
    return search
  }

  /// One search, which nothing hears of anymore once it ended.
  private final class Browse: Sendable {
    private let browser: NWBrowser
    private let ended = Mutex(false)
    private let watching = Mutex<RouteWatch?>(nil)

    init(_ browser: NWBrowser) { self.browser = browser }

    var isCurrent: Bool { !ended.withLock { $0 } }

    var watch: RouteWatch? {
      get { watching.withLock { $0 } }
      set { watching.withLock { $0 = newValue } }
    }

    func end() {
      let isFirst = ended.withLock { ended in
        defer { ended = true }
        return !ended
      }
      guard isFirst else { return }
      watching.withLock { $0 }?.cancel()
      browser.cancel()
    }
  }
}
#endif
