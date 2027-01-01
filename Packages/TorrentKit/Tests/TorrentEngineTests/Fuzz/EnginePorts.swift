import Foundation
@testable import TorrentCore
@testable import TorrentEngine

extension EngineFuzz {
  // MARK: UPnP

  /// What a router, or whoever answers in its place on the local network, says to UPnP: an answer to SSDP's search, its
  /// description, a SOAP answer, and the HTTP they come in, in pieces whose size the second byte says. The first byte says
  /// which. Every address that's taken is plain HTTP to the router's own address, written in numbers as everywhere else,
  /// with a path that can't break the request line; a document that declares entities isn't read, in any encoding; and an
  /// answer keeps to its limits.
  static func upnp(_ input: Data) throws {
    guard input.count >= 2 else { return }
    let kind = input[input.startIndex], step = 1 + Int(input[input.startIndex + 1] % 64)
    let rest = Data(input.dropFirst(2))
    let router = RouterURL(host: "192.168.1.1", port: 5000, path: "/upnp/rootDesc.xml")
    switch kind % 4 {
    case 0:
      guard let location = SSDP.location(in: rest) else { return }
      guard !location.isEmpty, location.count <= 512 else { throw Violation("a location of \(location.count) characters was taken") }
      for base in [nil, router] { if let url = RouterURL(location, relativeTo: base) { try check(url) } }
    case 1:
      guard let root = RouterXML.parse(rest, limit: 1 << 16) else { return }
      try checkNoEntities(rest)
      guard let device = IGDDevice(description: root, location: router) else { return }
      guard device.services.count <= 16, device.services.contains(where: { $0.kind != .firewall }) else {
        throw Violation("a description was taken with \(device.services.count) services")
      }
      for service in device.services {
        try check(service.control)
        guard RouterSocket.isSame(service.control.host, router.host) else { throw Violation("a service at \(service.control) was taken") }
      }
      for text in [device.name, device.udn].compactMap({ $0 })
      where text.unicodeScalars.count > 64 || text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
        throw Violation("a router's name is shown as \"\(text)\"")
      }
      _ = (device.connections.first?.hasAddAny, device.firewall?.igdVersion)
    case 2:
      guard let root = RouterXML.parse(rest, limit: IGDClient.answerLimit) else { return }
      try checkNoEntities(rest)
      let values = root.leaves
      if let entry = IGDClient.Entry(values) {
        guard entry.internalClient == values["NewInternalClient"], UInt16(values["NewInternalPort"] ?? "") == entry.internalPort else {
          throw Violation("a mapping was read as \(entry)")
        }
        _ = entry.isSwirls(on: "192.168.1.20")
      }
      _ = values["errorCode"].flatMap { Int($0) }
    default:
      let limit = 1 << 12
      var buffer = Data(), start = 0
      while start < rest.count {
        let end = min(start + step, rest.count)
        buffer.append(rest[start..<end])
        start = end
        guard let response = try? RouterHTTP.complete(buffer, limit: limit, isClosed: false) else { continue }
        try check(response, limit: limit)
        return
      }
      if let response = try? RouterHTTP.complete(buffer, limit: limit, isClosed: true) { try check(response, limit: limit) }
    }
  }

  /// An address on the router: in numbers as everywhere else, so that nothing on the way looks it up as a name or reads it
  /// as octal, on the router's port, and a path that can go into a request line as it is.
  private static func check(_ url: RouterURL) throws {
    guard let bytes = IPv4Bytes(url.host), url.host == bytes.map(String.init).joined(separator: "."), url.port > 0 else {
      throw Violation("a router's address was taken as \(url.host):\(url.port)")
    }
    guard url.path.hasPrefix("/"), url.path.unicodeScalars.allSatisfy({ (0x21...0x7E).contains($0.value) }) else {
      throw Violation("a router's path was taken as \"\(url.path)\"")
    }
  }

  /// A document that was read declares no entities, as XMLParser itself sees it: in UTF-16 or another encoding it reads, a
  /// search of the bytes for `<!ENTITY` misses one.
  private static func checkNoEntities(_ data: Data) throws {
    let parser = XMLParser(data: data), watcher = EntityWatcher()
    parser.shouldResolveExternalEntities = false
    parser.shouldProcessNamespaces = false
    parser.delegate = watcher
    _ = parser.parse()
    if watcher.declares { throw Violation("a document that declares entities was read") }
  }

  /// Notes whether a document declares entities.
  private final class EntityWatcher: NSObject, XMLParserDelegate {
    var declares = false
    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) { declares = true }
    func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) { declares = true }
  }

  private static func check(_ response: RouterHTTP.Response, limit: Int) throws {
    guard (100...599).contains(response.status), response.body.count <= limit, response.headers.count <= 64 else {
      throw Violation("an answer of status \(response.status) with \(response.body.count) bytes and \(response.headers.count) fields was taken")
    }
  }

  // MARK: PCP and NAT-PMP

  /// A PCP or NAT-PMP answer (RFC 6887, RFC 6886) from the router's port, the first byte says which, and the epochs of a
  /// few answers in a row. What's read has the sizes and kinds the RFCs give, and an answer's address is written as the
  /// engine writes addresses.
  static func pcp(_ input: Data) throws {
    guard let first = input.first else { return }
    let rest = Data(input.dropFirst())
    if first & 1 == 0 {
      switch PCP.parse(rest) {
      case .pcp(let response)?:
        guard rest.count >= 24, rest.count % 4 == 0, response.opcode < 0x80 else { throw Violation("a PCP answer of \(rest.count) bytes was taken") }
        if let map = response.map {
          guard response.opcode == PCP.Opcode.map.rawValue, map.nonce.count == 12, PeerAddress.numericHost(map.externalAddress) == map.externalAddress else {
            throw Violation("a PCP mapping was taken to \(map.externalAddress)")
          }
          guard let sixteen = PCP.sixteenBytes(map.externalAddress), PCP.text([UInt8](sixteen)) == map.externalAddress else {
            throw Violation("\(map.externalAddress) doesn't go back into 16 bytes")
          }
        }
      case .onlyNATPMP?, nil:
        break
      }
    } else if let response = NATPMP.parse(rest) {
      guard rest.count >= 8, response.opcode < 0x80 else { throw Violation("a NAT-PMP answer of \(rest.count) bytes was taken") }
      if let address = response.externalAddress, IPv4Bytes(address) == nil { throw Violation("a NAT-PMP answer was taken with the address \(address)") }
      if response.isSuccess, response.opcode == 1 || response.opcode == 2, response.internalPort == nil || response.lifetime == nil {
        throw Violation("a NAT-PMP mapping was taken without its ports")
      }
    }
    // The server's clock in answers that come one second apart: whatever it says, the watch only answers.
    var watch = EpochWatch()
    let start = ContinuousClock.now
    var bytes = Bytes(rest)
    for second in 0..<min(bytes.remaining / 4, 16) { _ = watch.lostState(epoch: bytes.uint32(), at: start + .seconds(second)) }
  }

  static var upnpSeeds: [Data] {
    let description = """
      <?xml version="1.0"?><root xmlns="urn:schemas-upnp-org:device-1-0"><URLBase>http://192.168.1.1:5000/</URLBase><device>\
      <deviceType>urn:schemas-upnp-org:device:InternetGatewayDevice:2</deviceType><friendlyName>Home\u{7}Router</friendlyName><UDN>uuid:1</UDN>\
      <deviceList><device><serviceList><service><serviceType>urn:schemas-upnp-org:service:WANIPConnection:2</serviceType>\
      <controlURL>ctl/IPConn</controlURL></service><service><serviceType>urn:schemas-upnp-org:service:WANIPv6FirewallControl:1</serviceType>\
      <controlURL>/ctl/IP6FCtl</controlURL></service><service><serviceType>urn:schemas-upnp-org:service:WANPPPConnection:1</serviceType>\
      <controlURL>http://203.0.113.9/ctl</controlURL></service></serviceList></device></deviceList></device></root>
      """
    let soap = """
      <?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body>\
      <u:GetSpecificPortMappingEntryResponse xmlns:u="urn:schemas-upnp-org:service:WANIPConnection:1"><NewInternalPort>6881</NewInternalPort>\
      <NewInternalClient>192.168.1.20</NewInternalClient><NewEnabled>1</NewEnabled><NewPortMappingDescription>Swirl 6881 TCP</NewPortMappingDescription>\
      <NewLeaseDuration>3600</NewLeaseDuration></u:GetSpecificPortMappingEntryResponse></s:Body></s:Envelope>
      """
    let fault = """
      <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><s:Fault><faultcode>s:Client</faultcode><detail>\
      <UPnPError xmlns="urn:schemas-upnp-org:control-1-0"><errorCode>718</errorCode><errorDescription>ConflictInMappingEntry</errorDescription>\
      </UPnPError></detail></s:Fault></s:Body></s:Envelope>
      """
    return [
      Data([0, 0])
        + Data("HTTP/1.1 200 OK\r\nCACHE-CONTROL: max-age=120\r\nST: urn:schemas-upnp-org:device:InternetGatewayDevice:1\r\n".utf8)
        + Data("LOCATION: http://192.168.1.1:5000/rootDesc.xml\r\n\r\n".utf8),
      Data([0, 0]) + Data("HTTP/1.1 200 OK\r\nLocation:   /desc.xml?x=1 \r\n\r\n".utf8),
      Data([1, 0]) + Data(description.utf8),
      Data([2, 0]) + Data(soap.utf8),
      Data([2, 0]) + Data(fault.utf8),
      Data([3, 7]) + Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\n<a/>\r\n0\r\n\r\n".utf8),
      Data([3, 63]) + Data("HTTP/1.0 500 Internal Server Error\r\nContent-Length: 4\r\n\r\n<x/>".utf8),
      Data([3, 0]) + Data("HTTP/1.1 200 OK\r\nServer: x\r\n\r\nno length, until the end".utf8),
    ]
  }

  static var pcpSeeds: [Data] {
    var map = Data([2, 0x81, 0, 0])
    map.appendBE(UInt32(7200))
    map.appendBE(UInt32(1234))
    map.append(Data(count: 12))
    map.append(Data(repeating: 0x5A, count: 12) + Data([6, 0, 0, 0, 0x1A, 0xE1, 0x1A, 0xE1]))
    map.append(Data(count: 10) + Data([0xFF, 0xFF, 203, 0, 113, 9]))
    var six = map
    six.replaceSubrange((six.count - 16)..<six.count, with: [0x20, 0x01, 0x0D, 0xB8] + [UInt8](repeating: 0, count: 11) + [7])
    var natpmp = Data([0, 0x80, 0, 0])
    natpmp.appendBE(UInt32(1234))
    natpmp.append(contentsOf: [203, 0, 113, 9])
    var mapping = Data([0, 0x82, 0, 0])
    mapping.appendBE(UInt32(1235))
    mapping.appendBE(UInt16(6881))
    mapping.appendBE(UInt16(6881))
    mapping.appendBE(UInt32(7200))
    return [Data([0]) + map, Data([0]) + six, Data([0, 0, 0x80, 0, 1]), Data([1]) + natpmp, Data([1]) + mapping, Data([1, 0, 0x82, 0, 3, 0, 0, 0, 1])]
  }
}
