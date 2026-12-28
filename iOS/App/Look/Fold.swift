import SwiftUI

extension EnvironmentValues {
  /// On the inner display of a phone that folds, with all of it rather than half of it beside another app.
  @Entry var isUnfolded = false
  /// The same, held so that a list and a page fit beside each other, one on either side of the fold. Upright it's too narrow for both.
  @Entry var hasTwoSides = false
  /// The side where such a phone has its clock, its tabs and a page's buttons below each other, if it has them there now.
  @Entry var rail: HorizontalEdge?
  /// A phone that folds, opened or closed.
  @Entry var folds = false
}

/// Tells everything inside it about the display it's on. On other devices there's nothing to tell.
struct KnowsTheDisplay: ViewModifier {
  private struct Display: Equatable, Sendable {
    var isUnfolded = false
    var hasTwoSides = false
    var rail: HorizontalEdge?
  }
  @State private var display = Display()
  @State private var folds = false

  func body(content: Content) -> some View {
    content
      .onGeometryChange(for: Display.self) { place in
        // Only the rail keeps one side free and not the other.
        let sides = place.safeAreaInsets, isLopsided = abs(sides.leading - sides.trailing) > 40
        return Display(isUnfolded: place.isUnfolded, hasTwoSides: place.isUnfolded && place.size.width >= 760, rail: isLopsided ? (sides.leading > sides.trailing ? .leading : .trailing) : nil)
      } action: { new in
        display = new
        // Closed it always has a rail, and opened it's unfolded or, beside another app, has one again. In between there can be neither.
        if new.isUnfolded || new.rail != nil { folds = true }
      }
      .environment(\.isUnfolded, display.isUnfolded)
      .environment(\.hasTwoSides, display.hasTwoSides)
      .environment(\.rail, display.rail)
      .environment(\.folds, folds)
  }
}

// MARK: Where it folds

extension GeometryProxy {
  private func folds(alsoFlat: Bool) -> [CGRect] {
    guard #available(iOS 27.1, *) else { return [] }
    return reservedRegions(kind: .division, options: alsoFlat ? .includeInactive : []).map(\.frame)
  }

  /// See `EnvironmentValues.isUnfolded`.
  var isUnfolded: Bool { size.width >= 600 && !folds(alsoFlat: true).isEmpty }

  /// The strip that's bent while the device is half open, if it runs through the middle of this view. It's upright when the device
  /// is held like a book, and lies across when it stands like a laptop.
  var bend: CGRect? {
    folds(alsoFlat: false).first {
      $0.height > $0.width ? $0.minX > 60 && $0.maxX < size.width - 60 : $0.minY > 60 && $0.maxY < size.height - 60
    }
  }

  /// The same while the display is flat, too: the middle, which thumbs reach last and where nothing to tap should be.
  var crease: CGRect? {
    folds(alsoFlat: true).first {
      $0.height > $0.width ? $0.midX > 60 && $0.midX < size.width - 60 : $0.midY > 60 && $0.midY < size.height - 60
    }
  }

  /// Whether the camera, or the island around it, is in the lower part of this view.
  var hasCameraBelow: Bool {
    guard #available(iOS 27.1, *) else { return false }
    return reservedRegions(kind: .occlusion).contains { $0.frame.midY > size.height / 2 }
  }

  /// What to leave free at each edge so that something fits on one side of the bend: the trailing page of a book, or the chosen half
  /// of a laptop. A view that ends in the bend, such as a column or half of the display, only keeps out of it. A page with buttons in
  /// its middle keeps to the trailing side of a `flat` display as well, and one that `isSplit` has two sides of its own.
  func clearance(_ half: VerticalEdge, flat: Bool = false, isSplit: Bool = false) -> EdgeInsets {
    var room = EdgeInsets()
    if flat, isUnfolded, let crease, crease.height > crease.width { room.leading = crease.maxX }
    for fold in folds(alsoFlat: false) {
      if fold.height > fold.width {
        if isSplit { continue }
        if fold.maxX >= size.width - 60 { room.trailing = max(size.width - fold.minX, 0) } else { room.leading = max(fold.maxX, room.leading) }
      } else if fold.maxY >= size.height - 60 {
        room.bottom = max(size.height - fold.minY, 0)
      } else if fold.minY <= 60 || half == .bottom {
        room.top = max(fold.maxY, room.top)
      } else {
        room.bottom = size.height - fold.minY
      }
    }
    return room
  }

