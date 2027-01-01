import Foundation

/// The engine's settings for opening the listening port on the router.
public struct PortMappingSettings: Sendable, Codable, Hashable {
  /// Asks the router to open the listening port, by PCP, NAT-PMP or UPnP. Off unless the app turns it on, so that nothing
  /// opens a port on a router by itself, such as a test.
  public var isEnabled = false
  /// While Swirl may only use the VPN, asks the VPN's own server by NAT-PMP instead, as some VPN services allow. Swirl then
  /// listens on the port the VPN opens.
  public var allowsInsideVPN = false

  public init(isEnabled: Bool = false, allowsInsideVPN: Bool = false) {
    self.isEnabled = isEnabled
    self.allowsInsideVPN = allowsInsideVPN
  }
}

/// Whether port forwarding may open the listening port on a router now, as `NetworkFactory.portMappingPermission()` says.
enum PortMappingPermission: Sendable, Equatable {
  /// Yes, and only through this interface if there's one, such as the VPN's.
  case allowed(onlyThrough: NetworkInterface?)
  /// No, and why, in words people can read.
  case notAllowed(String)
}

/// The ways of asking a router to open a port, in the order they're tried.
public enum PortMappingProtocol: String, Sendable, Codable, Hashable, CaseIterable {
  /// RFC 6887, for IPv4 and for IPv6 firewalls.
  case pcp
  /// RFC 6886, PCP's predecessor on the same port.
  case natPMP
  /// UPnP Internet Gateway Device, versions 1 and 2.
  case upnp

  public var name: String {
    switch self {
    case .pcp: "PCP"
    case .natPMP: "NAT-PMP"
    case .upnp: "UPnP"
    }
  }
}

/// How the router was found for UPnP.
public enum PortMappingDiscovery: String, Sendable, Codable, Hashable {
  /// It answered a search on the local network (SSDP multicast).
  case search
  /// It was asked directly, at its own address, because a search by multicast isn't possible or found nothing.
  case direct
}

/// Whether others reach this device over IPv6 on the listening port.
public enum PortMappingIPv6: String, Sendable, Codable, Hashable {
  /// The router's firewall lets them in, because Swirl asked it to.
  case open
  /// The router said it has no firewall that would keep them out.
  case unfiltered
  /// The router has IPv6, but didn't open its firewall.
  case closed
}

/// What keeps the port from being opened, in words people can act on.
public enum PortMappingProblem: Sendable, Hashable {
  /// No router was found on this network.
  case noRouter
  /// Mobile networks don't let anyone open ports.
  case mobileData
  /// Swirl may only use the VPN, and opening the port on the router would show the real address.
  case onlyThroughVPN
  /// The system sends everything through a VPN, which the router at home can't open a port in.
  case vpnInUse
  /// The network settings don't allow it, and why.
  case notAllowed(String)
  /// The router answered none of PCP, NAT-PMP and UPnP.
  case noAnswer
  /// The router knows the way, but doesn't let this device use it.
  case refused(PortMappingProtocol)
  /// The router has no room for another open port.
  case routerFull
  /// The router has no connection to the internet itself.
  case routerOffline
  /// Every port Swirl tried is used by another device.
  case portsTaken
  /// The router answered something Swirl can't use, with its code.
  case broken(PortMappingProtocol, Int)
  /// The VPN didn't answer NAT-PMP: it doesn't open ports, or not this way.
  case vpnNoAnswer

