import ActivityKit
import SwiftUI
import TorrentEngine
import UserNotifications
import WidgetKit

struct GeneralSettings: View {
  @Environment(AppModel.self) private var app
  @Environment(AppSettings.self) private var settings
  @Environment(PhoneSettings.self) private var phone
  @Environment(Navigator.self) private var navigator
  @AppStorage("hasCompletedOnboarding") private var isSetUp = true

  var body: some View {
    @Bindable var settings = settings
    @Bindable var phone = phone
    SettingsForm {
      Section {
        Toggle("Show options when adding transfers", isOn: $settings.showAddOptions)
        Toggle("Ask before removing transfers", isOn: $settings.confirmRemoval)
      }
      Section {
        Picker("Open Swirl in", selection: $phone.firstTab) { ForEach(AppTab.allCases) { Text($0.title).tag($0) } }
        Toggle("Say hello and what’s new", isOn: $phone.greets)
      }
      Section {
        Button("Review Setup…") {
          Motion.run(Motion.heavy) { isSetUp = false }
        }
      } footer: {
        Text("Shows the welcome screen again so you can review notifications, folders and other permissions.")
      }
      Section { Button("Change Language…") { openSystemSettings() } }
      if app.updates.isOffered { UpdateSettings() }
    }
  }
}

@MainActor
func openSystemSettings() { if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) } }

/// Something here only works once it's allowed in the device's own settings.
struct DeviceNote: View {
  let text: LocalizedStringKey

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Label { Text(text) } icon: { Image(systemName: "exclamationmark.circle").foregroundStyle(.orange) }.font(.subheadline)
      Button("Open Settings") { openSystemSettings() }.font(.subheadline.weight(.medium)).padding(.leading, 30)
    }
    .padding(.vertical, 4)
  }
}

struct AppearanceSettings: View {
  @Environment(AppSettings.self) private var settings
  @Environment(\.scenePhase) private var phase
  @State private var hasActivities = true

  var body: some View {
    @Bindable var settings = settings
    SettingsForm {
      Section {
        Picker("Appearance", selection: $settings.appearance) { ForEach(AppearancePreference.allCases) { Text($0.title).tag($0) } }
          .pickerStyle(.segmented)
      } footer: {
        Text("Swirl uses the system’s Liquid Glass materials, which adapt to your wallpaper and accessibility settings.")
      }
      Section {
        Toggle("Compact transfer list", isOn: $settings.compactRows)
        TransferCard(torrent: Self.example, isCompact: settings.compactRows).allowsHitTesting(false).padding(.vertical, 4).moves(with: settings.compactRows)
          .accessibilityHidden(true)
      }
      Section {
        Toggle("Show a Live Activity while transferring", isOn: $settings.showLiveActivity)
        if settings.showLiveActivity, !hasActivities { DeviceNote(text: "Live Activities are off for Swirl.") }
      } footer: {
        Text("Progress on the Lock Screen, in the Dynamic Island and in StandBy.")
      }
    }
    .onChange(of: phase, initial: true) { hasActivities = ActivityAuthorizationInfo().areActivitiesEnabled }
  }

  private static let example: TorrentSnapshot = {
    var torrent = TorrentSnapshot.samples[0]
    torrent.priority = .normal
    return torrent
  }()
}

/// What gestures do, with a row to try them on.
struct TouchSettings: View {
  @Environment(PhoneSettings.self) private var phone
  @Environment(Navigator.self) private var navigator
  @Environment(\.folds) private var folds
  @State private var openRow: Int?

