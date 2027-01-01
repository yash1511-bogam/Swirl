import Foundation
import Testing

@testable import TorrentEngine

/// BEP 5's `implied_port`: nodes keep the port an announcement came from instead of the one it names, which is where uTP
/// takes peers behind a router that changes the port without saying so.
extension DHTNetworkTests {
  @Test(arguments: [false, true]) func announcesThePortItsPacketsComeFromWhenAsked(_ implies: Bool) async throws {
    let sim = SimulatedDHT()
    let nodes = await sim.honest(20, family: .ipv4)
    #expect(await sim.eventually { await sim.allKnow(nodes, atLeast: 8) })
    let hash = Data.random(count: 20)
    let seeder = nodes[0]
    // The simulated nodes send from port 6881, so the port it names is another one.
    #expect(seeder.contact.address.port != 7000)
    _ = await seeder.node.search(hash, announce: DHTAnnouncement(port: 7000, isSeed: true, impliesPort: implies), scrape: false) { _ in }
    #expect(await sim.eventually { await sim.isStored(hash, on: nodes) })
    let found = Found()
    _ = await nodes[12].node.search(hash, announce: nil, scrape: false) { found.add($0) }
    let named = PeerAddress(host: seeder.contact.address.host, port: 7000)
    #expect(found.all.contains(implies ? seeder.contact.address : named))
    #expect(!found.all.contains(implies ? named : seeder.contact.address))
    await sim.stop(nodes)
  }
}
