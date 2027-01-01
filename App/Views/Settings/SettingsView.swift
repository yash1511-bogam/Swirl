import ServiceManagement
import SwiftUI
import TorrentEngine
import UserNotifications
import WidgetKit

/// The panes in Settings, grouped the way they appear in its sidebar.
enum SettingsPane: String, CaseIterable, Identifiable {
  case general, appearance, notifications, widgets
  case downloads, categories, queue, bandwidth, backup
  case connection, privacy, remote
  case advanced
  case openSource
  case terms, policy

  static let storageKey = "settingsTab"
  static let app: [SettingsPane] = [.general, .appearance, .notifications, .widgets]
  static let transfers: [SettingsPane] = [.downloads, .categories, .queue, .bandwidth, .backup]
  static let network: [SettingsPane] = [.connection, .privacy, .remote, .advanced]
  static let about: [SettingsPane] = [.openSource]
  static let legal: [SettingsPane] = [.terms, .policy]

  var id: String { rawValue }
  var title: String {
    switch self {
    case .general: String(localized: "General")
    case .appearance: String(localized: "Appearance")
    case .notifications: String(localized: "Notifications")
    case .widgets: String(localized: "Widgets")
    case .downloads: String(localized: "Downloads")
    case .categories: String(localized: "Categories")
    case .queue: String(localized: "Queue")
    case .bandwidth: String(localized: "Bandwidth")
    case .backup: String(localized: "Backup & Moving")
    case .connection: String(localized: "Connection")
    case .privacy: String(localized: "Privacy")
    case .remote: String(localized: "Remote Control")
    case .advanced: String(localized: "Advanced")
    case .openSource: String(localized: "Open Source")
    case .terms: Legal.current.terms.title
    case .policy: Legal.current.privacy.title
    }
  }
  /// Symbols of similar width, so the icons line up in the sidebar.
  var symbol: String {
    switch self {
    case .general: "gearshape"
    case .appearance: "circle.lefthalf.filled"
    case .notifications: "bell"
    case .widgets: "square.grid.2x2"
    case .downloads: "arrow.down.to.line"
    case .categories: "rectangle.stack"
    case .queue: "list.number"
    case .bandwidth: "gauge.with.dots.needle.67percent"
    case .backup: "clock.arrow.circlepath"
    case .connection: "network"
    case .privacy: "hand.raised"
    case .remote: "iphone.radiowaves.left.and.right"
    case .advanced: "slider.horizontal.3"
    case .openSource: "heart"
    case .terms: "doc.text"
    case .policy: "lock"
    }
  }
}

extension SettingsPane {
  /// The same as on the other devices.
  var hue: Hue {
    switch self {
    case .general, .advanced, .terms: .graphite
    case .appearance: .amber
    case .notifications: .coral
    case .widgets, .queue, .remote: .teal
    case .downloads, .privacy: .blue
    case .bandwidth, .connection: .sky
    case .openSource: .rose
    case .policy, .backup: .green
    case .categories: .orange
    }
  }
}

/// Settings, laid out like the main window, with a floating sidebar, on a window of Liquid Glass.
struct SettingsView: View {
  let notifier: CompletionNotifier
  let router: WindowRouter
  @AppStorage(SettingsPane.storageKey) private var pane: SettingsPane = .general

  private static let sidebarWidth: CGFloat = 210
  private static let formWidth: CGFloat = 540

