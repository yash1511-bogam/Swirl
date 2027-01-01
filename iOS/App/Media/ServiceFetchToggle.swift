import CloudStorage
import SwiftUI

/// "Let the service fetch it" in the card for web downloads, where they go to a cloud connection whose service loads a
/// file from its address itself (`CloudDownloadPlaces.fetchingServices`): the file goes from the website to the service, and
/// this device's connection isn't used. A paired server's connections are the server's, which its own copy of the store knows.
struct ServiceFetchToggle: View {
  @Bindable var draft: LinkDraft
  @Environment(CloudStore.self) private var cloud
  @Environment(TorrentStore.self) private var store
  @Environment(AppSettings.self) private var settings

  var body: some View {
    // Where the files go: the place picked here, the chosen category's, or the usual one.
    let place = draft.location ?? store.shownCategories.place(of: draft.category) ?? settings.downloadLocation
    if let service = cloud.fetchingService(for: place) {
      VStack(alignment: .leading, spacing: 4) {
        Toggle("Let the service fetch it", isOn: $draft.letsServiceFetch)
          .font(.subheadline.weight(.medium))
          .frame(minHeight: Metrics.touch)
        Text(
          "\(service.title) downloads the file from the website itself, so it doesn’t pass through this device and uses none of its data. The link has to work from anywhere on the internet without a sign-in, and the website has to say how large the file is; otherwise it comes through this device. Its checksum is checked afterwards where the service allows."
        )
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      }
    }
  }
}
