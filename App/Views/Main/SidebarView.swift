import SwiftUI
import TorrentEngine

/// The source list, presented as a floating Liquid Glass panel.
struct SidebarPanel: View {
  @Environment(TorrentStore.self) private var store
  @Environment(FeedStore.self) private var feeds
  @Environment(MediaStore.self) private var media
  @Environment(WebDownloadStore.self) private var web
  @Environment(CloudStore.self) private var cloud
  @Environment(UpdateController.self) private var updates
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    @Bindable var store = store
    FloatingPanel {
      VStack(spacing: 0) {
        // This Mac or a paired server, whose transfers the list shows: ServerViews.swift.
        SourceSwitcher()
          .padding(.horizontal, 14)
          .padding(.top, PanelMetrics.sidebarToolbarZone + 14)
          .padding(.bottom, 2)
        List(selection: $store.sidebarSelection) {
          Section("Transfers") {
            ForEach(TransferFilter.allCases) { filter in
              Label(filter.title, systemImage: filter.systemImage)
                .badge(store.filterCounts[filter] ?? 0)
                .tag(SidebarItem.filter(filter))
            }
          }

          // While a paired server is shown, its downloads, connections, feeds and categories come from it (ServerMirror.swift).
          Section("From the Web") {
            Label("Downloads", systemImage: "arrow.down.circle")
              .badge(media.items.count + web.downloads.count)
              .tag(SidebarItem.media)
          }

          Section("Cloud Storage") {
            Label("Connections", systemImage: "externaldrive.badge.icloud")
              .tag(SidebarItem.cloud)
            ForEach(cloud.places) { account in
              Label { Text(account.name) } icon: { CloudIcon(provider: account.provider, size: 18) }
                .lineLimit(1)
                .badge(store.unfinished(in: account.id).count + media.unfinished(in: account.id).count)
                .tag(SidebarItem.cloudAccount(account.id))
            }
          }

          // Categories with their counts, the server's while one is shown: CategoryAppearance.swift.
          CategoriesSidebarSection()

          if !store.labels.isEmpty {
            Section("Labels") {
              ForEach(store.labels, id: \.name) { label in
                Label(label.name, systemImage: "tag")
                  .badge(label.count)
                  .tag(SidebarItem.label(label.name))
                  .contextMenu {
                    // A device that may only look at a server's transfers can't change their labels.
                    if store.canControlShown {
                      Button("Remove Label from All Transfers") {
                        let ids = store.torrents.filter { $0.labels.contains(label.name) }.map(\.id)
                        store.setLabels(ids, adding: nil, removing: label.name)
                      }
                    }
                  }
              }
            }
          }

          if !store.trackers.isEmpty {
            Section("Trackers") {
              ForEach(store.trackers.prefix(12), id: \.host) { tracker in
                Label(tracker.host, systemImage: "antenna.radiowaves.left.and.right")
                  .lineLimit(1)
                  .badge(tracker.count)
                  .tag(SidebarItem.tracker(tracker.host))
              }
            }
          }

          Section("RSS") {
            Label("All Feeds", systemImage: "dot.radiowaves.up.forward")
              .badge(feeds.unreadCount)
              .tag(SidebarItem.feeds)
            ForEach(feeds.feeds) { feed in
              Label(feed.title, systemImage: "dot.radiowaves.left.and.right")
                .lineLimit(1)
                .badge(feeds.unreadCount(for: feed.id))
                .tag(SidebarItem.feed(feed.id))
            }
          }
        }
        .panelSidebarList()
        .animation(.smooth, value: store.labels.map(\.name))

        if let update = updates.available {
          UpdateNotice(update: update, act: updates.update, stop: updates.stopDownload)
            .padding(.horizontal, 10)
            .padding(.bottom, 10)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
        Divider()
          .padding(.horizontal, 14)
        ConnectedDrives()
        HStack(spacing: 10) {
          StorageFooter()
            .frame(maxWidth: .infinity)
          HelpLink { openWindow(id: "help") }
            .controlSize(.small)
            .help("Swirl Help")
        }
        .padding(.horizontal, 16)
        // Its middle is on the line of the bar over the list.
        .frame(height: 2 * (PanelMetrics.barMargin + PanelMetrics.barHeight / 2 - PanelMetrics.margin))
      }
      // Not with every bit that arrives.
      .animation(.smooth, value: updates.available?.title)
    }
  }
}

