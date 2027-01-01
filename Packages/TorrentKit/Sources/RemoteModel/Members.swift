import Foundation
import RemoteKit

/// A value from a server that can't be used: a member that's missing, or one with another kind of value than the bridge sends.
public struct RemoteDecodingError: Error, Sendable, Hashable, CustomStringConvertible {
  /// The member's name, with the names on the way to it, such as "torrents.name".
  public let path: String

  public init(path: String) { self.path = path }

  public var description: String { "Not usable: \(path)" }
}

/// The members of one JSON object from a server, read strictly: a member that's there has to have the kind of value the bridge
/// sends (Android/Bridge/Sources/SwirlBridge/JSON.swift), and a missing one, or a null, is nil. Members it doesn't know are left
/// alone, so a newer server can add some. Numbers are never guessed from text.
struct Members {
  let members: [String: JSONValue]
  let path: String

  init(_ value: JSONValue?, at path: String) throws {
    guard case .object(let members)? = value else { throw RemoteDecodingError(path: path) }
    self.members = members
    self.path = path
  }

  func fail(_ key: String) -> RemoteDecodingError { RemoteDecodingError(path: path.isEmpty ? key : path + "." + key) }

  /// The bridge leaves out what's nil, and the server takes out nulls before patches: both mean nothing.
  func member(_ key: String) -> JSONValue? {
    guard let value = members[key], value != .null else { return nil }
    return value
  }

  func object(_ key: String) throws -> Members? {
    guard let value = member(key) else { return nil }
    return try Members(value, at: path.isEmpty ? key : path + "." + key)
  }

  func text(_ key: String) throws -> String? {
    guard let value = member(key) else { return nil }
    guard case .string(let text) = value else { throw fail(key) }
    return text
  }

  func flag(_ key: String) throws -> Bool? {
    guard let value = member(key) else { return nil }
    guard case .bool(let flag) = value else { throw fail(key) }
    return flag
  }

  func int64(_ key: String) throws -> Int64? {
    guard let value = member(key) else { return nil }
    guard case .integer(let number) = value else { throw fail(key) }
    return number
  }

  func int(_ key: String) throws -> Int? {
    guard let number = try int64(key) else { return nil }
    guard let small = Int(exactly: number) else { throw fail(key) }
    return small
  }

  /// Whole numbers arrive as integers, whatever the server had: JSON has only numbers.
  func double(_ key: String) throws -> Double? {
    guard let value = member(key) else { return nil }
    switch value {
    case .integer(let number): return Double(number)
    case .double(let number): return number
    default: throw fail(key)
    }
  }

  /// Seconds since 1970, as the bridge sends dates.
  func date(_ key: String) throws -> Date? {
    guard let seconds = try double(key) else { return nil }
    // Years beyond any date a transfer has: a number like that is a mistake.
    guard abs(seconds) < 1e11 else { throw fail(key) }
    return Date(timeIntervalSince1970: seconds)
  }

  func list(_ key: String, limit: Int) throws -> [JSONValue]? {
    guard let value = member(key) else { return nil }
    guard case .array(let items) = value, items.count <= limit else { throw fail(key) }
    return items
  }

  func texts(_ key: String, limit: Int) throws -> [String]? {
    guard let items = try list(key, limit: limit) else { return nil }
    return try items.map { item in
      guard case .string(let text) = item else { throw fail(key) }
      return text
    }
  }

  // What has to be there.

  func needText(_ key: String) throws -> String {
    guard let value = try text(key) else { throw fail(key) }
    return value
  }

  func needFlag(_ key: String) throws -> Bool {
    guard let value = try flag(key) else { throw fail(key) }
    return value
  }

  func needInt64(_ key: String) throws -> Int64 {
    guard let value = try int64(key) else { throw fail(key) }
    return value
  }

  func needInt(_ key: String) throws -> Int {
    guard let value = try int(key) else { throw fail(key) }
    return value
  }

  func needDouble(_ key: String) throws -> Double {
    guard let value = try double(key) else { throw fail(key) }
    return value
  }

  func needDate(_ key: String) throws -> Date {
    guard let value = try date(key) else { throw fail(key) }
    return value
  }
}
