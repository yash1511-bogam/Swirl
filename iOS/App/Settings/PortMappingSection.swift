import SwiftUI
import TorrentEngine

/// Port forwarding on the Connection page: the switch, what the router said, and what to do when it didn't work.
struct PortMappingSection: View {
  @Environment(AppSettings.self) private var settings
  @Environment(TorrentStore.self) private var store

  var body: some View {
    @Bindable var settings = settings
    let status = store.statistics.portMapping
    // A server's own switch asks nothing of this device's local network, and it tries again by itself.
    let isServers = store.remote != nil
    let isOn = settings.portMapping && (isServers || settings.localNetworkRequested)
    Section {
      // Asking the router also waits for the local network step in setup, so this shows whether it's really on.
      Toggle(
        "Open the port on my router automatically",
        isOn: Binding {
          isOn
        } set: { enabled in
          settings.portMapping = enabled
          if enabled, !isServers { settings.localNetworkRequested = true }
        })
      if isOn {
        Label(status.summary, systemImage: status.symbol)
          .foregroundStyle(status.phase == .open ? Color.green : status.phase == .failed ? Color.orange : Color.secondary)
        if status.phase == .open {
          if let endpoint = status.outsideEndpoint { LabeledContent("Outside address", value: endpoint) }
          if let transports = status.transports { LabeledContent("Open for", value: transports) }
          if let router = status.routerName ?? status.routerAddress { LabeledContent("Router", value: router) }
          if let foundBy = status.foundBy {
            LabeledContent("Found") { Text(foundBy == .search ? "By searching the network" : "By asking the router directly") }
          }
          LabeledContent("Renews") {
            if status.isPermanent {
              Text("Never, removed when Swirl quits")
            } else if let date = status.renewsAt {
              Text(date, format: .relative(presentation: .named))
            }
          }
          if let ipv6 = status.ipv6Summary { LabeledContent("IPv6", value: ipv6) }
        }
        if status.showsVPNChoice || settings.portMappingInVPN {
          Toggle("Ask the VPN for a port by NAT-PMP", isOn: $settings.portMappingInVPN)
        }
        // A server asks its own router again with the right to manage it there.
        if !isServers || store.allowsShown("portMapping.retry") {
          Button("Try Again") { store.retryPortMapping() }
            .disabled(status.phase == .working || status.phase == .idle)
        }
      }
    } header: {
      Text("Port Forwarding")
    } footer: {
      VStack(alignment: .leading, spacing: 6) {
        if isOn, let details = status.details { Text(details) }
        if isOn, let next = status.nextTry, status.phase == .failed { Text("Tries again \(next, format: .relative(presentation: .named))") }
        if isOn, !isServers, !MulticastPermission.isGranted {
          // UPnP searches by multicast, which iOS only allows apps that Apple gave a permission for. Said also when nothing
          // answered, because a router that only answers that search can't be found from here.
          Text("iOS lets apps search the network only with a permission from Apple, so Swirl asks the router directly.")
        }
        if isOn, settings.portMappingInVPN || status.showsVPNChoice {
          Text("Some VPN services open a port by NAT-PMP. Swirl then listens on the port the VPN opens.")
        }
        Text("Others can connect to Swirl directly, which makes transfers faster. The port is closed again when no transfer runs and when Swirl quits.")
      }
    }
  }
}

extension PortMappingStatus {
  /// The symbol beside the status, which the words beside it say too.
  var symbol: String {
    switch phase {
    case .open: "checkmark.circle.fill"
    case .failed: "exclamationmark.triangle.fill"
    case .working: "arrow.triangle.2.circlepath"
    case .blocked: "minus.circle"
    case .idle, .off: "pause.circle"
    }
  }
}
