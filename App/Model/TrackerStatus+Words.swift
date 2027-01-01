import Foundation
import TorrentEngine

/// What the Trackers part of the Mac's inspector and of the iPhone's and iPad's details says about a tracker beyond its
/// state: the numbers it counted, also for a transfer that doesn't run, and how IPv4 and IPv6 each fared (BEP 7).
extension TrackerStatus {
  /// Seeds, leechers and finished downloads as the tracker counted them.
  var countWords: [String] {
    var parts: [String] = []
    if let seeders { parts.append(String(localized: "\(seeders) seeds")) }
    if let leechers { parts.append(String(localized: "\(leechers) leechers")) }
    if let downloaded { parts.append(String(localized: "Downloads: \(downloaded)")) }
    return parts
  }

  /// One line for each kind of address, when it's announced to over both.
  var familyLines: [String] {
    guard families.count > 1 else { return [] }
    return families.map { family in
      let words =
        switch family.state {
        case .working: String(localized: "\(family.peersReceived) peers received")
        case .updating: String(localized: "Announcing…")
        case .failed: family.message ?? String(localized: "Couldn’t reach the tracker")
        case .notContacted: String(localized: "Not contacted yet")
        case .disabled: String(localized: "Disabled")
        }
      return "\(family.family == .ipv6 ? "IPv6" : "IPv4") · \(words)"
    }
  }

  /// Whether it has numbers to show although it wasn't announced to, such as for a paused transfer.
  var hasCountsOnly: Bool { state == .notContacted && countedAt != nil }
}
