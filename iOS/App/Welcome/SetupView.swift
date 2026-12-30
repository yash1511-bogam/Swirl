import SwiftUI
import UserNotifications

/// What Swirl can do and what it needs for it, one card at a time. The cards are a stack of things that follow
/// the finger, and each can be decided right on it.
struct SetupView: View {
  @Environment(AppModel.self) private var app
  @Environment(AppSettings.self) private var settings
  @Environment(PhoneSettings.self) private var phone
  @Binding var arrowFrame: CGRect
  let onFinish: () -> Void
  @Environment(\.dynamicTypeSize) private var typeSize
  @Environment(\.rail) private var rail

  private enum Card: Int, CaseIterable, Identifiable {
    case notifications, folder, network, background, haptics
    var id: Int { rawValue }

    /// Without something to vibrate there's nothing to say about it.
    @MainActor static let shown = allCases.filter { $0 != .haptics || Haptics.isAvailable }
  }

  @State private var index = 0
  @State private var hasArrived = false
  @State private var reading: Legal.Kind?
  @State private var status: UNAuthorizationStatus = .notDetermined
  @State private var isPicking = false

  var body: some View {
    @Bindable var phone = phone
    GeometryReader { geometry in
      if let halves = typeSize.isAccessibilitySize ? nil : geometry.halves(margin: Self.margin) { pages(halves, height: geometry.size.height) } else { column(geometry) }
    }
    .onCanvas()
    .task { status = await app.notifier.status }
    #if DEBUG
    .onAppear { if let number = Demo.value("-card").flatMap(Int.init) { index = min(number, Card.shown.count - 1) } }
    #endif
    .sheet(item: $reading) { kind in
      NavigationStack {
        LegalText(kind: kind, card: Color.cardFill)
          .onCanvas()
          .navigationTitle(Legal.current.document(kind).title)
          .toolbarTitleDisplayMode(.inline)
          .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", systemImage: "checkmark") { reading = nil } } }
      }
    }
    .fileImporter(isPresented: $isPicking, allowedContentTypes: [.folder]) { result in
      guard case .success(let url) = result else { return }
      FolderAccess.remember(url)
      settings.downloadLocation = .folder(url)
      Haptics.play(.success)
    }
  }

  // MARK: Layouts

  private static let margin: CGFloat = 24