  /// Two columns, one on either side of the fold, where a single one would be too wide. Nil on every other device. They're about the
  /// same whether it's flat or bent, so hardly anything moves, and what's in a card is at least 24 points away from the middle.
  func halves(margin: CGFloat = Metrics.margin) -> Halves? {
    guard isUnfolded, size.width >= 760, let crease, crease.height > crease.width else { return nil }
    let gap = max(crease.width, 32)
    return Halves(leading: crease.midX - gap / 2 - margin, gap: gap, trailing: size.width - margin - crease.midX - gap / 2)
  }
}

/// The widths of two columns beside the fold, and what's between them. Half open, that's the part that bends.
struct Halves: Equatable, Sendable {
  var leading: CGFloat
  var gap: CGFloat
  var trailing: CGFloat

  /// Columns for a grid, as many on either side, so that none of them lies in the fold.
  func columns(minimum: CGFloat = .infinity, spacing: CGFloat = Metrics.cardSpacing) -> [GridItem] {
    let each = max(Int((min(leading, trailing) + spacing) / (minimum + spacing)), 1)
    func side(_ width: CGFloat, then space: CGFloat) -> [GridItem] {
      let column = (width - spacing * CGFloat(each - 1)) / CGFloat(each)
      return (1...each).map { GridItem(.fixed(column), spacing: $0 == each ? space : spacing, alignment: .top) }
    }
    return side(leading, then: gap) + side(trailing, then: 0)
  }
}

/// The cards of a list: below each other, or in two columns on a display that's wide and folds. On such a device it's one grid all the
/// time. Changing between a grid and a list would make every card anew, and leave some of them out.
struct CardColumns<Cards: View>: View {
  @Environment(\.folds) private var folds
  let halves: Halves?
  var spacing: CGFloat = Metrics.cardSpacing
  @ViewBuilder let cards: Cards

  var body: some View {
    if folds || halves != nil {
      LazyVGrid(columns: halves?.columns() ?? [GridItem(.flexible(), alignment: .top)], spacing: spacing) { cards }
    } else {
      cards
    }
  }
}

// MARK: Keeping clear

private struct BesideTheFold: ViewModifier {
  let half: VerticalEdge
  let alignment: Alignment
  let flat: Bool
  let isSplit: Bool
  @State private var room = EdgeInsets()

  func body(content: Content) -> some View {
    let (half, flat, isSplit) = (half, flat, isSplit)
    content
      .padding(room)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
      .onGeometryChange(for: EdgeInsets.self) { $0.clearance(half, flat: flat, isSplit: isSplit) } action: { new in withAnimation(Motion.considerate(Motion.regular)) { room = new } }
  }
}

private struct FingerSized: ViewModifier {
  let width: CGFloat?
  let height: CGFloat?
  @Environment(\.folds) private var folds

  func body(content: Content) -> some View {
    content
      .frame(width: width, height: height)
      .frame(minWidth: folds ? Metrics.touch : nil, minHeight: folds ? Metrics.touch : nil)
      .contentShape(.rect)
  }
}

private struct EndsBeforeRail: ViewModifier {
  @Environment(\.rail) private var rail

  func body(content: Content) -> some View { content.padding(rail == .leading ? .leading : .trailing, rail == nil ? 0 : 1) }
}

private struct ReadableForm: ViewModifier {
  @State private var margin: CGFloat = 0

