import SwiftUI
import TorrentEngine

/// Whether the screen stays on while something moves, on the Background and Battery page. iOS lets an app keep nothing
/// else awake, and only while it's on screen.
struct ScreenAwakeSection: View {
  @Environment(AppSettings.self) private var settings

  var body: some View {
    @Bindable var settings = settings
    Section {
      Picker("Keep the screen on", selection: $settings.keepAwake) {
        ForEach(KeepAwake.allCases, id: \.self) { Text($0.title).tag($0) }
      }
      if settings.keepAwake != .never {
        Picker(
          "On battery",
          selection: Binding { KeepAwake.batteryLevel(near: settings.keepAwakeBatteryLevel) } set: { settings.keepAwakeBatteryLevel = $0 }
        ) {
          ForEach(KeepAwake.batteryLevels, id: \.self) { Text(KeepAwake.batteryTitle($0)).tag($0) }
        }
      }
    } footer: {
      Text("Only while Swirl is open. When you leave it, iOS decides how long transfers go on.")
    }
  }
}
