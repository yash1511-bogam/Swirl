import SwiftUI
import TorrentEngine

/// Progress around a button: the ring fills as data arrives, and tapping the middle pauses or resumes.
struct ProgressDial: View {
  let value: Double
  let tint: Color
  let symbol: String
  var size: CGFloat = 48
  /// Nothing is known about the size yet, so a short arc travels round instead.
  var isIndeterminate = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var turns = false

  var body: some View {
    let line = size * 0.085
    ZStack {
      Circle().fill(tint.opacity(0.12))
      Circle().strokeBorder(tint.opacity(0.2), lineWidth: line)
      Circle()
        .inset(by: line / 2)
        .trim(from: 0, to: isIndeterminate ? 0.22 : min(max(value, 0), 1))
        .stroke(tint, style: StrokeStyle(lineWidth: line, lineCap: .round))
        .rotationEffect(.degrees(isIndeterminate && turns ? 270 : -90))
        .animation(reduceMotion ? nil : .smooth(duration: 0.7), value: value)
      Image(systemName: symbol)
        .font(.system(size: size * 0.36, weight: .bold))
        .foregroundStyle(tint)
        .contentTransition(.symbolEffect(.replace.downUp))
    }
    .frame(width: size, height: size)
    .onAppear {
      guard isIndeterminate, !reduceMotion else { return }
      withAnimation(.linear(duration: 1.1).repeatForever(autoreverses: false)) { turns = true }
    }
  }
}

/// Side by side, or one below the other once the text is so large that nothing fits beside it.
struct SideBySide<Content: View>: View {
  var spacing: CGFloat = 12
  @ViewBuilder let content: Content
  @Environment(\.dynamicTypeSize) private var typeSize

  var body: some View {
    let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: spacing)) : AnyLayout(HStackLayout(spacing: spacing))
    layout { content }
  }
}

/// Numbers in three columns, or in two for very large text.
struct StatGrid<Content: View>: View {
  var spacing: CGFloat = 12
  @ViewBuilder let content: Content
  @Environment(\.dynamicTypeSize) private var typeSize

  var body: some View {
    let column = GridItem(.flexible(), spacing: 12, alignment: .topLeading)
    LazyVGrid(columns: Array(repeating: column, count: typeSize.isAccessibilitySize ? 2 : 3), alignment: .leading, spacing: spacing) { content }
  }
}

/// A number that matters, with what it is below it.
struct Stat: View {
  let title: LocalizedStringKey
  let value: String
  var symbol: String?
  var tint: Color = .secondary
  @Environment(\.dynamicTypeSize) private var typeSize

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      HStack(spacing: 4) {
        if let symbol { Image(systemName: symbol).font(.caption.weight(.bold)).foregroundStyle(tint) }
        Text(value)
          .font(.callout.weight(.semibold))
          .monospacedDigit()
          .lineLimit(1)
          .minimumScaleFactor(typeSize.isAccessibilitySize ? 0.4 : 0.7)
          .contentTransition(.numericText())
      }
      Text(title)
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .minimumScaleFactor(typeSize.isAccessibilitySize ? 0.4 : 0.8)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .combine)
  }
}

/// A speed with its arrow, as short as it can be.
struct SpeedLabel: View {
  enum Direction { case down, up }
  let direction: Direction
  let rate: Double
  @Environment(\.dynamicTypeSize) private var typeSize

  var body: some View {
    HStack(spacing: 4) {
      Image(systemName: direction == .down ? "arrow.down" : "arrow.up")
        .font(.caption2.weight(.heavy))
        .foregroundStyle(direction == .down ? Color.download : .upload)
      Text(Format.rate(rate, idle: Format.zeroRate))
        .monospacedDigit()
        .contentTransition(.numericText())
    }
    .lineLimit(1)
    // Very large text gets smaller rather than wider than the screen.
    .minimumScaleFactor(typeSize.isAccessibilitySize ? 0.4 : 1)
    .fixedSize(horizontal: !typeSize.isAccessibilitySize, vertical: true)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(direction == .down ? "Download" : "Upload")
    .accessibilityValue(Format.rate(rate, idle: Format.zeroRate))
  }
}

/// A small coloured tag.
struct Tag: View {
  let title: String
  var symbol: String?
  var tint: Color = .secondary

