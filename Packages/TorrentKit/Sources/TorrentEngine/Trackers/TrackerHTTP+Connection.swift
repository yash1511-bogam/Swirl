#if canImport(Darwin)
import Foundation
import Network
import Security

/// Apple's systems: the request goes over a Network.framework connection to the one address, bound to the route's interface
/// if it has one, and for HTTPS with the system's TLS, which checks the certificate for the tracker's name.
extension TrackerHTTP {
  static func exchange(
    _ target: Target, at address: PeerAddress, decision: NetworkDecision, request: NetworkRequest, fields: [(String, String)], limit: Int,
    deadline: ContinuousClock.Instant, factory: NetworkFactory
  ) async throws -> Fetched {
    var interface: NWInterface?
    if case .bound(let wanted) = decision {
      guard let system = factory.systemInterface(for: wanted) else {
        throw Unreachable(failure: .network(NetworkRefusal.missingInterface(wanted.name).localizedDescription))
      }
      interface = system
    }
    let left = deadline - .now
    guard left > .zero else { throw TrackerError.timedOut }
    let opening = min(left, connectLimit)
    // TCPChannel takes a connection that's made already, as it does a listener's: this one has TLS and the name to check.
    let channel = TCPChannel(accepted: NWConnection(to: address.endpoint, using: parameters(for: target, interface: interface, timeout: opening)))
    // Closed as soon as the route goes another way, like every connection the factory makes.
    factory.adopt(channel, request: request, route: decision.route)
    defer { channel.close() }
    // The whole exchange has to fit in the time, however slowly the tracker answers.
    let watchdog = channel.closeAfter(left)
    defer { watchdog.cancel() }
    do {
      try await channel.open(timeout: opening)
    } catch {
      if ContinuousClock.now >= deadline { throw TrackerError.timedOut }
      throw Unreachable(failure: .network((error as? ChannelError)?.description ?? error.localizedDescription))
    }
    var reader = HTTPResponseReader(bodyLimit: limit)
    do {
      try await channel.send(requestHead(target, fields: fields))
      while !reader.isComplete {
        // Only an answer that worked has a body worth reading. For a redirect or an error, the head says everything.
        if let head = reader.head, !(200..<300).contains(head.status) { return Fetched(head: head, body: Data()) }
        let data: Data
        do {
          data = try await channel.receive(upTo: 65_536)
        } catch ChannelError.closed {
          // Closed here because its time was up, rather than by the tracker.
          if ContinuousClock.now >= deadline { throw TrackerError.timedOut }
          try reader.end()
          break
        }
        try reader.take(data)
      }
    } catch let problem as HTTPResponseProblem {
      throw problem.trackerError
    } catch {
      if ContinuousClock.now >= deadline { throw TrackerError.timedOut }
      throw TrackerError.network((error as? ChannelError)?.description ?? error.localizedDescription)
    }
    guard let head = reader.head else { throw TrackerError.invalidResponse }
    return Fetched(head: head, body: reader.body)
  }

  /// TCP to the address, with TLS for HTTPS: the certificate has to be for the tracker's name, which the server hears first
  /// too (SNI). An address in numbers is no name, and the system checks the certificate for that address.
  static func parameters(for target: Target, interface: NWInterface?, timeout: Duration) -> NWParameters {
    let tcp = NWProtocolTCP.Options()
    tcp.noDelay = true
    tcp.connectionTimeout = max(1, Int(timeout.components.seconds))
    var tls: NWProtocolTLS.Options?
    if target.isSecure {
      let options = NWProtocolTLS.Options()
      let security = options.securityProtocolOptions
      if PeerAddress.numericHost(target.host) == nil { sec_protocol_options_set_tls_server_name(security, target.host) }
      sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
      sec_protocol_options_add_tls_application_protocol(security, "http/1.1")
      tls = options
    }
    let parameters = NWParameters(tls: tls, tcp: tcp)
    if let interface { parameters.requiredInterface = interface }
    return parameters
  }
}
#endif
