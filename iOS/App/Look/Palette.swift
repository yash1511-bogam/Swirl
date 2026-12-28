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
  @Environment(\.rowRoom) private var room

  func body(content: Content) -> some View {
    content.safeAreaPadding(.bottom, room).overlay {
      GeometryReader { page in
        let bars = max(page.safeAreaInsets.bottom + room, 0)
        // The room for the row includes a gap above it.
        EdgeFade(height: room > 0 ? fade + Metrics.gap : fade).frame(height: bars + fade).offset(y: page.size.height - room - fade)
      }
      .allowsHitTesting(false)
      .accessibilityHidden(true)
    }
  }
}

/// What scrolls down here fades out, and from the bars' upper edge on it's gone. Words would shine through glass, and between it.
private struct EdgeFade: View {
  let height: CGFloat

  var body: some View {
    VStack(spacing: 0) {
      LinearGradient(
        stops: [.init(color: .canvas.opacity(0), location: 0), .init(color: .canvas.opacity(0.6), location: 0.5), .init(color: .canvas, location: 1)],
        startPoint: .top, endPoint: .bottom
      )
      .frame(height: height)
      Color.canvas
    }
  }
}

/// The same behind a bar that a page or sheet brings itself.
struct BarBackdrop: View {
  var body: some View {
    EdgeFade(height: 32).padding(.top, -24)
    .ignoresSafeArea()
    .allowsHitTesting(false)
  }
}

/// The system's search field has margins of its own, and none at all beside a strip. This gives it those of the cards below it.
private struct FieldEdges: UIViewControllerRepresentable {
  /// What the page keeps free at its sides.
  let leading: CGFloat
  let trailing: CGFloat
  /// What's on the other side of the bend.
  let rest: CGFloat

  func makeUIViewController(context: Context) -> Finder { Finder() }
  func updateUIViewController(_ finder: Finder, context: Context) {
    (finder.leading, finder.trailing, finder.rest) = (leading, trailing, rest)
    finder.view.setNeedsLayout()
  }

  final class Finder: UIViewController {
    var leading: CGFloat = 0, trailing: CGFloat = 0, rest: CGFloat = 0
    private var aligning: Task<Void, Never>?

    override func loadView() {
      view = UIView()
      view.isUserInteractionEnabled = false
    }

    override func viewDidLayoutSubviews() {
      super.viewDidLayoutSubviews()
      align()
    }

    override func viewSafeAreaInsetsDidChange() {
      super.viewSafeAreaInsetsDidChange()
      align()
    }

    override func viewDidAppear(_ animated: Bool) {
      super.viewDidAppear(animated)
      align()
    }

    /// Now, and again when the bar has made its field and arranged itself, which isn't said anywhere.
    private func align() {
      alignNow()
      aligning?.cancel()
      aligning = Task { [weak self] in
        for delay in [100, 400, 900, 1500] {
          try? await Task.sleep(for: .milliseconds(delay))
          guard !Task.isCancelled else { return }
          self?.alignNow()
        }
      }
    }

    private func alignNow() {
      guard let navigation = navigationController, let field = navigation.navigationBar.topItem?.searchController?.searchBar, let window = view.window else { return }
      let bar = navigation.navigationBar
      // Beside another page, iOS also counts what's free at the display's edge, which this page doesn't reach. The bar would keep it free.
      let page = navigation.view.convert(navigation.view.bounds, to: window), isMirrored = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
      let reachesLeft = page.minX < 1, reachesRight = page.maxX > window.bounds.maxX - 1
      let own = navigation.additionalSafeAreaInsets, all = navigation.view.safeAreaInsets
      let left = reachesLeft ? 0 : own.left - all.left, right = reachesRight ? 0 : own.right - all.right
      if abs(own.left - left) > 0.5 || abs(own.right - right) > 0.5 {
        navigation.additionalSafeAreaInsets = UIEdgeInsets(top: own.top, left: left, bottom: own.bottom, right: right)
      }
      let atLeft = reachesLeft ? (isMirrored ? trailing : leading) : 0, atRight = reachesRight ? (isMirrored ? leading : trailing) : 0
      let begin = (isMirrored ? atRight : atLeft) + Metrics.margin, end = (isMirrored ? atLeft : atRight) + Metrics.margin + rest
      // What the bar keeps free for a strip or the camera isn't always what the page does. The field takes the margins of the bar, too.
      for view in [bar, field] {
        view.preservesSuperviewLayoutMargins = false
        view.insetsLayoutMarginsFromSafeArea = false
        let now = view.directionalLayoutMargins
        // The title keeps clear of the camera.
        let start = view === bar ? max(begin, Metrics.margin + (isMirrored ? bar.safeAreaInsets.right : bar.safeAreaInsets.left)) : begin
        guard abs(now.leading - start) > 0.5 || abs(now.trailing - end) > 0.5 else { continue }
        view.directionalLayoutMargins = NSDirectionalEdgeInsets(top: now.top, leading: start, bottom: now.bottom, trailing: end)
        view.setNeedsLayout()
      }
    }
  }
}

private struct AlignsField: ViewModifier {
  private struct Edges: Equatable, Sendable {
    var leading: CGFloat = 0, trailing: CGFloat = 0, width: CGFloat = 0
  }
  @Environment(\.folds) private var folds
  @Environment(\.isBent) private var isBent
  @Environment(\.halves) private var halves
  @State private var edges = Edges()

