import SwiftUI

/// The lock on the Privacy page. Turning it on asks first, so that it's known to open before it's needed.
struct AppLockSection: View {
  @Environment(AppSettings.self) private var settings
  @Environment(AppLock.self) private var lock

  var body: some View {
    CardSection {
      Toggle("Lock Swirl", isOn: Binding { settings.locksApp } set: { $0 ? lock.turnOn() : lock.turnOff() })
      if let problem = lock.problem { Text(problem).foregroundStyle(.red) }
    } header: {
      Text("App Lock")
    } footer: {
      VStack(alignment: .leading, spacing: 6) {
        Text(
          "Swirl asks for your face, your fingerprint or what unlocks this device before it shows anything. That keeps others from looking into Swirl on a device that’s unlocked. It doesn’t protect Swirl’s files any further: the device’s own lock and encryption do that."
        )
        Text("It covers Swirl’s windows, the player’s too. The menu bar item, the Dock, notifications, widgets and the Live Activity stay visible.")
      }
      .foregroundStyle(.secondary)
    }
  }
}