  var body: some View {
    HStack(spacing: 4) {
      if let symbol { Image(systemName: symbol).imageScale(.small) }
      Text(title)
    }
    .font(.caption2.weight(.semibold))
    .foregroundStyle(tint)
    .lineLimit(1)
    .padding(.horizontal, 8)
    .padding(.vertical, 4)
    .background(tint.opacity(0.13), in: .capsule)
  }
}

private struct BesideCards: ViewModifier {
  @Environment(\.hasRow) private var hasRow

  func body(content: Content) -> some View { content.padding(.horizontal, hasRow ? 0 : 4) }
}

/// The title above a group of cards.
struct GroupTitle: View {
  let title: LocalizedStringKey
  init(_ title: LocalizedStringKey) { self.title = title }

  var body: some View {
    Text(title)
      .font(.headline)
      .frame(maxWidth: .infinity, alignment: .leading)
      .besideCards()
      .accessibilityAddTraits(.isHeader)
  }
}

extension View {
  /// The line above a list on a transfer's page. Its buttons can be hit well above and below it.
  func partHeader() -> some View {
    font(.subheadline).frame(minHeight: 24).besideCards().contentShape(.rect.inset(by: -12))
  }

  /// Words above or below cards begin a little further in than those, except where everything on a page begins on one line.
  func besideCards() -> some View { modifier(BesideCards()) }
}

/// One of a few choices, all of which can be seen at once.
struct ChoiceChip: View {
  let title: String
  var symbol: String?
  var count: Int?
  let isOn: Bool
  /// On a card it needs a shade of its own to stand out.
  var isOnCard = false
  let action: () -> Void

  var body: some View {
    Button {
      Haptics.play(.tick)
      action()
    } label: {
      HStack(spacing: 8) {
        if let symbol { Image(systemName: symbol).imageScale(.small) }
        Text(title)
        if let count, count > 0 {
          Text(count.formatted())
            .font(.caption.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(isOn ? AnyShapeStyle(.white.opacity(0.8)) : AnyShapeStyle(.secondary))
            .contentTransition(.numericText())
        }
      }
      .font(.subheadline.weight(isOn ? .semibold : .medium))
      .foregroundStyle(isOn ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
      .lineLimit(1)
      .padding(.horizontal, 16)
      .frame(minHeight: 36)
      .background(isOn ? AnyShapeStyle(Color.accentColor.gradient) : AnyShapeStyle(isOnCard ? Color.well : .cardFill), in: .capsule)
      .overlay { if !isOn, !isOnCard { Capsule().strokeBorder(.primary.opacity(0.06), lineWidth: 0.75) } }
      // The chip looks 36 points tall and can be hit at 44.
      .padding(.vertical, 4)
      .contentShape(.rect)
    }
    .buttonStyle(PressStyle(scale: 0.94))
    .accessibilityAddTraits(isOn ? .isSelected : [])
  }
}

/// Lays views out in lines, like words in a paragraph.
struct FlowLayout: Layout {
  var spacing: CGFloat = 8

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    arrange(subviews, width: proposal.width ?? .infinity).size
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    for (subview, point) in zip(subviews, arrange(subviews, width: bounds.width).points) {
      subview.place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y), proposal: .init(width: bounds.width, height: nil))
    }
  }

  private func arrange(_ subviews: Subviews, width: CGFloat) -> (size: CGSize, points: [CGPoint]) {
    var points: [CGPoint] = []
    var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, widest: CGFloat = 0
    for subview in subviews {
      let size = subview.sizeThatFits(.init(width: width, height: nil))
      if x > 0, x + size.width > width {
        x = 0
        y += line + spacing
        line = 0
      }
      points.append(CGPoint(x: x, y: y))
      x += size.width + spacing
      line = max(line, size.height)
      widest = max(widest, x - spacing)
    }
    return (CGSize(width: widest, height: y + line), points)
  }
}

/// A problem, shown where it happened. `CloudAppearance` has the same on the Mac.
struct NoticeLabel: View {
  let text: String
  var symbol = "exclamationmark.triangle.fill"
  var tint: Color = .orange

  var body: some View {
    Label { Text(text).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: symbol) }
      .font(.callout)
      .foregroundStyle(tint)
  }
}

extension Bundle {
  var shortVersion: String { infoDictionary?["CFBundleShortVersionString"] as? String ?? "" }
}
