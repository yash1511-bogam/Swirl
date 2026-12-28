import SwiftUI

extension EnvironmentValues {
  /// Half open: held like a book, or standing like a laptop. Nothing runs across the bend then, so a page has a side on either side of it.
  @Entry var isBent = false
  /// The two sides are one above the other, since it stands like a laptop.
  @Entry var isStacked = false
}

/// The upper of two sides, one above the other, and the bend between them.
struct Stack: Equatable, Sendable {
  var top: CGFloat
  var gap: CGFloat
}

extension GeometryProxy {
  /// Where a display that stands like a laptop bends, for the two sides of this view. Nothing comes nearer to it than 8 points.
  func stack() -> Stack? {
    guard isUnfolded, let bend, bend.width > bend.height, min(bend.minY, size.height - bend.maxY) > 160 else { return nil }
    return Stack(top: bend.minY - Metrics.gap, gap: bend.height + 2 * Metrics.gap)
  }
}

/// A page and what was chosen on it: beside each other, or one above the other if the display stands like a laptop. The second one begins
/// exactly at the fold. Without it, the first has all the room, and it's the same one all the time.
struct TwoSides<First: View, Second: View>: View {
  let isSplit: Bool
  @ViewBuilder let first: First
  @ViewBuilder let second: Second
  @State private var width: CGFloat?
  @State private var stack: Stack?

  var body: some View {
    // The cards on the first side end as far from the fold as the words on the second begin.
    let sides = stack.map { AnyLayout(VStackLayout(spacing: $0.gap)) } ?? AnyLayout(HStackLayout(spacing: 8))
    let isShown = isSplit && (stack != nil || width != nil)
    sides {
      first
        .frame(height: isShown ? stack?.top : nil)
        .transformEnvironment(\.rowRoom) { if isShown, stack != nil { $0 = 0 } }
      if isShown {
        second
          .frame(width: stack == nil ? width : nil)
          .transformEnvironment(\.rowRoom) { if stack == nil { $0 = 0 } }
          .transition(Motion.isReduced ? .opacity : .move(edge: stack == nil ? .trailing : .bottom).combined(with: .opacity))
      }
    }
    .onCanvas()
    .onGeometryChange(for: CGFloat?.self) { $0.halves().map { $0.trailing + $0.gap / 2 + Metrics.margin } } action: { width = $0 }
    .onGeometryChange(for: Stack?.self) { $0.stack() } action: { stack = $0 }
  }
}

/// A page's own parts, one above and one below the bend, each of which scrolls by itself. For while `isStacked`.
struct AboveAndBelow<Above: View, Below: View>: View {
  @ViewBuilder let above: Above
  @ViewBuilder let below: Below
  @State private var stack: Stack?

  var body: some View {
    VStack(spacing: stack?.gap ?? Metrics.margin) {
      ScrollView { side { above } }.frame(height: stack?.top).clipped()
      ScrollView { side { below } }.softBottomEdge()
    }
    .scrollDismissesKeyboard(.interactively)
    .background { Color.clear.onGeometryChange(for: Stack?.self) { $0.stack() } action: { stack = $0 } }
  }

  private func side(@ViewBuilder _ content: () -> some View) -> some View {
    VStack(spacing: Metrics.cardSpacing) { content() }
      .padding(.horizontal, Metrics.margin)
      .padding(.bottom, Metrics.margin)
      .frame(maxWidth: .infinity)
  }
}

private struct KeepsToTheFirstSide: ViewModifier {
  @Environment(\.isBent) private var isBent
  @Environment(\.halves) private var halves

  func body(content: Content) -> some View {
    content.frame(maxWidth: isBent ? halves?.leading ?? .infinity : .infinity, alignment: .leading).frame(maxWidth: .infinity, alignment: .leading)
  }
}

extension View {
  /// For what's above a list. Held like a book, it doesn't run across the bend.
  func keepsToTheFirstSide() -> some View { modifier(KeepsToTheFirstSide()) }
}

/// The tabs in the row at the bottom, on the inner display of a phone that's held upright: in its lower corner, as in the strip that's there
/// when it's turned. They look like that, too.
struct RowTabs: View {
  static let width: CGFloat = CGFloat(AppTab.allCases.count) * tab + 2 * inset
  private static let tab: CGFloat = 49
  private static let inset: CGFloat = 4
  @Environment(Navigator.self) private var navigator
  @Environment(MediaStore.self) private var media
  @Environment(FeedStore.self) private var feeds

  var body: some View {
    HStack(spacing: 0) { ForEach(AppTab.allCases) { button($0) } }
      .padding(Self.inset)
      .frame(width: Self.width, height: Metrics.row)
      .glassEffect(.regular, in: .capsule)
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("tabs")
      .accessibilityAddTraits(.isTabBar)
  }

  private func button(_ tab: AppTab) -> some View {
    let isChosen = navigator.place == .tab(tab), count = count(tab)
    return Button { choose(tab) } label: {
      Image(systemName: tab.symbol)
        .symbolVariant(.fill)
        .font(.system(size: 19, weight: .medium))
        .foregroundStyle(isChosen ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
        .frame(width: Self.tab, height: Metrics.row - 2 * Self.inset)
        .background { if isChosen { Capsule().fill(.primary.opacity(0.1)) } }
        .overlay(alignment: .topTrailing) {
          if count > 0 {
            Text(count.formatted())
              .font(.system(size: 11, weight: .semibold))
              .monospacedDigit()
              .foregroundStyle(.white)
              .padding(.horizontal, 4)
              .frame(minWidth: 17, minHeight: 17)
              .background(.red, in: .capsule)
              .offset(x: -3, y: 2)
          }
        }
        .contentShape(.rect)
    }
    .buttonStyle(.pressSmall)
    .accessibilityLabel(tab.title)
    .accessibilityValue(count > 0 ? count.formatted() : "")
    .accessibilityAddTraits(isChosen ? .isSelected : [])
    .accessibilityShowsLargeContentViewer { Label(tab.title, systemImage: tab.symbol) }
  }

  private func count(_ tab: AppTab) -> Int {
    switch tab {
    case .media: media.items.count { $0.isActive }
    case .feeds: feeds.unreadCount
    default: 0
    }
  }

  /// Like the system's tabs: the one that's chosen already leads back to its first page.
  private func choose(_ tab: AppTab) {
    guard navigator.place == .tab(tab) else {
      Haptics.play(.tick)
      return navigator.open(tab)
    }
    switch tab {
    case .transfers: navigator.transfers = []
    case .cloud: navigator.cloud = []
    case .settings: navigator.settings = []
    case .media, .feeds: break
    }
  }
}
