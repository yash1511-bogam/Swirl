import SwiftUI
import TorrentEngine

/// Above the transfers while something holds back every one of them: a condition, or a time plan that pauses them all
///. It says why in the engine's words, and offers to go on where that's a choice rather than protection, such as the
/// mobile data limit but not the heat. Each transfer that waits says why in its row and in the inspector too.
struct WaitingBanner: View {
  @Environment(TorrentStore.self) private var store
  @Environment(AppSettings.self) private var settings
  @Environment(\.openWindow) private var openWindow
  @AppStorage(SettingsPane.storageKey) private var pane: SettingsPane = .general

  var body: some View {
    if store.hasLoaded, !store.torrents.isEmpty, let reason = store.waitReason {
      HStack(spacing: 10) {
        Image(systemName: reason.symbol)
          .foregroundStyle(.orange)
          .accessibilityHidden(true)
        Text(reason.message)
          .lineLimit(2)
          .fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 8)
        // The conditions it turns off are this Mac's own, not those of a server that's shown.
        if store.remote == nil, settings.canAllowAnyway(reason) {
          Button("Continue Anyway") { settings.allowAnyway(reason) }
            .help("Turns this condition off")
        }
        Button("Settings…") {
          pane = reason.isCondition ? .queue : .bandwidth
          openWindow(id: "settings")
        }
        .help(reason.isCondition ? "Settings › Queue" : "Settings › Bandwidth")
      }
      .buttonStyle(.borderless)
      .padding(.horizontal, 16)
      .padding(.vertical, 9)
      .raisedGlass(in: .capsule)
      .accessibilityElement(children: .contain)
    }
  }
}
