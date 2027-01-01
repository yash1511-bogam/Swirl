import SwiftUI

/// The lock on the Privacy page. Turning it on asks first, so that it's known to open before it's needed.
struct AppLockSection: View {
  @Environment(AppLock.self) private var lock

  var body: some View {
    Section {
      // This device's own lock, also on a page that shows a server's settings.
      Toggle("Lock Swirl", isOn: Binding { lock.isOn } set: { $0 ? lock.turnOn() : lock.turnOff() })
      if let problem = lock.problem { Text(problem).foregroundStyle(.red) }
    } header: {
      Text("App Lock")
    } footer: {
      VStack(alignment: .leading, spacing: 6) {
        Text(
          "Swirl asks for your face, your fingerprint or what unlocks this device before it shows anything. That keeps others from looking into Swirl on a device that’s unlocked. It doesn’t protect Swirl’s files any further: the device’s own lock and encryption do that."
        )
        Text("It covers Swirl’s screens, also in the app switcher. Notifications, widgets, the Live Activity and a video in Picture in Picture stay visible.")
      }
    }
  }
}
