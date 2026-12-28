import SwiftUI

/// Semantic colours, the same as on the Mac: the accent for downloads, green for uploads, purple for checking.
extension Color {
  static var download: Color { .accentColor }
  static var upload: Color { Color(uiColor: .systemGreen) }
  static var checking: Color { Color(uiColor: .systemPurple) }

  /// Lets the Mac's wording and colours of transfer states (`TransferAppearance.swift`) work here unchanged.
  init(nsColor: UIColor) { self.init(uiColor: nsColor) }

  /// What everything lies on: near-black, or a soft cool grey that white cards stand out from.
  static let canvas = Color(uiColor: UIColor { traits in
    let isDark = traits.userInterfaceStyle == .dark
    if traits.accessibilityContrast == .high { return isDark ? .black : .white }
    return isDark ? UIColor(red: 0.035, green: 0.035, blue: 0.043, alpha: 1) : UIColor(red: 0.937, green: 0.945, blue: 0.961, alpha: 1)
  })
  static let cardFill = Color(uiColor: UIColor { traits in
    traits.userInterfaceStyle == .dark ? UIColor(red: 0.105, green: 0.108, blue: 0.122, alpha: 1) : .white
  })
  /// Things inside a card, one step further from the canvas.
  static let well = Color(uiColor: UIColor { traits in
    traits.userInterfaceStyle == .dark ? UIColor(white: 1, alpha: 0.075) : UIColor(red: 0.1, green: 0.15, blue: 0.3, alpha: 0.055)
  })
}

/// Shared sizes, so that everything lines up.
enum Metrics {
  /// Between content and the edge of the screen.
  static let margin: CGFloat = 16
  static let addButton: CGFloat = 60
  /// Where the + button floats, lists end above it, so it never covers the last thing in them.
  static let addButtonRoom: CGFloat = addButton + 12 + 8
  static let cardRadius: CGFloat = 24
  static let cardSpacing: CGFloat = 12
  /// The smallest thing a finger can be expected to hit.
  static let touch: CGFloat = 44
  /// Swirl only uses distances of 4, 8, 12, 16, 20 and 24. Lines of text that belong together may be 2 apart.
  /// Lines of text and forms never get wider than this.
  static let readable: CGFloat = 640
}

/// A sheet of paper on the canvas. Glass is only for what floats above it.
struct CardBackground: ViewModifier {
  var radius: CGFloat = Metrics.cardRadius
  var isLifted = false
  @Environment(\.colorScheme) private var colorScheme

  func body(content: Content) -> some View {
    let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
    content
      .background {
        shape.fill(Color.cardFill)
          .shadow(color: .black.opacity(shade), radius: isLifted ? 22 : 8, y: isLifted ? 14 : 3)
      }
      .overlay {
        shape.strokeBorder(colorScheme == .dark ? .white.opacity(0.07) : .black.opacity(0.045), lineWidth: 0.75).allowsHitTesting(false)
      }
  }

  private var shade: Double {
    if isLifted { return colorScheme == .dark ? 0.55 : 0.18 }
    return colorScheme == .dark ? 0 : 0.045
  }
}

private struct SoftBottomEdge: ViewModifier {
  private let fade: CGFloat = 24

  func body(content: Content) -> some View {
    content.overlay {
      GeometryReader { page in
        let bars = page.safeAreaInsets.bottom
        LinearGradient(
          stops: [
            .init(color: .canvas.opacity(0), location: 0), .init(color: .canvas.opacity(0.78), location: fade / (bars + fade)),
            .init(color: .canvas.opacity(0.94), location: 1),
          ], startPoint: .top, endPoint: .bottom
        )
        .frame(height: bars + fade)
        .offset(y: page.size.height - fade)
      }
      .allowsHitTesting(false)
      .accessibilityHidden(true)
    }
  }
}

/// The same behind a bar that a page or sheet brings itself.
struct BarBackdrop: View {
  var body: some View {
    LinearGradient(
      stops: [.init(color: .canvas.opacity(0), location: 0), .init(color: .canvas.opacity(0.85), location: 0.35), .init(color: .canvas, location: 1)],
      startPoint: .top, endPoint: .bottom
    )
    .padding(.top, -24)
    .ignoresSafeArea()
    .allowsHitTesting(false)
  }
}

