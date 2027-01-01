import SwiftUI
import TorrentEngine
import UniformTypeIdentifiers

/// Writing to disk, on the Downloads page: reserving space, what's kept free on every drive, a folder for unfinished
/// downloads and an ending for files that aren't complete.
struct DiskSettingsSection: View {
  @Environment(AppSettings.self) private var settings
  /// Set while the page shows a paired server's settings, whose folders are typed rather than picked (ServerFolders.swift).
  @Environment(\.serverFolders) private var serverFolders
  @State private var isPicking = false

  var body: some View {
    @Bindable var settings = settings
    Section {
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
    }
    Section {
      Toggle(
        "Keep unfinished downloads in another folder",
        isOn: Binding {
          settings.unfinishedFolder != nil
        } set: { isOn in
          if isOn { isPicking = true } else { settings.unfinishedFolder = nil }
        }
      )
      .fileImporter(isPresented: Binding(get: { isPicking && serverFolders == nil }, set: { isPicking = $0 }), allowedContentTypes: [.folder]) { result in
        guard case .success(let url) = result else { return }
        FolderAccess.remember(url)
        settings.unfinishedFolder = url
      }
      .serverFolderPrompt(
        isPresented: Binding(get: { isPicking && serverFolders != nil }, set: { isPicking = $0 }), folders: serverFolders, start: settings.unfinishedFolder?.path
      ) { settings.unfinishedFolder = URL(filePath: $0, directoryHint: .isDirectory) }
      if let folder = settings.unfinishedFolder {
        Button {
          isPicking = true
        } label: {
          LabeledContent("Unfinished downloads", value: FilesApp.name(of: folder))
        }
        .accessibilityHint(Text("Chooses another folder"))
      }
      Toggle("Add “.part” to unfinished files", isOn: $settings.addsPartEnding)
    } footer: {
      Text(
        "Finished downloads move to their own folder. Between drives, Swirl copies them, compares the copy with the original and only then deletes the original. Both apply to transfers added from now on."
      )
    }
  }

  private var reservationNote: LocalizedStringKey {
    switch settings.disk.reservation {
    case .off: "Files grow as their data arrives."
    case .quick: "The drive sets the space aside at once, without writing anything. Drives that can’t, such as exFAT ones, go on without."
    case .full: "Zeros are written over the space first, which takes as long as writing the download. Nothing downloads meanwhile."
    }
  }
}