  var body: some View {
    @Bindable var phone = phone
    SettingsForm {
      if folds {
        Section {
          Toggle("Left-Handed Mode", isOn: $phone.isLeftHanded.animation(Motion.considerate(Motion.regular)))
        } footer: {
          Text("Moves the menu and the buttons you use most to the left, within reach of your left thumb.")
        }
      }
      Section {
        SwipeRow(id: 0, openRow: $openRow, radius: 18, leading: trial(phone.swipeRight, .upload), trailing: trial(phone.swipeLeft, .red)) {
          HStack(spacing: 12) {
            Image(systemName: "arrow.left.and.right").font(.title3).foregroundStyle(.tint)
            Text("Try it here: swipe either way").font(.subheadline.weight(.medium))
            Spacer(minLength: 0)
          }
          .padding(16)
          .card(radius: 18)
        }
        .listRowInsets(.init())
        .listRowBackground(Color.clear)
      } header: {
        Text("Swiping a Transfer")
      }
      Section {
        choice("Swipe right", $phone.swipeRight)
        choice("Swipe left", $phone.swipeLeft)
      } footer: {
        Text("Swipe a little to see the buttons, or all the way across to use the first one.")
      }
      Section("More Gestures") {
        gesture("hand.tap", "Tap the circle", "Pauses or resumes a transfer without opening it.")
        gesture("hand.point.up.left", "Touch and hold", "Lifts a transfer and shows everything you can do with it.")
        gesture("hand.draw", "Two fingers down the list", "Selects every transfer you pass.")
        gesture("plus.circle", "Hold + and slide", "Goes straight to a choice when you let go.")
        gesture("arrow.down", "Pull a page down", "Puts it back where it came from.")
      }
    }
  }

  private func choice(_ title: LocalizedStringKey, _ value: Binding<SwipeChoice>) -> some View {
    Picker(title, selection: value) { ForEach(SwipeChoice.allCases) { Text($0.title).tag($0) } }
  }

  private func trial(_ choice: SwipeChoice, _ tint: Color) -> [SwipeAction] {
    guard choice != .nothing else { return [] }
    return [
      SwipeAction(id: choice.rawValue, title: choice.title, symbol: choice.symbol.replacingOccurrences(of: ".fill", with: ""), tint: tint) {
        navigator.say(choice.title, symbol: choice.symbol)
      }
    ]
  }

  private func gesture(_ symbol: String, _ title: LocalizedStringKey, _ detail: LocalizedStringKey) -> some View {
    HStack(spacing: 12) {
      Image(systemName: symbol).font(.title3).foregroundStyle(.tint).frame(width: 30)
      VStack(alignment: .leading, spacing: 2) {
        Text(title)
        Text(detail).font(.footnote).foregroundStyle(.secondary)
      }
    }
    .accessibilityElement(children: .combine)
  }
}

struct NotificationSettings: View {
  @Environment(AppModel.self) private var app
  @Environment(AppSettings.self) private var settings
  @Environment(PhoneSettings.self) private var phone
  @Environment(\.scenePhase) private var phase
  @State private var status: UNAuthorizationStatus = .notDetermined

  var body: some View {
    @Bindable var settings = settings
    @Bindable var phone = phone
    SettingsForm {
      Section {
        Toggle("Allow Notifications", isOn: Binding(get: { status.isAllowed }, set: { allow($0) }))
      } footer: {
        if !status.isAllowed { Text("Notifications are off for Swirl") }
      }
      Section {
        Toggle("Notify when a download completes", isOn: $settings.notifyOnCompletion)
        Toggle("Play a sound", isOn: $settings.playCompletionSound).disabled(!settings.notifyOnCompletion)
        Toggle("Notify when a transfer stops with an error", isOn: $settings.notifyOnErrors)
        Toggle("Count finished downloads on the app icon", isOn: $phone.showsBadge)
      }
      .disabled(!status.isAllowed)
    }
    .task(id: phase) { status = await app.notifier.status }
  }

  /// iOS asks only once. After that it's decided in its own settings.
  private func allow(_ isOn: Bool) {
    guard isOn, status == .notDetermined || status == .provisional else { return openSystemSettings() }
    Task {
      _ = await app.notifier.requestAuthorization()
      status = await app.notifier.status
    }
  }
}

extension UNAuthorizationStatus {
  var isAllowed: Bool { self == .authorized || self == .ephemeral }
}

struct WidgetSettings: View {
  @Environment(AppModel.self) private var app
  @Environment(AppSettings.self) private var settings

