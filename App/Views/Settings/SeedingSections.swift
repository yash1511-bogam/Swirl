import SwiftUI
import TorrentEngine

/// Super seeding on the Queue page: whether it starts by itself while Swirl is the only seed. Each transfer's menu has
/// its own switch.
struct SuperSeedingSection: View {
  @Environment(AppSettings.self) private var settings

  var body: some View {
    @Bindable var settings = settings
    CardSection {
      Toggle("Super seed while Swirl is the only seed", isOn: $settings.superSeedsAutomatically)
    } header: {
      Text("Super Seeding")
    } footer: {
      Text(
        "Each peer gets one piece at a time, and the next once it has passed that piece on, so the first full copy reaches everyone with far less uploading. It ends by itself once there are other seeds. Private torrents only super seed when you switch it on for them in a transfer’s menu."
      )
      .foregroundStyle(.secondary)
    }
  }
}

/// The upload speed that Swirl finds by itself, on the Bandwidth page, and what it does now.
struct UploadSpeedSection: View {
  @Environment(AppSettings.self) private var settings
  @Environment(TorrentStore.self) private var store

  var body: some View {
    @Bindable var settings = settings
    CardSection {
      Toggle("Find the best upload speed", isOn: $settings.findsUploadSpeed)
      if settings.findsUploadSpeed, let status = store.statistics.uploadSpeed {
        Text(Self.summary(status))
          .foregroundStyle(.secondary)
          .monospacedDigit()
      }
    } header: {
      Text("Upload Speed")
    } footer: {
      Text("Swirl tries out now and then whether uploads slow your downloads down, and keeps uploads just below that speed. Never above your own limit.")
        .foregroundStyle(.secondary)
    }
  }

  static func summary(_ status: UploadSpeedStatus) -> String {
    if status.isTesting { return String(localized: "Testing whether uploads slow downloads") }
    guard let limit = status.limit else { return String(localized: "No limit needed") }
    return String(localized: "Up to \(Format.rate(Double(limit)))")
  }
}
