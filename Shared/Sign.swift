import SwiftUI

/// The colours of the signs in the settings and the setup, the same on every device. A sign is only its colour, with nothing behind it.
enum Hue: Sendable {
  case graphite, coral, orange, amber, rose, green, teal, sky, blue

  func color(in scheme: ColorScheme) -> Color {
    let (light, dark): (Int, Int) =
      switch self {
      case .graphite: (0x5F6672, 0xAEB4BF)
      case .coral: (0xE5484D, 0xFF6B6B)
      case .orange: (0xD9730D, 0xFF9F45)
      case .amber: (0xB7791F, 0xF5C04E)
      case .rose: (0xD6336C, 0xFF7AA2)
      case .green: (0x2B8A3E, 0x5FD07A)
      case .teal: (0x0B8577, 0x3FD0BC)
      case .sky: (0x0C7FB0, 0x5CC8F5)
      case .blue: (0x0A6CE0, 0x4DA3FF)
      }
    let hex = scheme == .dark ? dark : light
    return Color(red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
  }
}

/// What a row or a card is about.
struct Sign: View {
  let symbol: String
  let hue: Hue
  var size: CGFloat = 20
  @Environment(\.colorScheme) private var scheme
  /// On the coloured background of a chosen row.
  @Environment(\.backgroundProminence) private var prominence

  var body: some View {
    Image(systemName: symbol)
      .font(.system(size: size, weight: .medium))
      .symbolRenderingMode(.hierarchical)
      .foregroundStyle(prominence == .increased ? AnyShapeStyle(.white) : AnyShapeStyle(hue.color(in: scheme)))
      .accessibilityHidden(true)
  }
}
