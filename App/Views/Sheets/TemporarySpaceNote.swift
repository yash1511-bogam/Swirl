import SwiftUI
import TorrentEngine

/// Says before a torrent goes to the cloud that its pieces are too large for memory, so that they wait on this Mac for a
/// while on their way, and how much room is missing if there isn't enough. Then it can't be added.
struct TemporarySpaceNote: View {
  let space: TemporarySpace

  var body: some View {
    Text(space.note)
      .font(.callout)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
    if let problem = space.problem { ProblemLabel(text: problem) }
  }
}
