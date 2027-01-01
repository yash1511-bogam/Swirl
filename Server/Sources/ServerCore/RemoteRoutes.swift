import Foundation

/// Which person a remote connection belongs to. Swirl Server has a `RemoteServer` of RemoteKit's for each person, behind one TLS
/// listener with one key, so each connection is handed to one of them once its handshake proved the device's key: to the person
/// whose device it is, or else to the one who opened pairing last, since that's the only one a new device can pair with.
public struct RemoteRoutes: Sendable, Equatable {
  private var owners: [Data: Int] = [:]
  /// Who opened pairing last, by their place in the settings file.
  public private(set) var pairing: Int?

  public init() {}

  /// A person's paired devices, by the SHA-256 of their keys, after any change. A key belongs to one person: when another had
  /// it too, it's theirs no longer, and it comes back by its earlier owner so that it can be removed there.
  @discardableResult
  public mutating func update(person: Int, keys: Set<Data>) -> [Data: Int] {
    var moved: [Data: Int] = [:]
    for (key, owner) in owners where owner == person && !keys.contains(key) { owners[key] = nil }
    for key in keys {
      if let owner = owners[key], owner != person { moved[key] = owner }
      owners[key] = person
    }
    return moved
  }

  public mutating func opened(person: Int) { pairing = person }

  /// The person whose device has this key, or who pairs; nil when nobody does.
  public func person(for key: Data) -> Int? { owners[key] ?? pairing }

  public func owner(of key: Data) -> Int? { owners[key] }

  /// How many devices each person has, for the log.
  public var counts: [Int: Int] { owners.values.reduce(into: [:]) { $0[$1, default: 0] += 1 } }
}
