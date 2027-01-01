import Foundation
import NetworkRoute

/// uTP for the whole session: its manager over the shared UDP sockets of the listening port, whether others' uTP
/// connections are answered, TCP's share of the upload beside uTP, and what the Advanced pages say about it.
///
/// Incoming uTP connections take the same way as TCP's (`acceptIncoming`): the doorway, the session's connection budget,
/// the handshake and encryption. Outgoing ones race TCP (TorrentController+Connect.swift).
extension TorrentSession {
  /// Makes the session's uTP manager, with the session's memory budget, before the sockets it goes over are made. From then
  /// on, `SessionNetwork.replaceMultiplexer` hands it every new socket.
  func startUTP() {
    var options = UTPManager.Options()
    options.budget = memoryBudget
    let manager = UTPManager(options: options)
    let sockets = AddressFamily.allCases.compactMap { family in network.multiplexer(family).map { (family, $0) } }
    network.transports.install(manager, sockets: sockets)
    acceptUTP(configuration.transports.mode)
  }

  /// Ends every uTP connection, last of all, while the sockets can still carry the goodbyes.
  func stopUTP() {
    network.transports.close()
  }

  /// Others' uTP connections are answered unless the settings say "Only TCP". Each goes the way TCP's do.
  func acceptUTP(_ mode: PeerTransportSettings.Mode) {
    guard let manager = network.transports.manager else { return }
    guard mode.usesUTP else { return manager.accept(nil) }
    let factory = network.factory
    let book = network.transports.book
    manager.accept { [weak self, weak manager] channel in
      guard let self, let manager else { return channel.close() }
      // Closed like every other connection once the way it came may not be used anymore, or at once if it may not now.
      guard factory.adopt(incoming: channel, through: manager) else { return }
      // uTP comes from the peer's own port, which is where it can be reached again.
      book.worked(.utp, for: channel.peer)
      Task.detached(priority: .utility) { await self.acceptIncoming(channel) }
    }
  }

  /// The settings chose another way to connect. With "Only TCP", uTP connections end, and their peers are tried again by TCP.
  func transportSettingsChanged(from old: PeerTransportSettings, to new: PeerTransportSettings) async {
    guard old.mode != new.mode else { return }
    acceptUTP(new.mode)
    guard !new.mode.usesUTP else { return }
    for id in order { await controllers[id]?.dropUTPPeers() }
  }

  /// Once a second: what each kind of connection uploads, TCP's share beside uTP on a full line, and uTP's status.
  func tendTransports(_ stats: inout SessionStatistics) async {
    var load = MixedModeRule.Load()
    for id in order {
      guard let part = await controllers[id]?.transportLoad() else { continue }
      load.add(part)
    }
    let transports = network.transports
    if let manager = transports.manager {
      let sending = manager.load()
      load.utpSending = sending.sending
      load.utpAtTarget = sending.atTarget
    }
    let holdsBackTCP = transports.share(load)
    stats.utp = utpStatus(holdsBackTCP: holdsBackTCP)
  }

  /// Whether uTP can be used now and, while the settings want it and it can't, why, in words people can read.
  func utpStatus(holdsBackTCP: Bool = false) -> UTPStatus {
    var status = UTPStatus()
    status.holdsBackTCP = holdsBackTCP
    let manager = network.transports.manager
    status.connections = manager?.counts.connections ?? 0
    guard configuration.transports.mode.usesUTP, manager != nil else { return status }
    let router = network.router.withLock { $0 }
    switch router.decide(for: .outgoingPeers, transport: .udp) {
    case .off(let why): status.problem = why.description
    case .waiting(let why):
      status.problem = why.description
      status.isWaiting = true
    case .direct, .interface, .proxy: break
    }
    // Through a proxy, uTP takes the proxy's relay for UDP, which can fail by itself. It's tried again a little later.
    if status.problem == nil, let problem = network.datagramProblem.withLock({ $0 }) {
      status.problem = problem
      status.isWaiting = true
    }
    if status.problem == nil, AddressFamily.allCases.allSatisfy({ network.multiplexer($0) == nil }) {
      status.problem = String(localized: "Swirl couldn’t open its UDP port, so uTP is off for now.")
    }
    status.isOn = status.problem == nil
    return status
  }
}
