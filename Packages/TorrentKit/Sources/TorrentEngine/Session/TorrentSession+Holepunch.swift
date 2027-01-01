import Foundation

/// Holepunching for the whole session. Each transfer asks, introduces and answers by itself
/// (TorrentController+Holepunch.swift); what they share, the limits for all of them and what came of it, is
/// `SessionNetwork.holepunches`.
extension TorrentSession {
  /// Whether peers behind closed routers can be met halfway now, and why not. It only says something of its own while uTP
  /// works: otherwise uTP's line says why, and that's the reason for both.
  func holepunchStatus(_ utp: UTPStatus) -> HolepunchStatus {
    var status = HolepunchStatus()
    let counts = network.holepunches.counts
    status.connected = counts.connected
    status.introduced = counts.introduced
    guard configuration.transports.mode.usesUTP, utp.isOn else { return status }
    let probe = NetworkRequest(
      traffic: .peer, direction: .outgoing, transport: .udp, target: .address(TorrentController.holepunchProbe), isPrivate: nil)
    // uTP goes through the proxy's relay for datagrams, but a punch can't: the other side's router would have to see this
    // device's own packets.
    if case .proxied = network.factory.decide(probe) {
      status.problem = String(localized: "Through a proxy, Swirl can’t meet peers behind closed routers halfway, because both sides have to send straight to each other.")
    }
    status.isOn = status.problem == nil
    return status
  }
}
