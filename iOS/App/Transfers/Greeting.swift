import SwiftUI

/// Says hello, and what happened in the meantime.
struct Greeting: View {
  @Environment(AppModel.self) private var app
  @Environment(TorrentStore.self) private var store

  var body: some View {
    let finished = app.finishedWhileAway
    HStack(alignment: .center, spacing: 14) {
      FillingAppIcon(progress: finished.isEmpty ? app.active.progress : 1, size: 46)
      VStack(alignment: .leading, spacing: 2) {
        Text(hello).font(.headline)
        Text(news(finished))
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .lineLimit(3)
          .fixedSize(horizontal: false, vertical: true)
      }
      Spacer(minLength: 0)
      if !finished.isEmpty {
        Button("Dismiss", systemImage: "xmark") {
          Haptics.play(.soft)
          Motion.run { app.forgetWhatFinished() }
        }
        .labelStyle(.iconOnly)
        .font(.footnote.weight(.bold))
        .foregroundStyle(.secondary)
        .frame(width: Metrics.touch, height: Metrics.touch)
        .buttonStyle(.pressSmall)
      }
    }
    .padding(.horizontal, 6)
    .padding(.vertical, 4)
    .accessibilityElement(children: .contain)
  }

  private var hello: LocalizedStringKey {
    switch Calendar.current.component(.hour, from: .now) {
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

/// Why transfers are waiting, when it's because of the phone.
struct ConditionsNotice: View {
  let reason: Conditions.Reason
  @Environment(PhoneSettings.self) private var phone

  var body: some View {
    HStack(spacing: 12) {
      Image(systemName: reason == .mobileData ? "antenna.radiowaves.left.and.right.slash" : "battery.25percent")
        .font(.title3)
        .foregroundStyle(.orange)
        .frame(width: 34)
      Text(reason == .mobileData ? "Waiting for Wi-Fi. Transfers don’t use mobile data." : "Waiting for more battery. Transfers continue when you charge.")
        .font(.subheadline)
      Spacer(minLength: 0)
      Button("Continue") {
        Haptics.play(.tick)
        if reason == .mobileData { phone.usesMobileData = true } else { phone.pausesOnLowBattery = false }
      }
      .font(.subheadline.weight(.semibold))
      .buttonStyle(.bordered)
      .buttonBorderShape(.capsule)
    }
    .padding(14)
    .card(radius: 20)
  }
}
