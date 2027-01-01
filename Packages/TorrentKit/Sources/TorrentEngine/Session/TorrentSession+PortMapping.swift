import Foundation
import OSLog

/// Port forwarding for the session: what it remembers, what it's told with every refresh, and what it does when the router's
/// port changes. The work itself is `PortMapper`'s, in `SessionNetwork`.
extension TorrentSession {
  /// Reads what port forwarding remembered from earlier runs, and tells it what to do when its ports change.
  func startPortMapping() async {
    let mapper = network.portMapper
    let database = self.database
    await mapper.load(try? await database.value(for: PortMapper.memoryKey))
    await mapper.setHandlers(
      portChanged: { [weak self] in Task { await self?.outsidePortChanged() } },
      follow: { [weak self] port in Task { await self?.followVPNPort(port) } },
      save: { data in Task { try? await database.setValue(data, for: PortMapper.memoryKey) } })
  }

  /// With every refresh: whether a transfer runs, on which port, and what the settings say. Nothing happens while that's the same.
  func portMappingTick(running: Bool) async {
    let wish = PortMapper.Wish(
      settings: configuration.portMapping, localPort: portBox.withLock { $0 }, isListening: network.isListening, isRunning: running)
    await network.portMapper.want(wish)
  }

  /// "Try again": asks the router again at once.
  public func retryPortMapping() async {
    await network.portMapper.retry()
    wake()
  }

  /// Removes what's open on the router. It starts at once, and quitting waits for it a moment.
  func stopPortMapping() -> Task<Void, Never> {
    let mapper = network.portMapper
    return Task { await mapper.shutdown() }
  }

  /// Others reach this device on another port now: trackers hear it at once, and DHT nodes with the next search.
  private func outsidePortChanged() async {
    logger.info("The port on the router changed")
    for id in order { await controllers[id]?.reannounce(isNews: true) }
    wake()
  }

  /// The VPN forwards another port, the same one on this device, so Swirl listens there; or back on the settings' port.
  private func followVPNPort(_ port: UInt16?) async {
    guard !network.isStopped else { return }
    await network.serially { [weak self] in await self?.buildNetwork(.follow(port)) }
  }
}
