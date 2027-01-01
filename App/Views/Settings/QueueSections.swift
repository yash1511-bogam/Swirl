import CoreLocation
import CoreWLAN
import SwiftUI
import TorrentEngine

/// Transfers that hardly move give their place in the queue to the next one.
struct SlowTransfersSection: View {
  @Environment(AppSettings.self) private var settings
  @Environment(TorrentStore.self) private var store

  /// How long a transfer has to be slow before it no longer counts, in seconds.
  private static let patiences = [30, 60, 2 * 60, 5 * 60, 10 * 60, 30 * 60, 3_600]

  var body: some View {
    @Bindable var settings = settings
    let slow = settings.queue.slow
    CardSection {
      // While a server is shown, the queue's rules are the server's (RemoteSettings.deviceKeys), in the page's copy of its settings.
      Toggle("Let others start while a transfer hardly moves", isOn: $settings.queue.slow.isEnabled)
      if slow.isEnabled {
        KilobytesRow(title: "Downloads slower than", bytes: $settings.queue.slow.downloadThreshold)
        KilobytesRow(title: "Seeds slower than", bytes: $settings.queue.slow.uploadThreshold)
        Picker("For at least", selection: $settings.queue.slow.patience) {
          ForEach(Self.patiences.contains(slow.patience) ? Self.patiences : (Self.patiences + [slow.patience]).sorted(), id: \.self) {
            // With seconds too: the shortest patience is 30 of them, which days, hours and minutes alone would round away.
            Text(Duration.seconds($0).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide, maximumUnitCount: 1))).tag($0)
          }
        }
      }
    } header: {
      Text("Slow Transfers")
    } footer: {
      Text("A transfer that’s this slow for a while doesn’t take a place in the queue, so the next one can start. It takes its place again as soon as it’s faster. More transfers at once make this Mac known to more swarms.")
        .foregroundStyle(.secondary)
    }
  }
}

/// Which finished transfers get the places for seeding first.
struct SeedingOrderSection: View {
  @Environment(AppSettings.self) private var settings
  @Environment(TorrentStore.self) private var store

  var body: some View {
    @Bindable var settings = settings
    CardSection {
      Picker("Seeding order", selection: $settings.queue.seedingOrder) {
        Text("Queue Order").tag(SeedingOrder.queue)
        Text("Those That Need It Most").tag(SeedingOrder.need)
      }
    } footer: {
      Text(
        settings.queue.seedingOrder == .need
          ? "Within each priority, first those furthest from their seeding goal, then those whose swarm has the fewest seeds, then those that went longest without uploading. A seed that started keeps its place for a while."
          : "Within each priority, finished transfers seed in the order of the queue.")
        .foregroundStyle(.secondary)
    }
  }
}

/// When transfers may run on this Mac: what holds them back now, the Wi-Fi networks, mobile data, power, heat, and whether
/// someone uses the Mac. The engine decides with what `DeviceWatcher` measures; what a Mac can't tell holds nothing back.
struct RunConditionsSections: View {
  @Environment(AppSettings.self) private var settings
  @Environment(TorrentStore.self) private var store
  @Environment(DeviceWatcher.self) private var device
  /// The Wi-Fi this Mac is on, when macOS tells it.
  @State private var currentNetwork: String?
  @State private var location: CLAuthorizationStatus = .notDetermined
  @State private var limitGB = 10.0