/// Appears above the storage footer when a newer version of Swirl is available, shows how far it is, and installs it.
private struct UpdateNotice: View {
  let update: UpdateController.AvailableUpdate
  let act: () -> Void
  let stop: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 8) {
        Image(systemName: update.stage == .ready ? "arrow.trianglehead.clockwise" : "arrow.down.circle.fill")
          .foregroundStyle(.tint)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 1) {
          Text(update.title)
            .font(.callout.weight(.semibold))
          Text("Version \(update.version)")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.85)
        if case .downloading = update.stage {
          Spacer(minLength: 0)
          Button("Cancel Download", systemImage: "xmark.circle.fill", action: stop)
            .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary).help("Cancel Download")
        }
      }
      if update.isMoving {
        UpdateBar(update: update)
      } else {
        Button(action: act) {
          Text(update.stage == .ready ? "Install and Restart" : "Update…")
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
      }
    }
    .padding(10)
    .card(cornerRadius: 12, darkOpacity: 0.6)
  }
}

/// Free space on the download volume, like Finder's status bar.
private struct StorageFooter: View {
  @Environment(AppSettings.self) private var settings
  @Environment(TorrentStore.self) private var store
  @State private var volume: (name: String, available: Int64, total: Int64)?

  /// The Mac's own page about what takes how much.
  private func openStorage() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.settings.Storage") { NSWorkspace.shared.open(url) }
  }

  var body: some View {
    // A stack rather than a `Group`: an empty group has no view for `task` to run on.
    VStack(spacing: 0) {
      if let volume, volume.total > 0 {
        Button(action: openStorage) { StorageLine(name: volume.name, symbol: "internaldrive", available: volume.available, total: volume.total) }
          .buttonStyle(.plain)
          .accessibilityElement(children: .combine)
          .accessibilityLabel("\(volume.name), \(Format.bytes(volume.available)) available")
          .accessibilityHint("Open Storage Settings")
          // This Mac's disk, also while a server's transfers are shown, which are saved on the server.
          .help(
            store.remote.map { String(localized: "Free space on this Mac. Transfers of “\($0.name)” are saved on the server.") }
              ?? String(localized: "Free space where new downloads are saved"))
      }
    }
    .task(id: settings.downloadFolderPath) {
      #if DEBUG
      if SampleDrive.isForStores { return volume = ("Macintosh HD", 312_400_000_000, 494_384_795_648) }
      #endif
      while !Task.isCancelled {
        let url = settings.downloadFolder
        let values = try? url.resourceValues(forKeys: [
          .volumeNameKey, .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey, .volumeTotalCapacityKey,
        ])
        if let values, let total = values.volumeTotalCapacity {
          // Some disks only say how much is free, and nothing for important files.
          let important = values.volumeAvailableCapacityForImportantUsage ?? 0
          volume = (values.volumeName ?? String(localized: "Disk"), important > 0 ? important : Int64(values.volumeAvailableCapacity ?? 0), Int64(total))
        }
        try? await Task.sleep(for: .seconds(60))
      }
    }
  }
}

/// What's connected to the Mac besides the disk that downloads go to. Each one opens in the Finder.
private struct ConnectedDrives: View {
  @Environment(AppSettings.self) private var settings
  private let drives = Drives.shared

  var body: some View {
    let used = (try? settings.downloadFolder.resourceValues(forKeys: [.volumeURLKey]))?.volume
    let others = drives.all.filter { $0.url.standardizedFileURL != used?.standardizedFileURL }
    if !others.isEmpty {
      VStack(spacing: 12) {
        ForEach(others) { drive in
          Button { NSWorkspace.shared.open(drive.url) } label: { StorageLine(name: drive.name, symbol: "externaldrive", available: drive.available, total: drive.total) }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(drive.name), \(Format.bytes(drive.available)) available")
        }
      }
      .padding(.horizontal, 16)
      .padding(.top, 14)
      .task {
        while !Task.isCancelled {
          drives.refresh()
          try? await Task.sleep(for: .seconds(60))
        }
      }
    }
  }
}

private struct StorageLine: View {
  let name: String
  let symbol: String
  let available: Int64
  let total: Int64

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 5) {
        Image(systemName: symbol)
          .foregroundStyle(.secondary)
        Text(name)
          .lineLimit(1)
        Spacer(minLength: 2)
        Text("\(Format.bytes(available)) free")
          .monospacedDigit()
          .lineLimit(1)
          .fixedSize()
          .foregroundStyle(.secondary)
      }
      .font(.caption)
      // The system's own bar loses its tint when the appearance changes. Orange is for a disk that's really nearly full.
      ProgressBar(value: Double(total - available) / Double(total), tint: Double(available) / Double(total) < 0.05 ? .orange : .accentColor, height: 4)
    }
    .contentShape(.rect)
  }
}

