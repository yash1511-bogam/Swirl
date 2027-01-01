import Foundation
import Network
import Synchronization
@testable import TorrentEngine

/// A router's PCP and NAT-PMP server (RFC 6887, RFC 6886) on this device: it maps and renews, refuses, restarts, keeps the
/// ports that other devices use, and sends damaged answers when it's told to.
final class SimulatedPCPRouter: Sendable {
  enum Speaks: Sendable {
    /// PCP, and NAT-PMP for old clients, as miniupnpd does.
    case pcp
    /// Only NAT-PMP: it answers PCP with NAT-PMP's "Unsupported Version".
    case onlyNATPMP
    case nothing
  }

  struct Mapping: Sendable, Hashable {
    var transport: NetworkRequest.Transport
    var internalPort: UInt16
    var externalPort: UInt16
    var nonce: Data?
    var client: String
  }

  struct Settings: Sendable {
    var speaks = Speaks.pcp
    var outsideAddress = "203.0.113.5"
    /// The most it grants, or what's asked for if nil.
    var lifetime: UInt32?
    /// Outside ports that other devices have.
    var taken: Set<UInt16> = []
    var refuses = false
    /// Sends something broken before each real answer: too short, the wrong version, another nonce.
    var sendsGarbageFirst = false
  }

  private struct State {
    var settings: Settings
    var mappings: [Mapping] = []
    var started = ContinuousClock.now
    var epochBase: UInt32 = 5000
    var requests = 0
    var renewals = 0
  }

  let port: UInt16
  private let socket: UDPSocket
  private let state: Locked<State>

  init(_ settings: Settings = Settings()) throws {
    let state = Locked(State(settings: settings)), replies = Locked<UDPSocket?>(nil)
    let socket = try UDPSocket(port: 0, queue: DispatchQueue(label: "router.pcp")) { data, from in
      let answers = state.withLock { SimulatedPCPRouter.answers(to: data, from: from, state: &$0) }
      for answer in answers { replies.withLock { $0 }?.send(answer, to: from) }
    }
    replies.withLock { $0 = socket }
    self.socket = socket
    self.state = state
    port = socket.localPort
  }

  var mappings: [Mapping] { state.withLock { $0.mappings } }
  var renewals: Int { state.withLock { $0.renewals } }
  var requests: Int { state.withLock { $0.requests } }

  func change(_ body: @Sendable (inout Settings) -> Void) { state.withLock { body(&$0.settings) } }

  /// Forgets every mapping and starts its epoch from zero, as after a power cut.
  func restart() {
    state.withLock { state in
      state.mappings = []
      state.started = .now
      state.epochBase = 0
    }
  }

  /// Tells `port` on this device of its new epoch, as NAT-PMP's announcement after a restart does.
  func announce(to port: UInt16) {
    socket.send(state.withLock { Self.addressAnswer(&$0) }, to: PeerAddress(host: "127.0.0.1", port: port))
  }

  func close() { socket.close() }

  private static func epoch(_ state: State) -> UInt32 {
    state.epochBase + UInt32(max((ContinuousClock.now - state.started).components.seconds, 0))
  }

  private static func answers(to data: Data, from: PeerAddress, state: inout State) -> [Data] {
    state.requests += 1
    let bytes = [UInt8](data)
    guard bytes.count >= 2, state.settings.speaks != .nothing else { return [] }
    var out: [Data] = []
    if state.settings.sendsGarbageFirst {
      out.append(Data([2, 0x81, 0]))
      out.append(Data([7]) + Data(count: 59))
      var other = Data([2, 0x81, 0, 0])
      other.append(Data(count: 20))
      out.append(other + Data.random(count: 12) + Data(count: 24))
    }
    if bytes[0] == PCP.version {
      guard state.settings.speaks == .pcp else {
        var refusal = Data([0, 0x80 | bytes[1]])
        refusal.appendBE(UInt16(1))
        refusal.appendBE(epoch(state))
        return out + [refusal]
      }
      return out + pcp(bytes, state: &state)
    }
    if bytes[0] == 0 { return out + natPMP(bytes, from: from, state: &state) }
    return out
  }

  private static func pick(_ suggested: UInt16, _ transport: NetworkRequest.Transport, state: State) -> UInt16 {
    var port = suggested == 0 ? 40000 : suggested
    let used = Set(state.mappings.filter { $0.transport == transport }.map(\.externalPort)).union(state.settings.taken)
    while used.contains(port) { port = port == 65535 ? 1024 : port + 1 }
    return port
  }