  var body: some View {
    @Bindable var settings = settings
    let conditions = settings.queue.conditions
    let power = PowerSupply.shared.state
    CardSection {
      // While a server is shown, its own conditions take this page's place (ServerConditionsPage.swift).
      if let reason = store.remote == nil ? store.waitReason : store.deviceWaitReason {
        Label {
          Text(reason.message)
        } icon: {
          Image(systemName: reason.symbol).foregroundStyle(.orange)
        }
        if store.settings.canAllowAnyway(reason) {
          HStack {
            Spacer()
            Button("Continue Anyway") { store.settings.allowAnyway(reason) }
              .help("Turns this condition off")
          }
        }
      } else {
        Label("Nothing holds transfers back now.", systemImage: "checkmark.circle")
          .foregroundStyle(.secondary)
      }
    } header: {
      Text("Conditions")
    } footer: {
      Text("Conditions hold back every transfer, also those you force-started, and videos and uploads to the cloud wait with them. What this Mac can’t tell holds nothing back.")
        .foregroundStyle(.secondary)
    }

    NetworkNames(
      title: "Only on These Networks", names: $settings.queue.conditions.onlyNetworks, current: currentNetwork, footer: "With none, transfers run on any Wi-Fi.",
      added: askForNameIfNeeded)
    NetworkNames(title: "Never on These Networks", names: $settings.queue.conditions.avoidedNetworks, current: currentNetwork, footer: nil, added: askForNameIfNeeded)
    if !conditions.onlyNetworks.isEmpty || !conditions.avoidedNetworks.isEmpty {
      CardSection {
        switch location {
        case .notDetermined:
          Button("Allow Swirl to See the Wi-Fi’s Name") { device.requestNetworkNameAccess() }
        case .denied, .restricted:
          Text("Location access is off for Swirl, so macOS doesn’t tell it the Wi-Fi’s name. Until you allow it, transfers wait while these rules are set.")
          Button("Open Location Services Settings") { Self.openLocationSettings() }
        default:
          LabeledContent("Current Wi-Fi") {
            if let currentNetwork { Text(verbatim: currentNetwork) } else { Text("None") }
          }
        }
      } footer: {
        Text("macOS only tells an app the name of your Wi-Fi if the app may use your location. Swirl asks for it only for these rules, and doesn’t use your location for anything else.")
          .foregroundStyle(.secondary)
      }
    }

    CardSection {
      Picker("Mobile data", selection: mobileKind) {
        Text("Use It Freely").tag(MobileKind.allowed)
        Text("Never Use It").tag(MobileKind.never)
        Text("Up to a Limit Each Month").tag(MobileKind.limited)
      }
      // On one row that's always there: modifiers of a whole section would run for each of its rows.
      .onAppear {
        if let limit = conditions.mobileData.limit { limitGB = Double(limit) / ConditionWords.gigabyte }
      }
      .onChange(of: limitGB) { applyLimit() }
      .task(id: device.mayTellWiFiName) { look() }
      .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in look() }
      if case .limited(_, let day) = conditions.mobileData {
        LabeledContent("Limit") {
          HStack(spacing: 4) {
            TextField("Limit", value: $limitGB, format: .number.precision(.fractionLength(0...2)))
              .labelsHidden()
              .multilineTextAlignment(.trailing)
              .frame(width: 70)
              .onSubmit(applyLimit)
            Text("GB").foregroundStyle(.secondary)
          }
        }
        Stepper("The month starts on day \(day)", value: resetDay, in: 1...31)
      }
      // This Mac's own use, also while a server's statistics are shown: the conditions and their count are this Mac's.
      if let use = (store.remote == nil ? store.statistics : store.localUpdate?.statistics)?.mobileData {
        LabeledContent("Used this month") {
          Text(use.limit.map { String(localized: "\(Format.bytes(use.used)) of \(Format.bytes($0))") } ?? Format.bytes(use.used))
            .monospacedDigit()
        }
        LabeledContent("Counted since \(use.since.formatted(date: .abbreviated, time: .omitted))") {
          Button("Reset Count") { store.resetMobileDataCount() }
        }
      }
    } header: {
      Text("Mobile Data")
    } footer: {
      Text("On a Mac, that’s a network macOS treats as expensive, such as an iPhone’s Personal Hotspot. Swirl counts what transfers, videos and uploads use there, and a new month begins on the day you choose.")
        .foregroundStyle(.secondary)
    }

    CardSection {
      if power.hasBattery {
        Toggle("Only while the Mac is plugged in", isOn: $settings.queue.conditions.onlyWhileCharging)
        Toggle("Wait when the battery is low", isOn: Binding(get: { conditions.minimumBattery != nil }, set: { settings.queue.conditions.minimumBattery = $0 ? AppSettings.lowBattery : nil }))
        if let level = conditions.minimumBattery {
          Stepper("Below \(Int((level * 100).rounded())) percent", value: batteryPercent, in: 5...95, step: 5)
        }
      } else {
        Text("This Mac has no battery, so it’s always plugged in.").foregroundStyle(.secondary)
      }
      Picker("Wait for the Mac to cool down", selection: $settings.queue.conditions.heat) {
        Text("When It Gets Hot").tag(HeatRule.serious)
        Text("Only When It’s Very Hot").tag(HeatRule.critical)
        Text("Never").tag(HeatRule.never)
      }
    } header: {
      Text("Power and Heat")
    } footer: {
      Text("Transfers go on by themselves once the Mac is plugged in again or has cooled down.").foregroundStyle(.secondary)
    }

