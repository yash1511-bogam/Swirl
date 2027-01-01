import Foundation
import NetworkRoute
import Testing
@testable import TorrentEngine

/// The DHT nodes of a torrent that a paired device without the right to manage added from afar (DHTNode+Internet.swift): only
/// those on the internet are asked, by number or by name, never this device or its network. On the simulated network of
/// DHTNetworkTests, so nothing leaves the test.
@Suite("A torrent's own DHT nodes from afar", .timeLimit(.minutes(1)))
struct DHTNodesFromAfarTests {
  @Test func onlyNodesOnTheInternetAreAsked() async throws {
    let sim = SimulatedDHT()
    let address = sim.address(1, .ipv4)
    let node = DHTNode(family: .ipv4, nodeID: NodeIdentity.makeID(for: address.host), routers: [], clock: sim.clock.clock)
    await node.start(on: sim.network.link(at: address), saved: nil)
    sim.network.name("node.example", [PeerAddress(host: "45.7.1.1", port: 6881)])
    // One address nearby is enough to leave a name out, as for a tracker.
    sim.network.name("mixed.example", [PeerAddress(host: "45.7.1.2", port: 6881), PeerAddress(host: "192.168.1.9", port: 6881)])
    sim.network.name("nas.local", [PeerAddress(host: "45.7.1.3", port: 6881)])
    let own = try #require(NumericAddress("45.9.9.9"))
    let nodes: [(host: String, port: UInt16)] = [
      ("10.0.0.5", 6881), ("127.0.0.1", 6881), ("100.64.0.9", 6881), ("45.9.9.9", 6881), ("mixed.example", 6881), ("nas.local", 6881),
      ("node.example", 6881), ("45.7.1.4", 6882),
    ]
    await node.addNodesOnTheInternet(nodes, own: [own])
    #expect(Set(await node.pinged.keys) == [PeerAddress(host: "45.7.1.1", port: 6881), PeerAddress(host: "45.7.1.4", port: 6882)])
    await node.stop()
    sim.clock.finish()
  }

  @Test func aTorrentTheyAddKeepsItsNodesToTheInternetAfterAStart() throws {
    var resume = ResumeState(name: "Film", savePath: "/srv")
    #expect(resume.internetOnlyNodes == nil)
    resume.internetOnlyNodes = true
    let again = try JSONDecoder().decode(ResumeState.self, from: JSONEncoder().encode(resume))
    #expect(again.internetOnlyNodes == true)
  }
}
