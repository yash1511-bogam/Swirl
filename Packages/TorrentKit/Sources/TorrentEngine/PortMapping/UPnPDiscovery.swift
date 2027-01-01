import Foundation
import Network
import Synchronization

/// Finds the router's UPnP Internet Gateway Device (IGD 1 and 2): a search with SSDP, and its description, loaded only from
/// the router that answered, which has to be the network's own. Nothing that comes back is trusted beyond its limits.
enum UPnPDiscovery {
  /// What's searched for: the device of either version, and the services that open ports, which some routers only answer to.
  static let searchTargets = [
    "urn:schemas-upnp-org:device:InternetGatewayDevice:2", "urn:schemas-upnp-org:device:InternetGatewayDevice:1",
    "urn:schemas-upnp-org:service:WANIPConnection:2", "urn:schemas-upnp-org:service:WANIPConnection:1",
    "urn:schemas-upnp-org:service:WANPPPConnection:1",
  ]

  /// Where routers that don't answer a search usually keep their description: miniupnpd (OpenWrt, pfSense and many brands),
  /// AVM's FRITZ!Box, TP-Link, and Realtek's own.
  static let knownDescriptions: [(port: UInt16, path: String)] = [
    (5000, "/rootDesc.xml"), (49000, "/igd2desc.xml"), (49000, "/igddesc.xml"), (1900, "/igd.xml"), (2189, "/rootDesc.xml"),
    (52869, "/picsdesc.xml"), (49152, "/rootDesc.xml"),
  ]

  static let descriptionLimit = 128 * 1024

  struct Found: Sendable {
    var device: IGDDevice
    var foundBy: PortMappingDiscovery
  }

  /// Looks for the IGD on `router`, by searching and then at the usual places. Nil if there's none.
  static func find(router: String, environment: PortMappingEnvironment, factory: NetworkFactory) async -> Found? {
    let answers = Locked<[String]>([])
    let arrived = ChangeSignal()
    let made: (UDPSocket, NetworkDecision.Route)
    do {
      made = try factory.routerSocket(family: .ipv4, source: nil) { data, from in
        // Only the network's own router may answer: anyone else on the network could pretend to be one.
        guard RouterSocket.isSame(from.host, router), let location = SSDP.location(in: data) else { return }
        let isNew = answers.withLock { answers -> Bool in
          guard !answers.contains(location), answers.count < 8 else { return false }
          answers.append(location)
          return true
        }
        if isNew { arrived.signal() }
      }
    } catch {
      return nil
    }
    let (socket, route) = made
    defer { socket.close() }
    var canSearch = false
    let group = PeerAddress(host: environment.ssdpGroup, port: environment.ssdpPort), direct = PeerAddress(host: router, port: environment.ssdpPort)
    let timing = environment.timing
    // A description that couldn't be loaded isn't loaded again: each try can take the whole time limit.
    var tried = Set<String>()
    for round in 0..<2 {
      for target in searchTargets {
        // A search of the whole network needs multicast, which iOS only allows with Apple's permission. The router itself is
        // asked as well, which UPnP 1.1 allows and which needs no such permission.
        if round == 0 || canSearch {
          let search = SSDP.search(target, host: group.description, wait: 2)
          if factory.send(search, to: group, traffic: .portMapping, isPrivate: nil, through: socket, madeFor: route) == .sent { canSearch = true }
        }
        let ask = SSDP.search(target, host: direct.description, wait: nil)
        _ = factory.send(ask, to: direct, traffic: .portMapping, isPrivate: nil, through: socket, madeFor: route)
      }
      let deadline = ContinuousClock.now + (round == 0 ? timing.searchTime / 3 : timing.searchTime * 2 / 3)
      while !Task.isCancelled {
        let generation = arrived.generation
        for location in answers.withLock({ $0 }) where !tried.contains(location) {
          tried.insert(location)
          guard let url = RouterURL(location), RouterSocket.isSame(url.host, router) else { continue }
          if let device = await description(at: url, environment: environment, factory: factory) {
            return Found(device: device, foundBy: canSearch ? .search : .direct)
          }
        }
        let left = deadline - .now
        guard left > .zero else { break }
        await arrived.wait(after: generation, atMost: left)
      }
    }
    // Some routers answer no search at all, or not to this device. Their description is often in one of a few places.
    for known in environment.knownDescriptions where !Task.isCancelled {
      let url = RouterURL(host: router, port: known.port, path: known.path)
      if let device = await description(at: url, environment: environment, factory: factory, quickly: true) {
        return Found(device: device, foundBy: .direct)
      }
    }
    return nil
  }

