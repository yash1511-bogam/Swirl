import Foundation
import TorrentEngine

extension Engine {
  /// `portMapping.retry`: asks the router again at once to open the listening port. What it does comes with every `update`,
  /// as `statistics.portMapping`.
  func portMappingCall(_ method: String, _ a: Arguments) async throws -> Any? {
    switch method {
    case "portMapping.retry":
      store.retryPortMapping()
      return nil
    default: throw BridgeError.unknownMethod(method)
    }
  }
}

extension JSON {
  /// Port forwarding's status, with its words in the person's language.
  static func portMapping(_ p: PortMappingStatus) -> Object {
    object([
      "phase": p.phase.rawValue, "method": p.methodName, "protocol": p.method?.rawValue, "upnpVersion": p.upnpVersion, "foundBy": p.foundBy?.rawValue,
      "routerName": p.routerName, "routerAddress": p.routerAddress, "outsideAddress": p.outsideAddress, "outsidePort": p.outsidePort.map { Int($0) },
      "outsideUDPPort": p.outsideUDPPort.map { Int($0) }, "localPort": Int(p.localPort), "hasTCP": p.hasTCP, "hasUDP": p.hasUDP, "ipv6": p.ipv6?.rawValue,
      "renewsAt": p.renewsAt?.timeIntervalSince1970, "isPermanent": p.isPermanent, "isInsideVPN": p.isInsideVPN, "summary": p.summary,
      "details": p.details, "endpoint": p.outsideEndpoint, "transports": p.transports, "ipv6Summary": p.ipv6Summary, "showsVPNChoice": p.showsVPNChoice,
      "nextTry": p.nextTry?.timeIntervalSince1970,
    ])
  }
}
