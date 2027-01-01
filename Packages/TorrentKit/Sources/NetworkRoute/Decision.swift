import Foundation

/// What the route says about a connection, a socket or a name.
public enum RouteDecision: Sendable, Hashable, CustomStringConvertible {
  /// Straight there, the way the system chooses.
  case direct
  /// Only through this interface. If it goes away, nothing goes.
  case interface(InterfaceBinding)
  /// Through the proxy, which also looks names up.
  case proxy(ProxyRoute)
  /// Not at all.
  case off(RouteOff)
  /// Not yet: what it needs isn't there. Meanwhile it never goes another way.
  case waiting(RouteWait)

  /// It may go now.
  public var isReady: Bool {
    switch self {
    case .direct, .interface, .proxy: true
    case .off, .waiting: false
    }
  }

  /// The interface that sockets have to be bound to, also on the way to a proxy.
  public var binding: InterfaceBinding? {
    switch self {
    case .interface(let binding): binding
    case .proxy(let proxy): proxy.binding
    default: nil
    }
  }

  public var description: String {
    switch self {
    case .direct: "direct"
    case .interface(let binding): "only \(binding)"
    case .proxy(let proxy): "proxy \(proxy)"
    case .off(let why): "off (\(why))"
    case .waiting(let why): "waiting (\(why))"
    }
  }
}

/// The way through a proxy.
public struct ProxyRoute: Sendable, Hashable, CustomStringConvertible {
  public let server: ProxyServer
  /// What the connection to the proxy is bound to, if it has to be one interface.
  public let binding: InterfaceBinding?

  public init(server: ProxyServer, binding: InterfaceBinding?) {
    self.server = server
    self.binding = binding
  }

  /// The same for two routes that make the same connections, without the password: what decides whether a connection may stay.
  public var identity: String { server.description + (binding.map { " via \($0.name)" } ?? "") }
  public var description: String { identity }
}

/// Why something doesn't go at all.
public enum RouteOff: Sendable, Hashable, CustomStringConvertible {
  /// The person turned it off.
  case chosen
  /// Others would have to reach Swirl through the proxy, or it only works on the local network: proxies carry neither.
  case notThroughProxy
  /// An HTTP proxy only carries connections.
  case proxyWithoutUDP
  /// The SOCKS5 proxy said no to UDP.
  case proxyRefusedUDP
  /// Looking for peers nearby would show Swirl on the local network, while everything else only goes through the VPN.
  case onlyThroughVPN

  public var description: String {
    switch self {
    case .chosen: String(localized: "It’s turned off in the privacy settings.")
    case .notThroughProxy: String(localized: "This can’t go through a proxy, so it’s off.")
    case .proxyWithoutUDP: String(localized: "This needs UDP, which an HTTP proxy can’t carry, so it’s off.")
    case .proxyRefusedUDP: String(localized: "The proxy refused UDP, so DHT, uTP and UDP trackers are off.")
    case .onlyThroughVPN: String(localized: "It would show Swirl on the local network, so it’s off while everything goes through the VPN.")
    }
  }
}

/// Why something waits.
public enum RouteWait: Error, Sendable, Hashable, CustomStringConvertible {
  /// The system hasn't said yet which networks there are.
  case lookingForNetworks
  case noVPN
  /// The VPN the person picked isn't there.
  case pickedVPNMissing(String)
  /// More than one interface could be the VPN, and nobody said which.
  case unclearVPN([String])
  case interfaceMissing(String)
  /// `.proxy` was chosen, but there's no proxy that can be used.
  case noProxy

  public var description: String {
    switch self {
    case .lookingForNetworks: return String(localized: "Looking for this device’s networks.")
    case .noVPN: return String(localized: "Waiting for the VPN. Swirl only connects through it.")
    case .pickedVPNMissing(let name): return String(localized: "Waiting for the VPN “\(name)”. Swirl only connects through it.")
    case .unclearVPN(let names):
      let list = names.joined(separator: ", ")
      return String(localized: "Any of these could be the VPN: \(list). Choose yours in the privacy settings.")
    case .interfaceMissing(let name): return String(localized: "Waiting for the network “\(name)”.")
    case .noProxy: return String(localized: "Waiting for a proxy. Set one up in the privacy settings.")
    }
  }
}

