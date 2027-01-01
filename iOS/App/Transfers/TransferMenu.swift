import SwiftUI
import TorrentEngine

/// Everything that can be done with one or more transfers, as in the Mac's context menu.
struct TransferMenu: View {
  @Environment(AppModel.self) private var app
  @Environment(TorrentStore.self) private var store
  let ids: [TorrentID]
  /// Leaves out what the page it's on already has as buttons.
  var isOnDetailPage = false

  private var chosen: [TorrentSnapshot] { store.torrents.filter { ids.contains($0.id) } }

  var body: some View {
    let isInCloud = store.isInCloud(ids)
    // A server's transfers that this device may only look at get no buttons that change them.
    let canControl = store.canControlShown
    if !isOnDetailPage {
      if canControl {
        ControlGroup {
          if chosen.contains(where: \.canResume) {
            Button("Resume", systemImage: "play.fill") { store.resume(ids) }
          } else {
            Button("Pause", systemImage: "pause.fill") { store.pause(ids) }
          }
          Button("Force Start", systemImage: "forward.end.fill") { store.forceStart(ids) }
          Button("Stop", systemImage: "stop.fill") { store.stop(ids) }
        }
      }
      if ids.count == 1, let id = ids.first {
        Button("Select", systemImage: "checkmark.circle") { app.navigator.startSelecting(with: id) }
      }
    } else if canControl {
      Button("Force Start", systemImage: "forward.end.fill") { store.forceStart(ids) }
      Button("Stop", systemImage: "stop.fill") { store.stop(ids) }
    }

    if canControl {
      Section { OrganizationItems(ids: ids) }

      Section {
        if ids.count == 1, let torrent = chosen.first {
          // Also while it's on its way to the cloud, and from there once it arrived. A server's files play through the connection.
          if torrent.hasMetadata { Button("Play", systemImage: "play.rectangle") { app.play(torrent.id) } }
          Button("Rename…", systemImage: "pencil") { store.renameTarget = torrent }
        }
        if !isInCloud {
          Button("Verify Local Data", systemImage: "checkmark.arrow.trianglehead.counterclockwise") { store.recheck(ids) }
        } else {
          Button("Check Files in the Cloud", systemImage: "checkmark.icloud") { store.recheck(ids) }
        }
        CheckButtons(ids: Array(ids))
        SuperSeedingToggle(ids: ids)
        Button("Ask Trackers for More Peers", systemImage: "antenna.radiowaves.left.and.right") { store.reannounce(ids) }
        if !isInCloud { Button("Move Files To…", systemImage: "folder.badge.gearshape") { store.chooseDestination(for: ids) } }
      }
    }

    Section {
      Button("Copy Magnet Link", systemImage: "link") { copyLinks() }
      Button("Share…", systemImage: "square.and.arrow.up") { share() }
      if let remote = store.remote {
        // Its files are on the server, where this device's Files app can't show them.
        Button("Files Are on “\(remote.name)”", systemImage: "server.rack") {}
          .disabled(true)
      } else {
        Button(isInCloud ? "Show in Cloud Storage" : "Show in Files", systemImage: isInCloud ? "externaldrive.badge.icloud" : "folder") {
          store.revealInFinder(ids)
        }
      }
      // To another of the person's Swirls: ServerScreens.swift.
      SendToMenu(ids: Array(ids))
    }

    if canControl {
      Section {
        Button("Remove…", systemImage: "trash", role: .destructive) { store.requestRemoval(ids, deleteData: false) }
        // Deleting a server's data needs the right to manage it.
        if store.canDeleteShownData {
          Button("Remove and Delete Data…", systemImage: "trash.fill", role: .destructive) { store.requestRemoval(ids, deleteData: true) }
        }
      }
    }
  }

  private func copyLinks() {
    store.copyMagnetLinks(ids)
    Haptics.play(.success)
    app.navigator.say(String(localized: "Magnet link copied"), symbol: "link")
  }

  private func share() { app.share(ids) }
}

extension AppModel {
  /// Shares the files that are finished, or the magnet link of what isn't.
  func share(_ ids: [TorrentID]) {
    let chosen = store.torrents.filter { ids.contains($0.id) }
    Task {
      var items: [Any] = []
      for torrent in chosen {
        if torrent.isComplete, torrent.destination == nil, let url = await contentURL(of: torrent.id) {
          items.append(url)
        } else {
          items.append(torrent.magnetURI)
        }
      }
      ShareSheet.present(items)
    }
  }
}

/// Order, priority, labels and queue.
struct OrganizationItems: View {
  @Environment(TorrentStore.self) private var store
  let ids: [TorrentID]

  private var chosen: [TorrentSnapshot] { store.torrents.filter { ids.contains($0.id) } }

  var body: some View {
    Toggle(
      "Download Sequentially", systemImage: "text.line.first.and.arrowtriangle.forward",
      isOn: Binding(get: { !chosen.isEmpty && chosen.allSatisfy(\.isSequential) }, set: { store.setSequential(ids, $0) }))
    Menu("Priority", systemImage: "chevron.up.2") {
      Picker("Priority", selection: priority) {
        ForEach(TransferPriority.ordered) { Label($0.title, systemImage: $0.symbol).tag(Optional($0)) }
      }
    }
    Menu("Labels", systemImage: "tag") {
      ForEach(store.labels, id: \.name) { label in
        Toggle(
          label.name,
          isOn: Binding(
            get: { chosen.allSatisfy { $0.labels.contains(label.name) } },
            set: { store.setLabels(ids, adding: $0 ? label.name : nil, removing: $0 ? nil : label.name) }))
      }
      Divider()
      Button("New Label…", systemImage: "plus") { store.labelEditorTarget = ids }
    }
    CategoryMenu(ids: ids)
    // Category, labels, priority, limits, goals and folder together, with a preview, progress and Undo: EditTransfers.swift.
    Button("Edit Transfers…", systemImage: "slider.horizontal.3") { store.categorySheet = .change(ids) }
    Menu("Queue", systemImage: "list.number") {
      Button("Move to Top", systemImage: "arrow.up.to.line") { store.moveInQueue(ids, to: 0) }
      Button("Move to Bottom", systemImage: "arrow.down.to.line") { store.moveInQueue(ids, to: Int.max) }
    }
  }

  private var priority: Binding<TransferPriority?> {
    Binding {
      let all = Set(chosen.map(\.priority))
      return all.count == 1 ? all.first : nil
    } set: { if let new = $0 { store.setPriority(ids, new) } }
  }
}
