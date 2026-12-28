import SwiftUI

/// The round + button. It opens into its choices as one piece of glass. It works like a key on a keyboard, too:
/// press, slide to a choice and let go. It floats in the corner that a thumb rests on. On a phone that folds, that's an outer one:
/// opened, the one across from the tabs, also when details beside the list have the other half. Closed, the one away from the hinge.
struct AddMenu: View {
  @Environment(AppModel.self) private var app
  @Environment(TorrentStore.self) private var store
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.isUnfolded) private var isUnfolded
  @Environment(\.rail) private var rail
  @State private var highlighted: Int?
  @State private var pressed = false
  @State private var openedByHolding = false
  @State private var hasSlid = false
  @State private var holding: Task<Void, Never>?
  /// How far the bend of a half-open phone reaches into this page from its trailing edge.
  @State private var bend: CGFloat = 0
  @ScaledMetric(relativeTo: .body) private var row: CGFloat = 52
  private let size = Metrics.addButton
  private let width: CGFloat = 288

  private struct Choice {
    let title: LocalizedStringKey, symbol: String
    let perform: @MainActor () -> Void
  }

  private var choices: [Choice] {
    [
      Choice(title: "Open Torrent File…", symbol: "document.badge.plus") { app.navigator.isPickingTorrent = true },
      Choice(title: "Add Magnet Link…", symbol: "link.badge.plus") { store.isAddingMagnet = true },
      Choice(title: "Paste Link", symbol: "document.on.clipboard") { pasteLink() },
      Choice(title: "Download Video or Audio…", symbol: "play.rectangle.on.rectangle") { store.downloadMedia() },
      Choice(title: "Add RSS Feed…", symbol: "dot.radiowaves.up.forward") {
        app.navigator.open(.feeds)
        store.isAddingFeed = true
      },
      Choice(title: "Create Torrent…", symbol: "square.and.arrow.up") { store.isCreatingTorrent = true },
    ]
  }

  /// The left one of two apps has its rail, and with it its outer edge, on the leading side.
  private var isLeading: Bool { isUnfolded || rail == .leading }
  private var corner: Alignment { isLeading ? .bottomLeading : .bottomTrailing }
  private var isOpen: Bool { app.navigator.isAdding }
  private var height: CGFloat { row * CGFloat(choices.count) + size + 12 }

  var body: some View {
    ZStack(alignment: corner) {
      if isOpen {
        Color.black.opacity(0.12)
          .ignoresSafeArea()
          .contentShape(.rect)
          .onTapGesture { toggle(false) }
          .transition(.opacity)
          .accessibilityHidden(true)
      }
      glass.padding(.horizontal, Metrics.margin).padding(.trailing, isLeading || bend == 0 ? 0 : bend + 8).padding(.bottom, 12)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: corner)
    .onGeometryChange(for: CGFloat.self) { $0.clearance(.bottom).trailing } action: { bend = $0 }
    .moves(Motion.regular, with: isOpen)
  }

  private var glass: some View {
    ZStack(alignment: corner) {
      if isOpen { list.transition(.opacity.combined(with: .scale(scale: 0.6, anchor: isLeading ? .bottomLeading : .bottomTrailing))) }
      Image(systemName: "plus")
        .font(.system(size: 24, weight: .semibold))
        .rotationEffect(.degrees(isOpen ? 135 : 0))
        .frame(width: size, height: size)
    }
    .frame(width: isOpen ? width : size, height: isOpen ? height : size, alignment: corner)
    .contentShape(.rect(cornerRadius: size / 2))
    .glassEffect(.regular.interactive(), in: .rect(cornerRadius: size / 2, style: .continuous))
    .scaleEffect(pressed && !isOpen && !reduceMotion ? 0.92 : 1)
    .coordinateSpace(.named("add"))
    .gesture(slide)
    .accessibilityElement(children: isOpen ? .contain : .ignore)
    .accessibilityLabel("Add Transfer")
    .accessibilityAddTraits(isOpen ? [] : .isButton)
    .accessibilityAction { toggle(true) }
    .accessibilityAction(.escape) { toggle(false) }
  }

  private var list: some View {
    VStack(spacing: 0) {
      ForEach(choices.indices, id: \.self) { index in
        HStack(spacing: 12) {
          Image(systemName: choices[index].symbol)
            .font(.system(size: 18, weight: .medium))
            .foregroundStyle(.tint)
            .frame(width: 30)
          Text(choices[index].title)
            .font(.body.weight(.medium))
            .lineLimit(1)
            .minimumScaleFactor(0.75)
          Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .frame(height: row)
        .background {
          if highlighted == index {
            RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Color.primary.opacity(0.1)).padding(.horizontal, 8).padding(.vertical, 2)
          }
        }
        .scaleEffect(highlighted == index ? 1.03 : 1)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { choose(index) }
      }
    }
    .padding(.top, 12)
    .frame(width: width, height: height, alignment: .top)
    .moves(Motion.light, with: highlighted)
  }

  // MARK: The finger

  private var slide: some Gesture {
    DragGesture(minimumDistance: 0, coordinateSpace: .named("add"))
      .onChanged { drag in
        if !pressed {
          withAnimation(Motion.press) { pressed = true }
          openedByHolding = false
          Haptics.prepare()
          hasSlid = false
          if !isOpen {
            // Held rather than tapped: open at once, so the finger can go on to a choice.
            holding = Task {
              try? await Task.sleep(for: .milliseconds(220))
              guard !Task.isCancelled, pressed, !isOpen else { return }
              openedByHolding = true
              toggle(true)
            }
          }
        }
        if !isOpen, hypot(drag.translation.width, drag.translation.height) > 14 {
          holding?.cancel()
          openedByHolding = true
          toggle(true)
        }
        if isOpen { point(at: drag.location) }
      }
      .onEnded { drag in
        holding?.cancel()
        withAnimation(Motion.press) { pressed = false }
        if isOpen, let index = highlighted {
          highlighted = nil
          // A tap was felt when the row lit up.
          if hasSlid { Haptics.play(.land) }
          choose(index)
        } else if isOpen {
          // Let go on the button itself: it closes, unless this same touch opened it.
          if !openedByHolding { toggle(false) }
        } else if hypot(drag.translation.width, drag.translation.height) < 14 {
          toggle(true)
        }
      }
  }

  private func choose(_ index: Int) {
    toggle(false)
    choices[index].perform()
  }

  private func point(at location: CGPoint) {
    // The shape grows from its bottom corner, so its height tells where the rows are.
    let index = Int(((location.y - 12) / row).rounded(.down))
    let isInside = location.x > -40 && location.x < width + 40 && location.y > 0
    let new = isInside && choices.indices.contains(index) ? index : nil
    guard new != highlighted else { return }
    if highlighted != nil || openedByHolding { hasSlid = true }
    highlighted = new
    if new != nil { Haptics.play(.tick) }
  }

  private func toggle(_ open: Bool) {
    // It lifts under a finger that's held. A tap only opens it.
    if open, openedByHolding { Haptics.play(.lift) }
    Motion.run { app.navigator.isAdding = open }
  }

  private func pasteLink() {
    guard UIPasteboard.general.hasStrings || UIPasteboard.general.hasURLs else {
      Haptics.play(.failure)
      return app.navigator.say(String(localized: "There’s nothing to paste. Copy a web link first."), symbol: "document.on.clipboard")
    }
    store.paste()
  }
}