  var body: some View {
    Group {
      switch pane {
      case .general: GeneralSettings(router: router)
      case .appearance: AppearanceSettings()
      case .notifications: NotificationSettings(notifier: notifier)
      case .widgets: WidgetSettings()
      case .downloads: DownloadSettings().serverSettings()
      case .categories: CategoriesSettings().serverCategoriesNote()
      case .queue: QueueSettings().serverSettings()
      case .bandwidth: BandwidthSettings().serverSettings()
      case .backup: BackupSettings().serverBackups()
      case .connection: ConnectionSettings().serverSettings()
      case .privacy: PrivacySettings().serverSettings()
      case .remote: RemoteControlSettings()
      case .advanced: AdvancedSettings().serverSettings()
      case .openSource: OpenSourceSettings()
      case .terms: LegalText(kind: .terms, card: Color(nsColor: .quaternarySystemFill), margin: 20)
      case .policy: LegalText(kind: .privacy, card: Color(nsColor: .quaternarySystemFill), margin: 20)
      }
    }
    .belowTitleBar()
    .frame(width: Self.formWidth)
    .frame(minHeight: 480, idealHeight: 680, maxHeight: .infinity)
    .safeAreaInset(edge: .leading, spacing: 0) {
      SettingsSidebar(pane: $pane, notifier: notifier)
        .frame(width: Self.sidebarWidth)
        .padding([.leading, .bottom, .top], PanelMetrics.margin)
        .ignoresSafeArea(.container, edges: .top)
    }
    .glassWindow()
    .navigationTitle(pane.title)
    .toolbar {
      // Pushes the pane's title past the sidebar panel, as in the main window.
      ToolbarItem(placement: .navigation) {
        Color.clear
          .frame(width: Self.sidebarWidth + PanelMetrics.margin - 81, height: 1)
          .accessibilityHidden(true)
      }
      .sharedBackgroundVisibility(.hidden)
    }
  }
}

private struct SettingsSidebar: View {
  @Binding var pane: SettingsPane
  let notifier: CompletionNotifier
  @State private var hasNotifications = true

  var body: some View {
    FloatingPanel {
      VStack(spacing: 0) {
        List(selection: Binding(get: { pane }, set: { if let new = $0 { pane = new } })) {
          Section("App") { rows(SettingsPane.app) }
          Section("Transfers") { rows(SettingsPane.transfers) }
          Section("Network") { rows(SettingsPane.network) }
          Section("About") { rows(SettingsPane.about) }
          Section("Legal") { rows(SettingsPane.legal) }
        }
        .panelSidebarList()
        .padding(.top, PanelMetrics.sidebarToolbarZone)
      }
    }
    .task { hasNotifications = await notifier.authorizationStatus == .authorized }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      Task { hasNotifications = await notifier.authorizationStatus == .authorized }
    }
  }

  private func rows(_ panes: [SettingsPane]) -> some View {
    ForEach(panes) { pane in
      Label { Text(pane.title) } icon: { Sign(symbol: pane.symbol, hue: pane.hue, size: 14) }
        // So that it's found by who said no at first.
        .badge(pane == .notifications && !hasNotifications ? Text("Off") : nil)
        .tag(pane)
    }
  }
}

struct SettingsForm<Content: View>: View {
  @ViewBuilder var content: Content
  var body: some View {
    Form { content }
      .formStyle(.grouped)
      .scrollContentBackground(.hidden)
      .cardSections()
  }
}

private struct KilobyteField: View {
  let title: LocalizedStringKey
  @Binding var value: Int

  var body: some View {
    LabeledContent(title) {
      HStack(spacing: 4) {
        TextField(title, value: Binding(get: { value }, set: { value = min(max($0, 0), 10_000_000) }), format: .number)
          .labelsHidden()
          .multilineTextAlignment(.trailing)
          .frame(width: 90)
        Text("KB/s").foregroundStyle(.secondary)
      }
    }
  }
}

private struct GeneralSettings: View {
  let router: WindowRouter
  @Environment(AppSettings.self) private var settings
  // Both can change outside the app, so they're read again whenever it comes forward.
  @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
  @State private var isDefaultApp = false

