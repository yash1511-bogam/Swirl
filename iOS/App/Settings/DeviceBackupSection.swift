import SwiftUI

/// Whether the library goes into this device's backups to iCloud or a computer, on the Privacy page. It's off unless
/// someone wants it: Backup makes a copy whose place and password the person chooses instead.
struct DeviceBackupSection: View {
  @Environment(AppModel.self) private var app

  var body: some View {
    // This device's own setting, also on a page that shows a server's: the server's copy doesn't keep it.
    @Bindable var settings = app.settings
    Section {
      Toggle("Include in iCloud and Computer Backups", isOn: $settings.includesInDeviceBackups)
    } header: {
      Text("Device Backups")
    } footer: {
      Text(
        "When this is off, Swirl’s library stays out of this device’s backups, and Backup makes a copy where you choose. When it’s on, transfers, history, settings and connections go into them. Media on its way and caches always stay out. Saved passwords only open on this device, so on another one connections ask for them again."
      )
    }
    .onChange(of: settings.includesInDeviceBackups) { _, isOn in DataAtRest.backUpLibrary(isOn) }
  }
}