  private static func granted(_ asked: UInt32, _ state: State) -> UInt32 { min(asked, state.settings.lifetime ?? asked) }

  private static func pcp(_ bytes: [UInt8], state: inout State) -> [Data] {
    guard bytes.count >= PCP.headerSize else { return [] }
    let data = Data(bytes)
    let opcode = bytes[1] & 0x7F, asked = data.uint32BE(at: 4)
    var response = Data([PCP.version, 0x80 | opcode, 0, 0])
    if opcode == PCP.Opcode.announce.rawValue {
      response.appendBE(UInt32(0))
      response.appendBE(epoch(state))
      return [response + Data(count: 12)]
    }
    guard opcode == PCP.Opcode.map.rawValue, bytes.count >= PCP.headerSize + PCP.mapSize else { return [] }
    let client = PCP.text(Array(bytes[8..<24])) ?? ""
    let nonce = Data(bytes[24..<36]), number = bytes[36], inside = data.uint16BE(at: 40), suggested = data.uint16BE(at: 42)
    let transport: NetworkRequest.Transport = number == 6 ? .tcp : .udp
    var result: UInt8 = 0, lifetime: UInt32 = 0, external: UInt16 = 0
    let index = state.mappings.firstIndex { $0.transport == transport && $0.internalPort == inside && $0.client == client }
    if state.settings.refuses {
      result = PCP.Result.notAuthorized.rawValue
      lifetime = 600
    } else if let index, state.mappings[index].nonce != nonce {
      // Only the one that made a mapping may change it (RFC 6887 section 11.3).
      result = PCP.Result.notAuthorized.rawValue
      lifetime = 60
    } else if asked == 0 {
      if let index { state.mappings.remove(at: index) }
    } else if let index {
      state.renewals += 1
      external = state.mappings[index].externalPort
      lifetime = granted(asked, state)
    } else {
      external = pick(suggested, transport, state: state)
      state.mappings.append(Mapping(transport: transport, internalPort: inside, externalPort: external, nonce: nonce, client: client))
      lifetime = granted(asked, state)
    }
    response[3] = result
    response.appendBE(lifetime)
    response.appendBE(epoch(state))
    response.append(Data(count: 12))
    response.append(nonce)
    response.append(contentsOf: [number, 0, 0, 0])
    response.appendBE(inside)
    response.appendBE(external)
    response.append(PCP.sixteenBytes(state.settings.outsideAddress) ?? Data(count: 16))
    return [response]
  }

  private static func addressAnswer(_ state: inout State) -> Data {
    var answer = Data([0, 128])
    answer.appendBE(UInt16(state.settings.refuses ? 2 : 0))
    answer.appendBE(epoch(state))
    answer.append(contentsOf: IPv4Bytes(state.settings.outsideAddress) ?? [0, 0, 0, 0])
    return answer
  }

  private static func natPMP(_ bytes: [UInt8], from: PeerAddress, state: inout State) -> [Data] {
    let opcode = bytes[1]
    if opcode == 0 { return [addressAnswer(&state)] }
    var response = Data([0, 128 + opcode])
    guard opcode == 1 || opcode == 2, bytes.count >= 12 else {
      response.appendBE(UInt16(5))
      response.appendBE(epoch(state))
      return [response]
    }
    let data = Data(bytes)
    let inside = data.uint16BE(at: 4), suggested = data.uint16BE(at: 6), asked = data.uint32BE(at: 8)
    let transport: NetworkRequest.Transport = opcode == 1 ? .udp : .tcp
    var result: UInt16 = 0, external: UInt16 = 0, lifetime: UInt32 = 0
    let index = state.mappings.firstIndex { $0.transport == transport && $0.internalPort == inside && $0.client == from.host }
    if state.settings.refuses {
      result = 2
    } else if asked == 0 {
      if let index { state.mappings.remove(at: index) }
    } else if let index {
      state.renewals += 1
      external = state.mappings[index].externalPort
      lifetime = granted(asked, state)
    } else {
      external = pick(suggested, transport, state: state)
      state.mappings.append(Mapping(transport: transport, internalPort: inside, externalPort: external, nonce: nil, client: from.host))
      lifetime = granted(asked, state)
    }
    response.appendBE(result)
    response.appendBE(epoch(state))
    response.appendBE(inside)
    response.appendBE(external)
    response.appendBE(lifetime)
    return [response]
  }
}