  /// Loads and reads a description. Nil if it can't be loaded, isn't one, or names no service that opens ports.
  static func description(at url: RouterURL, environment: PortMappingEnvironment, factory: NetworkFactory, quickly: Bool = false) async
    -> IGDDevice?
  {
    let timeout = quickly ? min(environment.timing.httpTimeout, .seconds(2)) : environment.timing.httpTimeout
    guard
      let response = try? await RouterHTTP.send(
        "GET", url, headers: [("Accept", "text/xml, application/xml")], body: Data(), limit: descriptionLimit, timeout: timeout, factory: factory),
      response.status == 200, let root = RouterXML.parse(response.body, limit: descriptionLimit)
    else { return nil }
    return IGDDevice(description: root, location: url)
  }
}

/// SSDP's messages (UPnP Device Architecture 1.1 and 2.0).
enum SSDP {
  /// A search. `wait` is MX, the seconds a device may wait before it answers a search of the whole network; a search of
  /// one device has none.
  static func search(_ target: String, host: String, wait: Int?) -> Data {
    var lines = ["M-SEARCH * HTTP/1.1", "HOST: \(host)", "MAN: \"ssdp:discover\""]
    if let wait { lines.append("MX: \(wait)") }
    lines += ["ST: \(target)", "USER-AGENT: \(RouterHTTP.userAgent)", "", ""]
    return Data(lines.joined(separator: "\r\n").utf8)
  }

  /// The description's address in an answer to a search, or nil if it isn't one.
  static func location(in data: Data) -> String? {
    guard data.count <= 2048, let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else { return nil }
    // A line ends in CR LF, which Swift reads as one character: comparing with "\n" alone would find no line at all.
    let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    guard let first = lines.first, first.uppercased().hasPrefix("HTTP/1."), first.split(separator: " ").dropFirst().first == "200" else { return nil }
    for line in lines.dropFirst().prefix(32) {
      guard let colon = line.firstIndex(of: ":") else { continue }
      if line[..<colon].trimmingCharacters(in: .whitespaces).lowercased() == "location" {
        let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        return value.isEmpty || value.count > 512 ? nil : value
      }
    }
    return nil
  }
}

/// An address on a router: plain HTTP to a numeric address, which is all UPnP needs and all Swirl allows. Names are never
/// looked up, and nothing else, such as a user name, is taken.
struct RouterURL: Sendable, Hashable, CustomStringConvertible {
  var host: String
  var port: UInt16
  /// From the first `/`, with a query if there is one.
  var path: String

  init(host: String, port: UInt16, path: String) {
    self.host = host
    self.port = port
    self.path = path
  }

  /// Reads an address, absolute or relative to `base`. Nil for anything else than `http` to a numeric IPv4 address.
  init?(_ text: String, relativeTo base: RouterURL? = nil) {
    let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty, text.count <= 1024, !text.unicodeScalars.contains(where: { $0.value < 0x21 || $0.value > 0x7E }) else { return nil }
    if text.lowercased().hasPrefix("http://") {
      let rest = text.dropFirst(7)
      let authority = rest.prefix { $0 != "/" && $0 != "?" }
      guard !authority.contains("@") else { return nil }
      let parts = authority.split(separator: ":", omittingEmptySubsequences: false)
      // Written as numbers are everywhere, so that one such as 010.0.0.1 is never looked up as a name, or read as octal, on the way.
      guard parts.count <= 2, let bytes = parts.first.flatMap({ IPv4Bytes(String($0)) }) else { return nil }
      let host = bytes.map(String.init).joined(separator: ".")
      var port: UInt16 = 80
      if parts.count == 2 {
        guard let value = UInt16(parts[1]), value > 0 else { return nil }
        port = value
      }
      let path = String(rest.dropFirst(authority.count))
      self.init(host: host, port: port, path: path.isEmpty ? "/" : (path.hasPrefix("/") ? path : "/" + path))
    } else {
      // An address that starts with two slashes names another host.
      guard let base, !text.contains("://"), !text.hasPrefix("//") else { return nil }
      if text.hasPrefix("/") {
        self.init(host: base.host, port: base.port, path: text)
      } else {
        // Relative to the folder of the base, as browsers read it.
        let folder = base.path.prefix { $0 != "?" }
        let directory = folder.lastIndex(of: "/").map { String(folder[...$0]) } ?? "/"
        self.init(host: base.host, port: base.port, path: directory + text)
      }
    }
  }

  var address: PeerAddress { PeerAddress(host: host, port: port) }
  var description: String { "http://\(host):\(port)\(path)" }
}