  var body: some View {
    @Bindable var settings = settings
    SettingsForm {
      Section {
        Toggle("Include recently completed transfers", isOn: $settings.widgetsIncludeCompleted)
        HStack {
          Text("Shared data").foregroundStyle(Color.primary)
          Spacer()
          Text(SharedFolder.isAvailable ? "Connected" : "Unavailable in this build")
          Image(systemName: SharedFolder.isAvailable ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
        }
        .foregroundStyle(SharedFolder.isAvailable ? AnyShapeStyle(.green) : AnyShapeStyle(.orange))
        Button("Refresh Widgets") {
          app.widgets.reload()
          Haptics.play(.success)
        }
      } footer: {
        Text("Widgets refresh when transfers change, and their progress moves on in between.")
      }
      Section("Where to Find Them") {
        place("apps.iphone", "Home Screen", "Touch and hold the background, tap Edit, then Add Widget, and search for Swirl.")
        place("lock.iphone", "Lock Screen", "Touch and hold the Lock Screen, tap Customize, then add a widget.")
        place("switch.2", "Control Center", "Open Control Center, tap +, then Add a Control, and search for Swirl.")
        place("button.horizontal.top.press", "Action button", "In the Settings app, open Action Button, choose Controls or Shortcut, and pick one from Swirl.")
      }
    }
  }

  private func place(_ symbol: String, _ title: LocalizedStringKey, _ detail: LocalizedStringKey) -> some View {
    HStack(alignment: .top, spacing: 12) {
      Image(systemName: symbol).font(.title3).foregroundStyle(.tint).frame(width: 30)
      VStack(alignment: .leading, spacing: 2) {
        Text(title)
        Text(detail).font(.footnote).foregroundStyle(.secondary)
      }
    }
    .accessibilityElement(children: .combine)
  }
}

struct DownloadSettings: View {
  @Environment(AppSettings.self) private var settings
  @Environment(TorrentStore.self) private var store

  var body: some View {
    @Bindable var settings = settings
    SettingsForm {
      Section {
        DestinationRow(title: "Downloads folder", location: $settings.downloadLocation, isForSettings: true)
        Toggle("Ask where to save each download", isOn: $settings.asksWhereToSave).disabled(settings.downloadCloud != nil)
        // A server's folder is on the server, where the Files app can't show it.
        if store.remote == nil {
          Button("Show in Files", systemImage: "folder") { FilesApp.show(settings.downloadFolder) }.disabled(settings.downloadCloud != nil)
        }
      } footer: {
        Text(
          settings.asksWhereToSave
            ? "You choose a folder each time. Automatic RSS downloads and Shortcuts always save here."
            : "New transfers save here unless you choose another folder when adding them.")
      }
      Section { Toggle("Start transfers automatically", isOn: $settings.startAutomatically) }
      DiskSettingsSection()
      // A shown server's folders are its own, which it watches itself.
      if let mirror = store.shownMirror { ServerWatchedFoldersSection(mirror: mirror) } else { WatchedFoldersSection() }
      CloudTransferSection()
      CloudSeedingSection()
      Section { StorageBar().listRowInsets(.init()).listRowBackground(Color.clear) }
    }
  }
}

struct QueueSettings: View {
  @Environment(AppSettings.self) private var settings

  var body: some View {
    @Bindable var settings = settings
    SettingsForm {
      Section {
        NumberRow(title: "Active downloads", value: $settings.maxActiveDownloads, range: 1...50)
        NumberRow(title: "Active seeds", value: $settings.maxActiveSeeds, range: 1...100)
        NumberRow(title: "Active transfers", value: $settings.maxActiveTorrents, range: 1...150)
      } header: {
        Text("Queue")
      } footer: {
        Text("Transfers beyond these limits wait in the queue. Force Start bypasses the queue.")
      }
      // Slow transfers and the order of seeds: QueueRulesSections.swift.
      QueueRulesSections()
      Section("Seeding Goals") {
        Toggle("Stop Seeding at Ratio", isOn: $settings.ratioLimitEnabled.animation())
        if settings.ratioLimitEnabled {
          Stepper(value: $settings.ratioLimit.felt, in: 0.1...20, step: 0.1) {
            LabeledContent("Ratio", value: settings.ratioLimit.formatted(.number.precision(.fractionLength(1...2))))
          }
        }
        Toggle("Stop Seeding After a Time", isOn: $settings.seedTimeLimitEnabled.animation())
        if settings.seedTimeLimitEnabled {
          Stepper("\(settings.seedTimeLimitMinutes / 60) hours", value: $settings.seedTimeLimitMinutes.felt, in: 60...(24 * 60 * 30), step: 60)
        }
      }
      SuperSeedingSection()
    }
  }
}

struct BandwidthSettings: View {
  @Environment(AppSettings.self) private var settings

