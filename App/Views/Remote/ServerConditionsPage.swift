import SwiftUI
import TorrentEngine

/// The shown server's conditions: when its transfers may run, by what the server measures of itself. They're its
/// settings (`queue`), which the copy sends with `settings.set`; this device measures nothing for it, so its own Wi-Fi, battery
/// and use don't appear here. What holds the server's transfers back now is the server's word, from its statistics.
struct ServerConditionsSections: View {
  let mirror: ServerMirror
  @Environment(TorrentStore.self) private var store
  @State private var limitGB = 10.0

  private enum MobileKind: Hashable { case allowed, never, limited }

  private var settings: AppSettings { mirror.settings }

  var body: some View {
    let conditions = settings.queue.conditions
    let canChange = mirror.pages.canChangeSettings
    // The store holds the shown server's numbers while one is shown.
    let statistics = store.statistics
    PageSection {
      ServerOnlyNote(text: String(localized: "Conditions of “\(mirror.pages.name)”. They hold back its transfers by what that server measures of itself."))
      if let reason = statistics.waiting {
        Label {
          Text(reason.message)
        } icon: {
          Image(systemName: Self.symbol(reason)).foregroundStyle(.orange)
        }
        if settings.canAllowAnyway(reason) {
          Button("Continue Anyway") { settings.allowAnyway(reason) }
            .disabled(!canChange)
        }
      } else {
        Label("Nothing holds transfers back now.", systemImage: "checkmark.circle")
          .foregroundStyle(.secondary)
      }
      if !canChange { Text(ServerPageWords.needsManage).foregroundStyle(.secondary) }
    } header: {
      Text("Conditions")
    } footer: {
      Text("Conditions hold back every transfer there, also those that were force-started. What the server can’t tell, such as a battery it doesn’t have, holds nothing back.")
        .foregroundStyle(.secondary)
    }

    NetworkNameList(
      title: "Only on These Networks", names: Binding { settings.queue.conditions.onlyNetworks } set: { settings.queue.conditions.onlyNetworks = $0 },
      footer: "With none, its transfers run on any Wi-Fi.", isEnabled: canChange)
    NetworkNameList(
      title: "Never on These Networks", names: Binding { settings.queue.conditions.avoidedNetworks } set: { settings.queue.conditions.avoidedNetworks = $0 },
      footer: nil, isEnabled: canChange)

    PageSection {
      Picker("Mobile data", selection: mobileKind) {
        Text("Use It Freely").tag(MobileKind.allowed)
        Text("Never Use It").tag(MobileKind.never)
        Text("Up to a Limit Each Month").tag(MobileKind.limited)
      }
      .disabled(!canChange)
      .onAppear {
        if let limit = conditions.mobileData.limit { limitGB = Double(limit) / Self.gigabyte }
      }
      if case .limited(_, let day) = conditions.mobileData {
        Stepper(value: Binding { limitGB } set: { limitGB = $0; applyLimit() }, in: 1...1_000, step: 1) {
          Text("Limit: \(Int(limitGB.rounded())) GB")
        }
        .disabled(!canChange)
        Stepper("The month starts on day \(day)", value: resetDay, in: 1...31)
          .disabled(!canChange)
      }
      if let use = statistics.mobileData {
        LabeledContent("Used this month") {
          Text(use.limit.map { String(localized: "\(Self.bytes(use.used)) of \(Self.bytes($0))") } ?? Self.bytes(use.used))
            .monospacedDigit()
        }
        LabeledContent("Counted since \(use.since.formatted(date: .abbreviated, time: .omitted))") {
          Button("Reset Count") { mirror.pages.resetMobileData() }
            .disabled(!mirror.pages.may("mobileData.reset"))
        }
      }
    } header: {
      Text("Mobile Data")
    } footer: {
      Text("That’s a network the server’s system treats as expensive, such as a phone’s hotspot. The server counts what it uses there, and a new month begins on the day chosen.")
        .foregroundStyle(.secondary)
    }

    PageSection {
      Toggle("Also while roaming", isOn: Binding { conditions.allowsRoaming } set: { settings.queue.conditions.allowsRoaming = $0 })
      Toggle("Only while it’s plugged in", isOn: Binding { conditions.onlyWhileCharging } set: { settings.queue.conditions.onlyWhileCharging = $0 })
      Toggle("Wait when the battery is low", isOn: Binding { conditions.minimumBattery != nil } set: { settings.queue.conditions.minimumBattery = $0 ? AppSettings.lowBattery : nil })
      if let level = conditions.minimumBattery {
        Stepper("Below \(Int((level * 100).rounded())) percent", value: batteryPercent, in: 5...95, step: 5)
      }
      Picker("Wait for it to cool down", selection: Binding { conditions.heat } set: { settings.queue.conditions.heat = $0 }) {
        Text("When It Gets Hot").tag(HeatRule.serious)
        Text("Only When It’s Very Hot").tag(HeatRule.critical)
        Text("Never").tag(HeatRule.never)
      }
      Toggle("Only while nobody uses it", isOn: Binding { conditions.idleSeconds != nil } set: { settings.queue.conditions.idleSeconds = $0 ? 10 * 60 : nil })
      if let seconds = conditions.idleSeconds {
        Stepper("Minutes without use: \(seconds / 60)", value: idleMinutes, in: 1...1_440)
      }
    } header: {
      Text("Power and Heat")
    } footer: {
      Text("Its transfers go on by themselves once the server is plugged in again, has cooled down, or nobody uses it.").foregroundStyle(.secondary)
    }
    .disabled(!canChange)
  }

  // MARK: Values

  private static let gigabyte = 1_000_000_000.0

  private static func bytes(_ count: Int64) -> String { ByteCountFormatter.string(fromByteCount: count, countStyle: .file) }

  /// A picture for what holds transfers back, as this device's own pages show it.
  private static func symbol(_ reason: WaitReason) -> String {
    switch reason {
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
        settings.queue.conditions.mobileData = .limited(bytes: Int64(limitGB * Self.gigabyte), resetDay: rule.resetDay)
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
    let bytes = Int64(min(max(limitGB, 1), 1_000) * Self.gigabyte)
    if bytes != old { settings.queue.conditions.mobileData = .limited(bytes: bytes, resetDay: day) }
  }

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
}

/// Wi-Fi names for the server's conditions, typed: this device can't see which Wi-Fi the server is on.
private struct NetworkNameList: View {
  let title: LocalizedStringKey
  @Binding var names: [String]
  let footer: LocalizedStringKey?
  let isEnabled: Bool
  @State private var typed = ""

  var body: some View {
    PageSection {
      ForEach(names, id: \.self) { name in
        HStack {
          Label { Text(verbatim: name) } icon: { Image(systemName: "wifi") }
          Spacer()
          Button("Remove", systemImage: "minus.circle") { names.removeAll { $0 == name } }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .accessibilityLabel(Text("Remove \(name)"))
            .disabled(!isEnabled)
        }
      }
      HStack {
        TextField("Wi-Fi name", text: $typed)
          .autocorrectionDisabled()
          .onSubmit(add)
        Button("Add", action: add)
          .disabled(!isEnabled || DeviceState.networkName(typed).isEmpty || names.count >= RunConditions.maximumNetworks)
      }
    } header: {
      Text(title)
    } footer: {
      if let footer { Text(footer).foregroundStyle(.secondary) }
    }
  }

  private func add() {
    let name = DeviceState.networkName(typed)
    guard isEnabled, !name.isEmpty, !names.contains(name), names.count < RunConditions.maximumNetworks else { return }
    names.append(name)
    typed = ""
  }
}
