import SwiftUI
import TorrentEngine

/// Writing to disk, on the Downloads page: reserving space, what's kept free on every drive, a folder for unfinished
/// downloads and an ending for files that aren't complete.
struct DiskSettingsSection: View {
  @Environment(AppSettings.self) private var settings
  @Environment(TorrentStore.self) private var store

  var body: some View {
    @Bindable var settings = settings
    CardSection {
      Picker("Reserve space", selection: $settings.disk.reservation) {
        Text("Off").tag(SpaceReservation.off)
        Text("Quick").tag(SpaceReservation.quick)
        Text("Full").tag(SpaceReservation.full)
      }
      Picker("Keep free on every drive", selection: $settings.disk.reserve) {
        // A value from another device that isn't one of these is still shown.
        ForEach(Array(Set(AppSettings.reserveChoices + [settings.disk.reserve])).sorted(), id: \.self) { bytes in
          (bytes == 0 ? Text("Nothing") : Text(Format.bytes(bytes))).tag(bytes)
        }
      }
    } header: {
      Text("Disk Space")
    } footer: {
      VStack(alignment: .leading, spacing: 6) {
        Text(reservationNote)
        Text("Downloads only start where they fit next to what’s kept free, and pause when less is left. They continue by themselves once there’s room.")
      }
      .foregroundStyle(.secondary)
    }
    CardSection {
      Toggle(
        "Keep unfinished downloads in another folder",
        isOn: Binding {
          settings.unfinishedFolder != nil
        } set: { isOn in
          if isOn { choose() } else { settings.unfinishedFolder = nil }
        })
      if let folder = settings.unfinishedFolder {
        LabeledContent("Unfinished downloads") {
          Button {
            choose()
          } label: {
            Label(folder.lastPathComponent, systemImage: "folder").lineLimit(1).truncationMode(.middle)
          }
        }
        .help(folder.path)
      }
      Toggle("Add “.part” to unfinished files", isOn: $settings.addsPartEnding)
    } footer: {
      Text(
        "Finished downloads move to their own folder. Between drives, Swirl copies them, compares the copy with the original and only then deletes the original. Both apply to transfers added from now on."
      )
      .foregroundStyle(.secondary)
    }
  }

  private var reservationNote: LocalizedStringKey {
    switch settings.disk.reservation {
    case .off: "Files grow as their data arrives."
    case .quick: "The drive sets the space aside at once, without writing anything. Drives that can’t, such as exFAT ones, go on without."
    case .full: "Zeros are written over the space first, which takes as long as writing the download. Nothing downloads meanwhile."
    }
  }

  private func choose() {
    // A folder on a server is typed, since this Mac can't browse it (ServerFolders.swift).
    if let folders = store.serverFolders {
      let message = String(localized: "Choose where unfinished downloads wait.")
      if let path = ServerFolderPrompt.ask(folders, message: message, start: settings.disk.unfinishedFolder) { settings.disk.unfinishedFolder = path }
      return
    }
    let start = settings.unfinishedFolder ?? settings.downloadFolder
    if let folder = FolderAccess.choose(startingAt: start, message: String(localized: "Choose where unfinished downloads wait.")) {
      settings.unfinishedFolder = folder
    }
  }
}
