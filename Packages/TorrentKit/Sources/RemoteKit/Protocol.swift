import Foundation

/// The fixed parts of remote control's language. Docs/REMOTE.md describes all of it.
public enum RemoteProtocol {
  /// The versions this build speaks. A new version only adds to the one before, and both sides keep speaking the versions of
  /// the past year, so an older app and a newer server still understand each other.
  public static let versions: ClosedRange<Int> = 1...1
  /// What TLS agrees on before anything else, so nothing else that listens on the port mistakes Swirl for its own.
  public static let applicationProtocol = "swirl-remote"
  /// How servers are found in the home network.
  public static let serviceType = "_swirl._tcp"
  /// The label of the TLS exporter (RFC 8446, section 7.5) whose 32 bytes tie pairing to one connection.
  public static let exporterLabel = "EXPORTER-Swirl-Remote"
  /// The port a server listens on, unless the person chose another.
  public static let defaultPort: UInt16 = 7_443
  /// The scheme of what a device gets to play from the server: `swirl-stream://<id>/<name>`, read through the connection.
  public static let streamScheme = "swirl-stream"

  /// What this build can do beyond version 1's minimum. Unknown ones are ignored.
  public static let capabilities: Set<String> = ["patch", "once", "code", "stream"]

  /// The highest version both speak, or nil when there's none.
  public static func choose(_ offered: [Int]) -> Int? { offered.filter { versions.contains($0) }.max() }
}

/// What a device says about itself when it connects. Only names, never anything that identifies it beyond its key.
public struct DeviceDescription: Sendable, Hashable, Codable {
  /// The name the person gave it, such as "Anna's iPhone".
  public var name: String
  /// Such as "iOS 26.1".
  public var system: String
  /// Such as "Swirl 0.31".
  public var app: String

  public init(name: String, system: String, app: String) {
    self.name = name
    self.system = system
    self.app = app
  }

  static let limit = 64

  init(_ value: JSONValue?, fallbackName: String = "") {
    let name = Text.clean(value?["name"]?.stringValue ?? "", limit: Self.limit)
    self.init(
      name: name.isEmpty ? fallbackName : name, system: Text.clean(value?["system"]?.stringValue ?? "", limit: Self.limit),
      app: Text.clean(value?["app"]?.stringValue ?? "", limit: Self.limit))
  }

  var json: JSONValue { ["name": .string(name), "system": .string(system), "app": .string(app)] }
}

/// A paired device as the server tells it about itself.
public struct RemoteDeviceSummary: Sendable, Hashable, Codable {
  public var id: UUID
  public var name: String
  public var rights: RemoteRight

  public init(id: UUID, name: String, rights: RemoteRight) {
    self.id = id
    self.name = name
    self.rights = rights
  }

  init?(_ value: JSONValue?) {
    guard let id = value?["id"]?.stringValue.flatMap(UUID.init(uuidString:)), let rights = value?["rights"]?.stringValue.flatMap(RemoteRight.init(rawValue:))
    else { return nil }
    self.init(id: id, name: Text.clean(value?["name"]?.stringValue ?? "", limit: DeviceDescription.limit), rights: rights)
  }

  var json: JSONValue { ["id": .string(id.uuidString), "name": .string(name), "rights": .string(rights.rawValue)] }
}

/// What a device learns about the server when it connects.
public struct RemoteServerInfo: Sendable, Hashable, Codable {
  /// The SHA-256 of the server's public key, in hexadecimal. It stays the same for as long as the server keeps its key.
  public var id: String
  public var name: String
  public var version: String
  /// Where it can be reached in the home network.
  public var addresses: [RemoteAddress]

  public init(id: String, name: String, version: String, addresses: [RemoteAddress]) {
    self.id = id
    self.name = name
    self.version = version
    self.addresses = addresses
  }

  init(_ value: JSONValue?) {
    self.init(
      id: value?["id"]?.stringValue ?? "", name: Text.clean(value?["name"]?.stringValue ?? "", limit: DeviceDescription.limit),
      version: Text.clean(value?["version"]?.stringValue ?? "", limit: DeviceDescription.limit),
      addresses: (value?["addresses"]?.arrayValue ?? []).prefix(PairingLink.maximumAddresses).compactMap { $0.stringValue.flatMap { RemoteAddress($0) } })
  }

  var json: JSONValue {
    ["id": .string(id), "name": .string(name), "version": .string(version), "addresses": .array(addresses.map { .string($0.description) })]
  }
}

/// Why one side ends the connection, in the `bye` message.
public enum ByeReason: String, Sendable, Hashable {
  /// No version that both speak.
  case version
  /// The server doesn't know this device, and nobody is pairing.
  case unknown
  /// The device was removed from the server.
  case removed
  /// The pairing code or QR code is too old, or the server closed it.
  case expired
  /// The QR code was already used.
  case used
  /// The code didn't match.
  case wrongCode
  /// Pairing failed for another reason.
  case pairing
  /// Too many connections, calls or bytes.
  case limits
  /// Something that doesn't follow this language.
  case invalid
  /// Nothing came for too long.
  case timeout
  /// The server is stopping.
  case shutdown
  /// The device is going away by itself.
  case leaving
}

/// Messages: every one is a JSON object with its `type`. Members that one side doesn't know are ignored, so later versions
/// can add some.
enum Wire {
  struct Message {
    let type: String
    let body: [String: JSONValue]

    subscript(key: String) -> JSONValue? { body[key] }
  }

  /// How deeply a message's values may nest.
  static let depth = 32

  static func parse(_ payload: Data) throws -> Message {
    guard case .object(let body) = try JSONValue(parsing: payload, depth: depth), let type = body["type"]?.stringValue, !type.isEmpty, type.utf8.count <= 32
    else { throw RemoteError.invalidMessage }
    return Message(type: type, body: body)
  }

  static func message(_ type: String, _ members: [String: JSONValue] = [:]) -> JSONValue {
    var body = members
    body["type"] = .string(type)
    return .object(body)
  }

  static func bye(_ reason: ByeReason) -> JSONValue {
    var members: [String: JSONValue] = ["reason": .string(reason.rawValue)]
    if reason == .version { members["versions"] = .array(RemoteProtocol.versions.map { .integer(Int64($0)) }) }
    return message("bye", members)
  }

  static func strings(_ value: JSONValue?, limit: Int) -> [String] {
    (value?.arrayValue ?? []).prefix(limit).compactMap { $0.stringValue }.filter { $0.utf8.count <= 64 }
  }
}