  var body: some View {
    @Bindable var settings = settings
    SettingsForm {
      CardSection {
        Toggle(
          "Open at login",
          isOn: Binding {
            launchAtLogin
          } set: { enabled in
            if enabled { try? SMAppService.mainApp.register() } else { try? SMAppService.mainApp.unregister() }
            refresh()
          })
        Toggle("Show options when adding transfers", isOn: $settings.showAddOptions)
        Toggle("Ask before removing transfers", isOn: $settings.confirmRemoval)
      }
      BackgroundWorkSection()
      KeepAwakeSection()
      SoftwareUpdateSection()
      CardSection {
        LabeledContent("Swirl Help") {
          Button("Open Help") { router.showHelp() }
        }
        LabeledContent("Permissions") {
          Button("Review Setup…") {
            // The welcome screen is a sheet on the main window, which may be closed.
            UserDefaults.standard.set(false, forKey: "hasCompletedOnboarding")
            router.showMainWindow()
          }
        }
      } footer: {
        Text("Shows the welcome screen again so you can review notifications, folders and other permissions.")
          .foregroundStyle(.secondary)
      }
      CardSection {
        LabeledContent("Default torrent app") {
          if isDefaultApp {
            Label("Swirl", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
          } else {
            Button("Make Swirl the Default") {
              Task {
                await DefaultTorrentApp.makeDefault()
                refresh()
              }
            }
          }
        }
      } footer: {
        Text("Opens .torrent files and magnet links in Swirl.").foregroundStyle(.secondary)
      }
    }
    .onAppear(perform: refresh)
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
  }

  private func refresh() {
    launchAtLogin = SMAppService.mainApp.status == .enabled
    isDefaultApp = DefaultTorrentApp.isDefault
  }
}

/// The installed version, how updates are handled and a button to look for one now.
private struct SoftwareUpdateSection: View {
  @Environment(UpdateController.self) private var updates

  var body: some View {
    @Bindable var updates = updates
    CardSection {
      Toggle("Automatically check for updates", isOn: $updates.checksAutomatically)
      if updates.installsUpdates {
        Toggle("Automatically download updates", isOn: $updates.downloadsAutomatically)
          .disabled(!updates.checksAutomatically)
      }
      LabeledContent {
        if let update = updates.available {
          if update.isMoving {
            if case .downloading = update.stage { Button("Cancel Download", action: updates.stopDownload) }
          } else {
            Button(update.stage == .ready ? "Install and Restart" : "Update…", action: updates.update)
              .buttonStyle(.borderedProminent)
          }
        } else {
          Button("Check for Updates…", action: updates.checkForUpdates)
            .disabled(updates.isChecking)
        }
      } label: {
        if let update = updates.available {
          if update.isMoving {
            Text(update.title)
            UpdateBar(update: update).frame(maxWidth: 280)
          } else {
            Text(update.stage == .ready ? "Swirl \(update.version) is ready to install" : "Swirl \(update.version) is available")
          }
        } else {
          Text("Swirl \(Bundle.main.shortVersion)")
        }
        if let date = updates.lastCheck {
          Text("Last checked \(date, format: .relative(presentation: .named))")
        }
      }
    } header: {
      Text("Software Update")
    } footer: {
      if let heldBack = updates.heldBack {
        Text(heldBack).foregroundStyle(.secondary)
      } else if !updates.installsUpdates {
        Text("New versions are downloaded from Swirl’s page on GitHub.").foregroundStyle(.secondary)
      } else {
        Text("Swirl asks before it installs an update. If you wait, it’s installed when you quit.").foregroundStyle(.secondary)
      }
    }
  }
}

extension Bundle {
  fileprivate var shortVersion: String { infoDictionary?["CFBundleShortVersionString"] as? String ?? "" }
}

private struct DownloadSettings: View {
  @Environment(AppSettings.self) private var settings
  @Environment(TorrentStore.self) private var store

  var body: some View {
    @Bindable var settings = settings
    SettingsForm {
      CardSection {
        Picker("When downloading", selection: $settings.asksWhereToSave) {
          Text("Save to the downloads folder").tag(false)
          Text("Ask where to save each download").tag(true)
        }
        .pickerStyle(.radioGroup)
        .disabled(settings.downloadCloud != nil)
        DestinationPicker(title: "Downloads folder", location: $settings.downloadLocation)
      } footer: {
        Text(
          settings.asksWhereToSave
            ? "You choose a folder each time, starting from this one. Automatic RSS downloads and Shortcuts always save here."
            : "New transfers save here unless you choose another folder when adding them.")
          .foregroundStyle(.secondary)
      }
      CardSection {
        Toggle("Start transfers automatically", isOn: $settings.startAutomatically)
      }
      DiskSettingsSection()
      // A shown server's folders are its own, which it watches itself.
      if let mirror = store.shownMirror { ServerWatchedFoldersSection(mirror: mirror) } else { WatchedFoldersSection() }
      CloudTransferSection()
      CloudSeedingSection()
    }
  }
}

private struct ConnectionSettings: View {
  @Environment(AppSettings.self) private var settings

