import Foundation

/// How sure a destination is that one of a torrent's files arrived whole. The engine doesn't know the services, so the
/// destination's sink says it.
public enum FileCheck: String, Codable, Sendable, Hashable, CaseIterable {
  /// The service's own checksum of the file is the one that was worked out while sending.
  case checked
  /// The service states no checksum that could be compared, but the file there is as large as what was sent.
  case sizeMatches
  /// Nothing could be compared.
  case notChecked

  /// One that a later version knows, and this one doesn't, says nothing, so the rest of what was saved can still be read.
  public init(from decoder: any Decoder) throws {
    let text = try decoder.singleValueContainer().decode(String.self)
    self = FileCheck(rawValue: text) ?? .notChecked
  }
}

extension TorrentFileSink {
  /// A sink that compares nothing says so.
  public var check: FileCheck { .notChecked }
}