  func body(content: Content) -> some View {
    content
      .safeAreaPadding(.horizontal, margin)
      .onGeometryChange(for: CGFloat.self) { place in
        // The rows have a margin of their own.
        place.isUnfolded ? max((place.size.width - Metrics.readable) / 2 - Metrics.margin, 0) : 0
      } action: { margin = $0 }
  }
}

private struct BarsOnTop: ViewModifier {
  let isOn: Bool

  func body(content: Content) -> some View {
    if #available(iOS 27.1, *) { content.toolbarVerticalBehavior(isOn ? .disabled : .automatic) } else { content }
  }
}

private struct WhenOpened: ViewModifier {
  let action: () -> Void
  @State private var isOpen = false

  func body(content: Content) -> some View {
    content.onAppear {
      if !isOpen { action() }
      isOpen = true
    }
  }
}

private struct KeepsButtons: ViewModifier {
  let isOn: Bool

  func body(content: Content) -> some View {
    if #available(iOS 27.1, *) { content.toolbarVerticalCompressionBehavior(isOn ? .prefersToolbarItems : .automatic) } else { content }
  }
}

extension View {
  /// Fills the page like before, and while the device is half open, keeps to one side of the bend: the trailing one of a book, or the
  /// chosen half of a laptop. See `clearance` for the rest.
  func besideTheFold(_ half: VerticalEdge, alignment: Alignment = .center, flat: Bool = false, isSplit: Bool = false) -> some View {
    modifier(BesideTheFold(half: half, alignment: alignment, flat: flat, isSplit: isSplit))
  }

  /// The place of a small button's label, all of which can be tapped. On a phone that folds, where thumbs come from the sides, it's never smaller than a finger.
  func fingerSized(width: CGFloat? = nil, height: CGFloat? = nil) -> some View { modifier(FingerSized(width: width, height: height)) }

  /// For what scrolls sideways. If it touched the rail, it would carry on beneath the clock and the tabs, so it ends just before it.
  func endsBeforeRail() -> some View { modifier(EndsBeforeRail()) }

  /// Rows no wider than can be read comfortably, on a display that folds.
  func readableForm() -> some View { modifier(ReadableForm()) }

  /// For sheets with a single button, which isn't worth a rail that takes a fifth of the width.
  func barsOnTop(_ isOn: Bool = true) -> some View { modifier(BarsOnTop(isOn: isOn)) }

  /// Once, when a sheet opens. It may appear again while a phone is opened or closed, and what was typed into it has to stay.
  func whenOpened(_ action: @escaping () -> Void) -> some View { modifier(WhenOpened(action: action)) }

  /// While there's a task at hand, the page's buttons stay in a short rail and the tabs make room for them.
  func keepsButtons(_ isOn: Bool) -> some View { modifier(KeepsButtons(isOn: isOn)) }
}

// MARK: Buttons in the rail

/// A page's "…". In a rail it's the system's own, where buttons without room go as well. A menu of ours would end up as a second "…" in it.
struct MoreMenu<Choices: View>: ToolbarContent {
  @ViewBuilder let choices: Choices

  var body: some ToolbarContent {
    if #available(iOS 27.1, *) {
      RailMoreMenu { choices }
    } else {
      ToolbarItem(placement: .topBarTrailing) { Menu("More", systemImage: "ellipsis") { choices } }
    }
  }
}

@available(iOS 27.1, *)
private struct RailMoreMenu<Choices: View>: ToolbarContent {
  @Environment(\.toolbarVerticalEdge) private var edge
  @ViewBuilder let choices: Choices

  var body: some ToolbarContent {
    if edge != nil {
      ToolbarOverflowMenu { choices }
    } else {
      ToolbarItem(placement: .topBarTrailing) { Menu("More", systemImage: "ellipsis") { choices } }
    }
  }
}

extension ToolbarContent {
  /// The last to go into "…" when there isn't room for every button.
  @ToolbarContentBuilder func staysInReach() -> some ToolbarContent {
    if #available(iOS 27.0, *) { visibilityPriority(.high) } else { self }
  }
}
