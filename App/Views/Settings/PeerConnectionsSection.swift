import SwiftUI
import TorrentEngine

/// How Swirl connects to peers, on the Advanced page: TCP and uTP side by side, uTP first, or TCP alone, and what
/// stands in uTP's way now.
struct PeerConnectionsSection: View {
  @Environment(AppSettings.self) private var settings
  @Environment(TorrentStore.self) private var store

  var body: some View {
    @Bindable var settings = settings
    let status = store.statistics.utp
    CardSection {
      Picker("Connect by", selection: $settings.peerTransport) {
        ForEach(PeerTransportSettings.Mode.offered, id: \.self) { mode in Text(mode.title).tag(mode) }
      }
      if settings.peerTransport.usesUTP {
        if let problem = status.problem {
          Label {
            VStack(alignment: .leading, spacing: 2) {
              if status.isWaiting { Text("uTP is waiting") } else { Text("uTP is off") }
              Text(problem)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
          } icon: {
            Image(systemName: status.isWaiting ? "clock" : "exclamationmark.triangle")
              .foregroundStyle(.orange)
          }
          .accessibilityElement(children: .combine)
        } else {
          LabeledContent("uTP connections", value: status.connections.formatted())
          // Whether peers behind closed routers can be met halfway: HolepunchStatusRow.swift.
          HolepunchStatusRow(status: store.statistics.holepunch)
        }
        if status.holdsBackTCP {
          Text("The line is full, so TCP uploads a little slower for now and uTP isn’t pushed aside.")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }
    } header: {
      Text("Peer Connections")
    } footer: {
      Text("uTP gives way to everything else on your network, so that calls, games and video stay smooth while Swirl uploads. TCP reaches the peers that have no uTP.")
    }
  }
}

extension PeerTransportSettings.Mode {
  var title: String {
    switch self {
    case .tcpAndUTP: String(localized: "TCP and uTP")
    case .preferUTP: String(localized: "Prefer uTP")
    case .onlyTCP: String(localized: "Only TCP")
    // Not offered in the app: only tests choose it.
    case .onlyUTP: "uTP"
    }
  }
}
