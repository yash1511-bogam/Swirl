import Foundation
import NetworkRoute

// The DHT nodes that a torrent file names (`nodes`), when a paired device that doesn't manage this one added it from afar
// (TorrentSession+FromAfar.swift). Like its trackers, they may only be on the internet, or the device could have this one send
// its questions to itself or into its network: an address in numbers is asked only when it's public and not this device's own,
// and a name only when it's no name of a local network and every address it has now is like that. Those addresses are the
// ones asked, so a later answer of the name can't lead elsewhere. A name that a proxy looks up can't be checked, and is left out.

extension MainlineDHT {
  /// A torrent's own nodes, on each kind of address that runs: from afar only those on the internet.
  func addTorrentNodes(_ nodes: [(host: String, port: UInt16)], keepingToTheInternet: Bool) async {
    guard keepingToTheInternet else { return await addTorrentNodes(nodes) }
    let own = Nearby.ownAddresses()
    for family in AddressFamily.allCases { await node(family).addNodesOnTheInternet(nodes, own: own) }
  }
}

extension DHTNode {
  /// - Parameter own: This device's own addresses, which count as nearby however public they are.
  func addNodesOnTheInternet(_ nodes: [(host: String, port: UInt16)], own: [NumericAddress]) async {
    guard isRunning, let link else { return }
    let family = self.family
    for node in nodes.prefix(8) where !Nearby.isLocalName(node.host) {
      let found: [PeerAddress]
      if NumericAddress(node.host) != nil {
        found = [PeerAddress(host: node.host, port: node.port)]
      } else {
        found = await link.resolveDHT(node.host, port: node.port, family: family)
      }
      // As for a tracker, one address nearby is enough to leave the name out.
      guard found.allSatisfy({ Nearby.isOnTheInternet(numeric: $0.host, own: own) }) else { continue }
      for address in found.prefix(2) where address.family == family { ping(address) }
    }
  }
}
