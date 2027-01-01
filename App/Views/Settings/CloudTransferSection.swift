import SwiftUI
import TorrentEngine

/// Between downloading and uploading to the cloud, on the Downloads page: whether checked pieces may wait on this
/// device when the upload is slower than the download, how much room they get there, and how fast uploads may go.
struct CloudTransferSection: View {
  @Environment(AppSettings.self) private var settings

  var body: some View {
    @Bindable var settings = settings
    CardSection {
      Picker("Buffer on this device", selection: $settings.cloudTransfers.buffer) {
        Text("Off").tag(CloudTransferSettings.Buffer.off)
        Text("Automatic").tag(CloudTransferSettings.Buffer.automatic)
        Text("Set Size").tag(CloudTransferSettings.Buffer.size)
      }
      if settings.cloudTransfers.buffer == .size {
        Picker("Buffer size", selection: $settings.cloudTransfers.size) {
          // A value from another device that isn't one of these is still shown.
          ForEach(Array(Set(CloudTransferSettings.sizes + [settings.cloudTransfers.size])).sorted(), id: \.self) { bytes in
            Text(Format.bytes(bytes)).tag(bytes)
          }
        }
      }
      Picker("Upload limit to the cloud", selection: $settings.cloudTransfers.uploadLimit) {
        Text("None").tag(Int?.none)
        ForEach(Array(Set(CloudTransferSettings.uploadLimits + [settings.cloudTransfers.uploadLimit].compactMap { $0 })).sorted(), id: \.self) { rate in
          Text(Format.rate(Double(rate))).tag(Int?.some(rate))
        }
      }
    } header: {
      Text("Cloud Transfers")
    } footer: {
      VStack(alignment: .leading, spacing: 6) {
        Text(CloudTransferSection.note(for: settings.cloudTransfers.buffer))
        Text("The limit applies to everything that transfers send to the cloud together.")
      }
      .foregroundStyle(.secondary)
    }
  }

  static func note(for buffer: CloudTransferSettings.Buffer) -> LocalizedStringKey {
    switch buffer {
    case .off: "Pieces only wait in memory. When the upload is slower than the download, the download waits for it."
    case .automatic:
      "When the upload is slower than the download, checked pieces wait on this device, encrypted, in up to a quarter of its free space and no more than 4 GB, so that the download keeps going. They’re removed once they’re sent."
    case .size:
      "When the upload is slower than the download, checked pieces wait on this device, encrypted, up to this size, so that the download keeps going. They’re removed once they’re sent."
    }
  }
}
