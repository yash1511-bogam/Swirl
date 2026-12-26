import SwiftUI

/// What can be felt, how strongly, and a way to try each of them.
struct HapticSettings: View {
  @Environment(PhoneSettings.self) private var phone

  var body: some View {
    @Bindable var phone = phone
    SettingsForm {
      Section {
        Toggle("Haptics", isOn: $phone.haptics.animation(Motion.considerate(Motion.regular)))
      } footer: {
        Text("Small taps you can feel when something clicks into place, lands or finishes. If System Haptics is off in the Settings app, Swirl is quiet too.")
      }
      if phone.haptics {
        Section("Strength") { StrengthPicker(strength: $phone.hapticStrength).listRowInsets(.init(top: 12, leading: 12, bottom: 12, trailing: 12)) }
        Section {
          kind(.controls, "slider.horizontal.3", "Controls", "Tabs, filters, sliders and steps", [.tick, .tick, .tick])
          kind(.gestures, "hand.draw", "Gestures", "Swiping, lifting, moving and dropping", [.lift, .shift, .land])
          kind(.results, "checkmark.seal", "Results", "Added, finished, copied, or gone wrong", [.success])
        } header: {
          Text("What You Feel")
        } footer: {
          Text("Touch a row to feel it.")
        }
        Section("Try Them") {
          HapticTrack(isOn: true).padding(.vertical, 4)
          sample("smallcircle.filled.circle", "A notch", .tick)
          sample("arrow.right.to.line", "A swipe that’s armed", .arm)
          sample("arrow.uturn.backward", "A swipe that’s let go", .disarm)
          sample("arrow.up", "Lifting", .lift)
          sample("arrow.down.to.line", "Landing", .land)
          sample("checkmark", "Success", .success)
          sample("exclamationmark.triangle", "A word of caution", .warning)
          sample("xmark", "Something went wrong", .failure)
        }
      }
    }
  }

  private func kind(_ kind: HapticKind, _ symbol: String, _ title: LocalizedStringKey, _ detail: LocalizedStringKey, _ moments: [HapticMoment]) -> some View {
    HStack(spacing: 12) {
      Button { Haptics.shared.sample(moments) } label: {
        HStack(spacing: 12) {
          Image(systemName: symbol).font(.title3).foregroundStyle(.tint).frame(width: 32)
          VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(detail).font(.footnote).foregroundStyle(.secondary)
          }
          Spacer(minLength: 0)
        }
        .contentShape(.rect)
      }
      .buttonStyle(.press)
      .accessibilityHint("Plays an example")
      Toggle(title, isOn: Binding(get: { phone.hapticKinds.contains(kind) }, set: { if $0 { phone.hapticKinds.insert(kind) } else { phone.hapticKinds.remove(kind) } }))
        .labelsHidden()
    }
  }

  private func sample(_ symbol: String, _ title: LocalizedStringKey, _ moment: HapticMoment) -> some View {
    Button { Haptics.shared.sample([moment]) } label: {
      HStack(spacing: 12) {
        Image(systemName: symbol).foregroundStyle(.tint).frame(width: 32)
        Text(title).foregroundStyle(Color.primary)
        Spacer(minLength: 0)
        Image(systemName: "wave.3.right").font(.footnote).foregroundStyle(.tertiary)
      }
      .contentShape(.rect)
    }
    .buttonStyle(.press)
  }
}

/// Three strengths, drawn as strong as they feel. Each is felt when it's chosen.
private struct StrengthPicker: View {
  @Binding var strength: HapticStrength

  var body: some View {
    HStack(spacing: 8) {
      ForEach(HapticStrength.allCases) { option in
        let isOn = option == strength
        Button {
          withAnimation(Motion.considerate(Motion.light)) { strength = option }
          Haptics.shared.sample([.land], strength: option)
        } label: {
          VStack(spacing: 8) {
            Bars(option: option).foregroundStyle(isOn ? AnyShapeStyle(.white) : AnyShapeStyle(.tint))
            Text(title(option)).font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7)
          }
          .foregroundStyle(isOn ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
          .padding(.horizontal, 4)
          .frame(maxWidth: .infinity, minHeight: 80)
          .background(isOn ? AnyShapeStyle(Color.accentColor.gradient) : AnyShapeStyle(Color.well), in: .rect(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(PressStyle(scale: 0.95))
        .accessibilityAddTraits(isOn ? .isSelected : [])
      }
    }
  }

  private func title(_ option: HapticStrength) -> String {
    switch option {
    case .subtle: String(localized: "Subtle")
    case .standard: String(localized: "Standard")
    case .strong: String(localized: "Strong")
    }
  }

  private struct Bars: View {
    let option: HapticStrength

    var body: some View {
      let height: CGFloat = option == .subtle ? 10 : option == .standard ? 18 : 28
      HStack(spacing: 4) {
        ForEach([0.5, 1, 0.7, 0.4], id: \.self) { part in Capsule().frame(width: 4, height: max(height * part, 4)) }
      }
      .frame(height: 28)
    }
  }
}