  /// What happened.
  public var description: String {
    switch self {
    case .noRouter: String(localized: "No router was found on this network.")
    case .mobileData: String(localized: "Mobile networks don’t let devices open ports.")
    case .onlyThroughVPN: String(localized: "Swirl only uses the VPN, and opening the port on your router would show your real address.")
    case .vpnInUse: String(localized: "Everything goes through a VPN, so your router can’t open a port for Swirl.")
    case .notAllowed(let why): why
    case .noAnswer: String(localized: "The router didn’t answer PCP, NAT-PMP or UPnP.")
    case .refused(let method): String(localized: "The router turned down the request by \(method.name).")
    case .routerFull: String(localized: "The router has no room for another open port.")
    case .routerOffline: String(localized: "The router isn’t connected to the internet itself.")
    case .portsTaken: String(localized: "Other devices use every port Swirl tried.")
    case .broken(let method, let code): String(localized: "The router gave an answer by \(method.name) that Swirl can’t use (code \(code)).")
    case .vpnNoAnswer: String(localized: "The VPN didn’t answer NAT-PMP, so it doesn’t open ports this way.")
    }
  }

  /// What to do about it, often in the router's settings.
  public var advice: String {
    switch self {
    case .noRouter, .routerOffline: String(localized: "Swirl tries again when the network changes.")
    case .mobileData: String(localized: "Others can still reach Swirl over IPv6 where the network has it.")
    case .onlyThroughVPN, .vpnInUse:
      String(localized: "If your VPN service opens ports by NAT-PMP, allow Swirl to ask it. Otherwise open a port in your VPN account and enter it as the port.")
    case .notAllowed: String(localized: "Swirl still connects to others. Change the network settings if others should reach Swirl.")
    case .noAnswer, .refused:
      String(localized: "Turn on UPnP or NAT-PMP in your router’s settings, often under “Port Forwarding” or “Sharing”, and allow it for this device. Or forward the port there by hand, for TCP and UDP.")
    case .routerFull: String(localized: "Remove port forwardings you no longer need in your router’s settings.")
    case .portsTaken: String(localized: "Choose another port, or remove old port forwardings in your router’s settings.")
    case .broken: String(localized: "Update the router’s software, or forward the port in its settings by hand, for TCP and UDP.")
    case .vpnNoAnswer: String(localized: "Open a port in your VPN account instead, and enter it as the port.")
    }
  }
}

/// Why an open port on this router may still not be enough.
public enum PortMappingNotice: Sendable, Hashable {
  /// The router's own address outside is on a local network: another router sits between it and the internet.
  case anotherRouter(String)
  /// The provider shares one public address between several customers (RFC 6598, 100.64.0.0/10). `ipv6` is what the router
  /// said about IPv6, which is the way others could still come in: nil where this device has no IPv6 that others could use.
  case sharedAddress(String, ipv6: PortMappingIPv6?)

  public var description: String {
    switch self {
    case .anotherRouter(let address):
      String(
        localized:
          "The router’s outside address \(address) is itself on a local network, so another router sits in front of it. Open the port there too, or put one of them in bridge mode."
      )
    case .sharedAddress(let address, .open), .sharedAddress(let address, .unfiltered):
      String(
        localized:
          "Your provider shares the outside address \(address) with other customers, so nobody can reach this port from the internet. Others can still reach Swirl over IPv6, and Swirl still connects to them."
      )
    case .sharedAddress(let address, .closed):
      String(
        localized:
          "Your provider shares the outside address \(address) with other customers, so nobody can reach this port from the internet. The router’s IPv6 firewall keeps others out too, but Swirl still connects to them."
      )
    case .sharedAddress(let address, nil):
      String(
        localized:
          "Your provider shares the outside address \(address) with other customers, so nobody can reach this port from the internet. There’s no IPv6 here that others could use instead, but Swirl still connects to them."
      )
    }
  }
}

/// What port forwarding does now, for every app.
public struct PortMappingStatus: Sendable, Hashable {
  public enum Phase: String, Sendable, Codable, Hashable {
    /// Turned off in the settings.
    case off
    /// No transfer runs, so nothing has to be open.
    case idle
    /// It may not open anything here: `problem` says why.
    case blocked
    /// Looking for the router, or asking it.
    case working
    /// The router keeps the port open.
    case open
    /// It didn't work. `problem` says why, and it's tried again at `nextTry`.
    case failed
  }

