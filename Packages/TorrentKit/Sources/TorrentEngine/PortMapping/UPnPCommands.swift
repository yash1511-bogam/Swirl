import Foundation

/// UPnP IGD's actions, as SOAP over HTTP to the router: opening ports with WANIPConnection 1 and 2 or WANPPPConnection 1, and
/// IPv6 pinholes with IGD 2's WANIPv6FirewallControl 1.
struct IGDClient: Sendable {
  let service: IGDService
  let factory: NetworkFactory
  let timeout: Duration

  static let answerLimit = 32 * 1024
  /// What Swirl's mappings are called on the router, by which Swirl's own leftovers are recognized, with their address.
  static let mappingName = "Swirl"

  /// The router said no, with UPnP's code.
  struct Fault: Error, Sendable, Equatable {
    var code: Int
  }

  /// UPnP's codes that change what's done next (IGD 1 and 2, and UPnP Device Architecture's own).
  enum Code {
    static let invalidAction = 401, invalidArguments = 402, actionFailed = 501, optionalNotImplemented = 602, notAuthorized = 606
    static let pinholeSpaceExhausted = 701, firewallDisabled = 702, inboundPinholeNotAllowed = 703
    static let arrayIndexInvalid = 713, noSuchEntry = 714, conflict = 718, samePortValuesRequired = 724, onlyPermanentLeases = 725
    static let noPortMapsAvailable = 728, conflictWithOtherMechanisms = 729
  }

  /// A mapping the router has, as it describes it.
  struct Entry: Sendable, Hashable {
    var externalPort: UInt16?
    var transport: NetworkRequest.Transport?
    var internalClient: String
    var internalPort: UInt16
    var description: String

    init?(_ values: [String: String], externalPort: UInt16? = nil) {
      guard let client = values["NewInternalClient"], let port = values["NewInternalPort"].flatMap({ UInt16($0) }) else { return nil }
      internalClient = client
      internalPort = port
      description = values["NewPortMappingDescription"] ?? ""
      self.externalPort = externalPort ?? values["NewExternalPort"].flatMap { UInt16($0) }
      transport = values["NewProtocol"].flatMap { IGDClient.transport($0) }
    }

    /// Swirl's own on this device: its name, and this device's address.
    func isSwirls(on address: String) -> Bool {
      description.hasPrefix(IGDClient.mappingName) && RouterSocket.isSame(internalClient, address)
    }
  }

  // MARK: Ports

  /// The router's address on the internet. Nil or empty while it has none.
  func externalAddress() async throws -> String? {
    try await call("GetExternalIPAddress", [])["NewExternalIPAddress"]
  }

  /// The mapping of an outside port, or nil if there's none.
  func entry(port: UInt16, transport: NetworkRequest.Transport) async throws -> Entry? {
    do {
      let values = try await call(
        "GetSpecificPortMappingEntry", [("NewRemoteHost", ""), ("NewExternalPort", String(port)), ("NewProtocol", Self.name(transport))])
      return Entry(values, externalPort: port)
    } catch let fault as Fault where fault.code == Code.noSuchEntry {
      return nil
    }
  }

  /// The mapping at a place in the router's list, or nil past its end.
  func entry(at index: Int) async throws -> Entry? {
    do {
      return Entry(try await call("GetGenericPortMappingEntry", [("NewPortMappingIndex", String(index))]))
    } catch let fault as Fault where fault.code == Code.arrayIndexInvalid || fault.code == Code.noSuchEntry || fault.code == Code.invalidArguments {
      return nil
    }
  }

  /// Opens `external` for `client`'s `internal` port. A lease of 0 is for good, for routers that only keep those (IGD 1).
  func add(external: UInt16, internalPort: UInt16, client: String, transport: NetworkRequest.Transport, lease: UInt32) async throws {
    _ = try await call("AddPortMapping", arguments(external: external, internalPort: internalPort, client: client, transport: transport, lease: lease))
  }

  /// IGD 2: opens `external` if it's free, or another port the router chooses, and never one of another device. Returns the port.
  func addAny(external: UInt16, internalPort: UInt16, client: String, transport: NetworkRequest.Transport, lease: UInt32) async throws -> UInt16 {
    let values = try await call("AddAnyPortMapping", arguments(external: external, internalPort: internalPort, client: client, transport: transport, lease: lease))
    guard let port = values["NewReservedPort"].flatMap({ UInt16($0) }), port != 0 else { throw RouterHTTP.Problem.malformed }
    return port
  }

