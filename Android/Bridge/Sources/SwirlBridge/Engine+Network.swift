#if os(Android)
import Android
#elseif os(Linux)
import Glibc
#endif
import Foundation
import Network
import RemoteKit

// Android's report of its networks, which Linux takes the same way. Apple's systems watch theirs with Network.framework.
#if os(Android) || os(Linux)
extension Engine {
  /// `app.network`: Android says which network apps use now. Another one, even of the same kind, can mean other addresses,
  /// and then trackers and the DHT are told again.
  func reportNetwork(_ a: Arguments) {
    var interfaces: [NWInterface] = []
    if let name = a.optionalText("interface"), !name.isEmpty, name.utf8.count < 64 {
      let kind: NWInterface.InterfaceType =
        switch a.optionalText("kind") ?? "" {
        case "wifi": .wifi
        case "cellular": .cellular
        case "ethernet": .wiredEthernet
        default: .other
        }
      // What Kotlin calls the network (`Network.getNetworkHandle()`), which sockets are bound with.
      let handle = a.number("network")?.uint64Value ?? 0
      interfaces.append(NWInterface(name: name, index: Int(if_nametoindex(name)), type: a.flag("vpn") ? .other : kind, networkHandle: handle))
    }
    let gateways = a.texts("gateways").prefix(8).map { NWEndpoint.hostPort(host: NWEndpoint.Host($0), port: .any) }
    // This device's own addresses in it, for a server that it sends a transfer to and stays a peer of ("Send To", OwnPeer.swift).
    OwnPeer.report(addresses: a.texts("addresses"))
    NWPathMonitor.report(
      NWPath(
        status: a.flag("available", true) ? .satisfied : .unsatisfied, availableInterfaces: interfaces, isExpensive: a.flag("metered"),
        gateways: Array(gateways)))
  }
}
#endif