  var body: some View {
    @Bindable var settings = settings
    SettingsForm {
      CardSection("Listening Port") {
        LabeledContent("Port") {
          HStack {
            TextField("Port", value: Binding(get: { settings.listenPort }, set: { settings.listenPort = min(max($0, 1024), 65535) }), format: .number.grouping(.never))
              .labelsHidden()
              .frame(width: 80)
            Button("Random") { settings.listenPort = Int.random(in: 49152...65000) }
          }
        }
        Toggle("Pick a random port at launch", isOn: $settings.randomizePort)
      }
      ReachabilitySection()
      PortMappingSection()
      CardSection("Connections") {
        Stepper("Maximum connections: \(settings.maxConnections)", value: $settings.maxConnections, in: 20...2000, step: 20)
        Stepper("Per transfer: \(settings.maxConnectionsPerTorrent)", value: $settings.maxConnectionsPerTorrent, in: 5...500, step: 5)
      }
      UploadSlotsSection()
      CardSection {
        Picker("Encryption", selection: $settings.encryption) {
          ForEach([EncryptionMode.prefer, .require, .disabled], id: \.self) { Text($0.title).tag($0) }
        }
      } footer: {
        Text("Encryption hides BitTorrent traffic from simple filters on the network. It doesn’t make you anonymous, and it doesn’t prove who’s on the other end. Requiring it can mean fewer peers.")
          .foregroundStyle(.secondary)
      }
    }
  }
}

private struct BandwidthSettings: View {
  @Environment(AppSettings.self) private var settings

  var body: some View {
    @Bindable var settings = settings
    SettingsForm {
      CardSection("Global Limits") {
        Toggle("Limit download speed", isOn: $settings.downloadLimitEnabled)
        if settings.downloadLimitEnabled { KilobyteField(title: "Download", value: $settings.downloadLimit) }
        Toggle("Limit upload speed", isOn: $settings.uploadLimitEnabled)
        if settings.uploadLimitEnabled { KilobyteField(title: "Upload", value: $settings.uploadLimit) }
      }
      CardSection {
        Toggle("Use alternative speed limits", isOn: $settings.alternativeSpeedsEnabled)
        KilobyteField(title: "Download", value: $settings.alternativeDownloadLimit)
        KilobyteField(title: "Upload", value: $settings.alternativeUploadLimit)
      } header: {
        Label("Alternative Speed Limits", systemImage: "tortoise")
      } footer: {
        Group {
          if settings.alternativeSpeedsFromSchedule {
            Text("On now because of a time plan below.")
          } else {
            Text("Turn these on from the toolbar, the menu bar, Control Center or a widget.")
          }
        }
        .foregroundStyle(.secondary)
      }
      // In place of the one schedule, which is the first plan now: TimePlansSection.swift.
      TimePlansSection()
      UploadSpeedSection()
    }
  }
}

private struct QueueSettings: View {
  @Environment(AppSettings.self) private var settings
  @Environment(TorrentStore.self) private var store

