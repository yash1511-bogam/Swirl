import SwiftUI
import TorrentEngine

/// Says before a torrent goes to the cloud that its pieces are too large for memory, so that they wait on this device for
/// a while on their way, and how much room is missing if there isn't enough. Then it can't be added.
struct TemporarySpaceSection: View {
  let space: TemporarySpace

  var body: some View {
    Section {
      Label {
        Text(space.note).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      } icon: {
        Image(systemName: "internaldrive").foregroundStyle(.secondary).accessibilityHidden(true)
      }
      .font(.footnote)
      if let problem = space.problem { NoticeLabel(text: problem) }
    }
    .listRowBackground(Color.cardFill)
  }
}
