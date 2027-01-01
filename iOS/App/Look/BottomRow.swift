import SwiftUI

extension EnvironmentValues {
  /// Whether everything at the bottom is one row of ours, so that nothing lies over the cards. An ordinary phone that's held upright has
  /// the system's tabs below it. Before iOS 26.1 a phone has the system's capsule there instead, with the + above it.
  @Entry var hasRow = false
  /// What pages leave free at their end for that row.
  @Entry var rowRoom: CGFloat = 0
  /// What the session overview grows out of.
  @Entry var overviewZoom: Namespace.ID?
  /// Which of the overviews it was, since every tab has one.
  @Entry var overviewSource: UUID?
  /// The columns beside the fold on this page, if there are two.
  @Entry var halves: Halves?
}

extension Metrics {
  /// Everything in the row at the bottom is this high.
  static let row: CGFloat = 52
  /// Between neighbours in it.
  static let gap: CGFloat = 8
  static let widestOverview: CGFloat = 440
  static let aboveCorner: CGFloat = 44

  /// What's between the row and the safe area, so that it's as far from the display's edge on every page. Above a tab bar it's a gap.
  /// Beside the strip of an iPhone that folds, the row ends on a line with the tabs in there. They reach into the safe area, and are a
  /// little narrower and higher up where the display is low, since it's closed and on its side. `FoldTests` compares them.
  @MainActor static func belowRow(_ safeArea: CGFloat, rail: HorizontalEdge?, isLow: Bool = false) -> CGFloat {
    if rail != nil { return (isLow ? 26 : 24) - safeArea }
    // A window on an iPad is resized at its corner. Any lower, holding the + and sliding to a choice took hold of that, too.
    let margin = UIDevice.current.userInterfaceIdiom == .pad ? aboveCorner : margin
    return safeArea > 48 ? gap : max(margin - safeArea, 0)
  }
}

private struct RowPlace: Equatable, Sendable {
  var safeArea: CGFloat = 0
  var isLow = false
  var width: CGFloat = 0
  var halves: Halves?
}

/// What's moving, all together, and the + in one row, over the end of the page: the overview begins with the cards, and the + ends with
/// them. In the first of two columns, the + is in the outer corner, and the overview beside it. Where the tabs are in the row, too, they're
/// at the end of it that's near the thumb, and the + is at the other one. All of that is mirrored for the left hand.
private struct BottomRow<Bar: View>: ViewModifier {
  let adds: Bool
  let isShown: Bool
  /// A page that's open has all of the display.
  let hidesTabs: Bool
  /// In the place of the overview.
  let bar: Bar?
  let halves: Binding<Halves?>?
  @Environment(AppModel.self) private var app
  @Environment(Navigator.self) private var navigator
  @Environment(\.hasRow) private var hasRow
  @Environment(\.hasTwoSides) private var hasTwoSides
  @Environment(\.rail) private var rail
  @Environment(\.hasTabsInRow) private var hasTabs
  @Environment(\.isLeftHanded) private var isLeft
  @Environment(\.overviewZoom) private var zoom
  @State private var place = RowPlace()
  @State private var id = UUID()

