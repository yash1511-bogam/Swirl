import Foundation
import RemoteKit

/// The last states of one paired server on this device, so its transfers show at once when the app opens, marked with how old
/// they are, before the server is reached or while it can't be. It's a file of its own, readable only by the user; it holds
/// what the server sent, which never has passwords (Docs/REMOTE.md).
public struct StateCache: Sendable {
  public struct Contents: Sendable {
    /// When the states were the server's.
    public var saved: Date
    public var states: [String: JSONValue]
  }

  public let url: URL
  static let version = 1
  /// A thousand torrents are about 1.5 MB. Anything far larger isn't a cache this app wrote.
  static let limit = 64 << 20

  public init(url: URL) { self.url = url }

  /// What the file holds.
  public enum Found: Sendable {
    /// No file, or one that can't be read: then the states come from the server.
    case nothing
    /// A newer version's, which is left as it is: nothing is saved over it.
    case newer
    case states(Contents)
  }

  /// Nil when there's none, it can't be read, or a newer version wrote it: then the states come from the server.
  public func load() -> Contents? {
    guard case .states(let contents) = find() else { return nil }
    return contents
  }

  public func find() -> Found {
    guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= Self.limit, let data = try? Data(contentsOf: url),
      // The states nest as deeply as messages may, inside two more levels.
      let file = try? JSONValue(parsing: data, depth: 40), let version = file["version"]?.intValue
    else { return .nothing }
    guard version <= Self.version else { return .newer }
    guard version == Self.version, let seconds = file["saved"]?.doubleValue, seconds.isFinite, case .object(let states)? = file["states"]
    else { return .nothing }
    // Only states, and only those that remote control has: whatever else is there didn't come from this version.
    return .states(Contents(saved: Date(timeIntervalSince1970: seconds), states: states.filter { RemoteTopics.states[$0.key] != nil }))
  }

  public func save(_ contents: Contents) throws {
    let file: JSONValue = [
      "version": .integer(Int64(Self.version)), "saved": JSONValue(contents.saved.timeIntervalSince1970),
      "states": .object(contents.states.filter { RemoteTopics.states[$0.key] != nil }),
    ]
    let data = file.serialized
    guard data.count <= Self.limit else { return remove() }
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url, options: [.atomic])
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
  }

  public func remove() { try? FileManager.default.removeItem(at: url) }
}