    CardSection {
      Toggle("Only while nobody uses the Mac", isOn: Binding(get: { conditions.idleSeconds != nil }, set: { settings.queue.conditions.idleSeconds = $0 ? 10 * 60 : nil }))
      if let seconds = conditions.idleSeconds {
        Stepper("Minutes without use: \(seconds / 60)", value: idleMinutes, in: 1...1_440)
      }
    } header: {
      Text("While You Use the Mac")
    } footer: {
      Text("Swirl looks at how long the keyboard, mouse and trackpad weren’t used. Transfers start once nobody used them for this long, and wait again as soon as someone does.")
        .foregroundStyle(.secondary)
    }
  }

  // MARK: Mobile data

  private enum MobileKind: Hashable { case allowed, never, limited }

  private var mobileKind: Binding<MobileKind> {
    Binding {
      switch settings.queue.conditions.mobileData {
      case .allowed: .allowed
      case .never: .never
      case .limited: .limited
      }
    } set: { kind in
      let rule = settings.queue.conditions.mobileData
      switch kind {
      case .allowed: settings.queue.conditions.mobileData = .allowed
      case .never: settings.queue.conditions.mobileData = .never
      case .limited:
        guard rule.limit == nil else { return }
        settings.queue.conditions.mobileData = .limited(bytes: ConditionWords.bytes(gigabytes: limitGB), resetDay: rule.resetDay)
      }
    }
  }

  private var resetDay: Binding<Int> {
    Binding {
      settings.queue.conditions.mobileData.resetDay
    } set: { day in
      guard let bytes = settings.queue.conditions.mobileData.limit else { return }
      settings.queue.conditions.mobileData = .limited(bytes: bytes, resetDay: min(max(day, 1), 31))
    }
  }

  private func applyLimit() {
    guard case .limited(let old, let day) = settings.queue.conditions.mobileData else { return }
    let bytes = ConditionWords.bytes(gigabytes: limitGB)
    if bytes != old { settings.queue.conditions.mobileData = .limited(bytes: bytes, resetDay: day) }
  }

  // MARK: Power and use

  private var batteryPercent: Binding<Int> {
    Binding {
      Int(((settings.queue.conditions.minimumBattery ?? AppSettings.lowBattery) * 100).rounded())
    } set: { percent in
      settings.queue.conditions.minimumBattery = Double(min(max(percent, 5), 95)) / 100
    }
  }

  private var idleMinutes: Binding<Int> {
    Binding {
      (settings.queue.conditions.idleSeconds ?? 600) / 60
    } set: { minutes in
      settings.queue.conditions.idleSeconds = min(max(minutes, 1), 1_440) * 60
    }
  }

  // MARK: Wi-Fi

  /// What macOS says now: whether Swirl may know the Wi-Fi's name, and the name.
  private func look() {
    location = CLLocationManager().authorizationStatus
    currentNetwork = CWWiFiClient.shared().interface()?.ssid().map(DeviceState.networkName).flatMap { $0.isEmpty ? nil : $0 }
  }

  /// Only once a name is chosen does it matter what the Wi-Fi is called, so only then is macOS asked.
  private func askForNameIfNeeded() {
    if location == .notDetermined { device.requestNetworkNameAccess() }
  }

  private static func openLocationSettings() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices") { NSWorkspace.shared.open(url) }
  }
}

/// A list of Wi-Fi names, with a field for another and the current network offered.
private struct NetworkNames: View {
  let title: LocalizedStringKey
  @Binding var names: [String]
  let current: String?
  let footer: LocalizedStringKey?
  let added: () -> Void
  @State private var typed = ""

