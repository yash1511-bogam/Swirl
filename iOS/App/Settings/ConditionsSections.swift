import SwiftUI
import TorrentEngine

/// When transfers may run on this iPhone or iPad: mobile data with a monthly limit and what was used, power, heat and
/// the Wi-Fi networks. The engine decides with what `Conditions` measures. iOS doesn't tell apps whether they're roaming, so
/// that one says so instead of offering a switch.
struct ConditionsSections: View {
  @Environment(AppSettings.self) private var settings
  @Environment(Conditions.self) private var conditions
  @Environment(TorrentStore.self) private var store

  private enum DataChoice: Hashable { case allowed, limited, never }

  private static let limits: [Int64] = [500, 1_000, 2_000, 3_000, 5_000, 10_000, 15_000, 20_000, 30_000, 50_000, 100_000].map { Int64($0) * 1_000_000 }
  private static let levels = [10, 15, 20, 25, 30, 40, 50]

  var body: some View {
    let rules = settings.queue.conditions
    // What holds back this device's own transfers, also while a server's are shown.
    let reason = store.remote == nil ? conditions.reason : store.deviceStatistics.waiting
    if let reason, reason.isCondition {
      Section {
        ConditionsNotice(reason: reason).listRowInsets(.init()).listRowBackground(Color.clear)
      }
    }
    Section {
      Picker("Transfers on mobile data", selection: dataChoice.felt) {
        Text("Allowed").tag(DataChoice.allowed)
        Text("Up to a Limit Each Month").tag(DataChoice.limited)
        Text("Never").tag(DataChoice.never)
      }
      if let limit = rules.mobileData.limit {
        Picker("Monthly limit", selection: Binding(get: { limit }, set: { setLimit(bytes: $0) }).felt) {
          ForEach(QueueRulesSections.including(limit, in: Self.limits), id: \.self) { Text(Format.bytes($0)).tag($0) }
        }
        Stepper(value: Binding(get: { rules.mobileData.resetDay }, set: { setLimit(day: $0) }).felt, in: 1...31) {
          Text("The month starts on day \(rules.mobileData.resetDay)")
        }
      }
      MobileDataUsage()
      Label {
        VStack(alignment: .leading, spacing: 2) {
          Text("Roaming")
          Text("iOS doesn’t tell apps when they’re roaming. To keep transfers from using data abroad, choose Never above, or turn off Data Roaming in the Settings app.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
      } icon: {
        Image(systemName: "globe").foregroundStyle(.secondary)
      }
      .accessibilityElement(children: .combine)
    } header: {
      Text("Mobile Data")
    } footer: {
      Text(dataFooter(rules.mobileData))
    }
    Section {
      Toggle("Only while charging", isOn: rule(\.onlyWhileCharging))
      Toggle(
        "Pause when the battery is low",
        isOn: Binding(get: { rules.minimumBattery != nil }, set: { settings.queue.conditions.minimumBattery = $0 ? AppSettings.lowBattery : nil })
          .animation(Motion.considerate(Motion.regular)))
      if let level = rules.minimumBattery {
        let percent = Int((level * 100).rounded())
        Picker("Below", selection: Binding(get: { percent }, set: { settings.queue.conditions.minimumBattery = Double($0) / 100 }).felt) {
          ForEach(QueueRulesSections.including(percent, in: Self.levels), id: \.self) { Text(Double($0) / 100, format: .percent).tag($0) }
        }
      }
    } header: {
      Text("Power and Heat")
    } footer: {
      Text(
        rules.minimumBattery == nil
          ? "Transfers that wait go on by themselves once nothing holds them back."
          : "Below this level, transfers wait until this device charges, and then go on by themselves.")
    }
    Section {
      Picker("Pause when this device is hot", selection: rule(\.heat).felt) {
        Text("As soon as it’s hot").tag(HeatRule.serious)
        Text("Only when it’s very hot").tag(HeatRule.critical)
        Text("Never").tag(HeatRule.never)
      }
    } footer: {
      switch rules.heat {
      case .serious: Text("iOS slows a device down when it gets hot. Transfers wait until it’s cooler.")
      case .critical: Text("Transfers only wait when iOS has to cool this device down at once.")
      case .never: Text("Transfers go on even when iOS has to cool this device down.")
      }
    }
    Section {
      NavigationLink {
        WiFiNetworksPage()
      } label: {
        LabeledContent("Wi-Fi Networks", value: networks(rules))
      }
    } footer: {
      Text("Keep transfers to the Wi-Fi networks you name, or away from some.")
    }
  }

  private var dataChoice: Binding<DataChoice> {
    Binding {
      switch settings.queue.conditions.mobileData {
      case .allowed: .allowed
      case .limited: .limited
      case .never: .never
      }
    } set: { choice in
      let rule = settings.queue.conditions.mobileData
      switch choice {
      case .allowed: settings.queue.conditions.mobileData = .allowed
      case .never: settings.queue.conditions.mobileData = .never
      case .limited:
        guard rule.limit == nil else { return }
        // A month starts where counting started already.
        settings.queue.conditions.mobileData = .limited(bytes: 5_000_000_000, resetDay: rule.resetDay)
      }
    }
  }

  private func setLimit(bytes: Int64? = nil, day: Int? = nil) {
    let rule = settings.queue.conditions.mobileData
    guard let limit = rule.limit else { return }
    settings.queue.conditions.mobileData = .limited(bytes: bytes ?? limit, resetDay: day ?? rule.resetDay)
  }

  private func rule<Value>(_ path: WritableKeyPath<RunConditions, Value>) -> Binding<Value> {
    Binding { settings.queue.conditions[keyPath: path] } set: { settings.queue.conditions[keyPath: path] = $0 }
  }

  private func dataFooter(_ rule: MobileDataRule) -> String {
    switch rule {
    case .allowed: String(localized: "Swirl counts what its transfers, videos and uploads use over mobile data. Your carrier may count a little differently.")
    case .limited:
      String(localized: "Transfers wait once this much is used, until the next month of your plan begins. Swirl counts transfers, videos and uploads; your carrier may count a little differently.")
    case .never: String(localized: "Transfers wait for Wi-Fi or a wired network.")
    }
  }

  private func networks(_ rules: RunConditions) -> String {
    var parts: [String] = []
    if !rules.onlyNetworks.isEmpty { parts.append(String(localized: "Only: \(rules.onlyNetworks.count)")) }
    if !rules.avoidedNetworks.isEmpty { parts.append(String(localized: "Avoided: \(rules.avoidedNetworks.count)")) }
    return parts.isEmpty ? String(localized: "Any") : parts.joined(separator: " · ")
  }
}

/// The mobile data Swirl used in this month of the data plan, from the engine, and a way to start counting again.
private struct MobileDataUsage: View {
  @Environment(TorrentStore.self) private var store
  @State private var isResetting = false

  var body: some View {
    // This device's own count, also while a server's numbers are shown.
    if let use = store.deviceStatistics.mobileData {
      VStack(alignment: .leading, spacing: 8) {
        LabeledContent("Used this month", value: use.limit.map { String(localized: "\(Format.bytes(use.used)) of \(Format.bytes($0))") } ?? Format.bytes(use.used))
        if let limit = use.limit, limit > 0 {
          ProgressBar(value: min(Double(use.used) / Double(limit), 1), tint: use.used >= limit ? .red : .download, height: 6)
            .accessibilityHidden(true)
        }
        Text("Since \(use.since.formatted(date: .abbreviated, time: .omitted)). The next month begins on \(use.resets.formatted(date: .abbreviated, time: .omitted)).")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
      .accessibilityElement(children: .combine)
      Button("Start counting again…") {
        Haptics.play(.warning)
        isResetting = true
      }
      .disabled(use.used == 0)
      .confirmationDialog("Start counting this month’s mobile data again?", isPresented: $isResetting, titleVisibility: .visible) {
        Button("Start Again", role: .destructive) {
          store.resetMobileDataCount()
          Haptics.play(.success)
        }
      } message: {
        Text("Do this when your carrier’s count starts again, so that the limit matches it.")
      }
    }
  }
}
