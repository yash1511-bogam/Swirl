import Foundation
import NetworkRoute

// Trackers that only go to the internet: those a paired device that doesn't manage this one named from afar, by themselves
// or with a torrent or link (Docs/REMOTE.md, "Rights"). Their names are looked up and their addresses checked before every
// announcement, and every redirect's too, so a name that leads into this device's network by now is caught as well. They're
// announced to on the engine's own connections, which go to the addresses that were checked; through a proxy, which looks
// names up and connects itself, only its own network is reachable from there, and that's left to it, as the relay does.
// They aren't scraped: a scrape asks for many transfers at once.

extension TrackerHTTP {
  /// Refuses a tracker whose host is a name only a local network has, or one of whose addresses is this device or nearby.
  static func refuseNearby(_ host: String, _ found: [PeerAddress], factory: NetworkFactory) throws {
    let own = factory.monitor.current.addresses.compactMap { NumericAddress($0.host) }
    let isNearby = found.contains { address in NumericAddress(address.host).map { Nearby.isNearby($0, own: own) } ?? true }
    if isNearby || Nearby.isLocalName(host) || NumericAddress(host).map({ Nearby.isNearby($0, own: own) }) == true {
      throw TrackerError.network(RouteError.localDestination.localizedDescription)
    }
  }

  /// Loads an announcement on the engine's own connections over `family`, or over the kind the usual way would take, else the
  /// first kind of address the tracker has, checking every address on the way. Nil when the route goes through a proxy, which
  /// then loads it the usual way.
  static func loadKeepingToTheInternet(
    _ url: URL, family: AddressFamily?, hidesClient: Bool, authorization: String?, factory: NetworkFactory
  ) async throws -> (data: Data, family: AddressFamily?)? {
    let target = try Target(url)
    var kind = family
    if kind == nil {
      let found: [PeerAddress]
      do {
        found = try await factory.resolve(target.host, port: target.port, traffic: .tracker)
      } catch NetworkRefusal.namesAtProxy {
        return nil
      } catch let refusal as NetworkRefusal {
        throw TrackerError.network(refusal.localizedDescription)
      } catch {
        throw TrackerError.network(error.localizedDescription)
      }
      try refuseNearby(target.host, found, factory: factory)
      // The one kind this device and the tracker share, as on a network with only IPv6, where IPv4 would never get through.
      kind = await usualFamily(of: url, factory: factory) ?? AddressFamily.allCases.first { family in found.contains { $0.family == family } }
    }
    guard let kind else { throw TrackerError.network(String(localized: "The tracker’s address couldn’t be found.")) }
    let request = Request(
      url: url, family: kind, userAgent: hidesClient ? PeerIdentity.neutralAgent : TrackerHTTP.userAgent, authorization: authorization,
      keepsToTheInternet: true)
    do {
      let loaded: (data: Data, family: AddressFamily?) = (try await load(request, factory: factory), kind)
      return loaded
    } catch is Proxied {
      return nil
    }
  }
}

extension TrackerAnnouncer {
  /// Lets these trackers go to the internet only, from now on and after the app starts again (`ResumeState.internetOnlyTrackers`).
  func keepToTheInternet(_ urls: [String]) {
    for url in urls { internetOnly.insert(TrackerURL.identity(url)) }
  }

  /// Adds a tracker, and one from afar marked in the same step: an announcement or scrape that comes in between would go to
  /// it unchecked. False if it's there already.
  func add(_ url: String, keepingToTheInternet: Bool) -> Bool {
    guard add(url) else { return false }
    if keepingToTheInternet { keepToTheInternet([url]) }
    return true
  }

  func keepsToTheInternet(_ url: String) -> Bool { !internetOnly.isEmpty && internetOnly.contains(TrackerURL.identity(url)) }

  /// The peers a tracker named that are connected to: from one that keeps to the internet, only addresses on the internet, so
  /// that a tracker from afar can't send this device to itself or its network either.
  func handedOver(_ peers: [PeerAddress], from url: String) -> [PeerAddress] {
    guard keepsToTheInternet(url) else { return peers }
    let own = Nearby.ownAddresses()
    return peers.filter { Nearby.isOnTheInternet(numeric: $0.host, own: own) }
  }

  /// What the transfer keeps of them: those it still has, or nil for none.
  var internetOnlyList: [String]? {
    let kept = trackerTiers.joined().map { TrackerURL.identity($0) }.filter { internetOnly.contains($0) }
    return kept.isEmpty ? nil : kept
  }
}
