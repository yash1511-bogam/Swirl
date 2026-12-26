import SwiftUI
import TorrentEngine

/// The menus and shortcuts of an iPad with a keyboard, the same ones as on the Mac.
struct SwirlCommands: Commands {
  let app: AppModel

  var body: some Commands {
    let store = app.store, navigator = app.navigator
    // What's being chosen, or the transfer whose details are open.
    let ids = navigator.isSelecting ? Array(navigator.selected) : navigator.transfers.last.map { [$0] } ?? Array(store.selection)
    let chosen = store.torrents.filter { ids.contains($0.id) }

    CommandGroup(replacing: .newItem) {
      Button("Open Torrent File…", systemImage: "document.badge.plus") { navigator.isPickingTorrent = true }.keyboardShortcut("o")
      Button("Add Magnet Link…", systemImage: "link.badge.plus") { store.isAddingMagnet = true }.keyboardShortcut("u")
      Button("Download Video or Audio…", systemImage: "play.rectangle.on.rectangle") { store.downloadMedia() }.keyboardShortcut("d")
      Button("Add RSS Feed…", systemImage: "dot.radiowaves.up.forward") {
        navigator.open(.feeds)
        store.isAddingFeed = true
      }
      Divider()
      Button("Create Torrent…", systemImage: "square.and.arrow.up") { store.isCreatingTorrent = true }.keyboardShortcut("n")
    }

    CommandGroup(replacing: .appSettings) {
      Button("Settings…", systemImage: "gear") { navigator.open(.settings) }.keyboardShortcut(",")
    }

    CommandMenu("Transfers") {
      Button("Resume", systemImage: "play.fill") { store.resume(ids) }.keyboardShortcut("r").disabled(!chosen.contains(where: \.canResume))
      Button("Pause", systemImage: "pause.fill") { store.pause(ids) }.keyboardShortcut(".").disabled(!chosen.contains(where: \.canPause))
      Button("Force Start", systemImage: "forward.end.fill") { store.forceStart(ids) }
        .keyboardShortcut("r", modifiers: [.command, .shift, .option]).disabled(ids.isEmpty)
      Button("Stop", systemImage: "stop.fill") { store.stop(ids) }.disabled(ids.isEmpty)
      Divider()
      Button("Resume All", systemImage: "play.fill") { app.resumeAll() }.keyboardShortcut("r", modifiers: [.command, .option]).disabled(!store.canResumeAny)
      Button("Pause All", systemImage: "pause.fill") { app.pauseAll() }.keyboardShortcut(".", modifiers: [.command, .option]).disabled(!store.canPauseAny)
      Divider()
      Button("Verify Local Data", systemImage: "checkmark.circle") { store.recheck(ids) }.disabled(ids.isEmpty)
      Button("Ask Trackers for More Peers", systemImage: "antenna.radiowaves.left.and.right") { store.reannounce(ids) }
        .keyboardShortcut("a", modifiers: [.command, .shift]).disabled(ids.isEmpty)
      Button("Move Files To…", systemImage: "folder.badge.gearshape") { store.chooseDestination(for: ids) }.disabled(ids.isEmpty)
      Button("Show in Files", systemImage: "folder") { store.revealInFinder(ids) }.keyboardShortcut("r", modifiers: [.command, .shift]).disabled(ids.isEmpty)
      Button("Copy Magnet Link", systemImage: "link") { store.copyMagnetLinks(ids) }.keyboardShortcut("c", modifiers: [.command, .shift]).disabled(ids.isEmpty)
      Divider()
      Button("Remove…", systemImage: "trash", role: .destructive) { store.requestRemoval(ids, deleteData: false) }
        .keyboardShortcut(.delete).disabled(ids.isEmpty)
      Button("Remove and Delete Data…", systemImage: "trash.fill", role: .destructive) { store.requestRemoval(ids, deleteData: true) }
        .keyboardShortcut(.delete, modifiers: [.command, .option]).disabled(ids.isEmpty)
      Divider()
      Toggle(
        "Alternative Speed Limits", systemImage: "tortoise",
        isOn: Binding(get: { app.settings.alternativeSpeedsEnabled }, set: { app.settings.alternativeSpeedsEnabled = $0 })
      )
      .keyboardShortcut("l", modifiers: [.command, .option])
    }

    CommandGroup(after: .sidebar) {
      ForEach(Array(TransferFilter.allCases.enumerated()), id: \.element) { index, filter in
        Button(filter.title, systemImage: filter.systemImage) {
          // The iPad's sidebar has a place for each filter. The tab bar has one for all of them.
          navigator.place = navigator.hasSidebar && filter != .all ? .list(.filter(filter)) : .tab(.transfers)
          if !navigator.hasSidebar || filter == .all { store.sidebarSelection = .filter(filter) }
        }
        .keyboardShortcut(KeyEquivalent(Character(String(index + 1))))
      }
      Divider()
      Button("Video & Audio", systemImage: "play.rectangle.on.rectangle") { navigator.open(.media) }.keyboardShortcut("0", modifiers: [.command, .option])
      Button("Feeds", systemImage: "dot.radiowaves.up.forward") { navigator.open(.feeds) }.keyboardShortcut("0")
      Toggle("Compact Transfer List", isOn: Binding(get: { app.settings.compactRows }, set: { app.settings.compactRows = $0 }))
    }

    CommandGroup(replacing: .help) {
      Button("Swirl Help", systemImage: "questionmark.circle") { navigator.showsHelp = true }.keyboardShortcut("?")
    }
  }
}
