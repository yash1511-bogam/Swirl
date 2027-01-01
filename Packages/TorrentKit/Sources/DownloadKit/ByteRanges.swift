#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation

/// Bytes of a file, as sorted ranges that neither touch nor overlap.
public struct ByteRanges: Sendable, Hashable, Codable {
  public private(set) var ranges: [Range<Int64>] = []

  public init(_ ranges: [Range<Int64>] = []) {
    for range in ranges { insert(range) }
  }

  /// How many bytes there are.
  public var count: Int64 { ranges.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) } }
  public var isEmpty: Bool { ranges.isEmpty }

  public mutating func insert(_ range: Range<Int64>) {
    guard !range.isEmpty, range.lowerBound >= 0 else { return }
    var lower = range.lowerBound, upper = range.upperBound
    var kept: [Range<Int64>] = []
    kept.reserveCapacity(ranges.count + 1)
    var placed = false
    for existing in ranges {
      if existing.upperBound < lower {
        kept.append(existing)
      } else if existing.lowerBound > upper {
        if !placed {
          kept.append(lower..<upper)
          placed = true
        }
        kept.append(existing)
      } else {
        lower = min(lower, existing.lowerBound)
        upper = max(upper, existing.upperBound)
      }
    }
    if !placed { kept.append(lower..<upper) }
    ranges = kept
  }

  public mutating func insert(_ other: ByteRanges) {
    for range in other.ranges { insert(range) }
  }

  public mutating func remove(_ range: Range<Int64>) {
    guard !range.isEmpty else { return }
    var kept: [Range<Int64>] = []
    kept.reserveCapacity(ranges.count + 1)
    for existing in ranges {
      if existing.upperBound <= range.lowerBound || existing.lowerBound >= range.upperBound {
        kept.append(existing)
        continue
      }
      if existing.lowerBound < range.lowerBound { kept.append(existing.lowerBound..<range.lowerBound) }
      if existing.upperBound > range.upperBound { kept.append(range.upperBound..<existing.upperBound) }
    }
    ranges = kept
  }

  public func contains(_ range: Range<Int64>) -> Bool {
    guard !range.isEmpty else { return true }
    return ranges.contains { $0.lowerBound <= range.lowerBound && $0.upperBound >= range.upperBound }
  }

  public func contains(_ offset: Int64) -> Bool { ranges.contains { $0.contains(offset) } }

  /// The parts of `range` that aren't here.
  public func gaps(in range: Range<Int64>) -> [Range<Int64>] {
    var result: [Range<Int64>] = []
    var cursor = range.lowerBound
    for existing in ranges where existing.upperBound > range.lowerBound {
      if existing.lowerBound >= range.upperBound { break }
      if existing.lowerBound > cursor { result.append(cursor..<existing.lowerBound) }
      cursor = max(cursor, existing.upperBound)
      if cursor >= range.upperBound { break }
    }
    if cursor < range.upperBound { result.append(cursor..<range.upperBound) }
    return result
  }

  /// The parts of `range` that are here.
  public func overlap(with range: Range<Int64>) -> [Range<Int64>] {
    ranges.compactMap { existing in
      let lower = max(existing.lowerBound, range.lowerBound), upper = min(existing.upperBound, range.upperBound)
      return lower < upper ? lower..<upper : nil
    }
  }

  /// How far from `start` every byte is here.
  public func end(from start: Int64) -> Int64 {
    ranges.first { $0.lowerBound <= start && $0.upperBound > start }?.upperBound ?? start
  }

  public init(from decoder: any Decoder) throws {
    let pairs = try decoder.singleValueContainer().decode([Int64].self)
    guard pairs.count % 2 == 0 else { throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "pairs")) }
    for index in stride(from: 0, to: pairs.count, by: 2) where pairs[index] < pairs[index + 1] { insert(pairs[index]..<pairs[index + 1]) }
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(ranges.flatMap { [$0.lowerBound, $0.upperBound] })
  }
}

/// Adds up bytes with one of the kinds of checksum.
struct DigestHasher {
  private enum Kind {
    case sha256(SHA256)
    case sha384(SHA384)
    case sha512(SHA512)
    case sha1(Insecure.SHA1)
    case md5(Insecure.MD5)
  }
  let algorithm: DownloadDigest.Algorithm
  private var kind: Kind

  init(_ algorithm: DownloadDigest.Algorithm) {
    self.algorithm = algorithm
    kind =
      switch algorithm {
      case .sha256: .sha256(SHA256())
      case .sha384: .sha384(SHA384())
      case .sha512: .sha512(SHA512())
      case .sha1: .sha1(Insecure.SHA1())
      case .md5: .md5(Insecure.MD5())
      }
  }

  mutating func update(_ data: Data) {
    switch kind {
    case .sha256(var hasher):
      hasher.update(data: data)
      kind = .sha256(hasher)
    case .sha384(var hasher):
      hasher.update(data: data)
      kind = .sha384(hasher)
    case .sha512(var hasher):
      hasher.update(data: data)
      kind = .sha512(hasher)
    case .sha1(var hasher):
      hasher.update(data: data)
      kind = .sha1(hasher)
    case .md5(var hasher):
      hasher.update(data: data)
      kind = .md5(hasher)
    }
  }

  func finalize() -> Data {
    switch kind {
    case .sha256(let hasher): Data(hasher.finalize())
    case .sha384(let hasher): Data(hasher.finalize())
    case .sha512(let hasher): Data(hasher.finalize())
    case .sha1(let hasher): Data(hasher.finalize())
    case .md5(let hasher): Data(hasher.finalize())
    }
  }

  static func hash(_ data: Data, _ algorithm: DownloadDigest.Algorithm) -> Data {
    var hasher = DigestHasher(algorithm)
    hasher.update(data)
    return hasher.finalize()
  }
}

/// The checksums a file has to match: the best of each kind, and only one of each.
enum ExpectedDigests {
  /// Hand-given ones first, then those of a Metalink file, the server and a checksum file, and within each the better kind.
  static func best(_ digests: [DownloadDigest]) -> [DownloadDigest] {
    let order: [DownloadDigest.Origin] = [.byHand, .metalink, .server, .checksumFile]
    var chosen: [DownloadDigest] = []
    for digest in digests.sorted(by: { (order.firstIndex(of: $0.origin) ?? 9, $0.algorithm.rank) < (order.firstIndex(of: $1.origin) ?? 9, $1.algorithm.rank) })
    where !chosen.contains(where: { $0.algorithm == digest.algorithm }) {
      chosen.append(digest)
    }
    // A weak one adds nothing once there's a strong one.
    if chosen.contains(where: { !$0.algorithm.isWeak }) { chosen.removeAll { $0.algorithm.isWeak } }
    return chosen
  }

  /// Whether two say different things about the same file.
  static func conflict(_ digests: [DownloadDigest], with others: [DownloadDigest]) -> Bool {
    digests.contains { mine in others.contains { $0.algorithm == mine.algorithm && $0.value != mine.value } }
  }
}
