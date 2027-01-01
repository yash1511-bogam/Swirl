import SwiftUI
import TorrentEngine

/// Says hello, and what happened in the meantime.
struct Greeting: View {
  @Environment(AppModel.self) private var app
  @Environment(\.dynamicTypeSize) private var typeSize

  var body: some View {
    let finished = app.finishedWhileAway
    HStack(alignment: .center, spacing: 12) {
      FillingAppIcon(progress: finished.isEmpty ? app.active.progress : 1, size: 40)
      VStack(alignment: .leading, spacing: 2) {
        Text(hello).font(.headline)
        Text(news(finished))
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .lineLimit(typeSize.isAccessibilitySize ? 3 : 2)
          .minimumScaleFactor(0.8)
          .truncationMode(.middle)
      }
      Spacer(minLength: 0)
      if !finished.isEmpty {
        Button {
          Motion.run { app.forgetWhatFinished() }
        } label: {
          Label("Dismiss", systemImage: "xmark").frame(width: 28, height: Metrics.touch).contentShape(.rect.inset(by: -8))
        }
        .labelStyle(.iconOnly)
        .font(.footnote.weight(.bold))
        .foregroundStyle(.secondary)
        .buttonStyle(.pressSmall)
      }
    }
    .besideCards()
    .accessibilityElement(children: .contain)
  }

  private var hour: Int {
    #if DEBUG
    // The clock in pictures for the App Store always says 9:41.
    if SampleDrive.isForStores { return 9 }
    #endif
    return Calendar.current.component(.hour, from: .now)
  }

  private var hello: LocalizedStringKey {
    switch hour {
    case 5..<12: "Good morning"
    case 12..<17: "Good afternoon"
    case 17..<22: "Good evening"
    default: "Up late?"
    }
  }

  private func news(_ finished: [String]) -> String {
    if finished.count == 1 { return String(localized: "“\(finished[0])” finished while you were away.") }
    if finished.count > 1 { return String(localized: "\(finished.count) downloads finished while you were away.") }
    if app.active.isDownloading {
      if let eta = app.active.eta { return String(localized: "Everything arrives in about \(Format.eta(eta)).") }
      return String(localized: "Your downloads are on their way.")
    }
    if !app.active.isEmpty { return String(localized: "You’re sharing what you have. Thank you.") }
    return String(localized: "All quiet. Nothing is moving right now.")
  }
}

/// Why transfers are waiting, when it's because of the phone or a time plan, and a way to go on anyway where that's safe.
struct ConditionsNotice: View {
  let reason: Conditions.Reason
  /// Whether it's about this device's own transfers, whose conditions can let them go on. Not a server's that's shown.
  var isHere = true
  @Environment(AppSettings.self) private var settings

  var body: some View {
    HStack(spacing: 12) {
      Image(systemName: Self.symbol(reason))
        .font(.title3)
        .foregroundStyle(.orange)
        .frame(width: 34)
        .accessibilityHidden(true)
      Text(reason.message)
        .font(.subheadline)
      Spacer(minLength: 0)
      if isHere, settings.canAllowAnyway(reason) {
        Button("Continue") {
          Haptics.play(.tick)
          settings.allowAnyway(reason)
        }
        .font(.subheadline.weight(.semibold))
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
      }
    }
    .padding(16)
    .card(radius: 20)
  }

  static func symbol(_ reason: Conditions.Reason) -> String {
    switch reason {
    case .mobileData, .dataLimit, .roaming: "antenna.radiowaves.left.and.right.slash"
    case .lowBattery, .notCharging: "battery.25percent"
    case .heat: "thermometer.high"
    case .otherNetwork, .avoidedNetwork, .networkNameUnknown: "wifi.exclamationmark"
    case .inUse: "hand.raised"
    case .timePlan, .queue: "clock"
    }
  }
}
