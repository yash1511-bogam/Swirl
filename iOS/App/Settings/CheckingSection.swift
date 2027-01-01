import SwiftUI
import TorrentEngine

/// Regular checks on the Advanced page (D2): whether finished downloads are read again from time to time, and how often.
struct CheckingSection: View {
  @Environment(AppSettings.self) private var settings

  var body: some View {
    @Bindable var settings = settings
    Section {
      Toggle("Check finished downloads regularly", isOn: $settings.regularChecks)
      if settings.regularChecks {
        Picker("How Often", selection: $settings.regularCheckDays) {
          ForEach(CheckSettings.intervals, id: \.self) { days in Text(Self.title(days)).tag(days) }
        }
      }
    } header: {
      Text("Regular Checks")
    } footer: {
      // iOS stops apps soon after they leave the screen, so a check can't go on for long in the background.
      Text("Swirl reads finished downloads again and downloads anything damaged once more. Checks start while the device is charging and cool, and only go on while Swirl is open.")
    }
  }

  static func title(_ days: Int) -> String {
    switch days {
    case ...7: String(localized: "Every week")
    case 31...: String(localized: "Every three months")
    default: String(localized: "Every month")
    }
  }
}

/// Pause Check and Resume Check, for transfers whose files are being checked.
struct CheckButtons: View {
  @Environment(TorrentStore.self) private var store
  let ids: [TorrentID]

  var body: some View {
    let checks = store.torrents.filter { ids.contains($0.id) }.compactMap(\.check)
    if checks.contains(where: { !$0.isPaused }) { Button("Pause Check", systemImage: "pause.circle") { store.pauseCheck(ids) } }
    if checks.contains(where: \.isPaused) { Button("Resume Check", systemImage: "play.circle") { store.resumeCheck(ids) } }
  }
}