/// What a router's description says: its name, and the services that open ports or its IPv6 firewall, with their control
/// addresses on the router itself.
struct IGDDevice: Sendable, Hashable {
  var name: String?
  var udn: String?
  var location: RouterURL
  var services: [IGDService]

  /// Reads a description. Nil if it names no service that opens ports. Control addresses elsewhere than the router that sent
  /// it are left out.
  init?(description root: RouterNode, location: RouterURL) {
    self.location = location
    let base = root.first("URLBase").flatMap { RouterURL($0.text, relativeTo: location) }.flatMap { RouterSocket.isSame($0.host, location.host) ? $0 : nil }
    let device = root.first("device")
    name = device?.child("friendlyName").map(\.text).map(IGDDevice.printable).flatMap { $0.isEmpty ? nil : $0 }
    udn = device?.child("UDN").map(\.text).map(IGDDevice.printable)
    var found: [IGDService] = []
    for node in root.all("service") where found.count < 16 {
      guard let type = node.child("serviceType")?.text.trimmingCharacters(in: .whitespacesAndNewlines), let kind = IGDService.Kind(type),
        let control = node.child("controlURL").flatMap({ RouterURL($0.text, relativeTo: base ?? location) }),
        RouterSocket.isSame(control.host, location.host)
      else { continue }
      found.append(IGDService(type: type, kind: kind, control: control))
    }
    guard found.contains(where: { $0.kind != .firewall }) else { return nil }
    services = found
  }

  /// The services that open ports, the best first: WANIPConnection 2, then 1, then WANPPPConnection.
  var connections: [IGDService] {
    services.filter { $0.kind != .firewall }.sorted { $0.rank > $1.rank }
  }

  var firewall: IGDService? { services.first { $0.kind == .firewall } }

  /// A name to show: printable, short.
  static func printable(_ text: String) -> String {
    String(text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(64).map(Character.init))
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

struct IGDService: Sendable, Hashable {
  enum Kind: Sendable, Hashable {
    case ipConnection(version: Int)
    case pppConnection
    /// IGD 2's WANIPv6FirewallControl, which opens IPv6 pinholes.
    case firewall

    init?(_ type: String) {
      let lower = type.lowercased()
      if lower.hasPrefix("urn:schemas-upnp-org:service:wanipconnection:") {
        self = .ipConnection(version: Int(lower.split(separator: ":").last ?? "") ?? 1)
      } else if lower.hasPrefix("urn:schemas-upnp-org:service:wanpppconnection:") {
        self = .pppConnection
      } else if lower.hasPrefix("urn:schemas-upnp-org:service:wanipv6firewallcontrol:") {
        self = .firewall
      } else {
        return nil
      }
    }
  }

  var type: String
  var kind: Kind
  var control: RouterURL

  var rank: Int {
    switch kind {
    case .ipConnection(let version): version >= 2 ? 3 : 2
    case .pppConnection: 1
    case .firewall: 0
    }
  }

  /// IGD 2's connection service has AddAnyPortMapping, which never takes another device's port.
  var hasAddAny: Bool {
    if case .ipConnection(let version) = kind { return version >= 2 }
    return false
  }

  var igdVersion: Int { hasAddAny ? 2 : 1 }
}

// MARK: XML

/// An element of a document from a router, with its own text and its children. Names are without their prefix.
struct RouterNode: Sendable, Hashable {
  var name: String
  var text = ""
  var children: [RouterNode] = []

  func child(_ name: String) -> RouterNode? { children.first { $0.name.caseInsensitiveCompare(name) == .orderedSame } }

  /// The first element of that name here or below, depth first.
  func first(_ name: String) -> RouterNode? {
    if self.name.caseInsensitiveCompare(name) == .orderedSame { return self }
    for child in children { if let found = child.first(name) { return found } }
    return nil
  }

  /// Every element of that name here or below.
  func all(_ name: String) -> [RouterNode] {
    var found: [RouterNode] = []
    if self.name.caseInsensitiveCompare(name) == .orderedSame { found.append(self) }
    for child in children { found += child.all(name) }
    return found
  }

  /// The text of every element without children, by name, the first of each: what a SOAP answer says.
  var leaves: [String: String] {
    var result: [String: String] = [:]
    func walk(_ node: RouterNode) {
      if node.children.isEmpty {
        if result[node.name] == nil { result[node.name] = node.text.trimmingCharacters(in: .whitespacesAndNewlines) }
      } else {
        node.children.forEach(walk)
      }
    }
    walk(self)
    return result
  }
}

/// Reads XML from routers with `XMLParser`, which loads nothing from outside. A document that declares a DOCTYPE or
/// entities is refused before it's read, and the number of elements, their depth and their text have limits.
enum RouterXML {
  static let elementLimit = 4096, depthLimit = 32, textLimit = 4096

  static func parse(_ data: Data, limit: Int) -> RouterNode? {
    guard data.count <= limit, !declaresEntities(data) else { return nil }
    let parser = XMLParser(data: data)
    parser.shouldResolveExternalEntities = false
    parser.shouldProcessNamespaces = false
    let reader = RouterXMLReader()
    parser.delegate = reader
    guard parser.parse(), !reader.failed, let root = reader.root else { return nil }
    return root
  }

  /// Whether `<!DOCTYPE` or `<!ENTITY` appears anywhere, in any case.
  static func declaresEntities(_ data: Data) -> Bool {
    let bytes = [UInt8](data)
    let marks = [Array("<!doctype".utf8), Array("<!entity".utf8)]
    guard bytes.count >= 8 else { return false }
    for start in 0..<(bytes.count - 7) where bytes[start] == UInt8(ascii: "<") && bytes[start + 1] == UInt8(ascii: "!") {
      for mark in marks where start + mark.count <= bytes.count {
        if zip(bytes[start..<(start + mark.count)], mark).allSatisfy({ $0 | 0x20 == $1 | 0x20 }) { return true }
      }
    }
    return false
  }
}

private final class RouterXMLReader: NSObject, XMLParserDelegate {
  var root: RouterNode?
  var failed = false
  private var stack: [RouterNode] = []
  private var count = 0

  private func stop(_ parser: XMLParser) {
    failed = true
    parser.abortParsing()
  }

  func parser(
    _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]
  ) {
    count += 1
    guard count <= RouterXML.elementLimit, stack.count < RouterXML.depthLimit else { return stop(parser) }
    let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
    stack.append(RouterNode(name: local))
  }

  func parser(_ parser: XMLParser, foundCharacters string: String) {
    guard !stack.isEmpty else { return }
    guard stack[stack.count - 1].text.count + string.count <= RouterXML.textLimit else { return stop(parser) }
    stack[stack.count - 1].text += string
  }

  func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
    self.parser(parser, foundCharacters: String(decoding: CDATABlock.prefix(RouterXML.textLimit), as: UTF8.self))
  }

