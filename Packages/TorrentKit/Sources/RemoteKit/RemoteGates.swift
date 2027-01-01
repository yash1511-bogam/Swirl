import Foundation

/// The gates of several servers behind one listener, as Swirl Server has a `RemoteServer` for each person on one port: an address
/// may start a handshake only when every gate lets it, so that growing waits and the limits for strangers hold for the whole
/// listener, whichever server saw the failure; and a key may finish it when one of them knows it, since a device belongs to
/// one person.
public struct RemoteGates: Sendable {
  public let gates: [RemoteGate]

  public init(_ gates: [RemoteGate]) { self.gates = gates }

  /// When it says yes, `finished` has to follow, once.
  public func admits(_ address: RemoteAddress) -> Bool {
    var admitted: [RemoteGate] = []
    for gate in gates {
      guard gate.admits(address) else {
        // Those that said yes forget it again, without counting a failure.
        for each in admitted { each.finished(address, succeeded: true) }
        return false
      }
      admitted.append(gate)
    }
    return !gates.isEmpty
  }

  public func accepts(key: Data) -> Bool { gates.contains { $0.accepts(key: key) } }

  public func finished(_ address: RemoteAddress, succeeded: Bool) {
    for gate in gates { gate.finished(address, succeeded: succeeded) }
  }
}
