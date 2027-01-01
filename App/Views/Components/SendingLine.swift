import SwiftUI
import TorrentEngine

/// The upload half of a transfer to the cloud: how much of it arrived there, how fast it goes, how long it still
/// takes, and when it's tried again if something stopped it. The transfer's own bar is the download's.
struct SendingLine: View {
  let sending: SendingProgress
  var isCompact = false

  var body: some View {
    VStack(alignment: .leading, spacing: 3) {
      ProgressBar(value: sending.progress, tint: .teal, height: isCompact ? 3 : 4)
      if !isCompact {
        Label(SendingLine.summary(sending), systemImage: sending.problem == nil ? "icloud.and.arrow.up" : "exclamationmark.icloud")
          .labelStyle(.titleAndIcon)
          .font(.caption)
          .foregroundStyle(.secondary)
          .monospacedDigit()
          .lineLimit(1)
      }
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(Text("Upload to the cloud"))
    .accessibilityValue(Text(SendingLine.summary(sending)))
  }

  static func summary(_ sending: SendingProgress) -> String {
    var parts = [String(localized: "In the cloud: \(Format.percent(sending.progress))")]
    if sending.places > 1 { parts.append(String(localized: "Places: \(sending.places)")) }
    if sending.rate >= 1 { parts.append("↑ " + Format.rate(sending.rate)) }
    if let eta = sending.eta { parts.append(Format.eta(eta)) }
    if sending.problem != nil, let retryAt = sending.retryAt {
      parts.append(String(localized: "Next try at \(retryAt.formatted(date: .omitted, time: .shortened))"))
    } else if sending.pace != nil {
      parts.append(String(localized: "The download follows the upload"))
    }
    return parts.joined(separator: " · ")
  }
}
