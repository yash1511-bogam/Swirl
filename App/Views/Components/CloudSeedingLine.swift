import SwiftUI
import TorrentEngine

/// What a transfer to the cloud shares with others, for its card, its status and its details: whether it seeds from
/// the cloud and how much of the month's limit for reading is used, or why it shares less than it could.
struct CloudSeedingLine: View {
  let status: CloudSeedingStatus

  var body: some View {
    if let text = Self.summary(status) {
      Label(text, systemImage: status.notice == nil ? "icloud.and.arrow.down" : "exclamationmark.icloud")
        .labelStyle(.titleAndIcon)
        .font(.caption)
        .foregroundStyle(.secondary)
        .monospacedDigit()
        .lineLimit(3)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Sharing from the cloud"))
        .accessibilityValue(Text(text))
    }
  }

  /// Nil while there's nothing to say about it: it doesn't seed from the cloud, and nothing went wrong.
  static func summary(_ status: CloudSeedingStatus) -> String? {
    if let notice = status.notice { return notice }
    guard status.isOn else { return nil }
    return ([String(localized: "Seeds from the cloud")] + [month(status)].compactMap { $0 }).joined(separator: " · ")
  }

  /// How much was read from its connection this month, and of how much, if there's a limit.
  nonisolated static func month(_ status: CloudSeedingStatus) -> String? {
    if let limit = status.monthlyLimit {
      return String(localized: "Read this month: \(Format.bytes(status.readThisMonth)) of \(Format.bytes(limit))")
    }
    return status.readThisMonth > 0 ? String(localized: "Read this month: \(Format.bytes(status.readThisMonth))") : nil
  }

  /// The status of a transfer that seeds from the cloud, in its card's words.
  nonisolated static func seeding(_ torrent: TorrentSnapshot) -> String {
    let seeding = String(localized: "Seeding from the cloud to \(torrent.connectedPeers) peers")
    guard let status = torrent.cloudSeeding, let month = month(status) else { return seeding }
    return "\(seeding) · \(month)"
  }

  /// What its details say: what peers are offered, and how many of those pieces wait on this device.
  static func offered(_ status: CloudSeedingStatus) -> String {
    String(localized: "Pieces offered to others: \(status.offered) of \(status.pieces)")
  }

  /// Everything about it in one line, for the details.
  static func details(_ status: CloudSeedingStatus) -> String {
    ([offered(status)] + [summary(status) ?? String(localized: "Seeding from the cloud is off")]).joined(separator: " · ")
  }
}