/// The transfer list: a native table with sortable, customizable columns.
struct TorrentTable: View {
  @Environment(TorrentStore.self) private var store
  @Environment(AppSettings.self) private var settings
  @SceneStorage("TransferTableColumns") private var columns = TableColumnCustomization<TorrentSnapshot>()
  @State private var sortOrder = [KeyPathComparator(\TorrentSnapshot.queuePosition)]

  var body: some View {
    @Bindable var store = store
    let rows = store.visibleTorrents.sorted(using: sortOrder)
    Table(rows, selection: $store.selection, sortOrder: $sortOrder, columnCustomization: $columns) {
      primaryColumns
      secondaryColumns
    }
    .tableStyle(.inset(alternatesRowBackgrounds: false))
    .scrollContentBackground(.hidden)
    .contextMenu(forSelectionType: TorrentID.self) { ids in
      TransferContextMenu(ids: Array(ids))
    } primaryAction: { ids in
      store.revealInFinder(Array(ids))
    }
    .onDeleteCommand { if store.canControlShown { store.requestRemoval(Array(store.selection), deleteData: false) } }
    .onKeyPress(.space) {
      guard !store.selection.isEmpty, store.canControlShown else { return .ignored }
      store.togglePause(Array(store.selection))
      return .handled
    }
  }
}

extension TorrentTable {
  typealias Comparator = KeyPathComparator<TorrentSnapshot>

  @TableColumnBuilder<TorrentSnapshot, Comparator>
  var primaryColumns: some TableColumnContent<TorrentSnapshot, Comparator> {
    TableColumn("Name", value: \.name) { NameCell(torrent: $0, compact: settings.compactRows) }
      .width(min: 240, ideal: 296)
      .customizationID("name")
      .disabledCustomizationBehavior(.visibility)

    TableColumn("Progress", value: \.progress) { ProgressCell(torrent: $0) }
      .width(min: 86, ideal: 92)
      .customizationID("progress")

    TableColumn("Priority", value: \.priority) { PriorityBadge(priority: $0.priority) }
      .width(min: PriorityBadge.columnWidth, ideal: PriorityBadge.columnWidth)
      .customizationID("priority")

    TableColumn("Status", value: \.activitySortKey) { StatusCell(torrent: $0) }
      .width(min: 70, ideal: 100)
      .customizationID("status")
      .defaultVisibility(.hidden)

    TableColumn("Size", value: \.wantedSize) { BytesCell(value: $0.wantedSize, known: $0.hasMetadata) }
      .width(min: 62, ideal: 72)
      .customizationID("size")

    TableColumn("Downloaded", value: \.completedSize) { BytesCell(value: $0.completedSize) }
      .width(min: 60, ideal: 90)
      .customizationID("downloaded")
      .defaultVisibility(.hidden)

    TableColumn("Download", value: \.downloadRate) { RateCell(rate: $0.downloadRate) }
      .width(min: 64, ideal: 70)
      .customizationID("downloadRate")

    TableColumn("Upload", value: \.uploadRate) { RateCell(rate: $0.uploadRate) }
      .width(min: 60, ideal: 66)
      .customizationID("uploadRate")
  }