/// A router's UPnP Internet Gateway Device, version 1 or 2, on this device: SSDP's answers, a description, and the actions
/// that open ports and IPv6 pinholes, over a real HTTP connection.
final class SimulatedIGD: Sendable {
  struct Mapping: Sendable, Hashable {
    var externalPort: UInt16
    var transport: String
    var client: String
    var internalPort: UInt16
    var description: String
    var lease: UInt32
  }

  struct Settings: Sendable {
    var version = 2
    var onlyPermanent = false
    var refuses = false
    var answersSearch = true
    var hasFirewall = false
    var outsideAddress = "198.51.100.20"
    /// Answers every action with something that isn't SOAP.
    var isDamaged = false
  }

  private struct State {
    var settings: Settings
    var mappings: [Mapping] = []
    var pinholes: [String: String] = [:]
    var nextPinhole = 1
    var actions: [String] = []
  }

  let httpPort: UInt16
  let ssdpPort: UInt16
  private let listener: NWListener
  private let ssdp: UDPSocket
  private let state: Locked<State>

  private init(listener: NWListener, httpPort: UInt16, ssdp: UDPSocket, state: Locked<State>) {
    self.listener = listener
    self.httpPort = httpPort
    self.ssdp = ssdp
    ssdpPort = ssdp.localPort
    self.state = state
  }

