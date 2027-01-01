import SwiftUI
import TorrentEngine

/// What adding a torrent to the cloud asks besides the place: whether its files may be there already, and for a
/// private torrent, that nothing more is given back once they've arrived while seeding from the cloud is off.
struct CloudAddOptions: View {
  @Environment(AppSettings.self) private var settings
  @Binding var usesFilesThere: Bool
  var isPrivate = false

  var body: some View {
    Toggle(isOn: $usesFilesThere) {
      VStack(alignment: .leading, spacing: 2) {
        Text("Use files that are already there")
        Text(CloudAddOptions.filesThereNote)
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
    if isPrivate, !settings.cloudSeeding.isOn {
      Label(CloudAddOptions.privateNote, systemImage: "exclamationmark.triangle")
        .font(.callout)
        .foregroundStyle(.secondary)
    }
  }

  static var filesThereNote: String {
    String(
      localized:
        "Files of this torrent that are in the cloud folder already are read and checked first, and only what’s missing or different is sent. Services may charge for reading."
    )
  }

  static var privateNote: String {
    String(
      localized:
        "This torrent is private. Once its files are in the cloud, nothing more is given back to others while seeding from the cloud is off, and its trackers may count that against you. You can turn on seeding from the cloud in Settings."
    )
  }
}