  var body: some View {
    @Bindable var settings = settings
    SettingsForm {
      Section("Global Limits") {
        Toggle("Limit download speed", isOn: $settings.downloadLimitEnabled.animation())
        if settings.downloadLimitEnabled { KilobyteRow(title: "Download", value: $settings.downloadLimit) }
        Toggle("Limit upload speed", isOn: $settings.uploadLimitEnabled.animation())
        if settings.uploadLimitEnabled { KilobyteRow(title: "Upload", value: $settings.uploadLimit) }
      }
      Section {
        Toggle("Use alternative speed limits", isOn: $settings.alternativeSpeedsEnabled)
        KilobyteRow(title: "Download", value: $settings.alternativeDownloadLimit)
        KilobyteRow(title: "Upload", value: $settings.alternativeUploadLimit)
      } header: {
        Label("Alternative Speed Limits", systemImage: "tortoise")
      } footer: {
        Text(
          settings.alternativeSpeedsFromSchedule
            ? "On now because of a time plan below." : "Turn these on with the tortoise above your transfers, in Control Center or on a widget.")
      }
      // Several plans a day, of which the schedule from before is the first: TimePlansSection.swift.
      TimePlansSection()
      UploadSpeedSection()
    }
  }
}

/// A week of round buttons. A finger can run over them to switch several.
struct DayPicker: View {
  @Binding var days: Set<Int>
  @State private var width: CGFloat = 300
  @State private var sets: Bool?

  /// Starting with the day a week starts with here.
  private var order: [Int] { (0..<7).map { (Calendar.current.firstWeekday - 1 + $0) % 7 + 1 } }

  var body: some View {
    HStack(spacing: 0) {
      ForEach(order, id: \.self) { day in
        let isOn = days.contains(day)
        Text(Calendar.current.veryShortStandaloneWeekdaySymbols[day - 1])
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(isOn ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
          .frame(width: 38, height: 38)
          .background(isOn ? AnyShapeStyle(Color.accentColor.gradient) : AnyShapeStyle(Color.well), in: .circle)
          .frame(maxWidth: .infinity, minHeight: Metrics.touch)
          .contentShape(.rect)
          .accessibilityLabel(Calendar.current.standaloneWeekdaySymbols[day - 1])
          .accessibilityAddTraits(isOn ? [.isButton, .isSelected] : .isButton)
          .accessibilityAction { days.formSymmetricDifference([day]) }
      }
    }
    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    .contentShape(.rect)
    .gesture(
      DragGesture(minimumDistance: 0)
        .onChanged { drag in
          let day = order[min(max(Int(drag.location.x / max(width / 7, 1)), 0), 6)]
          let turnsOn = sets ?? !days.contains(day)
          sets = turnsOn
          guard days.contains(day) != turnsOn else { return }
          Haptics.play(.tick)
          withAnimation(Motion.considerate(Motion.light)) { if turnsOn { days.insert(day) } else { days.remove(day) } }
        }
        .onEnded { _ in sets = nil })
  }
}

struct PowerSettings: View {
  @Environment(PhoneSettings.self) private var phone
  @Environment(TorrentStore.self) private var store
  @Environment(\.scenePhase) private var phase
  @State private var canRefresh = true

  var body: some View {
    @Bindable var phone = phone
    SettingsForm {
      Section {
        Toggle("Continue in the background", isOn: $phone.continuesInBackground)
        if phone.continuesInBackground, !canRefresh { DeviceNote(text: "Background App Refresh is off for Swirl, so downloads stop when you leave.") }
      } footer: {
        Text("Downloads carry on when you leave Swirl, for as long as iOS allows. If it stops them, they continue the next time you open the app. Seeding only happens while Swirl is open.")
      }
      WebDownloadsInBackground()
      // Mobile data, power, heat and the Wi-Fi networks: ConditionsSections.swift. A shown server's conditions are about the
      // server, which measures itself.
      if let mirror = store.shownMirror { ServerConditionsSections(mirror: mirror) } else { ConditionsSections() }
      ScreenAwakeSection()
      Section { Toggle("Keep the screen on while playing", isOn: $phone.keepsScreenOn) }
    }
    .onChange(of: phase, initial: true) { canRefresh = UIApplication.shared.backgroundRefreshStatus == .available }
  }
}

struct ConnectionSettings: View {
  @Environment(AppSettings.self) private var settings