  func delete(external: UInt16, transport: NetworkRequest.Transport) async throws {
    _ = try await call("DeletePortMapping", [("NewRemoteHost", ""), ("NewExternalPort", String(external)), ("NewProtocol", Self.name(transport))])
  }

  private func arguments(external: UInt16, internalPort: UInt16, client: String, transport: NetworkRequest.Transport, lease: UInt32) -> [(String, String)] {
    [
      ("NewRemoteHost", ""), ("NewExternalPort", String(external)), ("NewProtocol", Self.name(transport)), ("NewInternalPort", String(internalPort)),
      ("NewInternalClient", client), ("NewEnabled", "1"), ("NewPortMappingDescription", Self.mappingName), ("NewLeaseDuration", String(lease)),
    ]
  }

  // MARK: IPv6 firewall

  /// Whether the firewall is on, and whether it lets devices open pinholes.
  func firewallStatus() async throws -> (isEnabled: Bool, allowsPinholes: Bool) {
    let values = try await call("GetFirewallStatus", [])
    return (values["FirewallEnabled"] != "0", values["InboundPinholeAllowed"] == "1")
  }

  /// Lets anyone reach `client`'s `port` from outside. Returns the pinhole's ID.
  func addPinhole(client: String, port: UInt16, transport: NetworkRequest.Transport, lease: UInt32) async throws -> String {
    let values = try await call(
      "AddPinhole",
      [
        ("RemoteHost", ""), ("RemotePort", "0"), ("InternalClient", client), ("InternalPort", String(port)), ("Protocol", String(PCP.protocolNumber(transport))),
        ("LeaseTime", String(min(max(lease, 1), 86400))),
      ])
    guard let id = values["UniqueID"]?.trimmingCharacters(in: .whitespaces), !id.isEmpty, id.count <= 16, UInt16(id) != nil else {
      throw RouterHTTP.Problem.malformed
    }
    return id
  }

  func updatePinhole(_ id: String, lease: UInt32) async throws {
    _ = try await call("UpdatePinhole", [("UniqueID", id), ("NewLeaseTime", String(min(max(lease, 1), 86400)))])
  }

  func deletePinhole(_ id: String) async throws {
    _ = try await call("DeletePinhole", [("UniqueID", id)])
  }

  // MARK: SOAP

  /// Calls an action and returns what it answered, by name. A SOAP fault becomes `Fault`.
  func call(_ action: String, _ arguments: [(String, String)]) async throws -> [String: String] {
    let response = try await RouterHTTP.send(
      "POST", service.control,
      headers: [("Content-Type", "text/xml; charset=\"utf-8\""), ("SOAPAction", "\"\(service.type)#\(action)\"")],
      body: Self.envelope(action, service: service.type, arguments), limit: Self.answerLimit, timeout: timeout, factory: factory)
    guard let root = RouterXML.parse(response.body, limit: Self.answerLimit) else {
      throw response.status == 200 ? RouterHTTP.Problem.malformed : RouterHTTP.Problem.status(response.status)
    }
    let values = root.leaves
    if response.status == 200 {
      guard root.first(action + "Response") != nil else { throw RouterHTTP.Problem.malformed }
      return values
    }
    if let code = values["errorCode"].flatMap({ Int($0) }) { throw Fault(code: code) }
    throw RouterHTTP.Problem.status(response.status)
  }

  static func envelope(_ action: String, service: String, _ arguments: [(String, String)]) -> Data {
    var xml = "<?xml version=\"1.0\"?>\r\n"
    xml += "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\">"
    xml += "<s:Body><u:\(action) xmlns:u=\"\(escape(service))\">"
    for (name, value) in arguments { xml += "<\(name)>\(escape(value))</\(name)>" }
    xml += "</u:\(action)></s:Body></s:Envelope>\r\n"
    return Data(xml.utf8)
  }

  static func escape(_ text: String) -> String {
    text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
      .replacingOccurrences(of: "\"", with: "&quot;")
  }

  static func name(_ transport: NetworkRequest.Transport) -> String { transport == .tcp ? "TCP" : "UDP" }

  static func transport(_ name: String) -> NetworkRequest.Transport? {
    switch name.uppercased() {
    case "TCP": .tcp
    case "UDP": .udp
    default: nil
    }
  }
}