  @TableColumnBuilder<TorrentSnapshot, Comparator>
  var secondaryColumns: some TableColumnContent<TorrentSnapshot, Comparator> {
    TableColumn("ETA", value: \.etaSortKey) { Text(Format.eta($0.eta)).monospacedDigit() }
      .width(min: 40, ideal: 58)
      .customizationID("eta")
      .defaultVisibility(.hidden)

    TableColumn("Seeds", value: \.connectedSeeds) { SwarmCount(connected: $0.connectedSeeds, total: $0.swarmSeeds) }
      .width(min: 60, ideal: 76)
      .customizationID("seeds")

    TableColumn("Peers", value: \.connectedPeers) { SwarmCount(connected: $0.connectedPeers, total: $0.swarmLeechers) }
      .width(min: 56, ideal: 66)
      .customizationID("peers")

    TableColumn("Ratio", value: \.ratio) { Text(Format.ratio($0.ratio)).monospacedDigit() }
      .width(min: 42, ideal: 48)
      .customizationID("ratio")
      // The inspector shows it. Names need the room more.
      .defaultVisibility(.hidden)

    TableColumn("Uploaded", value: \.uploadedTotal) { BytesCell(value: $0.uploadedTotal) }
      .width(min: 60, ideal: 90)
      .customizationID("uploaded")
      .defaultVisibility(.hidden)

    TableColumn("Added", value: \.addedDate) { Text($0.addedDate, format: .dateTime.day().month().year()) }
      .width(min: 70, ideal: 100)
      .customizationID("added")
      .defaultVisibility(.hidden)

    TableColumn("Labels", value: \.labelsSortKey) { Text($0.labels.joined(separator: ", ")).foregroundStyle(.secondary) }
      .width(min: 60, ideal: 100)
      .customizationID("labels")
      .defaultVisibility(.hidden)

    TableColumn("Category", value: \.category, comparator: CategoryOrder(names: store.shownCategories.names)) { CategoryCell(id: $0.category) }
      .width(min: 60, ideal: 100)
      .customizationID("category")
      .defaultVisibility(.hidden)

    TableColumn("Queue", value: \.queuePosition) { Text(($0.queuePosition + 1).formatted()).monospacedDigit() }
      .width(min: 36, ideal: 50)
      .customizationID("queue")
      .defaultVisibility(.hidden)
  }
}

private struct NameCell: View {
  let torrent: TorrentSnapshot
  let compact: Bool
  @Environment(\.backgroundProminence) private var background

  var body: some View {
    HStack(spacing: 8) {
      StateSymbol(activity: torrent.activity)
        .font(compact ? .callout : .body)
      VStack(alignment: .leading, spacing: 1) {
        Text(torrent.name)
          .lineLimit(1)
          .truncationMode(.middle)
        if !compact {
          Text(TransferStatusText.describe(torrent))
            .font(.caption)
            .foregroundStyle(torrent.activity == .error && background != .increased ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
            .lineLimit(1)
        }
      }
    }
    .padding(.vertical, compact ? 0 : 3)
    // Compact rows have no line for the state, so why it waits is in the tooltip.
    .help(compact ? "\(torrent.name)\n\(TransferStatusText.describe(torrent))" : torrent.name)
  }
}

private struct StatusCell: View {
  let torrent: TorrentSnapshot
  @Environment(\.backgroundProminence) private var background
  var body: some View {
    Text(TransferStatusText.title(torrent.activity))
      .foregroundStyle(torrent.activity == .error && background != .increased ? .red : .secondary)
      .help(TransferStatusText.describe(torrent))
  }
}

private struct BytesCell: View {
  let value: Int64
  var known = true
  var body: some View {
    Text(known ? Format.bytes(value) : "—").monospacedDigit()
  }
}

private struct RateCell: View {
  let rate: Double
  var body: some View {
    Text(Format.rate(rate))
      .monospacedDigit()
      .foregroundStyle(rate >= 1 ? .primary : .tertiary)
  }
}

private struct SwarmCount: View {
  let connected: Int
  let total: Int?

  var body: some View {
    HStack(spacing: 2) {
      Text(connected.formatted())
      if let total {
        Text("(\(total.formatted(.number.notation(.compactName))))").foregroundStyle(.tertiary)
      }
    }
    .monospacedDigit()
  }
}

extension TorrentSnapshot {
  var etaSortKey: Double { eta ?? .greatestFiniteMagnitude }
  var activitySortKey: String { activity.rawValue }
  var labelsSortKey: String { labels.joined(separator: ",") }
}

/// Actions for one or more selected transfers.
struct TransferContextMenu: View {
  @Environment(TorrentStore.self) private var store
  let ids: [TorrentID]

  private var chosen: [TorrentSnapshot] { store.torrents.filter { ids.contains($0.id) } }

