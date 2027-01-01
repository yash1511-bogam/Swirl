import Foundation

/// A web download's own speed limit while its details change it: what the switch and the number show, in kilobytes per
/// second as a transfer's, and the limits that were asked for and that the download hasn't shown yet. Only a limit that was
/// changed elsewhere, or that a server took back because it refused it, comes in from the download, so that a slider isn't
/// pulled back by what it asked for a moment ago. The Mac's details and the iPhone's share it.
struct WebLimitDraft {
  var isOn = false
  var kilobytes = 1_000
  /// In the order they were asked for. The download shows them in that order, or only the newest of some.
  private var asked: [Int?] = []

  /// About a gigabyte a second, as Android's details take it.
  static let largestKilobytes = 1_000_000

  init(_ limit: Int?) { show(limit) }

  /// Bytes per second as chosen, nil for none.
  var limit: Int? { isOn ? Self.bytes(kilobytes) : nil }

  /// Shows the download's limit as it is, and forgets what was asked for.
  mutating func show(_ limit: Int?) {
    isOn = limit != nil
    kilobytes = limit.map { min(max($0 / 1024, 1), Self.largestKilobytes) } ?? 1_000
    asked = []
  }

  /// Whether the choice is another limit than the download's, as far as whole kilobytes tell, so that it has to be asked for.
  /// It's then expected back.
  mutating func needsAsking(_ current: Int?) -> Bool {
    guard limit != current.map({ Self.bytes($0 / 1024) }) else { return false }
    // One that never shows them, such as a download removed meanwhile, doesn't make the list grow.
    asked = Array((asked + [limit]).suffix(64))
    return true
  }

  /// The download's limit changed: one that was asked for is expected, and any other one is shown.
  mutating func follow(_ limit: Int?) {
    if let index = asked.firstIndex(of: limit) { asked.removeFirst(index + 1) } else { show(limit) }
  }

  private static func bytes(_ kilobytes: Int) -> Int { min(max(kilobytes, 1), largestKilobytes) * 1024 }
}