  func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
    guard let node = stack.popLast() else { return stop(parser) }
    if stack.isEmpty {
      root = node
    } else {
      stack[stack.count - 1].children.append(node)
    }
  }

  func parser(_ parser: XMLParser, parseErrorOccurred parseError: any Error) { failed = true }

  // In UTF-16 and the other encodings XMLParser reads, the search of the bytes for `<!ENTITY` doesn't see one.
  func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) { stop(parser) }
  func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) { stop(parser) }
}

// MARK: HTTP

/// HTTP/1.1 to a router, over a connection that the factory makes. No redirects are followed, the answer has a size and a
/// time limit, and only `Content-Length`, chunks or the end of the connection end it.
enum RouterHTTP {
  static let userAgent = "Swirl UPnP/1.1"
  static let headLimit = 16 * 1024

  enum Problem: Error, Sendable, Equatable {
    case tooLarge
    case malformed
    /// Any status that isn't 200 or a SOAP fault, redirects among them.
    case status(Int)
  }

  struct Response: Sendable {
    var status: Int
    var headers: [String: String]
    var body: Data
  }

  static func send(
    _ method: String, _ url: RouterURL, headers: [(String, String)], body: Data, limit: Int, timeout: Duration, factory: NetworkFactory
  ) async throws -> Response {
    let channel = try factory.routerChannel(to: url.address)
    defer { channel.close() }
    // The whole exchange has to fit in the time, however slowly the router answers.
    let deadline = channel.closeAfter(timeout)
    defer { deadline.cancel() }
    try await channel.open(timeout: min(timeout, .seconds(4)))
    var head = "\(method) \(url.path) HTTP/1.1\r\nHost: \(url.host):\(url.port)\r\nUser-Agent: \(userAgent)\r\nConnection: close\r\n"
    for (name, value) in headers { head += "\(name): \(value)\r\n" }
    if method != "GET" || !body.isEmpty { head += "Content-Length: \(body.count)\r\n" }
    head += "\r\n"
    try await channel.send(Data(head.utf8) + body)
    var buffer = Data()
    while true {
      if let response = try complete(buffer, limit: limit, isClosed: false) { return response }
      let chunk: Data
      do {
        chunk = try await channel.receive(upTo: 16 * 1024)
      } catch ChannelError.closed {
        // Without a length, the end of the connection is the end of the answer.
        guard let response = try complete(buffer, limit: limit, isClosed: true) else { throw Problem.malformed }
        return response
      }
      buffer.append(chunk)
      guard buffer.count <= limit + headLimit else { throw Problem.tooLarge }
    }
  }

