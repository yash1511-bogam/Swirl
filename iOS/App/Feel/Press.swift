import SwiftUI

/// Sinks a little under the finger and comes back with a spring.
struct PressStyle: ButtonStyle {
  var scale: CGFloat = 0.97

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .contentShape(.rect)
      .scaleEffect(configuration.isPressed && !Motion.isReduced ? scale : 1)
      .opacity(configuration.isPressed ? 0.82 : 1)
      .animation(Motion.press, value: configuration.isPressed)
      .onChange(of: configuration.isPressed) { _, isPressed in if isPressed { Haptics.prepare() } }
  }
}

extension ButtonStyle where Self == PressStyle {
  static var press: PressStyle { PressStyle() }
  /// For symbols and other small things, which have to give more to be noticed.
  static var pressSmall: PressStyle { PressStyle(scale: 0.86) }
}

extension Binding where Value: Equatable & Sendable {
  /// The same value, which can be felt when a person changes it. Changes from code aren't.
  @MainActor var felt: Binding<Value> {
    Binding {
      wrappedValue
    } set: { new in
      if new != wrappedValue { Haptics.play(.tick) }
      wrappedValue = new
    }
  }
}

/// A round glass button that floats over content.
struct FloatingButton: View {
  let title: LocalizedStringKey
  let symbol: String
  var size: CGFloat = 44
  let action: () -> Void

  var body: some View {
    // The label has the whole size, since only what's in it can be tapped.
    Button(action: action) { Label(title, systemImage: symbol).frame(width: size, height: size).contentShape(.circle) }
      .labelStyle(.iconOnly)
      .font(.system(size: size * 0.4, weight: .semibold))
      .buttonStyle(.plain)
      .glassEffect(.regular.interactive(), in: .circle)
      // Its symbol doesn't grow with the text. With very large text, holding a finger on it shows it large.
      .accessibilityShowsLargeContentViewer { Label(title, systemImage: symbol) }
  }
}
