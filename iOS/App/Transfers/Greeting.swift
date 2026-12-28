import SwiftUI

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
          .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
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
    .padding(.horizontal, 4)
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
    .padding(16)
    .card(radius: 20)
  }
}