  func body(content: Content) -> some View {
    let hasBar = bar != nil || navigator.isSelecting || !app.active.isEmpty
    let isOn = hasRow && isShown && (adds || hasBar || hasTabs), below = Metrics.belowRow(place.safeArea, rail: rail, isLow: place.isLow)
    content
      .environment(\.halves, place.halves)
      .environment(\.rowRoom, isOn ? Metrics.row + below + Metrics.gap : 0)
      .overlay {
        ZStack(alignment: .bottomLeading) {
          if isOn, hasBar, fits { wide.padding(.bottom, below).transition(.opacity) }
          if isOn, hasTabs {
            RowTabs()
              .padding(.horizontal, Metrics.margin)
              .padding(.bottom, below)
              .frame(maxWidth: .infinity, alignment: isLeft ? .leading : .trailing)
              .transition(.opacity)
          }
          if isOn, adds { AddMenu(size: Metrics.row, below: below, isLeading: isAddLeading).transition(.opacity) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .moves(with: isOn)
      }
      .background {
        // Measured out here for everything on the page. In there, how wide a list is depends on its columns, and it can end up with those of
        // a moment ago when the display changes.
        // A keyboard would count as well, but the row stays below it.
        Color.clear
          .onGeometryChange(for: RowPlace.self) { page in
            let safeArea = page.safeAreaInsets.bottom
            return RowPlace(safeArea: safeArea, isLow: page.size.height + safeArea < 560, width: page.size.width, halves: page.halves())
          } action: { new in
            place = new
            halves?.wrappedValue = new.halves
          }
          .ignoresSafeArea(.keyboard, edges: .bottom)
      }
      .toolbar(hasTabs || hidesTabs ? .hidden : .automatic, for: .tabBar)
  }

  private var isAddLeading: Bool { isLeft ? !hasTabs : hasTwoSides || hasTabs }

  /// What the others in the row take from either end.
  private var room: (leading: CGFloat, trailing: CGFloat) {
    let add = adds ? Metrics.row + Metrics.gap : 0, tabs = hasTabs ? RowTabs.width + Metrics.gap : 0
    return ((isAddLeading ? add : 0) + (isLeft ? tabs : 0), (isAddLeading ? 0 : add) + (isLeft ? 0 : tabs))
  }

  /// Beside a transfer there can be too little room for the overview next to the tabs.
  private var fits: Bool { !hasTabs || bar != nil || navigator.isSelecting || place.width - 2 * Metrics.margin - room.leading - room.trailing >= 200 }

  private var wide: some View {
    // Beside the fold it keeps to one side: that of the +.
    let side = place.halves.map { isLeft && hasTabs ? $0.trailing - room.trailing : $0.leading - room.leading }
    return Group { if let bar { bar } else { overview } }
      // A page's own bar is as wide as the card above it.
      .frame(maxWidth: min(bar == nil ? Metrics.widestOverview : .infinity, side.map { max($0, 0) } ?? .infinity))
      // The choices of the + open over it.
      .opacity(navigator.isAdding ? 0 : 1)
      .padding(.leading, Metrics.margin + room.leading)
      .padding(.trailing, Metrics.margin + room.trailing)
      .frame(maxWidth: .infinity, alignment: isLeft && hasTabs && place.halves != nil ? .trailing : .leading)
  }

  private var overview: some View {
    OverviewCapsule()
      .frame(height: Metrics.row)
      .glassEffect(.regular, in: .capsule)
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("overview")
      .modifier(ZoomSource(id: id, zoom: zoom))
      .environment(\.overviewSource, id)
  }
}

private struct ZoomSource: ViewModifier {
  let id: UUID
  let zoom: Namespace.ID?

  func body(content: Content) -> some View {
    if let zoom { content.matchedTransitionSource(id: id, in: zoom) } else { content }
  }
}

extension View {
  /// The row at the bottom of a tab's pages, where there is one: what's moving, and the + where something can be added.
  /// - Parameter halves: Gets the columns beside the fold. Pages inside find them in their environment.
  func bottomRow(adds: Bool = false, isShown: Bool = true, hidesTabs: Bool = false, halves: Binding<Halves?>? = nil) -> some View {
    bottomRow(adds: adds, isShown: isShown, hidesTabs: hidesTabs, halves: halves, bar: EmptyView?.none)
  }

  /// With a bar of the page's own in the place of what's moving.
  func bottomRow<Bar: View>(adds: Bool = false, isShown: Bool = true, hidesTabs: Bool = false, halves: Binding<Halves?>? = nil, bar: Bar?) -> some View {
    modifier(BottomRow(adds: adds, isShown: isShown, hidesTabs: hidesTabs, bar: bar, halves: halves))
  }

  /// The + floating over a page, where it isn't in the row.
  func floatingAdd(_ isShown: Bool) -> some View { modifier(FloatingAdd(isShown: isShown)) }

  /// For pages that don't scroll under the row, such as empty ones.
  func aboveTheRow() -> some View { modifier(AboveTheRow()) }

  /// What a list leaves free after its last card.
  func endOfList(adds: Bool) -> some View { modifier(EndOfList(adds: adds)) }
}

private struct FloatingAdd: ViewModifier {
  let isShown: Bool
  @Environment(\.hasRow) private var hasRow

  func body(content: Content) -> some View { content.overlay { if isShown, !hasRow { AddMenu() } } }
}

private struct AboveTheRow: ViewModifier {
  @Environment(\.rowRoom) private var room

  func body(content: Content) -> some View { content.safeAreaPadding(.bottom, room) }
}

private struct EndOfList: ViewModifier {
  let adds: Bool
  @Environment(\.hasRow) private var hasRow

  func body(content: Content) -> some View { content.padding(.bottom, adds && !hasRow ? Metrics.addButtonRoom : Metrics.margin) }
}
