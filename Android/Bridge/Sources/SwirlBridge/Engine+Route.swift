#if os(Android)
import Android
#elseif os(Linux)
import Glibc
#endif
import Foundation
import NetworkRoute
import TorrentEngine

/// The route on Android. Only Kotlin knows the networks and which one is the VPN, so it reports all of them with their
/// handles (`route.networks`), and the engine binds every socket to the handle the route names. The `route` event says what each
/// kind of traffic may do now: the privacy page shows it, and Kotlin's own connections follow it (system/RouteNetwork.kt).
extension Engine {
  static func isRouteMethod(_ name: String) -> Bool { name.hasPrefix("route.") }

  /// At most this many networks are taken from Kotlin, each with at most this many addresses.
  static let networkLimit = 16
  static let addressLimit = 16

  func routeCall(_ method: String, _ a: Arguments) async throws -> Any? {
    switch method {
    case "route.networks":
      route.router.updateInterfaces(try Self.networks(a))
      route.refresh()
    case "route.setProxy":
      let value = a.values["proxy"]
      let proxy: ProxyServer? = try value == nil || value is NSNull ? nil : JSON.decode(ProxyServer.self, value)
      try await route.setProxy(proxy, password: a.optionalText("password"))
    case "route.useInterface":
      // The engine remembers it by more than its name, which only it can read from what Android said.
      let name = try a.text("name")
      guard let found = route.overview.interfaces.first(where: { $0.name == name }) else { throw BridgeError.missing("name") }
      settings.route.everything = .interface(InterfaceIdentity(found))
    case "route.pickVPN":
      let name = a.optionalText("name")
      route.pickVPN(name.flatMap { name in route.overview.candidates.first { $0.name == name } })
    case "route.addException":
      var rules = settings.route
      if let problem = rules.addException(try a.text("text")) { throw RouteProblem(errorDescription: problem.description) }
      settings.route = rules
    case "route.test": route.test()
    case "route.stopTest": route.stopTest()
    case "route.relay":
      // For Kotlin's own connections through the proxy. The password is made at each start of the relay and is never logged.
      guard let kind = TrafficKind(rawValue: try a.text("kind")) else { throw BridgeError.missing("kind") }
      let access = try await LocalRelay.shared.access(for: kind)
      return ["port": Int(access.port), "username": access.username, "password": access.password] as JSON.Object
    default: throw BridgeError.unknownMethod(method)
    }
    return nil
  }

  /// What Kotlin says about its networks, within limits: the names Android gives, the system's word on which is a VPN, the
  /// addresses, and the handle that sockets and name lookups are bound with.
  static func networks(_ a: Arguments) throws -> [DeviceInterface] {
    let list = try JSON.decode([DeviceInterface].self, a.values["networks"] ?? [Any]())
    return list.prefix(networkLimit).compactMap { network in
      guard !network.name.isEmpty, network.name.utf8.count < 64, network.networkHandle != nil else { return nil }
      var network = network
      network.addresses = Array(network.addresses.prefix(addressLimit))
      if network.index <= 0 { network.index = Int(if_nametoindex(network.name)) }
      return network
    }
  }

  /// The `route` event: the way of each kind of traffic, what waits or is off and why, the VPN, the interfaces, and the Test.
  /// Everything in it is in the person's language.
  var routeState: JSON.Object {
    let overview = route.overview
    let rules = settings.route
    var state: JSON.Object = [
      "lines": overview.lines.map { line in
        ["group": line.group.rawValue, "name": line.group.name, "summary": line.summary, "isWaiting": line.isWaiting, "isOff": line.isOff] as JSON.Object
      },
      "ways": Dictionary(uniqueKeysWithValues: overview.decisions.map { ($0.key.rawValue, Self.way($0.value)) }),
      "groups": TrafficGroup.allCases.map { group in
        ["id": group.rawValue, "name": group.name, "kinds": group.kinds.map { ["id": $0.rawValue, "name": $0.name] as JSON.Object }] as JSON.Object
      },
      "interfaces": overview.interfaces.map(Self.interface),
      "candidates": overview.candidates.map(Self.interface),
      "hasPassword": route.hasPassword,
      "passwordProblem": route.passwordProblem != nil,
      // The same two under names that remote control passes on: it takes out every member that's named like a password.
      "savedLogin": route.hasPassword,
      "loginUnreadable": route.passwordProblem != nil,
      "isTesting": route.isTesting,
      "proxyProblems": rules.proxy?.problems.map(\.description) ?? [],
      "outsideVPN": rules.kindsOutsideVPN.map(\.name),
    ]
    switch overview.vpn {
    case .success(let found): state["vpn"] = Self.interface(found)
    case .failure(let why): state["vpnProblem"] = why.description
    }
    if let message = overview.waitingMessage { state["waiting"] = message }
    // Why everything waits. Kotlin adds that transfers go on by themselves, in its own words.
    if let why = route.emergency { state["emergency"] = why }
    if let report = route.report {
      state["report"] = JSON.object([
        "kind": route.testedKind?.rawValue, "delay": report.milliseconds, "address": report.address?.description, "udp": report.udp.summary,
        "udpWorks": report.udp.works, "problem": report.problem,
      ])
    }
    return state
  }

  private static func way(_ decision: RouteDecision) -> JSON.Object {
    switch decision {
    case .direct: return ["way": "direct"]
    case .interface(let binding): return JSON.object(["way": "interface", "interface": binding.name, "network": binding.interface.networkHandle])
    case .proxy(let proxy):
      return JSON.object(["way": "proxy", "interface": proxy.binding?.name, "network": proxy.binding?.interface.networkHandle])
    case .off(let why): return ["way": "off", "message": why.description]
    case .waiting(let why): return ["way": "waiting", "message": why.description]
    }
  }

  private static func interface(_ interface: DeviceInterface) -> JSON.Object {
    JSON.object(["name": interface.name, "title": interface.title, "isVPN": interface.vpnEvidence != .none, "network": interface.networkHandle])
  }
}

/// Why the route's settings didn't take something, in words people can read.
struct RouteProblem: LocalizedError {
  let errorDescription: String?
}
