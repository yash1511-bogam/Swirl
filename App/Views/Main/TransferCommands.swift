import SwiftUI
import TorrentEngine

/// Menu bar commands and keyboard shortcuts for transfers.
struct TransferCommands: Commands {
  let store: TorrentStore
  let settings: AppSettings
  let router: WindowRouter
  let updates: UpdateController
  @Environment(\.openWindow) private var openWindow

  var body: some Commands {
    let selection = Array(store.selection)
    let hasSelection = !selection.isEmpty
    let chosen = store.selectedTorrents
    // While a server is shown, the transfers and adding go there with the rights this device has. Its own things stay this Mac's.
    let canControl = store.canControlShown
    let remote = store.remote

    CommandGroup(replacing: .appInfo) {
      // The standard window, without the build number it adds after the version.
      Button("About Swirl", systemImage: "info.circle") { NSApp.orderFrontStandardAboutPanel(options: [.version: ""]) }
    }
    CommandGroup(after: .appInfo) {
      Button("Check for Updates…") { updates.checkForUpdates() }
        .disabled(updates.isChecking)
    }

    CommandGroup(replacing: .appSettings) {
      // Opens the window itself: the router falls back to this item before any window exists.
      Button("Settings…", systemImage: "gear") { openWindow(id: "settings") }
        .keyboardShortcut(",")
    }

    CommandGroup(replacing: .newItem) {
      Button("Open Torrent File…") {
        router.showMainWindow()
        store.isImportingTorrentFile = true
      }
      .keyboardShortcut("o")
      .disabled(!(remote?.allows("torrent.add") ?? true))
      Button("Add Magnet Link…") {
        router.showMainWindow()
        store.isAddingMagnet = true
      }
      .keyboardShortcut("u")
      .disabled(!(remote?.allows("torrent.addMagnet") ?? true))
      Button("Download from a Link…") {
        router.showMainWindow()
        store.downloadMedia()
      }
      .keyboardShortcut("d")
      .disabled(!(remote?.allows("web.add") ?? true))
      Button("Add RSS Feed…") {
        router.showMainWindow()
        store.sidebarSelection = .feeds
        store.isAddingFeed = true
      }
      .disabled(!(remote?.allows("feed.add") ?? true))
      Divider()
      // It makes a file from files on this Mac, which a server doesn't have.
      Button("Create Torrent…") {
        router.showMainWindow()
        store.isCreatingTorrent = true
      }
      .keyboardShortcut("n")
      .disabled(remote != nil)
    }

    // Backups, and moving in and out: BackupSettings.swift.
    CommandGroup(replacing: .importExport) { BackupCommands() }

    CommandGroup(after: .textEditing) {
      Button("Find Transfers") {
        router.showMainWindow()
        store.searchFocusRequest += 1
      }
      .keyboardShortcut("f")
    }

    CommandMenu("Transfers") {
      Button("Resume") { store.resume(selection) }
        .keyboardShortcut("r")
        .disabled(!canControl || !chosen.contains(where: \.canResume))
      Button("Pause") { store.pause(selection) }
        .keyboardShortcut(".")
        .disabled(!canControl || !chosen.contains(where: \.canPause))
      Button("Force Start") { store.forceStart(selection) }
        .keyboardShortcut("r", modifiers: [.command, .shift, .option])
        .disabled(!canControl || !hasSelection)
      Button("Stop") { store.stop(selection) }
        .disabled(!canControl || !hasSelection)

      Divider()

      Button("Resume All") { store.resumeAll() }
        .keyboardShortcut("r", modifiers: [.command, .option])
        .disabled(!canControl || !store.canResumeAny)
      Button("Pause All") { store.pauseAll() }
        .keyboardShortcut(".", modifiers: [.command, .option])
        .disabled(!canControl || !store.canPauseAny)

      Divider()

      TransferOrganizationItems(ids: selection)
        .environment(store)
        .disabled(!canControl || !hasSelection)
      SuperSeedingToggle(ids: selection)
        .environment(store)
        .disabled(!canControl)

      Divider()

      Button("Verify Local Data") { store.recheck(selection) }
        .disabled(!canControl || !hasSelection)
      CheckButtons(ids: Array(selection))
        .environment(store)
        .disabled(!canControl)
      Button("Ask Trackers for More Peers") { store.reannounce(selection) }
        .keyboardShortcut("a", modifiers: [.command, .shift])
        .disabled(!canControl || !hasSelection)
      Button("Move Files To…") { store.chooseDestination(for: selection) }
        .disabled(!canControl || !hasSelection)
      // A server's files are on the server, where this Mac's Finder can't show them.
      Button("Show in Finder") { store.revealInFinder(selection) }
        .keyboardShortcut("r", modifiers: [.command, .shift])
        .disabled(remote != nil || !hasSelection)
      Button("Copy Magnet Link") { store.copyMagnetLinks(selection) }
        .keyboardShortcut("c", modifiers: [.command, .shift])
        .disabled(!hasSelection)

      Divider()

      Button("Remove…") {
        router.showMainWindow()
        store.requestRemoval(selection, deleteData: false)
      }
        .keyboardShortcut(.delete)
        .disabled(!canControl || !hasSelection)
      Button("Remove and Delete Data…") {
        router.showMainWindow()
        store.requestRemoval(selection, deleteData: true)
      }
        .keyboardShortcut(.delete, modifiers: [.command, .option])
        .disabled(!store.canDeleteShownData || !hasSelection)

      Divider()

      Toggle(
        "Alternative Speed Limits",
        isOn: Binding(get: { settings.alternativeSpeedsEnabled }, set: { settings.alternativeSpeedsEnabled = $0 }))
      .keyboardShortcut("l", modifiers: [.command, .option])
    }

    CommandGroup(after: .toolbar) {
      ForEach(Array(TransferFilter.allCases.enumerated()), id: \.element) { index, filter in
        Toggle(filter.title, isOn: sectionBinding(.filter(filter)))
          .keyboardShortcut(KeyEquivalent(Character(String(index + 1))))
      }
      Toggle("Downloads", isOn: sectionBinding(.media))
        .keyboardShortcut("0", modifiers: [.command, .option])
      Toggle("Feeds", isOn: sectionBinding(.feeds))
        .keyboardShortcut("0")
      Divider()
    }

    CommandGroup(before: .toolbar) {
      PanelToggleCommands(store: store)
      Toggle("Compact Transfer List", isOn: Binding(get: { settings.compactRows }, set: { settings.compactRows = $0 }))
      Divider()
    }

    CommandGroup(after: .windowArrangement) {
      Button("Mini Transfers") { router.showMiniPanel() }
        .keyboardShortcut("m", modifiers: [.command, .option])
    }

    CommandGroup(replacing: .help) {
      HelpCommands(router: router)
    }
  }