private struct SearchField: ViewModifier {
  @Binding var text: String
  let prompt: LocalizedStringKey
  let isShown: Bool
  @Environment(\.dynamicTypeSize) private var typeSize

  func body(content: Content) -> some View {
    if isShown {
      // With very large text iOS makes room for a field of the usual height, which hides the words in it. One that always
      // stays there gets all it needs.
      content.searchable(text: $text, placement: .navigationBarDrawer(displayMode: typeSize.isAccessibilitySize ? .always : .automatic), prompt: prompt)
    } else {
      content
    }
  }
}

private struct TabTitle: ViewModifier {
  let title: String
  let isColumn: Bool
  @Environment(\.horizontalSizeClass) private var sizeClass
  @Environment(\.isUnfolded) private var isUnfolded

  func body(content: Content) -> some View {
    // The iPad's tab bar leaves no room for a title beside it. A phone's inner display has the tabs elsewhere.
    content.navigationTitle(title).toolbarTitleDisplayMode(sizeClass == .regular && !isColumn && !isUnfolded ? .large : .inlineLarge)
  }
}

private struct FreeSpace: ViewModifier {
  private struct Place: Equatable, Sendable {
    var free: CGFloat
    var width: CGFloat
  }
  @State private var free: CGFloat = 320
  @State private var width: CGFloat = 0
  /// Bars take their places in the first moments. After that it only changes by scrolling, which doesn't count.
  @State private var hasSettled = false

  func body(content: Content) -> some View {
    content
      .frame(maxWidth: .infinity, minHeight: max(free, 220))
      .onGeometryChange(for: Place.self) { place in
        // Never from above the visible part: a list that's scrolled a little, as with a hidden search field, would make this larger,
        // which would scroll it further, and so on.
        let page = place.bounds(of: .scrollView)
        return Place(free: (page?.height ?? 540) - max(place.frame(in: .scrollView).minY, 0) - Metrics.margin, width: page?.width ?? 0)
      } action: { place in
        // Turning the device, or opening one that folds, makes it another page.
        if place.width != width {
          width = place.width
          hasSettled = false
        }
        if !hasSettled { free = place.free }
      }
      .task(id: width) {
        try? await Task.sleep(for: .milliseconds(500))
        if !Task.isCancelled { hasSettled = true }
      }
  }
}

extension View {
  func card(radius: CGFloat = Metrics.cardRadius, isLifted: Bool = false) -> some View {
    modifier(CardBackground(radius: radius, isLifted: isLifted))
  }

  /// Centres what stands in for an empty list in the space that's really free: from where it starts to the bars.
  func centredInFreeSpace() -> some View { modifier(FreeSpace()) }

  /// A page's own background, reaching under the bars.
  func onCanvas() -> some View { background(Color.canvas.ignoresSafeArea()) }

  /// A search field that comes down with the list, if there's anything to search.
  func searchField(_ text: Binding<String>, prompt: LocalizedStringKey, isShown: Bool) -> some View {
    modifier(SearchField(text: text, prompt: prompt, isShown: isShown))
  }

  /// Content fades into the canvas under the glass bars at the bottom, so that their words don't mix with its own.
  func softBottomEdge() -> some View { scrollEdgeEffectStyle(.soft, for: .bottom).modifier(SoftBottomEdge()) }

  /// The large title of a tab, in the same row as its buttons, so that no row above it stays empty. On an iPad that row is
  /// usually the tab bar's, unless the page is a column of its own.
  func tabTitle(_ title: String, isColumn: Bool = false) -> some View { modifier(TabTitle(title: title, isColumn: isColumn)) }

  /// For bars whose place doesn't grow with the text, like the system's own.
  func barText() -> some View { dynamicTypeSize(...DynamicTypeSize.xLarge) }

  /// Forms and lists that lie on the canvas instead of the system's grey.
  func canvasForm() -> some View {
    // The system leaves a wide band above the first group, and wide ones between them.
    contentMargins(.top, 8, for: .scrollContent).listSectionSpacing(16).scrollContentBackground(.hidden).readableForm().onCanvas()
  }
}