  public var phase: Phase = .off
  /// What opened the port, or what was tried last.
  public var method: PortMappingProtocol?
  /// UPnP IGD's version, 1 or 2.
  public var upnpVersion: Int?
  /// How the router was found for UPnP.
  public var foundBy: PortMappingDiscovery?
  /// The router's name as it gives it, if it does.
  public var routerName: String?
  /// The router's address on the local network.
  public var routerAddress: String?
  /// The router's address on the internet, as it says.
  public var outsideAddress: String?
  /// The port others connect to, on the router: for TCP, and for UDP if that's another.
  public var outsidePort: UInt16?
  public var outsideUDPPort: UInt16?
  /// Swirl's own listening port, which the router forwards to.
  public var localPort: UInt16 = 0
  public var hasTCP = false
  public var hasUDP = false
  /// IPv6, where this device has an address that others can reach.
  public var ipv6: PortMappingIPv6?
  /// When the router is asked again. Nil for a mapping the router keeps until Swirl removes it.
  public var renewsAt: Date?
  /// The router only keeps mappings for good, so Swirl removes them when it quits.
  public var isPermanent = false
  /// Inside the VPN, by NAT-PMP, rather than on the router.
  public var isInsideVPN = false
  public var problem: PortMappingProblem?
  public var notice: PortMappingNotice?
  /// When it's tried again after a failure.
  public var nextTry: Date?

  public init() {}

  /// One line for the status row.
  public var summary: String {
    switch phase {
    case .off: return String(localized: "Off")
    case .idle: return String(localized: "Opens the port while a transfer runs.")
    case .blocked: return problem?.description ?? String(localized: "Not open")
    case .working: return String(localized: "Asking the router…")
    case .open:
      let way = methodName ?? ""
      if isInsideVPN { return String(localized: "Open in the VPN by \(way)") }
      return String(localized: "Open on the router by \(way)")
    case .failed: return String(localized: "Not open")
    }
  }

  /// The protocol with UPnP's version, such as "UPnP IGD 2".
  public var methodName: String? {
    guard let method else { return nil }
    if method == .upnp, let upnpVersion { return "UPnP IGD \(upnpVersion)" }
    return method.name
  }

  /// The outside address with its port, as others reach Swirl, such as "203.0.113.7:51413".
  public var outsideEndpoint: String? {
    guard let outsidePort else { return nil }
    let port = String(outsidePort)
    guard let outsideAddress, !outsideAddress.isEmpty else { return port }
    return outsideAddress.contains(":") ? "[\(outsideAddress)]:\(port)" : "\(outsideAddress):\(port)"
  }

  /// Which transports are open, such as "TCP and UDP", with UDP's port where it's another.
  public var transports: String? {
    switch (hasTCP, hasUDP) {
    case (true, true):
      if let outsideUDPPort, outsideUDPPort != outsidePort { return String(localized: "TCP, and UDP on port \(Int(outsideUDPPort))") }
      return String(localized: "TCP and UDP")
    case (true, false): return String(localized: "Only TCP")
    case (false, true): return String(localized: "Only UDP")
    case (false, false): return nil
    }
  }

  /// What to do when it isn't open, or why an open port may still not be enough. Nil when there's nothing to say.
  public var details: String? {
    switch phase {
    case .blocked: return problem?.advice
    case .failed: return problem.map { $0.description + " " + $0.advice }
    case .open: return notice?.description
    case .off, .idle, .working: return nil
    }
  }

  /// Whether the choice to ask the VPN for a port matters now: Swirl only uses a VPN, or the system sends everything through one.
  public var showsVPNChoice: Bool { isInsideVPN || problem == .onlyThroughVPN || problem == .vpnInUse || problem == .vpnNoAnswer }

  /// IPv6 in words, where it applies.
  public var ipv6Summary: String? {
    switch ipv6 {
    case .open: String(localized: "Open in the router’s firewall")
    case .unfiltered: String(localized: "The router lets everyone in")
    case .closed: String(localized: "Closed by the router’s firewall")
    case nil: nil
    }
  }
}