  static func start(_ settings: Settings = Settings(), mappings: [Mapping] = []) async throws -> SimulatedIGD {
    let state = Locked(State(settings: settings, mappings: mappings))
    let listener = try NWListener(using: .tcp, on: .any)
    var isHandedOver = false
    defer {
      if !isHandedOver { listener.cancel() }
    }
    let queue = DispatchQueue(label: "router.igd")
    listener.newConnectionHandler = { connection in HTTPExchange(connection: connection, queue: queue, state: state).start() }
    let ready = Locked(false)
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      listener.stateUpdateHandler = { new in
        switch new {
        case .ready, .failed, .cancelled:
          let isFirst = ready.withLock { done -> Bool in
            defer { done = true }
            return !done
          }
          if isFirst { continuation.resume() }
        default: break
        }
      }
      listener.start(queue: queue)
    }
    guard let port = listener.port?.rawValue, port != 0 else { throw ChannelError.closed }
    let replies = Locked<UDPSocket?>(nil)
    let ssdp = try UDPSocket(port: 0, queue: DispatchQueue(label: "router.ssdp")) { data, from in
      guard state.withLock({ $0.settings.answersSearch }), String(decoding: data, as: UTF8.self).hasPrefix("M-SEARCH") else { return }
      let answer = "HTTP/1.1 200 OK\r\nCACHE-CONTROL: max-age=120\r\nST: urn:schemas-upnp-org:device:InternetGatewayDevice:1\r\n"
        + "USN: uuid:simulated::urn:schemas-upnp-org:device:InternetGatewayDevice:1\r\nEXT:\r\nSERVER: Test/1 UPnP/1.1 Simulated/1\r\n"
        + "LOCATION: http://127.0.0.1:\(port)/rootDesc.xml\r\n\r\n"
      replies.withLock { $0 }?.send(Data(answer.utf8), to: from)
    }
    replies.withLock { $0 = ssdp }
    isHandedOver = true
    return SimulatedIGD(listener: listener, httpPort: port, ssdp: ssdp, state: state)
  }

  var mappings: [Mapping] { state.withLock { $0.mappings } }
  var pinholes: [String: String] { state.withLock { $0.pinholes } }
  var actions: [String] { state.withLock { $0.actions } }

  func close() {
    listener.cancel()
    ssdp.close()
  }

  /// One request and its answer, on the connection's own queue, which is the only one that touches it.
  private final class HTTPExchange: @unchecked Sendable {
    let connection: NWConnection
    let queue: DispatchQueue
    let state: Locked<State>
    var buffer = Data()

    init(connection: NWConnection, queue: DispatchQueue, state: Locked<State>) {
      self.connection = connection
      self.queue = queue
      self.state = state
    }

    func start() {
      connection.start(queue: queue)
      read()
    }

    private func read() {
      connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
        if let data { self.buffer.append(data) }
        if let response = self.respond() {
          self.connection.send(content: response, completion: .contentProcessed { _ in self.connection.cancel() })
        } else if isComplete || error != nil || self.buffer.count > 1 << 20 {
          self.connection.cancel()
        } else {
          self.read()
        }
      }
    }

    private func respond() -> Data? {
      guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
      let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
      var headers: [String: String] = [:]
      let lines = head.components(separatedBy: "\r\n")
      for line in lines.dropFirst() {
        guard let colon = line.firstIndex(of: ":") else { continue }
        headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
      }
      let length = Int(headers["content-length"] ?? "0") ?? 0
      let body = buffer[end.upperBound...]
      guard body.count >= length else { return nil }
      let parts = (lines.first ?? "").split(separator: " ")
      let path = parts.count > 1 ? String(parts[1]) : "/"
      return state.withLock { state in
        SimulatedIGD.answer(path: path, action: headers["soapaction"], body: Data(body.prefix(length)), state: &state)
      }
    }
  }

  private static func http(_ status: String, _ body: String) -> Data {
    Data("HTTP/1.1 \(status)\r\nContent-Type: text/xml; charset=\"utf-8\"\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)".utf8)
  }

  private static func description(_ settings: Settings) -> String {
    let v = settings.version
    let firewall =
      settings.hasFirewall
      ? "<service><serviceType>urn:schemas-upnp-org:service:WANIPv6FirewallControl:1</serviceType><serviceId>urn:upnp-org:serviceId:WANIPv6FC1</serviceId><controlURL>/ctl/IP6FCtl</controlURL><eventSubURL>/evt/IP6FCtl</eventSubURL><SCPDURL>/WANIP6FC.xml</SCPDURL></service>"
      : ""
    return """
      <?xml version="1.0"?>
      <root xmlns="urn:schemas-upnp-org:device-1-0"><specVersion><major>1</major><minor>1</minor></specVersion>
      <device><deviceType>urn:schemas-upnp-org:device:InternetGatewayDevice:\(v)</deviceType><friendlyName>Simulated Router</friendlyName>
      <UDN>uuid:00000000-0000-0000-0000-000000000001</UDN><deviceList><device><deviceType>urn:schemas-upnp-org:device:WANDevice:\(v)</deviceType>
      <deviceList><device><deviceType>urn:schemas-upnp-org:device:WANConnectionDevice:\(v)</deviceType><serviceList>
      <service><serviceType>urn:schemas-upnp-org:service:WANPPPConnection:1</serviceType><serviceId>urn:upnp-org:serviceId:WANPPPConn1</serviceId><controlURL>http://192.0.2.9/ctl/PPPConn</controlURL></service>
      <service><serviceType>urn:schemas-upnp-org:service:WANIPConnection:\(v)</serviceType><serviceId>urn:upnp-org:serviceId:WANIPConn1</serviceId><controlURL>/ctl/IPConn</controlURL><eventSubURL>/evt/IPConn</eventSubURL><SCPDURL>/WANIPCn.xml</SCPDURL></service>
      \(firewall)
      </serviceList></device></deviceList></device></deviceList></device></root>
      """
  }

  private static func answer(path: String, action header: String?, body: Data, state: inout State) -> Data {
    if path == "/rootDesc.xml" { return http("200 OK", description(state.settings)) }
    guard path == "/ctl/IPConn" || path == "/ctl/IP6FCtl", let header else { return http("404 Not Found", "") }
    let parts = header.trimmingCharacters(in: CharacterSet(charactersIn: "\"")).split(separator: "#")
    guard parts.count == 2 else { return http("400 Bad Request", "") }
    let service = String(parts[0]), action = String(parts[1])
    state.actions.append(action)
    if state.settings.isDamaged { return http("200 OK", "<s:Envelope><s:Body><u:\(action)Response>") }
    let values = RouterXML.parse(body, limit: 65536)?.leaves ?? [:]
    func ok(_ arguments: [(String, String)] = []) -> Data {
      let inner = arguments.map { "<\($0.0)>\($0.1)</\($0.0)>" }.joined()
      return http(
        "200 OK",
        "<?xml version=\"1.0\"?><s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\"><s:Body><u:\(action)Response xmlns:u=\"\(service)\">\(inner)</u:\(action)Response></s:Body></s:Envelope>"
      )
    }
    func fault(_ code: Int) -> Data {
      http(
        "500 Internal Server Error",
        "<?xml version=\"1.0\"?><s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\"><s:Body><s:Fault><faultcode>s:Client</faultcode><faultstring>UPnPError</faultstring><detail><UPnPError xmlns=\"urn:schemas-upnp-org:control-1-0\"><errorCode>\(code)</errorCode><errorDescription>Error</errorDescription></UPnPError></detail></s:Fault></s:Body></s:Envelope>"
      )
    }
    let external = UInt16(values["NewExternalPort"] ?? "") ?? 0, transport = values["NewProtocol"] ?? ""
    let client = values["NewInternalClient"] ?? "", inside = UInt16(values["NewInternalPort"] ?? "") ?? 0
    let lease = UInt32(values["NewLeaseDuration"] ?? "") ?? 0, name = values["NewPortMappingDescription"] ?? ""
    let index = state.mappings.firstIndex { $0.externalPort == external && $0.transport == transport }
    switch action {
    case "GetExternalIPAddress": return ok([("NewExternalIPAddress", state.settings.outsideAddress)])
    case "GetSpecificPortMappingEntry":
      guard let index else { return fault(714) }
      let found = state.mappings[index]
      return ok([
        ("NewInternalPort", String(found.internalPort)), ("NewInternalClient", found.client), ("NewEnabled", "1"),
        ("NewPortMappingDescription", found.description), ("NewLeaseDuration", String(found.lease)),
      ])
    case "GetGenericPortMappingEntry":
      guard let at = Int(values["NewPortMappingIndex"] ?? ""), state.mappings.indices.contains(at) else { return fault(713) }
      let found = state.mappings[at]
      return ok([
        ("NewRemoteHost", ""), ("NewExternalPort", String(found.externalPort)), ("NewProtocol", found.transport),
        ("NewInternalPort", String(found.internalPort)), ("NewInternalClient", found.client), ("NewEnabled", "1"),
        ("NewPortMappingDescription", found.description), ("NewLeaseDuration", String(found.lease)),
      ])
    case "AddPortMapping", "AddAnyPortMapping":
      if action == "AddAnyPortMapping", state.settings.version < 2 { return fault(401) }
      if state.settings.refuses { return fault(606) }
      if state.settings.onlyPermanent, lease != 0 { return fault(725) }
      var port = external
      if let index, state.mappings[index].client != client {
        guard action == "AddAnyPortMapping" else { return fault(718) }
        // IGD 2 hands out another port instead of taking someone else's.
        while state.mappings.contains(where: { $0.externalPort == port && $0.transport == transport }) { port += 1 }
      }
      state.mappings.removeAll { $0.externalPort == port && $0.transport == transport }
      state.mappings.append(Mapping(externalPort: port, transport: transport, client: client, internalPort: inside, description: name, lease: lease))
      return action == "AddAnyPortMapping" ? ok([("NewReservedPort", String(port))]) : ok()
    case "DeletePortMapping":
      guard let index else { return fault(714) }
      state.mappings.remove(at: index)
      return ok()
    case "GetFirewallStatus": return ok([("FirewallEnabled", "1"), ("InboundPinholeAllowed", "1")])
    case "AddPinhole":
      let id = String(state.nextPinhole)
      state.nextPinhole += 1
      state.pinholes[id] = "\(values["InternalClient"] ?? "")/\(values["InternalPort"] ?? "")/\(values["Protocol"] ?? "")"
      return ok([("UniqueID", id)])
    case "UpdatePinhole": return state.pinholes[values["UniqueID"] ?? ""] == nil ? fault(704) : ok()
    case "DeletePinhole":
      guard state.pinholes.removeValue(forKey: values["UniqueID"] ?? "") != nil else { return fault(704) }
      return ok()
    default: return fault(401)
    }
  }
}