  /// A checkmark for the section being shown; choosing it again keeps it selected.
  private func sectionBinding(_ item: SidebarItem) -> Binding<Bool> {
    Binding(
      get: { store.sidebarSelection == item },
      set: { _ in
        router.showMainWindow()
        store.sidebarSelection = item
      })
  }
}

private struct HelpCommands: View {
  @Environment(\.openWindow) private var openWindow
  @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding = false
  let router: WindowRouter

  var body: some View {
    Button("Swirl Help") { openWindow(id: "help") }
      .keyboardShortcut("?")
    Divider()
    Button("Review Setup…") {
      router.showMainWindow()
      hasCompletedOnboarding = false
    }
  }
}

/// Shows or hides the floating sidebar and inspector panels.
private struct PanelToggleCommands: View {
  let store: TorrentStore
  @AppStorage("showsSidebarPanel") private var showsSidebar = true
  @AppStorage(MainWindow.inspectorKey) private var showsInspector = false
  @AppStorage("inspectorTab") private var inspectorTab: InspectorTab = .general

  var body: some View {
    Button(showsSidebar ? "Hide Sidebar" : "Show Sidebar") { showsSidebar.toggle() }
      .keyboardShortcut("s", modifiers: [.command, .control])
    // It shows what's selected, so without a selection there's nothing to open it for.
    Button(showsInspector ? "Hide Inspector" : "Show Inspector") { showsInspector.toggle() }
      .keyboardShortcut("i", modifiers: [.command, .option])
      .disabled(!showsInspector && store.selection.isEmpty)
    Picker("Inspector Section", selection: Binding(get: { inspectorTab }, set: {
      inspectorTab = $0
      showsInspector = true
    })) {
      ForEach(InspectorTab.allCases) { Text($0.title).tag($0) }
    }
    .disabled(!showsInspector && store.selection.isEmpty)
  }
}
