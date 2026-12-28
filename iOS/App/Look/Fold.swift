import SwiftUI

extension EnvironmentValues {
  /// On the inner display of a phone that folds, with all of it rather than half of it beside another app.
  @Entry var isUnfolded = false
  /// The same, with room for a list and a page, one on either side of the fold. Upright it's too narrow for both beside each other, so
  /// there they're one above the other, while it stands like a laptop.
  @Entry var hasTwoSides = false
  /// The side where such a phone has its clock, its tabs and a page's buttons below each other, if it has them there now.
  @Entry var rail: HorizontalEdge?
  /// A phone that folds, opened or closed.
  @Entry var folds = false
  /// The tabs are in our row at the bottom rather than in a bar of their own below it. See `RowTabs`.
  @Entry var hasTabsInRow = false
  /// The thumb of the left hand is the one that everything has to be near to.
  @Entry var isLeftHanded = false
  /// An ordinary phone that's held upright.
  @Entry var isPlainPhone = false
}

/// Tells everything inside it about the display it's on. On other devices there's nothing to tell.
struct KnowsTheDisplay: ViewModifier {
  private struct Display: Equatable, Sendable {
    var isUnfolded = false
    var hasTwoSides = false
    var isBent = false
    var isStacked = false
    var hasTabsInRow = false
    /// Closed, or any other phone, and lying on its side.
    var isLow = false
    var rail: HorizontalEdge?
  }
  /// Where the camera is. The system puts its strip on that side.
  private struct Camera: Equatable, Sendable {
    var side: HorizontalEdge?
    /// Where our row would be.
    var isLow = false
    var frame: CGRect?
  }
  @State private var display = Display()
  @State private var camera = Camera()
  @State private var folds = false
  @Environment(PhoneSettings.self) private var phone
  private let isPad = UIDevice.current.userInterfaceIdiom == .pad

  /// Before iOS 26.1 the system's capsule can't be taken away, so a phone keeps it.
  private var hasRow: Bool {
    if folds || isPad { return true }
    if #available(iOS 26.1, *) { return true }
    return false
  }

  func body(content: Content) -> some View {
    content
      .onGeometryChange(for: Display.self) { place in
        // Only the rail keeps one side free and not the other.
        let sides = place.safeAreaInsets, isLopsided = abs(sides.leading - sides.trailing) > 40
        let isUnfolded = place.isUnfolded, isWide = place.size.width >= 760, isStacked = place.stack() != nil
        let isLow = !isUnfolded && place.size.width > place.size.height && place.size.height + sides.top + sides.bottom < 560
        return Display(
          isUnfolded: isUnfolded, hasTwoSides: isUnfolded && (isWide || isStacked), isBent: isUnfolded && place.bend != nil, isStacked: isStacked,
          hasTabsInRow: (isUnfolded || isLow) && !isLopsided, isLow: isLow, rail: isLopsided ? (sides.leading > sides.trailing ? .leading : .trailing) : nil)
      } action: { new in
        display = new
        note("\(new)")
        // Closed it always has a rail, and opened it's unfolded or, beside another app, has one again. In between there can be neither.
        if new.isUnfolded || new.rail != nil { folds = true }
      }
      .environment(\.isUnfolded, display.isUnfolded)
      .environment(\.hasTwoSides, display.hasTwoSides)
      .environment(\.isBent, display.isBent)
      .environment(\.isStacked, display.isStacked)
      .environment(\.hasTabsInRow, display.hasTabsInRow && hasRow && !isPad)
      .environment(\.isLeftHanded, folds && phone.isLeftHanded)
      .environment(\.isPlainPhone, !folds && !isPad && !display.isLow)
      .environment(\.rail, display.rail)
      .environment(\.folds, folds)
      .environment(\.hasRow, hasRow)
      // Where the camera's side isn't that of the thumb, there's no strip, and the tabs are in our row. That needs room at the bottom, so
      // with the camera there, the strip stays.
      .barsOnTop(folds && !camera.isLow && camera.side != nil && (camera.side == .leading) != phone.isLeftHanded)
      .background {
        // Only a view as large as the display is told about it.
        Color.clear
          .onGeometryChange(for: Camera.self) { place in
            guard let frame = place.camera else { return Camera() }
            return Camera(side: frame.midX < place.size.width / 2 ? .leading : .trailing, isLow: frame.maxY > place.size.height - 90, frame: frame)
          } action: { new in
            camera = new
            note("\(new)")
          }
          .ignoresSafeArea()
      }
  }

  /// For the tests: what the display is like in every position.
  private func note(_ line: String) {
    #if DEBUG
    guard let ready = Demo.value("-ready") else { return }
    let file = URL(filePath: ready).deletingLastPathComponent().appending(path: "displays.txt")
    try? (((try? String(contentsOf: file, encoding: .utf8)) ?? "") + line + "\n").write(to: file, atomically: true, encoding: .utf8)
    #endif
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

  /// The camera, or the island around it.
  var camera: CGRect? {
    guard #available(iOS 27.1, *) else { return nil }
    return reservedRegions(kind: .occlusion).map(\.frame).max { $0.width * $0.height < $1.width * $1.height }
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
  /// same whether it's flat or bent, so hardly anything moves, and nothing is nearer to the middle than 24 points.
  func halves(margin: CGFloat = Metrics.margin) -> Halves? {
    guard isUnfolded, size.width >= 760, let crease, crease.height > crease.width else { return nil }
    let gap = max(crease.width, 48)
    let halves = Halves(leading: crease.midX - gap / 2 - margin, gap: gap, trailing: size.width - margin - crease.midX - gap / 2)
    // While the window is on its way to another size, the fold can still be where it was.
    return min(halves.leading, halves.trailing) > 160 ? halves : nil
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
    let column = (leading - spacing * CGFloat(each - 1)) / CGFloat(each)
    // The second side takes what's left, so that they always end with everything else on the page.
    return (1...each).map { GridItem(.fixed(column), spacing: $0 == each ? gap : spacing, alignment: .top) }
      + (1...each).map { GridItem(.flexible(minimum: 40), spacing: $0 == each ? 0 : spacing, alignment: .top) }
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
  let fades: Bool
  @Environment(\.rail) private var rail
  @Environment(\.folds) private var folds

  func body(content: Content) -> some View {
    let isLeading = rail == .leading, fade = fades && folds ? Metrics.margin : 0
    content
      .padding(isLeading ? .leading : .trailing, rail == nil ? 0 : 1)
      // A word that goes on beneath an edge that can't be seen would look cut off.
      .mask {
        HStack(spacing: 0) {
          if isLeading { LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing).frame(width: fade) }
          Color.black
          if !isLeading { LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: fade) }
        }
        .padding(.vertical, -40)
      }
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

  /// Says how wide the columns beside the fold are, if there are two. It has to be around a page's navigation, and not in what scrolls: that
  /// gets as wide as what's in it, which is as wide as was measured last.
  func measuresHalves(_ action: @escaping (Halves?) -> Void) -> some View {
    background { Color.clear.onGeometryChange(for: Halves?.self) { $0.halves() } action: { action($0) } }
  }

  /// The place of a small button's label, all of which can be tapped. On a phone that folds, where thumbs come from the sides, it's never smaller than a finger.
  func fingerSized(width: CGFloat? = nil, height: CGFloat? = nil) -> some View { modifier(FingerSized(width: width, height: height)) }

  /// For what scrolls sideways. If it touched the rail, it would carry on beneath the clock and the tabs, so it ends just before it.
  func endsBeforeRail(fades: Bool = false) -> some View { modifier(EndsBeforeRail(fades: fades)) }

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
