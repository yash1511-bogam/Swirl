import SwiftUI
import TorrentEngine

/// When Swirl keeps the Mac awake, on the General page, and whether it does now.
struct KeepAwakeSection: View {
  @Environment(AppSettings.self) private var settings
  @Environment(SleepPrevention.self) private var prevention: SleepPrevention?
  private var power: PowerSupply { PowerSupply.shared }

  var body: some View {
    @Bindable var settings = settings
    CardSection {
      Picker("Keep the Mac awake", selection: $settings.keepAwake) {
        ForEach(KeepAwake.allCases, id: \.self) { Text($0.title).tag($0) }
      }
      // A Mac without a battery, or a UPS, has nothing to choose here.
      if power.state.hasBattery {
        Picker(
          "On battery",
          selection: Binding { KeepAwake.batteryLevel(near: settings.keepAwakeBatteryLevel) } set: { settings.keepAwakeBatteryLevel = $0 }
        ) {
          ForEach(KeepAwake.batteryLevels, id: \.self) { Text(KeepAwake.batteryTitle($0)).tag($0) }
        }
        .disabled(settings.keepAwake == .never)
      }
    } header: {
      Text("Sleep")
    } footer: {
      VStack(alignment: .leading, spacing: 4) {
        if let status { Text(status) }
        Text("The display can still turn off. Closing the lid or choosing Sleep from the Apple menu always puts the Mac to sleep.")
      }
      .foregroundStyle(.secondary)
    }
  }

  private var status: String? {
    guard let prevention else { return nil }
    if prevention.isKeepingAwake { return String(localized: "Swirl is keeping the Mac awake now.") }
    return prevention.isHeldBackByBattery ? String(localized: "The Mac may sleep now, because the battery is below the level you chose.") : nil
  }
}
