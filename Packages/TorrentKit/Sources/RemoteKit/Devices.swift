import Foundation

/// A device that was paired with this server.
public struct RemoteDevice: Sendable, Hashable, Codable, Identifiable {
  public let id: UUID
  public var name: String
  public var system: String
  public var app: String
  /// The SHA-256 of its public key, which it proves with every connection.
  public let key: Data
  public var rights: RemoteRight
  public let paired: Date
  public var lastUsed: Date

  public init(id: UUID = UUID(), name: String, system: String, app: String, key: Data, rights: RemoteRight, paired: Date, lastUsed: Date) {
    self.id = id
    self.name = name
    self.system = system
    self.app = app
    self.key = key
    self.rights = rights
    self.paired = paired
    self.lastUsed = lastUsed
  }

  var summary: RemoteDeviceSummary { RemoteDeviceSummary(id: id, name: name, rights: rights) }
}

/// Where the server keeps its paired devices.
public protocol RemoteDeviceStore: Sendable {
  func load() throws -> [RemoteDevice]
  func save(_ devices: [RemoteDevice]) throws
}

public enum RemoteStoreError: Error, Sendable, Hashable {
  /// The list couldn't be read. It was put aside next to where it was, and a new one starts.
  case unreadable
  /// A newer version of Swirl wrote it. It's left as it is, and nothing is saved over it.
  case newer
}

/// The paired devices in a file of their own, readable only by the user. It has no secrets, only the hashes of the devices'
/// public keys, but whoever could change it could add a device.
public struct RemoteDeviceFile: RemoteDeviceStore {
  public let url: URL
  static let version = 1

  private struct Contents: Codable {
    var version: Int
    var devices: [RemoteDevice]
  }

  public init(url: URL) { self.url = url }

  public func load() throws -> [RemoteDevice] {
    guard FileManager.default.fileExists(atPath: url.path) else { return [] }
    let contents: Contents
    do {
      let data = try Data(contentsOf: url)
      guard data.count <= 8 << 20 else { throw RemoteStoreError.unreadable }
      let decoder = JSONDecoder()
      decoder.dateDecodingStrategy = .secondsSince1970
      contents = try decoder.decode(Contents.self, from: data)
    } catch {
      // A newer version may have changed the format entirely: then its first member says so.
      if let data = try? Data(contentsOf: url), let version = (try? JSONValue(parsing: data))?["version"]?.intValue, version > Self.version {
        throw RemoteStoreError.newer
      }
      let aside = url.appendingPathExtension("unreadable")
      try? FileManager.default.removeItem(at: aside)
      try? FileManager.default.moveItem(at: url, to: aside)
      throw RemoteStoreError.unreadable
    }
    guard contents.version <= Self.version else { throw RemoteStoreError.newer }
    // Only one device for each key.
    var seen = Set<Data>()
    return contents.devices.filter { $0.key.count == 32 && seen.insert($0.key).inserted }
  }

  public func save(_ devices: [RemoteDevice]) throws {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .secondsSince1970
    encoder.outputFormatting = [.sortedKeys]
    let data = try encoder.encode(Contents(version: Self.version, devices: devices))
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url, options: .atomic)
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
  }
}