  var body: some View {
    @Bindable var settings = settings
    SettingsForm {
      CardSection {
        Stepper("Active downloads: \(settings.maxActiveDownloads)", value: $settings.maxActiveDownloads, in: 1...50)
        Stepper("Active seeds: \(settings.maxActiveSeeds)", value: $settings.maxActiveSeeds, in: 1...100)
        Stepper("Active transfers: \(settings.maxActiveTorrents)", value: $settings.maxActiveTorrents, in: 1...150)
      } header: {
        Text("Queue")
      } footer: {
        Text("Transfers beyond these limits wait in the queue. Force Start bypasses the queue.").foregroundStyle(.secondary)
      }
      // Slow transfers, the order of seeds, the conditions and what happens when everything is done: QueueSections.swift.
      SlowTransfersSection()
      CardSection("Seeding Goals") {
        Toggle("Stop seeding at ratio", isOn: $settings.ratioLimitEnabled)
        if settings.ratioLimitEnabled {
          LabeledContent("Ratio") {
            TextField("Ratio", value: Binding(get: { settings.ratioLimit }, set: { settings.ratioLimit = min(max($0, 0.1), 1_000) }), format: .number.precision(.fractionLength(1...2)))
              .labelsHidden()
              .frame(width: 70)
          }
        }
        Toggle("Stop seeding after a time", isOn: $settings.seedTimeLimitEnabled)
        if settings.seedTimeLimitEnabled {
          Stepper("\(settings.seedTimeLimitMinutes / 60) hours", value: $settings.seedTimeLimitMinutes, in: 60...(24 * 60 * 30), step: 60)
        }
      }
      SeedingOrderSection()
      SuperSeedingSection()
      // A shown server's conditions are about the server, which measures itself.
      if let mirror = store.shownMirror { ServerConditionsSections(mirror: mirror) } else { RunConditionsSections() }
      WhenDoneSection()
    }
  }
}

private struct PrivacySettings: View {
  @Environment(AppSettings.self) private var settings
  @Environment(TorrentStore.self) private var store

  var body: some View {
    @Bindable var settings = settings
    // A server's own switch asks nothing of this Mac's local network.
    let isServers = store.remote != nil
    SettingsForm {
      if let mirror = store.shownMirror { ServerRouteSections(mirror: mirror) } else { RouteSections() }
      CardSection {
        Toggle("Distributed Hash Table (DHT)", isOn: $settings.dhtEnabled)
        Toggle("Peer Exchange (PEX)", isOn: $settings.pexEnabled)
        // Discovery also waits for the local network step in setup, so show whether it's really on.
        Toggle(
          "Local Peer Discovery",
          isOn: Binding {
            settings.lpdEnabled && (isServers || settings.localNetworkRequested)
          } set: { enabled in
            settings.lpdEnabled = enabled
            if enabled, !isServers { settings.localNetworkRequested = true }
          })
      } header: {
        Text("Peer Discovery")
      } footer: {
        Text("These find peers without trackers. They’re always off for private torrents.").foregroundStyle(.secondary)
      }
      BlocklistSections()
      AppLockSection()
      CardSection {
        LabeledContent("Peer encryption", value: settings.encryption.title)
      } footer: {
        Text("Peer encryption hides BitTorrent traffic from simple filters, but it doesn’t make you anonymous or prove who’s on the other end. Your IP address is visible to peers in the swarm and to trackers. Swirl doesn’t collect analytics or send data anywhere else.")
          .foregroundStyle(.secondary)
      }
    }
  }
}

private struct AppearanceSettings: View {
  @Environment(AppSettings.self) private var settings
  @AppStorage("showsSidebarPanel") private var showsSidebar = true

