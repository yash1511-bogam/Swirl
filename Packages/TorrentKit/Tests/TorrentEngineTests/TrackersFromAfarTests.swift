import Foundation
import NetworkRoute
import Synchronization
import Testing
@testable import TorrentCore
@testable import TorrentEngine

/// Trackers and peers that a paired device without the right to manage named from afar (TorrentSession+FromAfar.swift,
/// TrackerHTTP+Internet.swift): never this device or its network, by number, by name, after a lookup or after a redirect.
@Suite("Trackers and peers from afar", .timeLimit(.minutes(1)))
struct TrackersFromAfarTests {
  static let hash = String(repeating: "ab", count: 20)

  /// A tracker on this Mac that answers every announcement: one from afar is never asked, while the same one that the person
  /// added is, as before.
  @Test func aTrackerFromAfarIsNeverAskedOnThisDevice() async throws {
    let tracker = try await TrackerFamilyTests.LoopbackTracker.start { asked in TrackerFamilyTests.ok(TrackerFamilyTests.answer(for: asked.from)) }
    defer { tracker.stop() }
    let address = "http://localhost:\(tracker.port)/announce"
    let afar = TrackerAnnouncer(
      tiers: [[address]], network: SessionNetwork(), scheduler: TrackerScheduler(), internetOnly: [TrackerURL.identity(address)])
    await TrackerTests.announce(afar, TrackerTests.hash(11))
    #expect(tracker.requests.isEmpty)
    let status = try #require(await afar.allStatuses.first)
    #expect(status.state == .failed)
    #expect(status.message == RouteError.localDestination.localizedDescription)
    // Not even for its numbers.
    #expect(await afar.scrapeTargets().isEmpty)

    let own = TrackerAnnouncer(tiers: [[address]], network: SessionNetwork(), scheduler: TrackerScheduler())
    #expect(await own.scrapeTargets() == [address])
    // Over each kind of address by itself, which a Mac with both loopbacks has, as for the other tests of this tracker.
    guard await TrackerFamilyTests.hasBothLoopbacks() else { return }
    await TrackerTests.announce(own, TrackerTests.hash(12))
    #expect(!tracker.requests.isEmpty)
  }

  /// Before every request and after every redirect: a name that's only local, an address nearby among those a name has now,
  /// and a host in numbers nearby, also IPv4 inside IPv6 and the shared range of carriers.
  @Test func everyHopIsChecked() throws {
    let factory = NetworkFactory.standalone
    let outside = [PeerAddress(host: "93.184.216.34", port: 80), PeerAddress(host: "2606:4700::1111", port: 80)]
    try TrackerHTTP.refuseNearby("tracker.example", outside, factory: factory)
    for found in [[PeerAddress(host: "10.0.0.1", port: 80)], outside + [PeerAddress(host: "::ffff:192.168.1.1", port: 80)], [PeerAddress(host: "100.64.0.9", port: 80)]] {
      #expect(throws: TrackerError.self) { try TrackerHTTP.refuseNearby("tracker.example", found, factory: factory) }
    }
    for host in ["localhost", "nas", "box.local", "x.localhost", "127.0.0.1", "fd00::1"] {
      #expect(throws: TrackerError.self, "\(host)") { try TrackerHTTP.refuseNearby(host, outside, factory: factory) }
    }
    // A redirect of a tracker that keeps to the internet is never followed home, by name or by number.
    let from = try #require(URL(string: "http://tracker.example/announce?x=1"))
    for location in ["http://192.168.1.1/announce", "http://localhost/announce", "http://nas/announce", "http://[::1]/announce"] {
      #expect(TrackerHTTP.redirect(location, from: from, isLocalTracker: false) == nil, "\(location)")
    }
    #expect(TrackerHTTP.redirect("https://other.example/announce", from: from, isLocalTracker: false) != nil)
  }

  /// The marks stay with the trackers they're for: one the person adds or removes and adds again is theirs, as it is.
  @Test func marksFollowTheirTrackers() async {
    let afar = "http://tracker.example/announce", own = "udp://tracker.other.example:6969/announce"
    let announcer = TrackerAnnouncer(tiers: [[afar], [own]], internetOnly: [TrackerURL.identity(afar), TrackerURL.identity("http://gone.example/")])
    #expect(await announcer.keepsToTheInternet(afar))
    #expect(await !announcer.keepsToTheInternet(own))
    // Only those it has are kept.
    #expect(await announcer.internetOnlyList == [TrackerURL.identity(afar)])
    #expect(await announcer.remove(afar))
    #expect(await announcer.internetOnlyList == nil)
    #expect(await announcer.add(afar))
    #expect(await !announcer.keepsToTheInternet(afar))
    await announcer.keepToTheInternet([afar])
    #expect(await announcer.keepsToTheInternet("HTTP://Tracker.Example/announce"))
  }

  /// A link from afar keeps only the peers that are addresses in numbers on the internet; the rest of it stays as the engine
  /// reads it.
  @Test func aLinkFromAfarKeepsOnlyPeersOnTheInternet() throws {
    let text = "magnet:?xt=urn:btih:\(Self.hash)&dn=Film&tr=http%3A%2F%2Ftracker.example%2Fannounce"
      + "&x.pe=10.0.0.2:6881&x.pe=93.184.216.34:6881&x.pe=nas.local:6881&x.pe=%5B::1%5D:6881&x.pe=%5B2606:4700::1111%5D:6882"
      + "&x.pe=100.64.0.1:6881&x.pe=203.0.113.9:6883"
    let link = try MagnetLink(text)
    let own = [try #require(NumericAddress("203.0.113.9"))]
    let kept = try MagnetLink(TorrentSession.keepingPeersOnTheInternet(link, own: own))
    #expect(kept.peers == ["93.184.216.34:6881", "[2606:4700::1111]:6882"])
    #expect(kept.infoHashes == link.infoHashes)
    #expect(kept.displayName == "Film")
    #expect(kept.trackers == ["http://tracker.example/announce"])
    #expect(TorrentSession.identities(kept.trackers) == [TrackerURL.identity("http://tracker.example/announce")])
    #expect(TorrentSession.identities([]) == nil)
  }
}