  var body: some View {
    // A server's transfers that this device may only look at get no buttons that change them.
    let canControl = store.canControlShown
    if canControl {
      let inactive = chosen.contains { [.paused, .stopped, .error].contains($0.activity) }
      if inactive {
        Button("Resume", systemImage: "play.fill") { store.resume(ids) }
      } else {
        Button("Pause", systemImage: "pause.fill") { store.pause(ids) }
      }
      Button("Force Start", systemImage: "forward.end.fill") { store.forceStart(ids) }
      Button("Stop", systemImage: "stop.fill") { store.stop(ids) }

      Divider()

      TransferOrganizationItems(ids: ids)
      SuperSeedingToggle(ids: ids)

      Divider()

      if !store.isInCloud(ids) {
        Button("Verify Local Data", systemImage: "checkmark.circle") { store.recheck(ids) }
      } else {
        Button("Check Files in the Cloud", systemImage: "checkmark.icloud") { store.recheck(ids) }
      }
      CheckButtons(ids: Array(ids))
      Button("Ask Trackers for More Peers", systemImage: "antenna.radiowaves.left.and.right") { store.reannounce(ids) }
      if !store.isInCloud(ids) { Button("Move Files To…", systemImage: "folder") { store.chooseDestination(for: ids) } }

      Divider()
    }

    Button("Copy Magnet Link", systemImage: "link") { store.copyMagnetLinks(ids) }
    RevealButton(ids: ids)
    // To another of the person's Swirls: ServerViews.swift.
    SendToMenu(ids: ids)

    if canControl {
      Divider()

      Button("Remove…", systemImage: "trash", role: .destructive) { store.requestRemoval(ids, deleteData: false) }
      // Deleting a server's data needs the right to manage it.
      if store.canDeleteShownData {
        Button("Remove and Delete Data…", systemImage: "trash", role: .destructive) { store.requestRemoval(ids, deleteData: true) }
      }
    }
  }
}

/// Shows transfers' files where they are: in Finder or in the cloud.
struct RevealButton: View {
  @Environment(TorrentStore.self) private var store
  let ids: [TorrentID]

  var body: some View {
    let isInCloud = store.isInCloud(ids)
    Button(isInCloud ? "Show in Cloud Storage" : "Show in Finder", systemImage: isInCloud ? "externaldrive.badge.icloud" : "folder") {
      store.revealInFinder(ids)
    }
    // A server's files are on the server, where this Mac's Finder can't show them.
    .disabled(store.remote != nil)
    .help(store.remote.map { String(localized: "The files are on “\($0.name)”.") } ?? (isInCloud ? String(localized: "Show in Cloud Storage") : String(localized: "Show in Finder")))
  }
}

/// Order, priority, label and queue controls shared by the context menu and the Transfers menu.
struct TransferOrganizationItems: View {
  @Environment(TorrentStore.self) private var store
  let ids: [TorrentID]

  private var chosen: [TorrentSnapshot] { store.torrents.filter { ids.contains($0.id) } }

  var body: some View {
    Toggle(
      "Download Sequentially",
      isOn: Binding(
        get: { !chosen.isEmpty && chosen.allSatisfy(\.isSequential) },
        set: { store.setSequential(ids, $0) }))

    Picker(
      "Priority",
      selection: Binding(
        get: { chosen.count == 1 ? chosen[0].priority : (Set(chosen.map(\.priority)).count == 1 ? chosen.first?.priority ?? .normal : .normal) },
        set: { store.setPriority(ids, $0) })
    ) {
      ForEach(TransferPriority.ordered) { priority in
        Label(priority.title, systemImage: priority.symbol).tag(priority)
      }
    }

    Menu("Labels") {
      ForEach(store.labels, id: \.name) { label in
        let applied = chosen.allSatisfy { $0.labels.contains(label.name) }
        Toggle(label.name, isOn: Binding(
          get: { applied },
          set: { store.setLabels(ids, adding: $0 ? label.name : nil, removing: $0 ? nil : label.name) }))
      }
      if !store.labels.isEmpty { Divider() }
      Button("New Label…") { store.labelEditorTarget = ids }
    }

    CategoryMenu(ids: ids)

    Menu("Queue") {
      Button("Move to Top") { store.moveInQueue(ids, to: 0) }
      Button("Move to Bottom") { store.moveInQueue(ids, to: Int.max) }
    }
  }
}

/// Creates a label and applies it to transfers.
struct NewLabelSheet: View {
  @Environment(TorrentStore.self) private var store
  @Environment(\.dismiss) private var dismiss
  let ids: [TorrentID]
  @State private var name = ""

  var body: some View {
    Form {
      TextField("Label Name", text: $name, prompt: Text("Linux ISOs"))
    }
    .formStyle(.grouped)
    .frame(width: 340)
    .sheetTitle("New Label")
    .toolbar {
      ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
      ToolbarItem(placement: .confirmationAction) {
        Button("Add") {
          store.setLabels(ids, adding: name.trimmingCharacters(in: .whitespaces))
          dismiss()
        }
        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
      }
    }
  }
}