  /// Opened wide, the welcome has the page on one side of the fold, and what there is to decide the one on the other. Both are in the middle of their
  /// page, and as high as each other.
  private func pages(_ halves: Halves, height: CGFloat) -> some View {
    HStack(spacing: halves.gap) {
      VStack(spacing: 0) {
        arrow(min(max(height * 0.25, 120), 190))
        Text("Welcome to Swirl").font(.system(.largeTitle, weight: .bold)).padding(.top, 28)
        Text("Choose what Swirl can do. You can change any of these later in Settings.")
          .font(.title3)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
          .frame(maxWidth: 340)
          .padding(.top, 8)
      }
      // The arrow's point pulls the eye down, so the middle looks right a little higher.
      .padding(.bottom, height * 0.05)
      .frame(width: halves.leading)
      VStack(spacing: 0) {
        GeometryReader { room in deck(room.size, margin: 0) }
          // A card that's thrown ends where its page does.
          .clipShape(Sides(isClipped: true, more: 22))
          .zIndex(hasArrived ? 1 : 0)
        dots.padding(.bottom, 14)
        BigButton(title: isLast ? "Start Using Swirl" : "Continue", action: next).padding(.horizontal, -Metrics.margin)
        Acceptance { reading = $0 }.font(.caption).foregroundStyle(.secondary).padding(.top, 4)
      }
      .frame(width: halves.trailing)
    }
    .padding(.horizontal, Self.margin)
    .padding(.vertical, 12)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private func column(_ geometry: GeometryProxy) -> some View {
    let size = geometry.size
    // Standing like a laptop, the cards have the upper half and the button the lower one.
    let bend = geometry.bend.flatMap { $0.width > $0.height ? $0 : nil }
    // The cards need the room more than the words above them do. Closed, a phone that folds is wide but not tall.
    let isShort = size.height < (rail == nil ? 560 : 700) || typeSize.isAccessibilitySize || bend != nil
    // On a tablet everything is larger, and not only farther apart.
    let isLarge = size.width >= 700 && size.height >= 900
    return VStack(spacing: 0) {
      if !isShort {
        VStack(spacing: 0) {
          arrow(isLarge ? 112 : 84).padding(.top, 8)
          Text("Welcome to Swirl").font((isLarge ? Font.largeTitle : .title).weight(.bold)).padding(.top, 16)
          Text("Choose what Swirl can do. You can change any of these later in Settings.")
            .font(isLarge ? .title3 : .subheadline)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 36)
            .padding(.top, 4)
        }
        // On a tall display, the words and the cards stay together.
        .padding(.top, max((size.height - 1000) * 0.4, 0))
      } else if size.height >= 520, bend == nil, !typeSize.isAccessibilitySize {
        // The outside of a phone that folds has room for a small one.
        VStack(spacing: 8) {
          arrow(52)
          Text("Welcome to Swirl").font(.title2.weight(.bold))
        }
        .padding(.top, 18)
      }
      GeometryReader { room in deck(room.size) }
        .frame(height: bend?.minY)
        .endsBeforeRail()
        // Beside something else, a card that's thrown ends where its side does.
        .clipShape(Sides(isClipped: rail != nil))
        // Its shadow lies on what's behind the button, but it comes up from behind.
        .zIndex(hasArrived ? 1 : 0)
      if let bend { Spacer(minLength: bend.height) }
      dots.padding(.bottom, 16)
      BigButton(title: isLast ? "Start Using Swirl" : "Continue", action: next).padding(.bottom, 12)
      Acceptance { reading = $0 }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 24).padding(.bottom, 8)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private func arrow(_ size: CGFloat) -> some View {
    LayeredArrow(size: size).onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { arrowFrame = $0 }
  }

  private var isLast: Bool { index == Card.shown.count - 1 }

  private var held: CGFloat? {
    #if DEBUG
    Demo.value("-held").flatMap(Double.init).map { CGFloat($0) }
    #else
    nil
    #endif
  }

  /// - Parameter margin: What stays free on either side.
  private func deck(_ size: CGSize, margin: CGFloat = SetupView.margin) -> some View {
    let cards = Card.shown, above: CGFloat = size.height < 330 ? 8 : rail != nil || margin == 0 ? 14 : 22
    let room = CGSize(width: size.width - margin * 2, height: size.height - CardStack<EmptyView>.room - above * 2)
    let shape = CardShape.fitting(room, isLargeText: typeSize.isAccessibilitySize)
    return CardStack(
      count: cards.count, top: $index, size: shape.size, radius: 32, color: .cardFill,
      feel: { Haptics.play($0 == .passed ? .tick : .land) }, held: held
    ) { index, gone in page(cards[index], shape: shape, isTop: index == self.index, gone: gone) }
      .padding(.vertical, above)
      .frame(maxHeight: .infinity)
      // The pile comes up from below, once the arrow has arrived.
      .offset(y: hasArrived ? 0 : 90)
      .opacity(hasArrived ? 1 : 0)
      .onAppear { withAnimation(Motion.considerate(.spring(duration: 0.6, bounce: 0.2).delay(0.08))) { hasArrived = true } }
  }

  private var dots: some View {
    HStack(spacing: 8) {
      ForEach(Card.shown.indices, id: \.self) { item in
        Capsule()
          .fill(item == index ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary))
          .frame(width: item == index ? 24 : 8, height: 8)
      }
    }
    .moves(Motion.light, with: index)
    .accessibilityHidden(true)
  }

  // MARK: Cards

