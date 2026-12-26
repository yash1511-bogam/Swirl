import SwiftUI
import TorrentEngine

/// The queue as things on a table: take one by its handle, and the others make room as it passes.
struct ReorderableQueue: View {
  @Environment(TorrentStore.self) private var store
  let rows: [TorrentSnapshot]

  @State private var order: [TorrentID] = []
  @State private var held: TorrentID?
  @State private var heights: [TorrentID: CGFloat] = [:]
  /// Where the finger is compared to where it took the row, and how far the row's place has moved since.
  @State private var drag: CGFloat = 0
  @State private var shifted: CGFloat = 0
  private let spacing: CGFloat = 8

  private var shown: [TorrentSnapshot] {
    let known = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
    return (order.isEmpty ? rows.map(\.id) : order).compactMap { known[$0] }
  }

  var body: some View {
    VStack(spacing: spacing) {
      Text("Drag the handles. Transfers at the top start first.")
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 4)
      let shown = shown
      ForEach(Array(shown.enumerated()), id: \.element.id) { index, torrent in
        let isHeld = held == torrent.id
        TransferCard(torrent: torrent, isCompact: true, isLifted: isHeld, position: index + 1)
          .overlay(alignment: .trailing) { handle(torrent.id) }
          .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { heights[torrent.id] = $0 }
          .scaleEffect(isHeld && !Motion.isReduced ? 1.035 : 1)
          .offset(y: isHeld ? drag - shifted : 0)
          .zIndex(isHeld ? 1 : 0)
          .accessibilityActions {
            Button("Move Up") { place(torrent.id, at: index - 1) }
            Button("Move Down") { place(torrent.id, at: index + 1) }
            Button("Move to Top") { place(torrent.id, at: 0) }
            Button("Move to Bottom") { place(torrent.id, at: shown.count - 1) }
          }
      }
    }
    .onChange(of: rows.map(\.id), initial: true) { _, new in
      // The engine's order comes back with its next update. Until then the row stays where it was put.
      if held == nil { Motion.run { order = new } }
    }
  }

  private func handle(_ id: TorrentID) -> some View {
    Image(systemName: "line.3.horizontal")
      .font(.body.weight(.semibold))
      .foregroundStyle(held == id ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
      .frame(width: 58, height: 58)
      .contentShape(.rect)
      .gesture(
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
          .onChanged { move(id, by: $0.translation.height) }
          .onEnded { drop(id, velocity: $0.velocity.height) }
      )
      .accessibilityHidden(true)
  }

  private func move(_ id: TorrentID, by distance: CGFloat) {
    if held != id {
      Haptics.prepare()
      Haptics.play(.lift)
      drag = 0
      shifted = 0
      withAnimation(Motion.considerate(Motion.light)) { held = id }
    }
    drag = distance
    guard let index = order.firstIndex(of: id) else { return }
    let ahead = drag - shifted
    if ahead > 0, index + 1 < order.count {
      let step = (heights[order[index + 1]] ?? 60) + spacing
      if ahead > step * 0.55 { swap(index, index + 1, shift: step) }
    } else if ahead < 0, index > 0 {
      let step = (heights[order[index - 1]] ?? 60) + spacing
      if -ahead > step * 0.55 { swap(index, index - 1, shift: -step) }
    }
  }

  private func swap(_ a: Int, _ b: Int, shift: CGFloat) {
    Haptics.play(.shift)
    // The held row's place jumps while the row itself stays under the finger, so both change together.
    withAnimation(Motion.considerate(Motion.light)) {
      order.swapAt(a, b)
      shifted += shift
    }
  }

  private func drop(_ id: TorrentID, velocity: CGFloat) {
    guard held == id else { return }
    Haptics.play(.land)
    if let index = order.firstIndex(of: id) { store.moveInQueue([id], to: index) }
    withAnimation(Motion.release(velocity: velocity, distance: shifted - drag, duration: 0.38, bounce: 0.24)) {
      held = nil
      drag = 0
      shifted = 0
    }
  }

  private func place(_ id: TorrentID, at index: Int) {
    guard let old = order.firstIndex(of: id), order.indices.contains(index) else { return }
    order.move(fromOffsets: [old], toOffset: index > old ? index + 1 : index)
    store.moveInQueue([id], to: index)
  }
}
