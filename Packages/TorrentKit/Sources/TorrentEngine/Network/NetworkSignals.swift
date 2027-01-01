import Foundation
import Synchronization

/// What this device can tell by itself about whether others reach it, for the connection check.
public struct NetworkSignals: Sendable, Hashable {
  /// A way someone reached this device without being asked to first.
  public struct Contact: Sendable, Hashable {
    public enum Way: String, Sendable, Hashable, CaseIterable {
      /// A TCP connection to the listening port.
      case tcp
      /// A new uTP connection on the shared UDP port.
      case utp
      /// A question from a DHT node on the shared UDP port.
      case dht
    }

    public var way: Way
    public var family: AddressFamily
    /// From the same local network, which says nothing about the internet.
    public var isLocal: Bool

    public init(way: Way, family: AddressFamily, isLocal: Bool) {
      self.way = way
      self.family = family
      self.isLocal = isLocal
    }
  }

  /// When each kind of contact happened last.
  public var lastContact: [Contact: Date] = [:]
  /// What arrived on the shared UDP sockets, and what was sent.
  public var datagrams = DatagramCounts()

  public init() {}

  /// When someone reached this device this way last, from outside the local network unless `local` is true, with either
  /// kind of address if `family` is nil.
  public func latest(_ way: Contact.Way, family: AddressFamily? = nil, local: Bool = false) -> Date? {
    lastContact.filter { $0.key.way == way && $0.key.isLocal == local && (family == nil || $0.key.family == family) }.values.max()
  }
}

/// Datagrams on the shared UDP sockets, counted by what they were.
public struct DatagramCounts: Sendable, Hashable {
  public var dht = 0
  public var utp = 0
  public var tracker = 0
  /// Ones that nobody waited for, or that were nothing known. They're dropped.
  public var unknown = 0
  /// Ones that the policy didn't let in.
  public var refused = 0
  /// Ones larger than any that's allowed, dropped before anyone looked at them.
  public var oversized = 0
  public var sent = 0
  /// Ones that couldn't be sent: no room, no way there, or not allowed.
  public var unsent = 0

  public init() {}
}

/// Keeps `NetworkSignals` up to date. Everything that receives or sends tells it, from any thread.
final class SignalRecorder: Sendable {
  enum Received: Sendable {
    case dht, utp, tracker, unknown, refused, oversized
  }

  /// How long a door that this device opened by sending stays open in most routers. A datagram from someone it sent
  /// something to in that time may have come through it, so it proves nothing.
  static let doorTime: Duration = .seconds(300)
  /// Hosts that are remembered as having been sent something.
  static let contactedLimit = 4096

  private struct State {
    var signals = NetworkSignals()
    var contacted: [String: ContinuousClock.Instant] = [:]
  }

  private let state = Mutex(State())

  var signals: NetworkSignals { state.withLock { $0.signals } }

  func sent(to address: PeerAddress) {
    let now = ContinuousClock.now
    state.withLock { state in
      state.signals.datagrams.sent += 1
      if state.contacted[address.host] == nil, state.contacted.count >= Self.contactedLimit {
        state.contacted = state.contacted.filter { now - $0.value < Self.doorTime }
        // Still full: those contacted longest ago are the least likely to have a door open.
        if state.contacted.count >= Self.contactedLimit {
          let newest = state.contacted.sorted { $0.value > $1.value }.prefix(Self.contactedLimit / 2)
          state.contacted = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
        }
      }
      state.contacted[address.host] = now
    }
  }

  func unsent() { state.withLock { $0.signals.datagrams.unsent += 1 } }

  func received(_ kind: Received) {
    state.withLock { state in
      switch kind {
      case .dht: state.signals.datagrams.dht += 1
      case .utp: state.signals.datagrams.utp += 1
      case .tracker: state.signals.datagrams.tracker += 1
      case .unknown: state.signals.datagrams.unknown += 1
      case .refused: state.signals.datagrams.refused += 1
      case .oversized: state.signals.datagrams.oversized += 1
      }
    }
  }

  /// Someone reached this device. A TCP connection always came by itself; a datagram only if nothing was sent to its host lately.
  func contact(_ way: NetworkSignals.Contact.Way, from address: PeerAddress) {
    let now = ContinuousClock.now
    state.withLock { state in
      if way != .tcp, let last = state.contacted[address.host], now - last < Self.doorTime { return }
      state.signals.lastContact[NetworkSignals.Contact(way: way, family: address.family, isLocal: address.isLocalNetwork)] = Date()
    }
  }
}