  var body: some View {
    CardSection {
      ForEach(names, id: \.self) { name in
        HStack {
          Label { Text(verbatim: name) } icon: { Image(systemName: "wifi") }
          Spacer()
          Button("Remove “\(name)”", systemImage: "minus.circle") { names.removeAll { $0 == name } }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help("Remove")
        }
      }
      HStack {
        TextField("Network name", text: $typed)
          .autocorrectionDisabled()
          .onSubmit { add(typed) }
        Button("Add") { add(typed) }
          .disabled(DeviceState.networkName(typed).isEmpty || names.count >= RunConditions.maximumNetworks)
      }
      if let current, !names.contains(where: { Self.same($0, current) }) {
        Button("Add “\(current)”") { add(current) }
          .disabled(names.count >= RunConditions.maximumNetworks)
      }
    } header: {
      Text(title)
    } footer: {
      if let footer { Text(footer).foregroundStyle(.secondary) }
    }
  }

  /// Adds a name as the engine compares it: cut like the standard does, and once, whatever its capital letters.
  private func add(_ text: String) {
    let name = DeviceState.networkName(text)
    guard !name.isEmpty, !names.contains(where: { Self.same($0, name) }), names.count < RunConditions.maximumNetworks else { return }
    names.append(name)
    typed = ""
    added()
  }

  private static func same(_ a: String, _ b: String) -> Bool { a.compare(b, options: .caseInsensitive) == .orderedSame }
}

/// A speed in KB/s that's kept in bytes a second.
private struct KilobytesRow: View {
  let title: LocalizedStringKey
  @Binding var bytes: Int

  var body: some View {
    LabeledContent(title) {
      HStack(spacing: 4) {
        TextField(title, value: Binding(get: { max(bytes / 1024, 1) }, set: { bytes = min(max($0, 1), 1_000_000) * 1024 }), format: .number)
          .labelsHidden()
          .multilineTextAlignment(.trailing)
          .frame(width: 90)
        Text("KB/s").foregroundStyle(.secondary)
      }
    }
  }
}

enum ConditionWords {
  /// Limits of mobile data are typed in gigabytes, as data plans count them.
  static let gigabyte = 1_000_000_000.0

  /// A typed limit in bytes: at least 10 MB and at most 100 TB, and 10 GB for something that isn't a number, since `Int64(_:)`
  /// traps on those.
  static func bytes(gigabytes: Double) -> Int64 {
    guard gigabytes.isFinite else { return Int64(10 * gigabyte) }
    return Int64(min(max(gigabytes, 0.01), 100_000) * gigabyte)
  }
}

/// What happens once nothing is left to do but seeding, for this time only: also in the Swirl menu (WhenDone.swift).
struct WhenDoneSection: View {
  @Environment(WhenDone.self) private var whenDone
  @Environment(TorrentStore.self) private var store

  var body: some View {
    @Bindable var whenDone = whenDone
    CardSection {
      if let remote = store.remote {
        ServerOnlyNote(text: String(localized: "This happens on this Mac, not on “\(remote.name)”."))
      }
      Picker("Once everything is done", selection: $whenDone.action) {
        ForEach(WhenDone.Action.allCases) { Text($0.title).tag($0) }
      }
      if let left = whenDone.secondsLeft {
        HStack {
          Text("Seconds left: \(left)").monospacedDigit()
          Spacer()
          Button("Cancel") { whenDone.cancel() }
        }
      }
    } header: {
      Text("When Everything Is Done")
    } footer: {
      Text("For this time only, so that the Mac never shuts down by surprise on another day. Done means nothing downloads, waits to download, is checked or goes to the cloud; seeding doesn’t count. A countdown of a minute comes first, which you can cancel. It’s in the Swirl menu too.")
        .foregroundStyle(.secondary)
    }
  }
}

extension WaitReason {
  /// A picture for what holds transfers back.
  var symbol: String {
    switch self {
    case .queue: "clock"
    case .timePlan: "calendar.badge.clock"
    case .heat: "thermometer.high"
    case .lowBattery: "battery.25percent"
    case .notCharging: "powerplug"
    case .roaming: "globe"
    case .mobileData, .dataLimit: "antenna.radiowaves.left.and.right"
    case .otherNetwork, .avoidedNetwork, .networkNameUnknown: "wifi.exclamationmark"
    case .inUse: "keyboard"
    }
  }
}
