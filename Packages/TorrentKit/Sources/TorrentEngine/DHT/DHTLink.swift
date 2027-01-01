import Foundation

/// Time as the DHT sees it: how long since its clock started.
///
/// Tests use a clock that only moves when they move it, so that nothing they check depends on how fast the machine is:
/// tokens that expire, nodes that turn questionable, questions that time out.
struct DHTClock: Sendable {
  /// The time since the clock's start.
  let now: @Sendable () -> Duration
  /// Waits for this long on this clock, or throws once the task is cancelled.
  let sleep: @Sendable (Duration) async throws -> Void

  init(now: @escaping @Sendable () -> Duration, sleep: @escaping @Sendable (Duration) async throws -> Void) {
    self.now = now
    self.sleep = sleep
  }

  static let continuous: DHTClock = {
    let start = ContinuousClock.now
    return DHTClock(now: { ContinuousClock.now - start }, sleep: { try await Task.sleep(for: $0) })
  }()
}

/// Where a DHT node sends and receives: the shared UDP socket of its kind of address, a proxy's relay, or, in tests, a
/// network that only exists in memory.
protocol DHTLink: AnyObject, Sendable {
  /// Sends a message. False if it never left: no way there from here, or not allowed now.
  func sendDHT(_ data: Data, to address: PeerAddress) -> Bool
  /// Messages go to `handler` from now on, or are dropped while it's nil.
  func receiveDHT(_ handler: (@Sendable (Data, PeerAddress) -> Void)?)
  /// Someone asked the node something, which can show that this device can be reached.
  func noteQuery(from address: PeerAddress)
  /// The addresses of a name of one kind, such as a public entry point's. Through a proxy that looks names up, the name.
  func resolveDHT(_ host: String, port: UInt16, family: AddressFamily) async -> [PeerAddress]
  /// Whether it goes through a proxy's relay, which takes names too.
  var isThroughProxy: Bool { get }
}

extension UDPMultiplexer: DHTLink {
  func sendDHT(_ data: Data, to address: PeerAddress) -> Bool { send(data, to: address, traffic: .dht) == .sent }

  func resolveDHT(_ host: String, port: UInt16, family: AddressFamily) async -> [PeerAddress] {
    do {
      return try await factory.resolve(host, port: port, traffic: .dht, family: family)
    } catch NetworkRefusal.namesAtProxy {
      // The proxy looks the name up: the question goes to the name, and the answer says where it was.
      return [PeerAddress(host: host, port: port)]
    } catch {
      return []
    }
  }
}
