import SwiftUI
import TorrentEngine

/// Whether peers behind closed routers can be met with another peer's help, under uTP's line on the Advanced page:
/// how many were, or why it's off.
struct HolepunchStatusRow: View {
  let status: HolepunchStatus

  var body: some View {
    if let problem = status.problem {
      Label {
        VStack(alignment: .leading, spacing: 2) {
          Text("Holepunching is off")
          Text(problem)
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
      } icon: {
        Image(systemName: "exclamationmark.triangle")
          .foregroundStyle(.orange)
      }
      .accessibilityElement(children: .combine)
    } else {
      LabeledContent("Met through other peers", value: status.connected.formatted())
    }
  }
}