/// A UDP tracker on this device, over IPv4 or IPv6, that remembers which port each announcement said.
final class PortTracker: Sendable {
  let port: UInt16
  private let socket: UDPSocket
  private let heard: Locked<[UInt16]>

  init(family: AddressFamily = .ipv4) throws {
    let heard = Locked<[UInt16]>([]), replies = Locked<UDPSocket?>(nil)
    let socket = try UDPSocket(port: 0, family: family, queue: DispatchQueue(label: "tracker.ports")) { data, from in
      var reply = Data()
      if data.count == 16 {
        reply.appendBE(UInt32(0))
        reply.append(data.dropFirst(12))
        reply.appendBE(UInt64(42))
      } else if data.count >= 98 {
        heard.withLock { $0.append(data.uint16BE(at: 96)) }
        reply.appendBE(UInt32(1))
        reply.append(data.dropFirst(12).prefix(4))
        for value: UInt32 in [1800, 0, 1] { reply.appendBE(value) }
      } else {
        return
      }
      replies.withLock { $0 }?.send(reply, to: from)
    }
    replies.withLock { $0 = socket }
    self.socket = socket
    self.heard = heard
    port = socket.localPort
  }

  var ports: [UInt16] { heard.withLock { $0 } }

  func close() { socket.close() }
}