  @ViewBuilder private func page(_ card: Card, shape: CardShape, isTop: Bool, gone: CGFloat) -> some View {
    let place = CardPlace(shape: shape, isTop: isTop, gone: gone)
    switch card {
    case .notifications:
      SetupCard(place: place, symbol: "bell.badge", hue: .coral, title: "Notifications", detail: "Know when a download finishes or needs attention, and play or open it from there.") {
        switch status {
        case .authorized, .provisional, .ephemeral: GrantedBadge()
        case .denied: SetupButton("Open Settings") { openSystemSettings() }
        default:
          SetupButton("Allow") {
            Task {
              let isAllowed = await app.notifier.requestAuthorization()
              status = await app.notifier.status
              if isAllowed { Haptics.play(.success) }
            }
          }
        }
      }
    case .folder:
      SetupCard(
        place: place, symbol: "folder", hue: .blue, title: "Download Location",
        detail: "Downloads are in the Files app, under Swirl. You can choose another folder, such as one in iCloud Drive or on a drive you connect."
      ) {
        VStack(spacing: 12) {
          LocationLabel(location: settings.downloadLocation).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
          SetupButton("Choose…", isQuiet: true) { isPicking = true }
        }
      }
    case .network:
      SetupCard(place: place, symbol: "network", hue: .teal, title: "Local Network", detail: "Find peers on your network for faster transfers. iOS will ask for permission.") {
        if settings.localNetworkRequested { GrantedBadge(title: "Requested") } else {
          SetupButton("Allow") {
            Haptics.play(.success)
            Motion.run { settings.localNetworkRequested = true }
          }
        }
      }
    case .background:
      SetupCard(
        place: place, symbol: "lock.iphone", hue: .green, title: "While You’re Away",
        detail: "Downloads can carry on after you leave the app, and show how far they are on your Lock Screen and in the Dynamic Island."
      ) {
        @Bindable var phone = phone
        @Bindable var settings = settings
        VStack(spacing: 12) {
          Toggle("Continue in the background", isOn: $phone.continuesInBackground)
          Toggle("Live Activities", isOn: $settings.showLiveActivity)
        }
        .font(.subheadline.weight(.medium))
        .holdsCard()
      }
    case .haptics:
      SetupCard(place: place, symbol: "hand.tap", hue: .rose, title: "Haptics", detail: "Swirl answers your touch: a tick for a notch, a soft thud when something lands.") {
        @Bindable var phone = phone
        VStack(spacing: 12) {
          HapticTrack(isOn: phone.haptics)
          Toggle("Haptics", isOn: $phone.haptics).font(.subheadline.weight(.medium))
        }
        .holdsCard()
      }
    }
  }

  private func next() {
    if isLast { finish() } else { index += 1 }
  }

  private func finish() {
    // Peers on the local network are part of normal operation. iOS asks the first time Swirl reaches them.
    settings.localNetworkRequested = true
    Haptics.play(.success)
    Motion.run(Motion.heavy, onFinish)
  }
}

/// Where a card is in the pile, and what it looks like.
private struct CardPlace {
  let shape: CardShape, isTop: Bool, gone: CGFloat
}

/// Only the sides: what a card throws up or down can be seen.
private struct Sides: Shape {
  let isClipped: Bool
  /// How much more can be seen, so that a card as wide as its side keeps its shadow.
  var more: CGFloat = 0
  func path(in rect: CGRect) -> Path { Path(isClipped ? rect.insetBy(dx: -more, dy: -200) : rect.insetBy(dx: -2000, dy: -2000)) }
}

/// All of them are the same size, with their signs, words and buttons on the same lines, whatever they say.
private struct SetupCard<Control: View>: View {
  let place: CardPlace
  let symbol: String
  let hue: Hue
  let title: LocalizedStringKey
  let detail: LocalizedStringKey
  @ViewBuilder let control: Control
  @Environment(\.colorScheme) private var scheme
  @Environment(\.dynamicTypeSize) private var typeSize

  var body: some View {
    let shape = place.shape
    if shape.isWide { wide(shape) } else { tall(shape) }
  }

  /// The sign has one side, and what there is to read and decide the other.
  private func wide(_ shape: CardShape) -> some View {
    HStack(spacing: 0) {
      SignSheets(symbol: symbol, hue: hue, size: shape.sign, isTop: place.isTop, gone: place.gone)
        .frame(width: shape.field - 12)
        .frame(maxHeight: .infinity)
        .background(hue.color(in: scheme).opacity(0.1), in: .rect(cornerRadius: 22, style: .continuous))
      VStack(alignment: .leading, spacing: 0) {
        Spacer(minLength: 0)
        words(.leading)
        Spacer(minLength: shape.size.height < 240 ? 6 : 16)
        control.frame(maxWidth: 420, alignment: .leading)
        Spacer(minLength: 0)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, shape.isRoomy ? 28 : 20)
      .padding(.vertical, 4)
    }
    .padding(12)
    .accessibilityElement(children: .contain)
  }

  private func tall(_ shape: CardShape) -> some View {
    // Where there isn't much height, the sign is beside the words.
    let isLow = shape.size.height < 330 || typeSize.isAccessibilitySize
    return VStack(spacing: 0) {
      if isLow {
        HStack(spacing: 16) {
          if !typeSize.isAccessibilitySize { SignSheets(symbol: symbol, hue: hue, size: 60, isTop: place.isTop, gone: place.gone).padding(12) }
          words(.leading)
        }
        .padding(8)
      } else {
        SignSheets(symbol: symbol, hue: hue, size: shape.sign, isTop: place.isTop, gone: place.gone)
          .frame(maxWidth: .infinity)
          .frame(height: shape.field)
          .background(hue.color(in: scheme).opacity(0.1), in: .rect(cornerRadius: 22, style: .continuous))
        words(.center).padding(.horizontal, 12).padding(.top, shape.isRoomy ? 28 : 16)
      }
      Spacer(minLength: 12)
      control.padding(.horizontal, shape.isRoomy ? 24 : 8).padding(.bottom, shape.isRoomy ? 20 : 4)
    }
    .padding(12)
    .accessibilityElement(children: .contain)
  }

