import SwiftUI

/// Something a swipe can do.
struct SwipeAction: Identifiable {
  let id: String
  let title: String
  let symbol: String
  let tint: Color
  let perform: @MainActor () -> Void
}

/// A row that slides aside under the finger and shows what's beneath it.
///
/// Let go early and it closes, a little further and the buttons stay. All the way across, the first action
/// takes over the whole space with a click, and happens when the finger lifts. Moving back takes that away
/// again, with another click. The row can be caught at any moment.
struct SwipeRow<ID: Hashable, Content: View>: View {
  let id: ID
  /// The row whose buttons show, so that opening one closes the others.
  @Binding var openRow: ID?
  var isEnabled = true
  var radius: CGFloat = Metrics.cardRadius
  let leading: [SwipeAction]
  let trailing: [SwipeAction]
  @ViewBuilder let content: Content

  @State private var offset: CGFloat = 0
  @State private var start: CGFloat = 0
  @State private var width: CGFloat = 360
  @State private var isArmed = false
  @State private var presented = Presented()
  @Environment(\.folds) private var folds

  private static var button: CGFloat { 76 }
  private static var gap: CGFloat { 8 }

  var body: some View {
    content
      .offset(offset, along: .horizontal, noting: presented)
      .background {
        if offset != 0 {
          HStack(spacing: 0) {
            if offset > 0 {
              buttons(leading, from: .leading)
              Spacer(minLength: 0)
            } else {
              Spacer(minLength: 0)
              buttons(trailing, from: .trailing)
            }
          }
        }
      }
      .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
      .gesture(
        SidewaysPan(
          isEnabled: isEnabled, border: folds ? 24 : 0, allows: { rightwards in offset != 0 || !(rightwards ? leading : trailing).isEmpty }, onBegan: begin,
          onChanged: change, onEnded: end))
      .onChange(of: openRow) { _, new in if new != id, offset != 0 { settle(at: 0, velocity: 0) } }
      .onChange(of: isEnabled) { _, isEnabled in if !isEnabled, offset != 0 { settle(at: 0, velocity: 0) } }
      .accessibilityActions {
        ForEach(leading + trailing) { action in Button(action.title, action: action.perform) }
      }
  }

  // MARK: Beneath the row

  private func buttons(_ actions: [SwipeAction], from edge: HorizontalEdge) -> some View {
    let room = max(abs(offset) - Self.gap, 0), count = CGFloat(actions.count)
    let each = max((room - Self.gap * (count - 1)) / count, 0)
    // The first action is the outermost one, where the thumb started.
    let ordered = edge == .leading ? actions : actions.reversed()
    return HStack(spacing: isArmed ? 0 : Self.gap) {
      ForEach(ordered) { action in
        let isFirst = action.id == actions.first?.id
        Button {
          settle(at: 0, velocity: 0)
          action.perform()
        } label: {
          VStack(spacing: 4) {
            Image(systemName: action.symbol).font(.system(size: 18, weight: .semibold)).symbolVariant(.fill)
            Text(action.title).font(.caption2.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7)
          }
          .foregroundStyle(.white)
          .scaleEffect(isArmed && isFirst ? 1.12 : min(max(each / Self.button, 0.3), 1))
          .opacity(each > 26 || isArmed ? 1 : 0)
          .padding(.horizontal, 4)
          .frame(width: isArmed ? (isFirst ? room : 0) : each)
          .frame(maxHeight: .infinity)
          .background(action.tint.gradient, in: .rect(cornerRadius: min(radius, max(each, room > 0 && isArmed ? room : 0) / 2), style: .continuous))
          .clipped()
        }
        .buttonStyle(PressStyle(scale: 0.95))
      }
    }
    .accessibilityHidden(true)
  }

  // MARK: The finger

  private func opening(_ actions: [SwipeAction]) -> CGFloat {
    actions.isEmpty ? 0 : CGFloat(actions.count) * (Self.button + Self.gap)
  }

  private func begin() {
    Haptics.prepare()
    // Wherever the row is right now, even halfway through a spring.
    start = presented.value
    var still = Transaction()
    still.disablesAnimations = true
    withTransaction(still) { offset = start }
    openRow = id
  }

  private func change(_ pan: PanState) {
    let moved = start + pan.translation.width
    offset = Motion.bounded(moved, in: (trailing.isEmpty ? 0 : -width)...(leading.isEmpty ? 0 : width))
    let actions = moved > 0 ? leading : trailing
    let isFar = !actions.isEmpty && abs(moved) > max(width * 0.52, opening(actions) + 44)
    guard isFar != isArmed else { return }
    Haptics.play(isFar ? .arm : .disarm)
    Motion.run(Motion.light) { isArmed = isFar }
  }

  private func end(_ pan: PanState, _ isCancelled: Bool) {
    let velocity = pan.velocity.x, side = offset > 0 ? leading : trailing, sign: CGFloat = offset > 0 ? 1 : -1
    if isArmed, !isCancelled, let action = side.first {
      settle(at: 0, velocity: velocity)
      action.perform()
      return
    }
    let open = opening(side), landing = Motion.landing(from: offset, velocity: velocity) * sign
    let stays = !isCancelled && open > 0 && landing > open * 0.5
    settle(at: stays ? sign * open : 0, velocity: velocity)
  }

  private func settle(at target: CGFloat, velocity: CGFloat) {
    withAnimation(Motion.release(velocity: velocity, distance: target - offset)) {
      offset = target
      isArmed = false
    }
    if target == 0, openRow == id { openRow = nil }
  }
}