  /// The response in `buffer` if it's all there, nil if more has to come.
  static func complete(_ buffer: Data, limit: Int, isClosed: Bool) throws -> Response? {
    let bytes = [UInt8](buffer)
    guard let end = headEnd(bytes) else {
      if bytes.count > headLimit { throw Problem.tooLarge }
      if isClosed { throw Problem.malformed }
      return nil
    }
    guard let text = String(bytes: bytes[0..<end], encoding: .utf8) ?? String(bytes: bytes[0..<end], encoding: .isoLatin1) else { throw Problem.malformed }
    var lines = text.components(separatedBy: "\r\n")
    let status = lines.removeFirst().split(separator: " ")
    guard status.count >= 2, status[0].uppercased().hasPrefix("HTTP/1."), let code = Int(status[1]), (100...599).contains(code) else {
      throw Problem.malformed
    }
    var headers: [String: String] = [:]
    for line in lines.prefix(64) {
      guard let colon = line.firstIndex(of: ":") else { continue }
      headers[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
    }
    let rest = Array(bytes[(end + 4)...])
    var body: Data
    if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
      guard let decoded = try dechunk(rest, limit: limit) else {
        if isClosed { throw Problem.malformed }
        return nil
      }
      body = decoded
    } else if let length = headers["content-length"].flatMap({ Int($0) }) {
      guard length >= 0, length <= limit else { throw Problem.tooLarge }
      guard rest.count >= length else {
        if isClosed { throw Problem.malformed }
        return nil
      }
      body = Data(rest.prefix(length))
    } else {
      guard isClosed else { return nil }
      body = Data(rest)
    }
    guard body.count <= limit else { throw Problem.tooLarge }
    return Response(status: code, headers: headers, body: body)
  }

  private static func headEnd(_ bytes: [UInt8]) -> Int? {
    guard bytes.count >= 4 else { return nil }
    for index in 0...(min(bytes.count, headLimit) - 4) where bytes[index] == 13 && bytes[index + 1] == 10 && bytes[index + 2] == 13 && bytes[index + 3] == 10 {
      return index
    }
    return nil
  }

  /// Joins a chunked body. Nil if it hasn't all arrived yet.
  static func dechunk(_ bytes: [UInt8], limit: Int) throws -> Data? {
    var body = Data()
    var index = 0
    while true {
      guard let lineEnd = line(bytes, from: index) else { return nil }
      let sizeText = String(decoding: bytes[index..<lineEnd], as: UTF8.self).split(separator: ";").first?.trimmingCharacters(in: .whitespaces) ?? ""
      guard !sizeText.isEmpty, sizeText.count <= 8, let size = Int(sizeText, radix: 16), size >= 0 else { throw Problem.malformed }
      index = lineEnd + 2
      if size == 0 { return body }
      guard body.count + size <= limit else { throw Problem.tooLarge }
      guard bytes.count >= index + size + 2 else { return nil }
      body.append(contentsOf: bytes[index..<(index + size)])
      guard bytes[index + size] == 13, bytes[index + size + 1] == 10 else { throw Problem.malformed }
      index += size + 2
    }
  }

  private static func line(_ bytes: [UInt8], from start: Int) -> Int? {
    var index = start
    while index + 1 < bytes.count {
      if bytes[index] == 13, bytes[index + 1] == 10 { return index }
      index += 1
      if index - start > 64 { return nil }
    }
    return nil
  }
}

extension NetworkFactory {
  /// A TCP connection to a router for port mapping, not open yet, made the way the policy says for that traffic.
  func routerChannel(to address: PeerAddress) throws -> TCPChannel {
    let request = NetworkRequest(traffic: .portMapping, direction: .outgoing, transport: .tcp, target: .address(address), isPrivate: nil)
    let decision = decide(request)
    let channel: TCPChannel
    switch decision {
    case .direct: channel = TCPChannel(to: address, timeout: 4)
    case .bound(let wanted):
      guard let system = systemInterface(for: wanted) else { throw NetworkRefusal.missingInterface(wanted.name) }
      channel = TCPChannel(to: address, timeout: 4, interface: system)
    case .proxied: throw NetworkRefusal.unsupported
    case .refused(let why): throw NetworkRefusal.refused(why)
    case .wait: throw NetworkRefusal.waiting
    }
    adopt(channel, request: request, route: decision.route)
    return channel
  }
}
