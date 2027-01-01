import SwiftUI
import TorrentEngine

/// Seeding from the cloud, on the Downloads page: whether transfers go on sharing their files from the cloud once
/// they arrived there, how much may be read from each connection in a month, and what that would read now, said before
/// it's turned on. iOS ends work in the background, so it seeds while Swirl may run, as every transfer does.
struct CloudSeedingSection: View {
  @Environment(AppSettings.self) private var settings
  @Environment(TorrentStore.self) private var store
  @State private var estimate: CloudSeedingEstimate?

  var body: some View {
    @Bindable var settings = settings
    Section {
      Toggle("Seed from the cloud", isOn: $settings.cloudSeeding.isOn)
      Picker("Monthly limit for reading", selection: $settings.cloudSeeding.monthlyLimit) {
        Text("None").tag(Int64(0))
        // A value from another device that isn't one of these is still shown.
        ForEach(Array(Set(CloudSeedingSettings.monthlyLimits + [settings.cloudSeeding.monthlyLimit].filter { $0 > 0 })).sorted(), id: \.self) { bytes in
          Text(Format.bytes(bytes)).tag(bytes)
        }
      }
      .disabled(!settings.cloudSeeding.isOn)
    } header: {
      Text("Seeding from the Cloud")
    } footer: {
      VStack(alignment: .leading, spacing: 6) {
        Text(Self.note)
        if let estimate, let text = Self.summary(of: estimate) { Text(text) }
      }
    }
    .task(id: settings.cloudSeeding) {
      // The estimate is the engine's of the device that's shown: a server counts its own.
      estimate = nil
      if let mirror = store.shownMirror {
        estimate = await mirror.cloudSeedingEstimate()
      } else if store.remote == nil {
        estimate = await store.session.cloudSeedingEstimate()
      }
    }
  }

  static var note: String {
    String(
      localized:
        "Once a transfer’s files are in the cloud, Swirl goes on sharing them from there until the transfer’s seeding goals are reached. Every piece someone gets is read from the service first, which some services charge for, and it goes through your connection twice. The limit counts for each cloud connection, for everything Swirl reads there in a month."
    )
  }

  /// What it would read now, for the transfers there are.
  static func summary(of estimate: CloudSeedingEstimate) -> String? {
    guard estimate.transfers > 0 else { return nil }
    var parts = [
      String(localized: "Transfers in the cloud: \(estimate.transfers). Seeding them to their goals reads about \(Format.bytes(estimate.reading)) from the services.")
    ]
    if let month = estimate.monthAtUploadLimit { parts.append(String(localized: "At your upload limit, at most \(Format.bytes(month)) a month.")) }
    return parts.joined(separator: " ")
  }
}