/// A decision that was ready, and the generation of its kind of traffic it was made in. Whatever is made with it has to close
/// once that generation changes, which `NetworkRouter.watch` takes care of.
public struct Route: Sendable, Hashable {
  public let kind: TrafficKind
  public let transport: Transport
  public let decision: RouteDecision
  public let generation: UInt64

  public var binding: InterfaceBinding? { decision.binding }
  public var proxy: ProxyRoute? {
    if case .proxy(let proxy) = decision { proxy } else { nil }
  }
}

/// The route changed for these kinds of traffic.
public struct RouteChange: Sendable, Hashable {
  public let generation: UInt64
  public let kinds: Set<TrafficKind>
  /// A way that was in use went away, such as the VPN. What used it was closed already, and everything waits for it.
  public let isEmergency: Bool
}

/// Whether a SOCKS5 proxy carries UDP. Only trying tells.
public enum UDPSupport: String, Sendable, Hashable, Codable {
  case unknown, works, refused
}

/// Why a connection through the route didn't happen.
public enum RouteError: Error, Sendable, Hashable, LocalizedError {
  case off(RouteOff)
  /// It waited, and the route didn't become ready in time.
  case notReady(RouteWait)
  case proxy(ProxyError)
  /// The system couldn't connect, or the connection broke, for this reason.
  case failed(String)
  case timedOut
  case closed
  /// Not a name or an address that anything can connect to.
  case badDestination
  /// The interface is there, but this connection can't be bound to it.
  case cantBind(String)
  /// Swirl's own proxy on this device couldn't start.
  case relayUnavailable
  /// It would reach this device or the local network, where this kind of traffic only goes when the person typed the address.
  case localDestination

  public var errorDescription: String? {
    switch self {
    case .off(let why): why.description
    case .notReady(let why): why.description
    case .proxy(let problem): problem.errorDescription
    case .failed(let why): String(localized: "Connection failed: \(why)")
    case .timedOut: String(localized: "Connection timed out")
    case .closed: String(localized: "Connection closed")
    case .badDestination: String(localized: "That’s not an address Swirl can connect to.")
    case .cantBind(let name): String(localized: "Swirl can’t bind this connection to “\(name)”, so it doesn’t go out.")
    case .relayUnavailable: String(localized: "Swirl couldn’t start its own proxy on this device.")
    case .localDestination: String(localized: "This leads to this device or your own network, where links from elsewhere may not go.")
    }
  }
}

/// What went wrong with a proxy, in words people can act on.
public enum ProxyError: Error, Sendable, Hashable, LocalizedError {
  /// The proxy itself can't be reached.
  case unreachable(String)
  case needsLogin
  case wrongLogin
  /// It wants a way of signing in that Swirl doesn't have, such as Digest or Kerberos.
  case unsupportedLogin
  /// It doesn't let Swirl connect there.
  case refused
  case destinationUnreachable
  case destinationRefused
  /// It took too long to answer.
  case timedOut
  /// It hung up in the middle.
  case vanished
  /// What answers isn't a proxy of this kind.
  case notAProxy
  case udpRefused
  /// TLS with an HTTPS proxy didn't come about, where Swirl does it itself (Android and Linux).
  case tls(TLSProblem)
  /// Another answer, with the proxy's code.
  case failed(Int)

  public var errorDescription: String? {
    switch self {
    case .unreachable(let why): String(localized: "Can’t reach the proxy: \(why)")
    case .needsLogin: String(localized: "The proxy asks for a name and password.")
    case .wrongLogin: String(localized: "The proxy didn’t accept the name or password.")
    case .unsupportedLogin: String(localized: "The proxy wants a kind of sign-in that Swirl doesn’t support.")
    case .refused: String(localized: "The proxy doesn’t allow that connection.")
    case .destinationUnreachable: String(localized: "The proxy couldn’t reach the server.")
    case .destinationRefused: String(localized: "The server refused the proxy’s connection.")
    case .timedOut: String(localized: "The proxy took too long to answer.")
    case .vanished: String(localized: "The proxy closed the connection.")
    case .notAProxy: String(localized: "That doesn’t answer like a proxy of this kind. Check the kind and the port.")
    case .udpRefused: String(localized: "The proxy refused UDP, so DHT, uTP and UDP trackers are off.")
    case .tls(let problem): problem.errorDescription
    case .failed(let code): String(localized: "The proxy refused with code \(code).")
    }
  }
}
