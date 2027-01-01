import Foundation

/// Hints that a torrent shares files with others (BEP 38): the info hashes of torrents that might (`similar`), and names of
/// collections it belongs to, such as a series' season (`collections`). They can be inside the info dictionary and outside
/// it, and both count. They come from strangers, so only a few of the right shape are kept.
public struct ReuseHints: Sendable, Hashable {
  public var similar: [Data]
  public var collections: [String]

  public static let maximumCount = 64
  public static let longestCollection = 256

  public init(similar: [Data] = [], collections: [String] = []) {
    self.similar = similar
    self.collections = collections
  }

  /// Reads the hints of a dictionary, the info dictionary or the one around it.
  public init(_ dictionary: BencodeValue?) {
    var similar: [Data] = []
    for value in dictionary?["similar"]?.list ?? [] where similar.count < Self.maximumCount {
      // Info hashes of version 1 or 2, or version 2's shortened to 20 bytes.
      guard let hash = value.data, hash.count == 20 || hash.count == 32, !similar.contains(hash) else { continue }
      similar.append(Data(hash))
    }
    var collections: [String] = []
    for value in dictionary?["collections"]?.list ?? [] where collections.count < Self.maximumCount {
      guard let data = value.data, !data.isEmpty, data.count <= Self.longestCollection, let name = String(data: data, encoding: .utf8),
        !name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }), !collections.contains(name)
      else { continue }
      collections.append(name)
    }
    self.init(similar: similar, collections: collections)
  }

  public var isEmpty: Bool { similar.isEmpty && collections.isEmpty }

  public func merged(with other: ReuseHints?) -> ReuseHints {
    guard let other else { return self }
    var merged = self
    for hash in other.similar where !merged.similar.contains(hash) && merged.similar.count < Self.maximumCount { merged.similar.append(hash) }
    for name in other.collections where !merged.collections.contains(name) && merged.collections.count < Self.maximumCount {
      merged.collections.append(name)
    }
    return merged
  }

  /// The hints as they're written into a dictionary.
  public var encoded: [Data: BencodeValue] {
    var dictionary: [Data: BencodeValue] = [:]
    if !similar.isEmpty { dictionary[Data("similar".utf8)] = .list(similar.map { .bytes($0) }) }
    if !collections.isEmpty { dictionary[Data("collections".utf8)] = .list(collections.map { .string($0) }) }
    return dictionary
  }

  /// Whether a torrent with these hints and those hashes may share files with one that has `other` and `otherHashes`, as
  /// either says. A hash of 20 bytes also stands for a version 2 hash that begins with it.
  public func relates(_ hashes: [Data], to other: ReuseHints, _ otherHashes: [Data]) -> Bool {
    func names(_ hints: [Data], _ hashes: [Data]) -> Bool {
      hints.contains { hint in hashes.contains { $0 == hint || (hint.count == 20 && $0.count == 32 && $0.prefix(20) == hint) } }
    }
    return names(similar, otherHashes) || names(other.similar, hashes) || !Set(collections).isDisjoint(with: other.collections)
  }
}
