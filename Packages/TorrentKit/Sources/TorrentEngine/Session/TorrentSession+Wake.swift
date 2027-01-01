import Foundation
import OSLog

extension TorrentSession {
  /// The device woke up from sleep. Meanwhile peers gave up on its connections, what trackers were told grew old, and its
  /// network may have changed without a word. So this goes the way of a network that came back: every peer that's known
  /// is tried again at once, trackers and the DHT are asked again, names are looked up afresh, and whatever closed is
  /// opened again. A network that isn't back yet is reported by the network monitor once it is, which goes the same way.
  public func deviceWoke() async {
    guard started, loopTask != nil, !network.isStopped else { return }
    logger.info("Woke up")
    let factory = network.factory
    factory.resolver.forget()
    let now = factory.monitor.current
    var before = now
    before.isAvailable = false
    await networkChanged(NetworkChange(cause: .device, old: before, new: now))
  }
}