  var body: some View {
    @Bindable var settings = settings
    SettingsForm {
      Section("Listening Port") {
        LabeledContent("Port") {
          TextField(
            "Port", value: Binding(get: { settings.listenPort }, set: { settings.listenPort = min(max($0, 1024), 65535) }), format: .number.grouping(.never)
          )
          .keyboardType(.numberPad)
          .multilineTextAlignment(.trailing)
        }
        Button("Random") {
          settings.listenPort = Int.random(in: 49152...65000)
        }
        Toggle("Pick a random port at launch", isOn: $settings.randomizePort)
      }
      ReachabilitySection()
      PortMappingSection()
      Section("Connections") {
        NumberRow(title: "Maximum connections", value: $settings.maxConnections, range: 20...2000, step: 20)
        NumberRow(title: "Per transfer", value: $settings.maxConnectionsPerTorrent, range: 5...500, step: 5)
      }
      UploadSlotsSection()
      Section {
        Picker("Encryption", selection: $settings.encryption) { ForEach([EncryptionMode.prefer, .require, .disabled], id: \.self) { Text($0.title).tag($0) } }
      } footer: {
        Text("Encryption hides BitTorrent traffic from simple filters on the network. It doesn’t make you anonymous, and it doesn’t prove who’s on the other end. Requiring it can mean fewer peers.")
      }
    }
  }
}

struct PrivacySettings: View {
  @Environment(AppSettings.self) private var settings
  @Environment(TorrentStore.self) private var store

  var body: some View {
    @Bindable var settings = settings
    // A server's own switch asks nothing of this device's local network.
    let isServers = store.remote != nil
    SettingsForm {
      if let mirror = store.shownMirror { ServerRouteSections(mirror: mirror) } else { RouteSections() }
      Section {
        Toggle("Distributed Hash Table (DHT)", isOn: $settings.dhtEnabled)
        Toggle("Peer Exchange (PEX)", isOn: $settings.pexEnabled)
        Toggle(
          "Local Peer Discovery",
          isOn: Binding {
            settings.lpdEnabled && (isServers || settings.localNetworkRequested)
          } set: { isOn in
            settings.lpdEnabled = isOn
            if isOn, !isServers { settings.localNetworkRequested = true }
          })
      } header: {
        Text("Peer Discovery")
      } footer: {
        VStack(alignment: .leading, spacing: 6) {
          Text("These find peers without trackers. They’re always off for private torrents.")
          // A paired server's own switch works there; on this device iOS keeps multicast away from the app.
          if !isServers, !MulticastPermission.isGranted {
            Text("Local Peer Discovery doesn’t work on iPhone and iPad: it uses multicast on the local network, which iOS allows only with a permission from Apple that Swirl doesn’t have.")
          }
        }
      }
      BlocklistSections()
      AppLockSection()
      DeviceBackupSection()
      Section {
        LabeledContent("Peer encryption", value: settings.encryption.title)
      } footer: {
        Text("Peer encryption hides BitTorrent traffic from simple filters, but it doesn’t make you anonymous or prove who’s on the other end. Your IP address is visible to peers in the swarm and to trackers. Swirl doesn’t collect analytics or send data anywhere else.")
      }
    }
  }
}

struct AdvancedSettings: View {
  @Environment(AppSettings.self) private var settings
  @Environment(TorrentStore.self) private var store

  var body: some View {
    @Bindable var settings = settings
    SettingsForm {
      Section { Toggle("Announce to every tracker tier", isOn: $settings.announceToAllTiers) }
      TrackerSettingsSection()
      CheckingSection()
      PeerConnectionsSection()
      Section {
        LabeledContent("Downloaded (all time)", value: Format.bytes(store.statistics.allTimeDownloaded))
        LabeledContent("Uploaded (all time)", value: Format.bytes(store.statistics.allTimeUploaded))
        LabeledContent("DHT nodes", value: store.statistics.dhtNodes.formatted())
        LabeledContent("IPv4 and IPv6 nodes", value: "\(store.statistics.dhtNodesIPv4.formatted()) · \(store.statistics.dhtNodesIPv6.formatted())")
        LabeledContent("Connected peers", value: store.statistics.connectedPeers.formatted())
      } header: {
        Text("Statistics")
      } footer: {
        if store.statistics.dhtReadOnly { Text("On mobile data or while saving power, the DHT only asks and answers no one.") }
      }
      DiagnosticsSection()
      #if DEBUG
      Section { NavigationLink { MemoryPage(session: store.session) } label: { Text(verbatim: "Memory") } }
      #endif
    }
  }
}