  var body: some View {
    @Bindable var settings = settings
    SettingsForm {
      CardSection {
        Picker("Appearance", selection: $settings.appearance) {
          ForEach(AppearancePreference.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
      } footer: {
        Text("Swirl uses the system’s Liquid Glass materials, which adapt to your wallpaper and accessibility settings.")
          .foregroundStyle(.secondary)
      }
      CardSection("Main Window") {
        Toggle("Show sidebar", isOn: $showsSidebar)
        Toggle("Compact transfer list", isOn: $settings.compactRows)
      }
      CardSection("Menu Bar and Dock") {
        Toggle("Show in menu bar", isOn: $settings.showMenuBarItem)
        Toggle("Show a Live Activity while transferring", isOn: $settings.showLiveActivity)
        Toggle("Show progress on the Dock icon", isOn: $settings.showDockProgress)
      }
    }
  }
}

private struct WidgetSettings: View {
  @Environment(AppSettings.self) private var settings

  var body: some View {
    @Bindable var settings = settings
    SettingsForm {
      CardSection {
        Toggle("Include recently completed transfers", isOn: $settings.widgetsIncludeCompleted)
        LabeledContent("Shared data") {
          if SharedFolder.isAvailable {
            Label("Connected", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
          } else {
            Label("Unavailable in this build", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
          }
        }
        Button("Refresh Widgets") {
          WidgetCenter.shared.reloadAllTimelines()
          ControlCenter.shared.reloadAllControls()
        }
      } footer: {
        Text("To add a widget, Control-click the desktop and choose Edit Widgets, then search for Swirl. Widgets refresh when transfers change, and their progress moves on in between.")
          .foregroundStyle(.secondary)
      }
    }
  }
}

private struct NotificationSettings: View {
  @Environment(AppSettings.self) private var settings
  let notifier: CompletionNotifier
  @State private var status: UNAuthorizationStatus = .notDetermined

  var body: some View {
    @Bindable var settings = settings
    SettingsForm {
      CardSection {
        Toggle("Allow Notifications", isOn: Binding(get: { status == .authorized }, set: { allow($0) }))
        if status == .denied { Text("Notifications are off for Swirl").foregroundStyle(.secondary) }
      }
      CardSection {
        Toggle("Notify when a download completes", isOn: $settings.notifyOnCompletion)
        Toggle("Play a sound", isOn: $settings.playCompletionSound)
          .disabled(!settings.notifyOnCompletion)
        Toggle("Notify when a transfer stops with an error", isOn: $settings.notifyOnErrors)
      }
      .disabled(status != .authorized)
    }
    .task { status = await notifier.authorizationStatus }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      Task { status = await notifier.authorizationStatus }
    }
  }

  /// macOS asks only once. After that it's decided in System Settings.
  private func allow(_ isOn: Bool) {
    if isOn, status == .notDetermined || status == .provisional {
      Task {
        _ = await notifier.requestAuthorization()
        status = await notifier.authorizationStatus
      }
    } else if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
      NSWorkspace.shared.open(url)
    }
  }
}

private struct AdvancedSettings: View {
  @Environment(AppSettings.self) private var settings
  @Environment(TorrentStore.self) private var store

  var body: some View {
    @Bindable var settings = settings
    SettingsForm {
      CardSection {
        Toggle("Announce to every tracker tier", isOn: $settings.announceToAllTiers)
      }
      TrackerSettingsSection()
      CheckingSection()
      PeerConnectionsSection()
      CardSection("Statistics") {
        // The store holds the shown server's numbers while one is shown.
        if let remote = store.remote { ServerOnlyNote(text: String(localized: "These numbers are of “\(remote.name)”, not of this Mac.")) }
        LabeledContent("Downloaded (all time)", value: Format.bytes(store.statistics.allTimeDownloaded))
        LabeledContent("Uploaded (all time)", value: Format.bytes(store.statistics.allTimeUploaded))
        LabeledContent("DHT nodes", value: store.statistics.dhtNodes.formatted())
        LabeledContent("IPv4 and IPv6 nodes", value: "\(store.statistics.dhtNodesIPv4.formatted()) · \(store.statistics.dhtNodesIPv6.formatted())")
        LabeledContent("Connected peers", value: store.statistics.connectedPeers.formatted())
        if store.statistics.dhtReadOnly {
          Text("On mobile data or while saving power, the DHT only asks and answers no one.")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }
      // What moved by day, category and tracker, with a chart, export and deleting: TransferHistorySection.swift.
      TransferHistorySection()
      CardSection {
        // The library is a folder of this Mac, and the server's isn't opened from here.
        if let remote = store.remote {
          ServerOnlyNote(text: String(localized: "The library is on “\(remote.name)”, not on this Mac."))
        } else {
          Button("Show Library in Finder") {
            NSWorkspace.shared.activateFileViewerSelecting([AppFolder.library])
          }
        }
      }
      DiagnosticsSection()
    }
  }
}

extension EncryptionMode {
  var title: String {
    switch self {
    case .prefer: String(localized: "Prefer Encrypted")
    case .require: String(localized: "Require Encryption")
    case .disabled: String(localized: "Allow Unencrypted Only")
    }
  }
}