  private func words(_ side: HorizontalAlignment) -> some View {
    let isRoomy = place.shape.isRoomy
    let text = VStack(alignment: side, spacing: isRoomy ? 10 : 6) {
      Text(title).font((isRoomy ? Font.title : .title2).weight(.bold))
      Text(detail).font(isRoomy ? .body : .subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
    .multilineTextAlignment(side == .center ? .center : .leading)
    .frame(maxWidth: .infinity, alignment: side == .center ? .center : .leading)
    return ViewThatFits(in: .vertical) {
      text
      ScrollView { text }
    }
  }
}

private struct SetupButton: View {
  let title: LocalizedStringKey
  var isQuiet = false
  let action: () -> Void

  init(_ title: LocalizedStringKey, isQuiet: Bool = false, action: @escaping () -> Void) {
    self.title = title
    self.isQuiet = isQuiet
    self.action = action
  }

  var body: some View {
    Button(action: action) {
      Text(title)
        .font(.headline)
        .foregroundStyle(.tint)
        .padding(.horizontal, 24)
        .frame(minHeight: 48)
        .background(isQuiet ? AnyShapeStyle(Color.well) : AnyShapeStyle(Color.accentColor.opacity(0.14)), in: .capsule)
    }
    .buttonStyle(.press)
  }
}

private struct GrantedBadge: View {
  var title: LocalizedStringKey = "Allowed"

  var body: some View {
    Label(title, systemImage: "checkmark.circle.fill").font(.headline).foregroundStyle(.green).frame(minHeight: 48).transition(.pop)
  }
}

/// A knob on a track with notches, only there to be felt.
struct HapticTrack: View {
  let isOn: Bool
  @State private var position: CGFloat = 0.5
  @State private var start: CGFloat?
  @State private var notch = 4
  private let notches = 9

  var body: some View {
    GeometryReader { geometry in
      let room = geometry.size.width - 48
      ZStack(alignment: .leading) {
        Capsule().fill(Color.well)
        HStack(spacing: 0) {
          ForEach(0..<notches, id: \.self) { index in
            Circle().fill(.primary.opacity(index == notch ? 0 : 0.18)).frame(width: 5, height: 5).frame(maxWidth: .infinity)
          }
        }
        .padding(.horizontal, 24 - room / CGFloat(notches - 1) / 2)
        Circle()
          .fill(.white)
          .overlay { LayeredArrow(size: 28) }
          .shadow(color: .black.opacity(0.18), radius: start == nil ? 5 : 10, y: start == nil ? 2 : 6)
          .frame(width: 48, height: 48)
          .scaleEffect(start == nil ? 1 : 1.1)
          .offset(x: position * room)
      }
      // All of the track is for the knob, not just the knob itself: a finger beside it would push the card away that it's on.
      .contentShape(.capsule)
      .gesture(
        DragGesture(minimumDistance: 0)
          .onChanged { drag in
            if start == nil {
              Haptics.play(.lift)
              // Held by the knob it keeps its place under the finger. From beside it, it comes to the finger.
              let isOnKnob = abs(drag.startLocation.x - position * room - 24) <= 24
              withAnimation(Motion.considerate(Motion.light)) {
                start = isOnKnob ? position : min(max((drag.startLocation.x - 24) / max(room, 1), 0), 1)
                position = start ?? position
              }
            }
            position = Motion.bounded((start ?? 0.5) + drag.translation.width / max(room, 1), in: 0...1, limit: 0.12)
            let new = min(max(Int((position * CGFloat(notches - 1)).rounded()), 0), notches - 1)
            if new != notch {
              notch = new
              Haptics.play(.tick)
            }
          }
          .onEnded { drag in
            let rest = CGFloat(notch) / CGFloat(notches - 1)
            withAnimation(Motion.release(velocity: drag.velocity.width, distance: (rest - position) * room, bounce: 0.35)) {
              position = rest
              start = nil
            }
            Haptics.play(.land)
          })
    }
    .frame(height: 48)
    .opacity(isOn ? 1 : 0.5)
    .accessibilityHidden(true)
  }
}