  func body(content: Content) -> some View {
    content.background {
      if folds || UIDevice.current.userInterfaceIdiom == .pad {
        // Half open, it doesn't run across the bend.
        let rest = isBent ? halves.map { max(edges.width - 2 * Metrics.margin - $0.leading, 0) } ?? 0 : 0
        FieldEdges(leading: edges.leading, trailing: edges.trailing, rest: rest)
          .onGeometryChange(for: Edges.self) { Edges(leading: $0.safeAreaInsets.leading, trailing: $0.safeAreaInsets.trailing, width: $0.size.width) } action: { edges = $0 }
      }
    }
  }
}

private struct TabTitle: ViewModifier {
  let title: String
  let hasButtons: Bool

  func body(content: Content) -> some View {
    content.navigationTitle(title).toolbarTitleDisplayMode(.inlineLarge).toolbar {
      // Below its tabs, an iPad only makes a row for a title if there's a button in it, too.
      if !hasButtons, UIDevice.current.userInterfaceIdiom == .pad {
        ToolbarItem(placement: .topBarTrailing) { Color.clear.frame(width: 1, height: Metrics.touch).accessibilityHidden(true) }.sharedBackgroundVisibility(.hidden)
      }
    }
    .modifier(AlignsField())
  }
}

/// Takes the room that its content needs, up to a limit, whatever it's offered.
private struct AsWideAsItIs: Layout {
  let most: CGFloat

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let size = subviews.first?.sizeThatFits(.unspecified) ?? .zero
    return CGSize(width: min(size.width, most), height: size.height)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
  }
}

private struct PageTitle: ViewModifier {
  let title: String
  @Environment(\.hasRow) private var hasRow
  @Environment(\.isPlainPhone) private var isPlainPhone
  @Environment(\.verticalSizeClass) private var height
  @Environment(\.horizontalSizeClass) private var width

  func body(content: Content) -> some View {
    // Where there's room, pages that were opened from a tab have the same title as the tab itself, on the same line. Beside the button
    // that leads back, the iPad only has a small one, and puts a large one below it.
    let isPad = UIDevice.current.userInterfaceIdiom == .pad
    content
      .navigationTitle(title)
      .toolbarTitleDisplayMode(hasRow && !isPlainPhone && height != .compact && !isPad ? .inlineLarge : .inline)
      .toolbar(removing: isPad ? .title : nil)
      .toolbar {
        if isPad {
          ToolbarItem(placement: .topBarLeading) {
            // As wide as it is. A bar that's asked how much room there is sometimes says none, and nothing would be left of it.
            AsWideAsItIs(most: width == .compact ? 180 : 420) {
              Text(title).font(.largeTitle.bold()).lineLimit(1).minimumScaleFactor(0.6).truncationMode(.middle)
            }
            .accessibilityAddTraits(.isHeader)
          }
          .sharedBackgroundVisibility(.hidden)
        }
      }
      .modifier(AlignsField())
  }
}

private struct SearchField: ViewModifier {
  @Binding var text: String
  let prompt: LocalizedStringKey
  let isShown: Bool
  @Environment(\.dynamicTypeSize) private var typeSize

  func body(content: Content) -> some View {
    // Behind the page rather than around it, so that the page stays the same one when the field comes and goes.
    content.background {
      if isShown {
        // With very large text iOS makes room for a field of the usual height, which hides the words in it. One that always
        // stays there gets all it needs.
        Color.clear.searchable(text: $text, placement: .navigationBarDrawer(displayMode: typeSize.isAccessibilitySize ? .always : .automatic), prompt: prompt)
      }
    }
  }
}

/// On an iPad with its tabs at the top, a page that could have a column beside it has a row of its own for title and buttons, and any other
/// shares that of the tabs, which leaves its title out. So that they're all the same, they all could.
private struct AsColumn: ViewModifier {
  func body(content: Content) -> some View {
    if UIDevice.current.userInterfaceIdiom == .pad {
      content.inspector(isPresented: .constant(false)) { EmptyView() }.onCanvas()
    } else {
      content
    }
  }
}

private struct CanvasForm: ViewModifier {
  @Environment(\.hasRow) private var hasRow
  @State private var safeArea = EdgeInsets()

  func body(content: Content) -> some View {
    content
      // The system leaves a wide band above the first group, and wide ones between them.
      .contentMargins(.top, 8, for: .scrollContent)
      // Its margins at the sides are wider than those of the cards on other pages. These count from the display's edge, also beside a strip.
      .contentMargins(.leading, hasRow ? Metrics.margin + safeArea.leading : nil, for: .scrollContent)
      .contentMargins(.trailing, hasRow ? Metrics.margin + safeArea.trailing : nil, for: .scrollContent)
      .onGeometryChange(for: EdgeInsets.self) { $0.safeAreaInsets } action: { safeArea = $0 }
      .listSectionSpacing(16)
      .scrollContentBackground(.hidden)
      .onCanvas()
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

  /// The large title of a tab, in the same row as its buttons, so that no row above it stays empty.
  func tabTitle(_ title: String, hasButtons: Bool = false) -> some View { modifier(TabTitle(title: title, hasButtons: hasButtons)) }

  /// With title and buttons in the same place as beside the transfers' details.
  func asColumn() -> some View { modifier(AsColumn()) }

  /// The title of a page that was opened from a tab.
  func pageTitle(_ title: String) -> some View { modifier(PageTitle(title: title)) }

  /// For bars whose place doesn't grow with the text, like the system's own.
  func barText() -> some View { dynamicTypeSize(...DynamicTypeSize.xLarge) }

  /// Forms and lists that lie on the canvas instead of the system's grey.
  func canvasForm() -> some View { modifier(CanvasForm()) }
}
