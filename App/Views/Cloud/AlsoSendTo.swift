import CloudStorage
import SwiftUI

/// More cloud folders that get a new transfer's files too: straight from the download next to a cloud folder, or as
/// a copy of what's saved on this Mac.
struct AlsoSendToPicker: View {
  @Environment(CloudStore.self) private var cloud
  @Binding var copies: [CloudLocation]
  /// Where the files go first, which isn't offered again.
  let location: SaveLocation
  @State private var choosing: CloudAccount?

  var body: some View {
    if !cloud.places.isEmpty {
      LabeledContent("Also Send To") {
        VStack(alignment: .trailing, spacing: 4) {
          ForEach(copies, id: \.self) { place in
            HStack(spacing: 6) {
              LocationLabel(location: .cloud(place)).lineLimit(1).truncationMode(.middle)
              Button {
                copies.removeAll { $0 == place }
              } label: {
                Image(systemName: "minus.circle")
              }
              .buttonStyle(.borderless)
              .accessibilityLabel(Text("Remove \(cloud.title(of: place))"))
            }
          }
          // A group has room for eight places, the first one included.
          if copies.count < 7 {
            Menu("Add Cloud Folder") {
              ForEach(cloud.places) { account in
                Button { choosing = account } label: { Label { Text("\(account.name)…") } icon: { account.provider.logo } }
              }
            }
            .fixedSize()
          }
        }
      }
      .appSheet(item: $choosing) { account in
        CloudFolderPicker(account: account, start: "") { path in
          let place = CloudLocation(account: account.id, path: path)
          if place != location.cloud, !copies.contains(place) { copies.append(place) }
        }
      }
      if !copies.isEmpty {
        Text(location.cloud == nil
          ? "A copy of what’s saved on this device goes to each of these as well."
          : "The same files go to each of these at once, straight from the download.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
    }
  }
}
